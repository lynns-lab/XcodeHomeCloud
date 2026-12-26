import ArgumentParser
import Darwin
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

extension Host {
    struct Update: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Install a signed XcodeHomeRunner app locally or on SSH destinations, one Mac at a time.",
            discussion: "Connect as the runner account from an independent management terminal, outside a running hosted job or submitted workflow. Stage the app before pausing execution and keep an existing pause. The running host must support this update API and use the same protocol."
        )
        @Argument(help: "The administrator-selected, signed XcodeHomeRunner.app.") var application: String?
        @Argument(help: "SSH destinations. Omit to update this Mac.") var destinations: [String] = []
        @Flag(help: "Update this Mac. Omit SSH destinations.") var local = false
        @Flag(help: .hidden) var status = false
        @Flag(help: .hidden) var health = false
        @Flag(help: .hidden) var confirmHandoff = false
        @Flag(help: .hidden) var identity = false
        @Flag(help: .hidden) var pauseForUpdate = false
        @Flag(help: .hidden) var finishUpdate = false
        @Option(help: .hidden) var updateID: String?

        func validate() throws {
            let reads = [status, health, identity, pauseForUpdate, finishUpdate, confirmHandoff].filter { $0 }.count
            guard !(local && !destinations.isEmpty), reads <= 1, (reads == 0) == (application != nil), reads == 0 || destinations.isEmpty else {
                throw ValidationError("Choose an app and optional SSH destinations.")
            }
        }

        func run() async throws {
            if identity { try HostApp.run(["update-identity"]) }
            if finishUpdate {
                guard let value = updateID, let updateID = UUID(uuidString: value) else { throw ValidationError("Supply --update-id with a UUID.") }
                guard case .saved = try await HostSettingsBridge().request(.finishUpdate(updateID)) else {
                    throw HostSettingsError("The service did not release the update pause.")
                }
                try write(true)
                return
            }
            if pauseForUpdate {
                guard let value = updateID, let updateID = UUID(uuidString: value) else { throw ValidationError("Supply --update-id with a UUID.") }
                guard case .updatePause(let acquired) = try await HostSettingsBridge().request(.pauseForUpdate(updateID)) else {
                    throw HostSettingsError("The installed host does not support update readiness.")
                }
                try write(acquired)
                return
            }
            if confirmHandoff {
                guard let value = updateID, let id = UUID(uuidString: value) else { throw ValidationError("Supply --update-id with a UUID.") }
                guard case .updateStatus(let report) = try await HostSettingsBridge().request(.confirmUpdateHandoff(id)) else {
                    throw HostSettingsError("The installed host did not confirm its handoff.")
                }
                try write(report)
                return
            }
            if health {
                guard case .updateHealth(let report) = try await HostSettingsBridge().request(.getUpdateHealth) else {
                    throw HostSettingsError("The installed host does not support startup verification.")
                }
                try write(report)
                return
            }
            if status {
                guard case .updateStatus(let report) = try await HostSettingsBridge().request(.getUpdateStatus) else {
                    throw HostSettingsError("The installed host does not support update readiness.")
                }
                try write(report)
                return
            }
            guard let application else { throw ValidationError("Choose an app.") }
            try Self.requireIndependentCaller()
            let app = URL(filePath: application, relativeTo: .currentDirectory()).standardizedFileURL
            guard Bundle(url: app)?.bundleIdentifier == "lynnpd.xcodehomerunner" else {
                throw ValidationError("Choose an XcodeHomeRunner app bundle.")
            }
            let cancellation = HostUpdateCancellation()
            defer { cancellation.finish() }
            try cancellation.check()
            let receiver = Data(PackageResources.update_host_py).base64EncodedString()
            if destinations.isEmpty {
                let options = try JSONEncoder().encode(["local", app.path]).base64EncodedString()
                let code = try await HostTransfer.runUpdate("/usr/bin/python3", ["-c", "import base64,sys; exec(base64.b64decode(sys.argv.pop(1)))", receiver, options], interrupts: cancellation.subscribe())
                try cancellation.check()
                guard code == 0 else { throw HostSettingsError("Host update exited with status \(code).") }
                return
            }
            let verification = try JSONEncoder().encode(["verify", app.path]).base64EncodedString()
            let checked = try await HostTransfer.run("/usr/bin/python3", ["-c", "import base64,sys; exec(base64.b64decode(sys.argv.pop(1)))", receiver, verification])
            try cancellation.check()
            guard checked == 0 else { throw HostSettingsError("Candidate verification exited with status \(checked).") }
            // The complete archive is ready before any destination stops executing jobs.
            let archive = try await HostTransfer.archive(of: app)
            let archiveBytes = try archive.seekToEnd()
            try cancellation.check()
            for (index, destination) in destinations.enumerated() {
                do {
                    try cancellation.check()
                    print("Updating \(destination)…")
                    fflush(nil)
                    try archive.seek(toOffset: 0)
                    let options = try JSONEncoder().encode(["receive", "XcodeHomeRunner.app", String(archiveBytes)]).base64EncodedString()
                    let command = "python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv.pop(1)))' \(receiver) \(options)"
                    let code = try await HostTransfer.runSSHUpdate(to: destination, command: command, archive: archive, interrupts: { cancellation.subscribe() })
                    try cancellation.check()
                    guard code == 0 else { throw HostSettingsError("Host update exited with status \(code).") }
                } catch {
                    let remaining = destinations.dropFirst(index + 1)
                    let suffix = remaining.isEmpty ? "" : " Not attempted: " + remaining.joined(separator: ", ") + "."
                    throw HostSettingsError("Stopped at \(destination): \(error.localizedDescription). Verify that host before continuing the rollout." + suffix)
                }
            }
        }

        private func write(_ value: some Encodable) throws {
            try FileHandle.standardOutput.write(contentsOf: JSONEncoder().encode(value) + Data("\n".utf8))
        }

        static func requireIndependentCaller(environment: [String: String] = ProcessInfo.processInfo.environment,
                                             installation: HostInstallation = .init()) throws {
            let message = "Run the host update from an independent management terminal, outside a hosted job or submitted workflow. The updated runner or coordinator may need this execution to finish first."
            if let job = environment["XCODE_RUNNER_GITHUB_JOB"],
               try HostExecutionPool(directory: HostInstallation.hostedPoolDirectory(environment: environment) ?? installation.poolDirectory)
                .workloadForGitHubJob(job) != nil {
                throw ValidationError(message)
            }
            if let path = environment["XCODE_RUNNER_REMOTE_OPERATION_LEASE"] {
                let descriptor = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW)
                if descriptor < 0 {
                    if errno != ENOENT { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                } else {
                    defer { close(descriptor) }
                    var query = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
                    guard fcntl(descriptor, F_GETLK, &query) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                    if query.l_type != F_UNLCK { throw ValidationError(message) }
                }
            }
        }
    }
}
