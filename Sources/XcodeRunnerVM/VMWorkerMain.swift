#if arch(arm64)
import Darwin
import Foundation
import XcodeRunnerHostProtocol

/// A private socket inherited at launch carries one job. The helper has no service endpoint.
@available(macOS 27, *)
@MainActor public enum VMWorkerMain {
    package static let cleanupFailure: Int32 = 2
    package static let jobFailureAfterCleanup: Int32 = 3

    public static func run() async {
        do {
            let parent = getppid()
            guard parent > 1 else { throw HostSettingsError("Missing VM supervisor.") }
            let exitWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
            exitWatch.setEventHandler { _exit(1) }
            exitWatch.resume()
            defer { exitWatch.cancel() }
            guard getppid() == parent else { return }
            let cacheFD = fcntl(STDERR_FILENO, F_DUPFD_CLOEXEC, 3)
            defer { if cacheFD >= 0 { close(cacheFD) } }
            let null = open("/dev/null", O_WRONLY | O_CLOEXEC)
            let redirected = null >= 0 && dup2(null, STDERR_FILENO) >= 0
            if null >= 0 { close(null) }
            let cacheWire = cacheFD >= 0 && redirected ? try? VMWire(cacheFD) : nil
            let control = try VMWire(STDIN_FILENO)
            var awaitingGuestReport = false
            var sentResult = false
            var cleanupFailed = false
            do {
                let folder = try await control.receive(VMFiles.GuestFolder.self, timeout: .seconds(30))
                let root = try folder.resolve()
                defer { root.stopAccessingSecurityScopedResource() }
                let image = try VMImage(root: root)
                try await image.withGuest(cleanedUp: { if case .failure = $0 { cleanupFailed = true } }) { wire, listener in
                    guard let guest = listener.guest else { throw HostSettingsError("Missing VM preflight.") }
                    let signing = try VMWire(STDOUT_FILENO)
                    listener.onStart = {
                        if (try? FileHandle.standardOutput.write(contentsOf: Data([1]))) != nil {
                            listener.enableSigning(signing)
                        }
                    }
                    try await listener.pauseWhileWaiting()
                    var report = VMReport(usage: guest.preflight, macOS: guest.macOS, xcode: guest.xcode, iOSRuntimes: guest.iOSRuntimes)
                    report.supportsSwiftBuild = listener.supportsSwiftBuild
                    try await control.send(report)
                    while control.isWaiting {
                        guard wire.isWaiting else { throw HostSettingsError("The idle VM disconnected.") }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard try await control.receive(Bool.self, timeout: .seconds(10), clock: .suspending) else { return }
                    guard wire.isWaiting else { throw HostSettingsError("The idle VM disconnected.") }
                    try await listener.resumeForJob()
                    try await control.send(VMReport(exitStatus: 0), clock: .suspending)
                    let task = try await control.receive(VMTask.self, timeout: .seconds(180), limit: VMWire.jobLimit, clock: .suspending)
                    let relay: VMWire?
                    switch task {
                    case .sealCache:
                        throw HostSettingsError("Cache authoring is unavailable in a worker.")
                    case .networkJob(let jit, _, _, let cache, let batches, let service), .run(let jit, let cache, let batches, let service):
                        guard service == nil || listener.supportsSwiftBuild else {
                            throw HostSettingsError("Update the public VM template to receive Swift Build.")
                        }
                        if case .networkJob(_, let repository, let policy, _, _, _) = task {
                            try await listener.configure(repository: repository, policy: policy)
                        }
                        relay = cache == true ? cacheWire : nil
                        let job = VMTask.run(jit: jit, cache: relay != nil, swiftBatchCount: batches, swiftBuild: service)
                        try await listener.sendJob(job, on: wire, limit: VMWire.jobLimit)
                        awaitingGuestReport = true
                        // The control stream expects one response per request. Wait for
                        // the receipt before writing a potentially immediate exit report.
                        var forwarded = VMReport()
                        forwarded.forwarded = true
                        try await control.send(forwarded)
                        guard try await control.receive(Bool.self, timeout: nil) else { return }
                    case .writeMarkers, .checkIsolation:
                        relay = nil
                        try await listener.sendJob(task, on: wire)
                    }
                    async let _: Void = {
                        if let relay { await listener.relayCompiler(to: relay) }
                    }()

                    let result = try await wire.receive(VMReport.self, timeout: .seconds(6 * 24 * 3600))
                    try await control.send(result)
                    sentResult = true
                }
            } catch {
                if sentResult { exit(cleanupFailure) }
                var report = VMReport(error: String(error.localizedDescription.prefix(512)))
                report.lostGuestReport = awaitingGuestReport
                if cleanupFailed {
                    try? await control.send(report)
                    exit(cleanupFailure)
                }
                try? await control.send(report)
                exit(jobFailureAfterCleanup)
            }
        } catch { exit(1) }
    }
}
#endif
