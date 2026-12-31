import Darwin
import Foundation
import ParameterStoreKit
import Subprocess
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
@testable import XcodeRunnerKit
@testable import XcodeRunnerCLI

@Suite(.timeLimit(.minutes(1)))
struct HostTransferTests {
    enum Route: String, CaseIterable { case local, remote, stalled, unacknowledged }

    @Test func onlyMacAppTestBuildsRequestDevelopmentSigning() throws {
        let selector = String(repeating: "A", count: 40)
        let name = "Apple Development: Fixture"
        let identity = DevelopmentSigningIdentity(name: name, selector: selector, team: "TEAM")
        let connection = try #require(try identity.connection(to: "socket"))
        #expect(!connection.contains(name))
        let environment = [DevelopmentSigningStatus.variable: connection]
        var request = XcodeBuildRequest(source: .workspace(URL(filePath: "App.xcworkspace")), scheme: "App",
                                        outputDirectory: .temporaryDirectory)
        func signing(_ action: XcodeBuildAction = .test) throws -> String? {
            try request.developmentSigningConnection(for: action, environment: environment)?.socket
        }
        request.developmentIdentity = try request.developmentSigningConnection(for: .test, environment: environment)?.identity
        #expect(try signing() == "socket")
        #expect(try signing(.buildForTesting) == "socket")
        #expect(try signing(.build) == nil)
        var defaults = HostJobOptions()
        defaults.buildSettings = [.init(name: "CODE_SIGNING_ALLOWED", value: "NO")]
        try defaults.apply(to: &request)
        #expect(!request.requiresDevelopmentSigning)
        request.arguments.append("CODE_SIGNING_ALLOWED=YES")
        #expect(request.requiresDevelopmentSigning)
        for disabled in ["NO", "false", "0"] {
            request.buildSettings["CODE_SIGNING_ALLOWED"] = disabled
            #expect(!request.requiresDevelopmentSigning)
        }
        request.buildSettings["CODE_SIGNING_ALLOWED"] = "YES"
        request.arguments += ["CODE_SIGN_STYLE=Manual", "CODE_SIGN_IDENTITY = -"]
        #expect(!request.requiresDevelopmentSigning)
        for other in ["Developer ID Application: Owner", "Apple Distribution", "", "Apple Development: Other", String(repeating: "B", count: 40)] {
            request.buildSettings["CODE_SIGN_IDENTITY"] = other
            #expect(!request.requiresDevelopmentSigning)
        }
        for allowed in ["Apple Development", name, selector.lowercased()] {
            request.buildSettings["CODE_SIGN_IDENTITY"] = allowed
            #expect(request.requiresDevelopmentSigning)
        }
        request.buildSettings["DEVELOPMENT_TEAM"] = "OTHER"
        #expect(!request.requiresDevelopmentSigning)
        request.buildSettings["DEVELOPMENT_TEAM"] = "TEAM"
        #expect(request.requiresDevelopmentSigning)
        request.destination = .managedSimulator(.init(runtimeIdentifier: "iOS", deviceTypeIdentifier: "Phone"))
        #expect(try signing() == nil)
        request.arguments += ["-destination", "platform=macOS"]
        #expect(try signing() == "socket")
        request.source = .package(.currentDirectory())
        #expect(try signing() == nil)
    }

    @Test(arguments: [SIGINT, SIGTERM, SIGHUP])
    func preparationCancellationStopsTheWholeProcessGroup(_ number: Int32) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let lease = root.appending(path: "lease")
        try Data().write(to: lease)
        let held = try FileHandle(forUpdating: lease)
        defer { try? held.close() }
        let output = Pipe()
        let signals = AsyncStream<Int32>.makeStream()
        let observed = AsyncStream<Data>.makeStream()
        output.fileHandleForReading.readabilityHandler = { handle in
            let data = handle.availableData
            observed.continuation.yield(data)
            if data.isEmpty { observed.continuation.finish() }
        }
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            observed.continuation.finish(); signals.continuation.finish()
        }
        let code = """
        import fcntl,os,signal,sys
        held=open(sys.argv[1],'r+')
        fcntl.flock(held,fcntl.LOCK_EX)
        child=os.fork()
        if child:
            os.waitpid(child,0)
        else:
            for number in (signal.SIGINT,signal.SIGTERM,signal.SIGHUP):
                signal.signal(number,signal.SIG_IGN)
            print(os.getpid(),flush=True)
            signal.pause()
        """
        let process = Task {
            try await HostTransfer.run("/usr/bin/python3", ["-c", code, lease.path], output: output.fileHandleForWriting,
                                       interrupts: signals.stream)
        }
        defer { process.cancel(); _ = await process.result }
        var events = observed.stream.makeAsyncIterator()
        var line = Data()
        while let data = await events.next() {
            line.append(data)
            if line.contains(10) { break }
        }
        let child = try #require(Int32(String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let exited = AsyncStream<Void>.makeStream()
        let monitor = DispatchSource.makeProcessSource(identifier: child, eventMask: .exit,
            queue: DispatchQueue(label: "host-update-preparation-exit"))
        monitor.setEventHandler { exited.continuation.yield(); exited.continuation.finish() }
        monitor.resume()
        defer { monitor.cancel(); exited.continuation.finish() }
        signals.continuation.yield(number)
        await #expect(throws: CancellationError.self) { _ = try await process.value }
        var stopped = exited.stream.makeAsyncIterator()
        _ = await stopped.next()
        #expect(flock(held.fileDescriptor, LOCK_EX | LOCK_NB) == 0)
    }

    @Test(arguments: RunnerWorkload.allCases)
    func hostUpdateMustNotWaitForItsOwnLocalBuild(_ workload: RunnerWorkload) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let base = HostExecutionPool(directory: installation.poolDirectory)
        try await base.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 1))
        let executable = root.appending(path: "xcodebuild")
        let release = root.appending(path: "release")
        try #require(mkfifo(release.path, S_IRUSR | S_IWUSR) == 0)
        try """
        #!/bin/sh
        printf '%s\\n%s\\n' "$XCODE_RUNNER_LOCAL_BUILD" "$XCODE_RUNNER_EXECUTION_POOL"
        IFS= read -r released < "$RELEASE_FILE"
        """.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var configured = XcodeRunner(executableURL: executable)
        configured.executionPool = workload.pool(in: base).respectingHostUpdates(in: installation.hostRoot)
        let runner = configured
        var request = XcodeBuildRequest(source: .package(root), scheme: "Fixture", outputDirectory: root.appending(path: "output"))
        request.environment = ["RELEASE_FILE": release.path, "HOME": root.appending(path: "Other").path]
        let configuredRequest = request
        let (output, continuation) = AsyncStream<Data>.makeStream()
        let build = Task {
            defer { continuation.finish() }
            return try await runner.run(.build, request: configuredRequest, onOutput: { continuation.yield($0) })
        }
        defer { build.cancel() }
        var line = Data()
        for await chunk in output {
            line.append(chunk)
            if line.filter({ $0 == 10 }).count == 2 { break }
        }
        let fields = line.split(separator: 10, omittingEmptySubsequences: false)
        try #require(fields.count == 3 && fields[2].isEmpty)
        let token = String(decoding: fields[0], as: UTF8.self)
        #expect(String(decoding: fields[1], as: UTF8.self) == base.directory.path(percentEncoded: false))
        let environment = [HostExecutionContext.localBuildEnvironmentKey: token,
            HostExecutionContext.poolEnvironmentKey: String(decoding: fields[1], as: UTF8.self)]
        #expect(try base.workloadForLocalBuild(token) == workload)
        #expect(try base.workloadForGitHubJob(token) == nil)
        #expect(try base.hasLocalBuildsForUpdate())
        #expect(throws: (any Error).self) { try Host.Update.requireIndependentCaller(environment: environment, installation: installation) }
        try Host.Update.requireIndependentCaller(environment: [HostExecutionContext.localBuildEnvironmentKey: "slot-0:local:" + UUID().uuidString], installation: installation)
        try Host.Update.requireIndependentCaller(environment: ["XCODE_RUNNER_HOST_ROOT": installation.hostRoot.path], installation: installation)
        #expect(throws: (any Error).self) {
            try Host.Update.requireIndependentCaller(environment: environment, installation: HostInstallation(homeDirectory: root.appending(path: "Other")))
        }
        let options = try BuildOptions.parse(["--local", "--scheme", "Fixture", "--destination", "platform=macOS"])
        var nested = XcodeRunner(executableURL: executable)
        try options.configureExecutionPools(of: &nested,
            host: (installation.poolDirectory, installation.hostRoot, true), environment: environment, installation: installation)
        let nestedPool = try #require(nested.executionPool)
        // A local context does not impersonate a GitHub reservation or a submitted workflow lease.
        if workload == .macOS { #expect(try await nestedPool.reserveAvailableSlot() == nil) }
        let writer = try FileHandle(forWritingTo: release)
        try writer.write(contentsOf: Data("release\n".utf8))
        try writer.close()
        _ = try await build.value
        #expect(try !base.hasLocalBuildsForUpdate())
        #expect(try base.workloadForLocalBuild(token) == nil)
        #expect(try await workload.pool(in: base).status()?.activeJobCount == 0)
        try Host.Update.requireIndependentCaller(environment: environment, installation: installation)
        #expect(try installation.updatePauseID() == nil)
    }

    @Test func aCustomPoolKeepsItsInheritedExecutionContext() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let managed = HostExecutionPool(directory: installation.poolDirectory).respectingHostUpdates(in: installation.hostRoot)
        try await managed.configure(maximumConcurrentJobs: 1)
        let custom = HostExecutionPool(directory: root.appending(path: "Custom"))
        try await custom.configure(maximumConcurrentJobs: 1)
        let executable = root.appending(path: "tool")
        try "#!/bin/sh\nprintf '%s\\n%s\\n' \"$XCODE_RUNNER_LOCAL_BUILD\" \"$XCODE_RUNNER_EXECUTION_POOL\"\n"
            .write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        var configured = XcodeRunner(executableURL: executable)
        configured.executionPool = custom
        let runner = configured
        let operation = await managed.slotOutcome(requestedAt: Date()) { context in
            do {
                let context = try #require(context)
                var request = XcodeBuildRequest(source: .package(root), scheme: "Fixture", outputDirectory: root.appending(path: "output"))
                request.environment = context.environment
                let result = try await runner.run(.build, request: request)
                let text = try String(contentsOf: result.logURL, encoding: .utf8)
                if case .slot(_, let token, let pool) = context {
                    #expect(text == token + "\n" + (try #require(pool)).path(percentEncoded: false) + "\n")
                }
                #expect(throws: (any Error).self) { try Host.Update.requireIndependentCaller(environment: context.environment, installation: installation) }
                return Result<Void, any Error>.success(())
            } catch { return Result<Void, any Error>.failure(error) }
        }
        try operation.value.get().get()
        #expect(operation.cleanupErrors.isEmpty)
        let unrelated = await custom.slotOutcome(requestedAt: Date()) { context in
            #expect(context == nil)
            return Result<Void, any Error> {
                try Host.Update.requireIndependentCaller(environment: context?.environment ?? [:], installation: installation)
            }
        }
        try unrelated.value.get().get()
        #expect(unrelated.cleanupErrors.isEmpty)
    }

    @Test(arguments: RunnerWorkload.allCases)
    func hostUpdateMustNotWaitForItsOwnGitHubReservation(_ workload: RunnerWorkload) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let base = HostExecutionPool(directory: installation.poolDirectory)
        try await base.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 1))
        let other = HostInstallation(homeDirectory: root.appending(path: "Other"))
        let token = try await workload.pool(in: base).withLocalSlot { slot in
            try await HostExecutionPool.withGitHubJob(slot: slot) { token in
                let environment = ["XCODE_RUNNER_GITHUB_JOB": token]
                #expect(throws: (any Error).self) { try Host.Update.requireIndependentCaller(environment: environment, installation: installation) }
                try Host.Update.requireIndependentCaller(environment: ["GITHUB_ACTIONS": "true", "RUNNER_NAME": "runner",
                    "XCODE_RUNNER_GITHUB_JOB": "slot-0:" + UUID().uuidString], installation: installation)
                try Host.Update.requireIndependentCaller(environment: environment, installation: other)
                let inherited = environment.merging(["HOME": other.homeDirectory.path,
                    "XCODE_RUNNER_HOST_ROOT": installation.hostRoot.path,
                    "XCODE_RUNNER_HOST_STORAGE_DIRECTORY": root.appending(path: "Storage").path]) { _, value in value }
                #expect(throws: (any Error).self) { try Host.Update.requireIndependentCaller(environment: inherited, installation: other) }
                return token
            }
        }
        try Host.Update.requireIndependentCaller(environment: ["XCODE_RUNNER_GITHUB_JOB": token], installation: installation)
        try Host.Update.requireIndependentCaller(environment: [:], installation: installation)
        #expect(try installation.updatePauseID() == nil)
    }

    @Test func onlyTheWorkerInheritsTheSlotEvenAfterALaunchFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let reservation = try #require(try await pool.reserveAvailableSlot())
        try await reservation.withDescriptor { slot in
            let file = FileHandle(fileDescriptor: slot, closeOnDealloc: false)
            try file.write(contentsOf: Data("worker".utf8))
            try file.seek(toOffset: 0)
            let reader = Subprocess.Configuration(executable: .path("/bin/cat"), arguments: ["/dev/fd/\(slot)"])
            let missing = Subprocess.Configuration(executable: .path(.init(root.appending(path: "missing").path)))
            await #expect(throws: SubprocessError.self) {
                _ = try await missing.run(inheritingSlot: slot, input: .none, output: .discarded, error: .discarded) { _ in }
            }
            #expect(fcntl(slot, F_GETFD) == (FD_CLOEXEC | FD_CLOFORK))
            let worker = try await reader.run(inheritingSlot: slot, input: .none, output: .string(limit: 16), error: .discarded) { _ in
                #expect(fcntl(slot, F_GETFD) == (FD_CLOEXEC | FD_CLOFORK))
            }
            #expect(worker.standardOutput == "worker")
            let other = try await Subprocess.run(reader, output: .discarded)
            #expect(!other.terminationStatus.isSuccess)
        }
    }

    @Test func hostUpdateMustNotWaitForItsSubmittedOperationLease() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let installation = HostInstallation(homeDirectory: root)
        let file = root.appending(path: "lease")
        let environment = ["XCODE_RUNNER_REMOTE_OPERATION_LEASE": file.path]
        try Host.Update.requireIndependentCaller(environment: environment, installation: installation)
        try Data().write(to: file)
        let lease = try FileHandle(forUpdating: file)
        defer { try? lease.close() }
        try Host.Update.requireIndependentCaller(environment: environment, installation: installation)
        #expect(flock(lease.fileDescriptor, LOCK_SH | LOCK_NB) == 0)
        #expect(throws: (any Error).self) { try Host.Update.requireIndependentCaller(environment: environment, installation: installation) }
        #expect(flock(lease.fileDescriptor, LOCK_UN) == 0)
        try Host.Update.requireIndependentCaller(environment: environment, installation: installation)
        #expect(try installation.updatePauseID() == nil)
    }

    @Test(arguments: [false, true], [false, true])
    func expiredHostedWorkUsesFreshUpdateAwareAdmission(workflow: Bool, trailingSlash: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let base = HostExecutionPool(directory: installation.poolDirectory)
        try await base.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1))
        let marker = RunnerIntake(hostRoot: installation.hostRoot).updatePauseRecord
        try Data(UUID().uuidString.utf8).write(to: marker)
        let host = (poolDirectory: installation.poolDirectory, hostRoot: installation.hostRoot, isWorkflow: workflow)
        let explicitPool = trailingSlash ? ["--pool-directory", installation.poolDirectory.path + "/"] : []
        let token = try await RunnerWorkload.macOS.pool(in: base).withLocalSlot { descriptor in
            try await HostExecutionPool.withGitHubJob(slot: descriptor) { token in
                let options = try BuildOptions.parse(["--local", "--scheme", "Fixture", "--destination", "platform=iOS Simulator"] + explicitPool)
                var continuation = XcodeRunner(executableURL: URL(filePath: "/usr/bin/true"))
                try options.configureExecutionPools(of: &continuation, host: host, environment: ["XCODE_RUNNER_GITHUB_JOB": token], installation: installation)
                let pool = try #require(continuation.executionPool)
                let slot = try #require(try await pool.reserveAvailableSlot())
                try await slot.withDescriptor { _ in }
                return token
            }
        }
        let options = try BuildOptions.parse(["--local", "--scheme", "Fixture", "--destination", "platform=macOS"] + explicitPool)
        var fresh = XcodeRunner(executableURL: URL(filePath: "/usr/bin/true"))
        try options.configureExecutionPools(of: &fresh, host: host, environment: ["XCODE_RUNNER_GITHUB_JOB": token], installation: installation)
        let selected = try #require(fresh.executionPool)
        #expect(try await selected.reserveAvailableSlot() == nil)
        try FileManager.default.removeItem(at: marker)
        let slot = try #require(try await selected.reserveAvailableSlot())
        try await slot.withDescriptor { _ in }
    }

    @Test(arguments: Route.allCases)
    func cancellationWaitsForReceiverRecovery(_ route: Route) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = root.appending(path: "restored")
        let payload = root.appending(path: "candidate.zip")
        try Data("data".utf8).write(to: payload)
        if route == .stalled {
            let large = try FileHandle(forWritingTo: payload)
            try large.truncate(atOffset: 64 * 1024 * 1024)
            try large.close()
        }
        let archive = try FileHandle(forReadingFrom: payload)
        defer { try? archive.close() }
        let output = Pipe()
        let ready = AsyncStream<Void>.makeStream()
        output.fileHandleForReading.readabilityHandler = { handle in
            if !handle.availableData.isEmpty { ready.continuation.yield() }
        }
        let signals = AsyncStream<Int32>.makeStream()
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            ready.continuation.finish()
            signals.continuation.finish()
        }
        let code = #"""
        import os,pathlib,signal,sys
        def recovered(*_):
            pathlib.Path(sys.argv[1]).write_text('restored')
            sys.exit(41)
        if sys.argv[2] == 'remote':
            assert sys.stdin.buffer.read(4) == b'data'
            os.write(1,b'\x00XHR_ARCHIVE_RECEIVED\x00')
            assert sys.stdin.buffer.readline() == b'start\n'
            print('ready',flush=True)
            assert sys.stdin.buffer.readline() == b'cancel\n'
            recovered()
        else:
            if sys.argv[2] == 'unacknowledged':
                assert sys.stdin.buffer.read(4) == b'data'
            signal.signal(signal.SIGTERM,recovered)
            print('ready'+' '*64,flush=True)
            signal.pause()
        """#
        let receiver = Task {
            defer { ready.continuation.finish() }
            return try await HostTransfer.runUpdate("/usr/bin/python3", ["-c", code, restored.path, route.rawValue],
                                             archive: route == .local ? nil : archive, output: output.fileHandleForWriting,
                                             interrupts: signals.stream)
        }
        defer { receiver.cancel() }
        for await _ in ready.stream { break }
        signals.continuation.yield(SIGTERM)
        signals.continuation.yield(SIGTERM)
        let status = try await receiver.value
        #expect(status == 41)
        #expect(try String(contentsOf: restored, encoding: .utf8) == "restored")
    }
    @Test(arguments: [false, true])
    func outputFailureKeepsReceiverAlive(closedPipe: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = root.appending(path: "restored")
        let sink = root.appending(path: "read-only-output")
        try Data().write(to: sink)
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        let output = try closedPipe ? pipe.fileHandleForWriting : FileHandle(forReadingFrom: sink)
        defer { try? output.close() }
        let signals = AsyncStream<Int32>.makeStream()
        defer { signals.continuation.finish() }
        let code = "import os,pathlib,sys; os.write(1,b'x'*1048576); pathlib.Path(sys.argv[1]).write_text('restored')"
        do {
            _ = try await HostTransfer.runUpdate("/usr/bin/python3", ["-c", code, restored.path], output: output, interrupts: signals.stream)
            Issue.record("A failed output write was reported as success")
        } catch {
            #expect(FileManager.default.fileExists(atPath: restored.path))
        }
    }

    @Test func closedInputReportsTransferFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appending(path: "candidate.zip")
        try Data(repeating: 0, count: 1024 * 1024).write(to: payload)
        let archive = try FileHandle(forReadingFrom: payload)
        defer { try? archive.close() }
        let signals = AsyncStream<Int32>.makeStream()
        defer { signals.continuation.finish() }
        await #expect(throws: (any Error).self) {
            _ = try await HostTransfer.runUpdate("/usr/bin/python3", ["-c", "import os,signal; os.close(0); signal.pause()"], archive: archive, interrupts: signals.stream)
        }
    }

    @Test(arguments: [0, 7])
    func sshAuthenticationKeepsTheTerminalSessionBeforeIsolatedTransfer(_ updateStatus: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let script = root.appending(path: "ssh")
        let log = root.appending(path: "calls.jsonl")
        let code = #"""
        #!/usr/bin/python3
        import json,os,pathlib,sys
        args=sys.argv[1:]
        root=pathlib.Path(__file__).parent
        control=pathlib.Path(args[args.index('-S')+1])
        with (root/'calls.jsonl').open('a') as log:
            log.write(json.dumps({'args':args,'session':os.getsid(0)})+'\n')
        if '-M' in args:
            control.touch()
        elif '-O' in args:
            control.unlink()
        else:
            assert sys.stdin.buffer.read(4) == b'data'
            os.write(1,b'\x00XHR_ARCHIVE_RECEIVED\x00')
            assert sys.stdin.buffer.readline() == b'start\n'
            sys.exit(int(args[-1]))
        """#
        try Data(code.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: script.path)
        let payload = root.appending(path: "candidate.zip")
        try Data("data".utf8).write(to: payload)
        let archive = try FileHandle(forReadingFrom: payload)
        defer { try? archive.close() }
        let result = try await HostTransfer.runSSHUpdate(to: "runner-alias", command: String(updateStatus), archive: archive, executable: script.path,
                                                       interrupts: { AsyncStream { _ in } })
        #expect(result == Int32(updateStatus))
        struct Call: Decodable { let args: [String]; let session: Int32 }
        let calls = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map {
            try JSONDecoder().decode(Call.self, from: Data($0.utf8))
        }
        try #require(calls.count == 3)
        #expect(calls[0].session == getsid(0))
        #expect(calls[1].session != getsid(0))
        let arguments = calls[0].args
        let control = arguments[try #require(arguments.firstIndex(of: "-S")) + 1]
        #expect(!FileManager.default.fileExists(atPath: URL(filePath: control).deletingLastPathComponent().path))
    }

}
