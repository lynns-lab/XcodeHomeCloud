#if arch(arm64)
import Darwin
import Foundation
import Security
import XcodeRunnerHostProtocol
import XcodeRunnerVM

@available(macOS 27, *)
@MainActor package final class VMWorker {
    private let process = Process()
    private let started: FileHandle
    package let signingWire: VMWire
    package private(set) var workerStartedAt: TimeInterval?
    private let socket: FileHandle
    private let cacheSocket: FileHandle?
    package let cacheWire: VMWire?
    private let wire: VMWire
    package private(set) var guest: VMGuestInfo?
    package private(set) var supportsSwiftBuild = false
    private var waiting = false

    package var workerStarted: Bool {
        if workerStartedAt == nil {
            var marker: UInt8 = 0
            if recv(signingWire.fd, &marker, 1, MSG_DONTWAIT) == 1 && marker == 1 {
                workerStartedAt = ProcessInfo.processInfo.systemUptime
            }
        }
        return workerStartedAt != nil
    }

    package static func executable() throws -> URL {
        let executable = Bundle.main.bundleURL.appending(path: "Contents/Helpers/XcodeRunnerVMWorker")
        let flags = SecCSFlags()
        var caller: SecStaticCode?
        var info: CFDictionary?
        var requirement: SecRequirement?
        var worker: SecStaticCode?
        guard SecStaticCodeCreateWithPath(Bundle.main.bundleURL as CFURL, flags, &caller) == errSecSuccess, let caller,
              SecCodeCopySigningInformation(caller, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let team = (info as? [String: Any])?[kSecCodeInfoTeamIdentifier as String] as? String else {
            throw HostSettingsError("Use a signed XcodeHomeRunner app for public VMs.")
        }
        let rule = """
        anchor apple generic and identifier "lynnpd.xcodehomerunner.vm-worker" and certificate leaf[subject.OU] = "\(team)" \
        and entitlement["com.apple.security.app-sandbox"] exists and entitlement["com.apple.security.virtualization"] exists
        """
        guard SecRequirementCreateWithString(rule as CFString, flags, &requirement) == errSecSuccess, let requirement,
              SecStaticCodeCreateWithPath(executable as CFURL, flags, &worker) == errSecSuccess, let worker,
              SecStaticCodeCheckValidity(worker, flags, requirement) == errSecSuccess,
              SecCodeCopySigningInformation(worker, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let rights = (info as? [String: Any])?[kSecCodeInfoEntitlementsDict as String] as? [String: Any],
              rights["com.apple.security.app-sandbox"] as? Bool == true,
              rights["com.apple.security.virtualization"] as? Bool == true else {
            throw HostSettingsError("Install the signed, sandboxed VM helper with XcodeHomeRunner.")
        }
        return executable
    }

    private init() throws {
        let executable = try Self.executable()
        var fds = [Int32](repeating: -1, count: 2)
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        socket = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        let other = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        wire = try VMWire(fds[0])
        process.executableURL = executable
        process.environment = ["PATH": "/usr/bin:/bin"]
        process.currentDirectoryURL = URL(filePath: "/")
        process.standardInput = other
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        started = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
        signingWire = try VMWire(fds[0])
        let output = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
        process.standardOutput = output
        // Process passes only standard descriptors into the sandbox. The helper moves this socket off
        // stderr before starting the guest. Cache traffic never shares the listener or its start marker.
        let peer: FileHandle?
        if socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0 {
            cacheSocket = FileHandle(fileDescriptor: fds[0], closeOnDealloc: true)
            peer = FileHandle(fileDescriptor: fds[1], closeOnDealloc: true)
            cacheWire = try? VMWire(fds[0])
        } else {
            cacheSocket = nil
            peer = nil
            cacheWire = nil
        }
        process.standardError = peer ?? FileHandle.nullDevice
        try process.run()
        try other.close()
        try output.close()
        try peer?.close()
    }

    private func preflight(in directory: URL) async throws {
        try await wire.send(VMFiles.GuestFolder(directory))
        let report = try await wire.receive(VMReport.self, timeout: .seconds(900))
        if let error = report.error { throw HostSettingsError(error) }
        guard let usage = report.usage, usage.cacheableTasks > 0, (0...usage.cacheableTasks).contains(usage.hits) else {
            throw HostSettingsError("Missing VM cache diagnostics.")
        }
        supportsSwiftBuild = report.supportsSwiftBuild == true
        guest = VMGuestInfo(macOS: report.macOS, xcode: report.xcode, iOSRuntimes: report.iOSRuntimes, preflight: usage)
        waiting = true
    }

    package func resumeForJob() async throws {
        waiting = false
        try await wire.send(true, clock: .suspending)
        let ready = try await wire.receive(VMReport.self, timeout: .seconds(60), clock: .suspending)
        guard ready.exitStatus == 0 else { throw HostSettingsError(ready.error ?? "Failed to resume the VM.") }
    }

    package func retire() async throws {
        if !process.isRunning { return }
        if waiting {
            waiting = false
            try? await wire.send(false)
        }
        shutdown(socket.fileDescriptor, SHUT_RDWR)
        shutdown(started.fileDescriptor, SHUT_RDWR)
        if let cacheSocket { shutdown(cacheSocket.fileDescriptor, SHUT_RDWR) }
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning && .now < deadline { try await Task.sleep(for: .milliseconds(50)) }
        if process.isRunning {
            if kill(process.processIdentifier, SIGKILL) != 0 && errno != ESRCH { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            while process.isRunning { try await Task.sleep(for: .milliseconds(50)) }
        }
    }

    /// The bookmark grants access only to disposable APFS clones. No credential or template directory is shared.
    package static func withGuest(
        image: VMImage, slot: Int, cleanedUp: @escaping @MainActor (Result<Bool?, any Error>) -> Void = { _ in },
        perform: @MainActor (VMWire, VMWorker) async throws -> Void
    ) async throws {
        let folder = image.root.appending(path: VMGuestInfo.directoryName(slot), directoryHint: .isDirectory)
        try image.discardInterruptedGuest(slot: slot, cleanedUp: { cleanedUp($0.map { nil }) })
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var retired: Bool? = false
        try await VMImage.withCleanup {
            for source in try VMFiles.guestSources(in: image.root) {
                let name = source.lastPathComponent
                guard clonefile(source.path, folder.appending(path: name).path, UInt32(CLONE_NOFOLLOW)) == 0 else {
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
            }
            let worker = try VMWorker()
            try await VMImage.withCleanup {
                try await worker.preflight(in: folder)
                try await perform(worker.wire, worker)
            } cleanup: {
                try await worker.retire()
                if worker.process.terminationReason == .exit {
                    switch worker.process.terminationStatus {
                    case 0, VMWorkerMain.jobFailureAfterCleanup: retired = true
                    case VMWorkerMain.cleanupFailure: retired = false
                    default: retired = nil
                    }
                } else { retired = nil }
            }
        } cleanup: {
            do { try VMFiles.discardGuest(at: folder) }
            catch { cleanedUp(.failure(error)); throw error }
            cleanedUp(.success(retired))
        }
    }

    package static func verify(_ image: VMImage, cleanedUp: @escaping @MainActor (Result<Bool?, any Error>) -> Void = { _ in },
                               usingGuest: VMImage.UsingGuest = { operation in try await operation() }) async throws {
        for task in [VMTask.writeMarkers, .checkIsolation] {
            try await usingGuest {
                try await withGuest(image: image, slot: 1, cleanedUp: cleanedUp) { wire, worker in
                    guard let ready = worker.guest?.preflight, ready.hits > 0 else { throw HostSettingsError("Xcode did not reuse the trusted cache.") }
                    try await worker.resumeForJob()
                    try await wire.send(task, clock: .suspending)
                    let runtimes: [String]
                    if case .checkIsolation = task { runtimes = worker.guest?.iOSRuntimes ?? [] }
                    else { runtimes = [] }
                    let usage = try await wire.result(simulatorCount: runtimes.count + (runtimes.isEmpty ? 0 : 1))
                    if !runtimes.isEmpty {
                        print("Simulator tests passed on iOS \(runtimes.joined(separator: ", ")).")
                    }
                    print("\(task) passed with \(usage.summary) cache hits.")
                }
            }
        }
        print("Verified two sandboxed workers with no shared directories, default routes or inherited markers.")
    }
}
#endif
