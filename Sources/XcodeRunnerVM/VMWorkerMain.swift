#if arch(arm64)
import Darwin
import Foundation
import XcodeRunnerHostProtocol

/// A private socket inherited at launch carries one job. The helper has no service endpoint.
@available(macOS 27, *)
@MainActor public enum VMWorkerMain {
    public static func run() async {
        do {
            let parent = getppid()
            guard parent > 1 else { throw HostSettingsError("Missing VM supervisor.") }
            let exitWatch = DispatchSource.makeProcessSource(identifier: parent, eventMask: .exit, queue: .global())
            exitWatch.setEventHandler { _exit(1) }
            exitWatch.resume()
            defer { exitWatch.cancel() }
            guard getppid() == parent else { return }
            let control = try VMWire(STDIN_FILENO)
            do {
                let folder = try await control.receive(VMFiles.GuestFolder.self, timeout: .seconds(30))
                let root = try folder.resolve()
                defer { root.stopAccessingSecurityScopedResource() }
                let image = try VMImage(root: root)
                try await image.withGuest { wire, listener in
                    guard let guest = listener.guest else { throw HostSettingsError("Missing VM preflight.") }
                    listener.onStart = { FileHandle.standardOutput.write(Data([1])) }
                    try await listener.pauseWhileWaiting()
                    try await control.send(VMReport(usage: guest.preflight, macOS: guest.macOS, xcode: guest.xcode, iOSRuntimes: guest.iOSRuntimes))
                    while control.isWaiting {
                        guard wire.isWaiting else { throw HostSettingsError("The idle VM disconnected.") }
                        try await Task.sleep(for: .milliseconds(250))
                    }
                    guard try await control.receive(Bool.self, timeout: .seconds(10)) else { return }
                    guard wire.isWaiting else { throw HostSettingsError("The idle VM disconnected.") }
                    try await listener.resumeForJob()
                    try await control.send(VMReport(exitStatus: 0))
                    let task = try await control.receive(VMTask.self, timeout: .seconds(180), limit: VMWire.jobLimit)
                    if case .sealCache = task { throw HostSettingsError("Cache authoring is unavailable in a worker.") }
                    if case .networkJob(let jit, let repository, let policy, let cache) = task {
                        listener.configure(repository: repository, policy: policy)
                        try await wire.send(VMTask.run(jit: jit, cache: cache))
                    } else {
                        try await wire.send(task)
                    }
                    let deadline = ContinuousClock.now + .seconds(6 * 24 * 3600)
                    while true {
                        let result = try await wire.receive(VMReport.self, timeout: ContinuousClock.now.duration(to: deadline), limit: VMWire.cacheLimit)
                        guard let operation = result.cache else {
                            try await control.send(result)
                            break
                        }
                        var request = VMReport()
                        request.cache = operation
                        try await control.send(request, limit: VMWire.cacheLimit)
                        let response = try await control.receive(VMCacheReply.self, timeout: ContinuousClock.now.duration(to: deadline), limit: VMWire.cacheLimit)
                        try await wire.send(response, limit: VMWire.cacheLimit)
                    }
                }
            } catch {
                try await control.send(VMReport(error: String(error.localizedDescription.prefix(512))))
                exit(1)
            }
        } catch { exit(1) }
    }
}
#endif
