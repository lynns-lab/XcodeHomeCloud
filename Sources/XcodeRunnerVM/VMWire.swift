import CompilerCacheKit
import Darwin
import Foundation
import Virtualization
import XcodeRunnerHostProtocol

package struct SigningFrame: Codable, Sendable {
    package var authorization: UUID?
    package var secret: String?
    package var team: String?
    package var digest: String?
    package var challenge: String?
    package var token: String?
    package var bytes: Data?
    package var error: String?
    package var done: Bool?
    package var submissionID: UUID?
    package var certificateSHA1: String?
    package init(challenge: String? = nil, bytes: Data? = nil, error: String? = nil, done: Bool? = nil,
                 submissionID: UUID? = nil, certificateSHA1: String? = nil) {
        self.challenge = challenge
        self.bytes = bytes
        self.error = error
        self.done = done
        self.submissionID = submissionID
        self.certificateSHA1 = certificateSHA1
    }
}

#if arch(arm64)
/// Only the coordinator's archive crosses the guest boundary. No host path is sent.
package struct VMSwiftBuild: Codable, Sendable {
    let release: SwiftBuildRelease
    let archive: Data

    package init(_ release: SwiftBuildRelease, in root: URL) throws {
        self.release = release
        archive = try release.archive(in: root)
    }

    package func prepare(in home: URL) async throws {
        try await release.install(archive, in: home)
    }
}

package enum VMTask: Codable, Sendable {
    case sealCache, writeMarkers, checkIsolation
    case run(jit: String, cache: Bool? = nil, swiftBatchCount: Int? = nil, swiftBuild: VMSwiftBuild? = nil)
    case networkJob(jit: String, repositoryID: Int, policy: VMNetworkPolicy, cache: Bool? = nil, swiftBatchCount: Int? = nil, swiftBuild: VMSwiftBuild? = nil)
}

package enum VMCacheRequest: Codable, Sendable {
    // Eight full-size replies use at most 128 MiB before encoding.
    package static let readLimit = 8
    case exchange(CacheMessage)
    case read([CacheKey], runID: Int64?)
    case next(skipping: Int)
    case finish
}

package struct VMCacheReply: Codable, Sendable {
    package let value: Data?
    package let available: Bool
    package let acceptsWrites: Bool
    // Older workers omit this field. An empty array advertises grouped reads.
    package let additionalValues: [Data?]?
    package init(_ value: Data?, available: Bool, acceptsWrites: Bool, additionalValues: [Data?]? = nil) {
        self.additionalValues = additionalValues
        self.available = available
        self.value = value
        self.acceptsWrites = acceptsWrites
    }
}

struct VMReleaseRequest: Codable, Sendable {
    let token: String
    let signing: Bool
}

package struct VMReport: Codable, Sendable {
    package init(usage: CompilationCacheUsage? = nil, macOS: String? = nil, xcode: String? = nil, iOSRuntimes: [String]? = nil,
                 error: String? = nil, exitStatus: Int32? = nil, supportsClockResync: Bool? = nil) {
        self.usage = usage
        self.macOS = macOS
        self.xcode = xcode
        self.iOSRuntimes = iOSRuntimes
        self.supportsClockResync = supportsClockResync
        self.error = error
        self.exitStatus = exitStatus
    }
    package var usage: CompilationCacheUsage?
    package var macOS: String?
    package var xcode: String?
    package var iOSRuntimes: [String]?
    package var error: String?
    package var exitStatus: Int32?
    package var signaled: Bool?
    package var lostGuestReport: Bool?
    package var forwarded: Bool?
    package var supportsClockResync: Bool?
    var supportsWakeClock: Bool?
    package var supportsRelease: Bool?
    package var supportsReleaseRoutes: Bool?
    package var supportsSwiftBuild: Bool?
}

#endif

/// The guest gets one job after preflight. No path, executable or physical Mac operation is selected by the guest.
package struct VMWire: Sendable {
    package static let clock: UInt32 = 7402
    package static let control: UInt32 = 7403
    package static let worker: UInt32 = 7405
    static let authorization: UInt32 = 7406
    static let compiler: UInt32 = 7407
    static let signing: UInt32 = 7408
    static let appleBase: UInt32 = 7410
    package let fd: Int32

    package init(_ fd: Int32) throws {
        self.fd = fd
        // Large compiler replies may exceed the socket send buffer even with MSG_DONTWAIT.
        let flags = fcntl(fd, F_GETFL)
        guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    package var isWaiting: Bool {
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&event, 1, 0) == 0
    }

    package static let messageLimit = 256 * 1024
    // Only host-to-guest tasks carry a policy, GitHub configuration and a base64-encoded
    // Swift Build archive from the authenticated Mac connection (up to 64 MiB).
    package static let jobLimit = messageLimit * 2 + (64 * 1024 * 1024 + 2) / 3 * 4
    // Base64 may contain escaped slashes. Only the running job uses these larger frames.
    package static let cacheLimit = CacheKey.maxBytes * 2

    static func encoded(_ message: some Encodable, limit: Int = messageLimit) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var bytes = try encoder.encode(message)
        bytes.append(10)
        guard bytes.count <= limit else { throw HostSettingsError("The message exceeds the VM control connection limit.") }
        return bytes
    }

    struct UnsentTimeout: Error {}

    package func send<C: Clock<Duration>>(_ message: some Encodable, limit: Int = messageLimit,
                                          clock: C = ContinuousClock(), deadline: C.Instant? = nil) async throws {
        let deadline = deadline ?? clock.now.advanced(by: .seconds(10))
        let frame = try Self.encoded(message, limit: limit)
        try await write(frame, limit: limit, clock: clock, deadline: deadline)
    }

    private func write<C: Clock<Duration>>(_ frame: Data, limit: Int, clock: C, deadline: C.Instant,
                                           isolation: isolated (any Actor)? = nil,
                                           beforeWrite: (() async throws -> Void)? = nil) async throws {
        var bytes = frame
        var writeDeadline = deadline
        while !bytes.isEmpty {
            if let beforeWrite {
                let start = clock.now
                try await beforeWrite()
                // Clock exchanges have their own deadlines. Keep the remaining
                // socket budget across them, including after a partial write.
                writeDeadline = writeDeadline.advanced(by: start.duration(to: clock.now))
            }
            try Task.checkCancellation()
            guard clock.now < writeDeadline else {
                if limit == Self.cacheLimit, bytes.count == frame.count { throw UnsentTimeout() }
                throw HostSettingsError("Timed out writing to the VM.")
            }
            let n = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if n > 0 { bytes.removeFirst(n) }
            else if n < 0, errno == EAGAIN { await waitFor(Int16(POLLOUT)) }
            else if n < 0, errno == EINTR { continue }
            else { throw HostSettingsError("Failed to send a VM message.") }
        }
    }

    private func waitFor(_ events: Int16) async {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                var event = pollfd(fd: fd, events: events, revents: 0)
                _ = poll(&event, 1, 250)
                continuation.resume()
            }
        }
    }

    package func receive<T: Decodable>(_ type: T.Type, timeout: Duration?, limit: Int = messageLimit,
                                       clock: some Clock<Duration> = ContinuousClock()) async throws -> T {
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: limit >= Self.cacheLimit ? 65536 : 4096)
        let deadline = timeout.map { clock.now.advanced(by: $0) }
        while bytes.count < limit {
            if let deadline, clock.now >= deadline { break }
            try Task.checkCancellation()
            let n = recv(fd, &buffer, min(buffer.count, limit - bytes.count), MSG_DONTWAIT)
            if n > 0 {
                bytes.append(contentsOf: buffer.prefix(n))
                if bytes.last == 10 { return try JSONDecoder().decode(type, from: bytes) }
            } else if n < 0, errno == EAGAIN {
                if limit >= Self.cacheLimit {
                    // A compiler can issue hundreds of successive lookups. Wake when a reply arrives.
                    await waitFor(Int16(POLLIN))
                } else {
                    try await Task.sleep(for: .milliseconds(100))
                }
            } else { throw HostSettingsError("The VM closed its control connection.") }
        }
        throw HostSettingsError("The VM exceeded its message limit or deadline.")
    }
}

#if arch(arm64)
extension VMWire {
    @concurrent private static func jobFrame(_ task: VMTask, limit: Int) async throws -> Data {
        try encoded(task, limit: limit)
    }

    @MainActor func sendJob(_ task: VMTask, limit: Int, synchronizing clock: VMClockConnection?,
                            timer: some Clock<Duration> = SuspendingClock()) async throws {
        // Encoding the Swift Build archive and waiting for socket space can both span
        // a wake. The guest can decode the job only after the final newline arrives.
        let frame = try await Self.jobFrame(task, limit: limit)
        try await write(frame, limit: limit, clock: timer, deadline: timer.now.advanced(by: .seconds(10)),
                        isolation: MainActor.shared) {
            try await clock?.confirmClock()
        }
        clock?.jobSent()
    }
}

@MainActor package final class VMListener: NSObject, @MainActor VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    package private(set) var guest: VMGuestInfo?
    private var clock: VZVirtioSocketConnection?
    private var control: VZVirtioSocketConnection?
    private var compiler: VZVirtioSocketConnection?
    private var signing: VZVirtioSocketConnection?
    private var supervisor: VMWire?

    // The supervisor has already received the one-byte start marker on this socket.
    func enableSigning(_ host: VMWire) { supervisor = host }

    private func relaySigning(_ connection: VZVirtioSocketConnection, to host: VMWire) async {
        defer {
            if signing === connection { signing = nil }
            connection.close()
        }
        guard let guest = try? VMWire(connection.fileDescriptor) else { return }
        do {
            try await Self.relaySigning(from: guest, to: host) { self.signing = nil }
        } catch {
            supervisor = nil
            shutdown(host.fd, SHUT_RDWR)
        }
    }

    package static func relaySigning(from guest: VMWire, to host: VMWire, finished: () -> Void) async throws {
        // One guest connection per product, one supervisor socket per job. End an
        // interrupted request before accepting the next product on this job.
        func cancelRequest() async throws {
            try await host.send(SigningFrame(done: true))
            let reply = try await host.receive(SigningFrame.self, timeout: .seconds(120), limit: VMWire.cacheLimit)
            guard reply.done == true else { throw HostSettingsError("The signing request did not end.") }
        }
        var started = false
        while !Task.isCancelled {
            let request: SigningFrame
            do { request = try await guest.receive(SigningFrame.self, timeout: .seconds(120), limit: VMWire.cacheLimit) }
            catch {
                if started { try await cancelRequest() }
                return
            }
            try await host.send(request, limit: VMWire.cacheLimit)
            started = true
            let reply = try await host.receive(SigningFrame.self, timeout: nil, limit: VMWire.cacheLimit)
            if reply.done == true {
                finished()
                try? await guest.send(reply, limit: VMWire.cacheLimit)
                return
            }
            do { try await guest.send(reply, limit: VMWire.cacheLimit) }
            catch {
                try await cancelRequest()
                return
            }
        }
    }

    /// A partial cache frame must never consume a byte of the job's status or JIT configuration.
    func relayCompiler(to host: VMWire) async {
        do {
            while compiler == nil { try await Task.sleep(for: .milliseconds(100)) }
            guard let compiler else { return }
            defer { compiler.close() }
            let guest = try VMWire(compiler.fileDescriptor)
            while !Task.isCancelled {
                let request = try await guest.receive(VMCacheRequest.self, timeout: nil, limit: VMWire.cacheLimit)
                try await host.send(request, limit: VMWire.cacheLimit)
                let reply = try await host.receive(VMCacheReply.self, timeout: .seconds(20), limit: VMWire.cacheLimit)
                try await guest.send(reply, limit: VMWire.cacheLimit)
                if case .finish = request { return }
            }
        } catch {
            // Cache disconnects (including normal guest exit) leave the control and clock sockets running.
            shutdown(host.fd, SHUT_RDWR)
        }
    }

    var onStart: (() -> Void)?
    package private(set) var workerStarted = false
    private var access: VMEgress.Access = []
    private var network: VMNetworkPolicy?
    private var services: [VMEgress.Service] = []
    private var release: (repository: Int, policy: VMNetworkPolicy)?
    private var supportsPublishing = false
    private var supportsReleaseRoutes = false
    private(set) var supportsSwiftBuild = false

    func configure(repository: Int, policy: VMNetworkPolicy) async throws {
        network = policy
        if policy.pypi == true { access = .pypi }
        if supportsPublishing && policy.release != nil { release = (repository, policy) }
        if supportsReleaseRoutes { try await installRoutes(policy.nativeServices(for: access)) }
    }

    private func installRoutes(_ routes: [VMEgress.Service]) async throws {
        guard !routes.isEmpty else { return }
        guard supportsReleaseRoutes, let resumeClock, let device = machine?.socketDevices.first as? VZVirtioSocketDevice else {
            throw HostSettingsError("This VM cannot configure native connections.")
        }
        for index in routes.indices {
            device.setSocketListener(listener, forPort: VMWire.appleBase + UInt32(index))
        }
        try await resumeClock.install(routes)
        services = routes
    }

    // A GitHub label routes a job but grants no release access. Each disposable
    // worker challenges the running job once, using its own unpredictable audience.
    private func authorize(_ connection: VZVirtioSocketConnection, repository: Int, policy: VMNetworkPolicy) async {
        defer { connection.close() }
        guard let wire = try? VMWire(connection.fileDescriptor) else { return }
        do {
            let audience = "urn:xcodehomerunner:release:" + UUID().uuidString
            try await wire.send(audience)
            let request = try await wire.receive(VMReleaseRequest.self, timeout: .seconds(60))
            let keysURL = URL(string: "https://token.actions.githubusercontent.com/.well-known/jwks")!
            let (keys, response) = try await URLSession.shared.data(from: keysURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == keysURL else { return }
            let granted: VMEgress.Access
            do {
                granted = try policy.authorize(request.token, signing: request.signing, repositoryID: repository,
                                               audience: audience, keys: keys, now: Date())
            } catch {
                try await wire.send("denied")
                return
            }
            if granted == .sign { try await installRoutes(policy.nativeServices(for: granted)) }
            access.insert(granted)
            try await wire.send(granted == .sign ? "sign" : "publish")
        } catch {
            // Never send token data or network diagnostics back across the VM boundary.
            return
        }
    }

    private var tunnels: [UUID: VZVirtioSocketConnection] = [:]

    package func attach(to device: VZVirtioSocketDevice, allowsHTTPS: Bool) {
        if allowsHTTPS {
            device.setSocketListener(listener, forPort: VMEgress.port)
            device.setSocketListener(listener, forPort: VMWire.worker)
            device.setSocketListener(listener, forPort: VMWire.authorization)
            device.setSocketListener(listener, forPort: VMWire.compiler)
            device.setSocketListener(listener, forPort: VMWire.signing)
        }
        listener.delegate = self
        device.setSocketListener(listener, forPort: VMWire.clock)
        device.setSocketListener(listener, forPort: VMWire.control)
    }

    package func listener(
        _ listener: VZVirtioSocketListener, shouldAcceptNewConnection connection: VZVirtioSocketConnection,
        from device: VZVirtioSocketDevice
    ) -> Bool {
        switch connection.destinationPort {
        case VMWire.clock where clock == nil:
            clock = connection
            Task { @MainActor [self] in
                guard let clock else { return }
                do {
                    let wire = try VMWire(clock.fileDescriptor)
                    try await wire.send(Int(Date().timeIntervalSince1970))
                } catch { clock.close() }
            }
        case VMWire.control where control == nil:
            control = connection
        case VMWire.compiler where compiler == nil:
            compiler = connection
        case VMWire.worker where !workerStarted:
            workerStarted = true
            onStart?()
            Task { @MainActor in connection.close() }
        case VMWire.signing:
            guard workerStarted, signing == nil, let supervisor else { return false }
            signing = connection
            Task { await relaySigning(connection, to: supervisor) }
        case VMWire.authorization:
            guard let release else { return false }
            self.release = nil
            Task { await authorize(connection, repository: release.repository, policy: release.policy) }
        default:
            guard tunnels.count < 32 else { return false }
            let access = self.access
            let policy = network
            let service: VMEgress.Service?
            if connection.destinationPort == VMEgress.port {
                service = nil
            } else {
                let index = Int(connection.destinationPort) - Int(VMWire.appleBase)
                guard services.indices.contains(index) else { return false }
                service = services[index]
            }
            let id = UUID()
            tunnels[id] = connection
            Task { @MainActor [self] in
                defer { tunnels[id] = nil }
                let fd = connection.fileDescriptor
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        // A malformed or interrupted tunnel fails only that client connection.
                        try? VMEgress.serve(fd, access: access, policy: policy, service: service)
                        continuation.resume()
                    }
                }
                connection.close()
            }
        }
        return true
    }

    private weak var machine: VZVirtualMachine?

    private var resumeClock: VMClockConnection?

    package func pauseWhileWaiting() async throws {
        // Images with a one-shot clock daemon must keep running between preflight and dispatch.
        guard resumeClock != nil else { return }
        guard let machine else { throw HostSettingsError("The VM is no longer available.") }
        try await machine.pause()
    }

    package func resumeForJob() async throws {
        guard let resumeClock else { return }
        guard let machine else { throw HostSettingsError("The VM is no longer available.") }
        try await machine.resume()
        try await resumeClock.resume()
    }

    func sendJob(_ task: VMTask, on wire: VMWire, limit: Int = VMWire.messageLimit) async throws {
        try await wire.sendJob(task, limit: limit, synchronizing: resumeClock)
    }

    func stopClockUpdates() async {
        let connection = resumeClock
        resumeClock = nil
        await connection?.stop()
    }

    package func retire() async throws {
        await stopClockUpdates()
        if let machine, machine.canStop { try await machine.stop() }
    }

    package func ready(on machine: VZVirtualMachine) async throws -> VMWire {
        self.machine = machine
        let deadline = ContinuousClock.now + .seconds(240)
        while control == nil, machine.state == .running, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(200))
        }
        guard let control else { throw HostSettingsError("The VM agent did not start.") }
        let wire = try VMWire(control.fileDescriptor)
        let report = try await wire.receive(VMReport.self, timeout: .seconds(600))
        if let failure = report.error { throw HostSettingsError("Guest preflight failed: \(failure)") }
        guard let usage = report.usage else { throw HostSettingsError("Missing guest cache diagnostics.") }
        supportsSwiftBuild = report.supportsSwiftBuild == true
        if report.supportsClockResync == true {
            guard let clock else { throw HostSettingsError("The guest clock is unavailable.") }
            resumeClock = try VMClockConnection(wire: VMWire(clock.fileDescriptor),
                                                supportsWakeClock: report.supportsWakeClock == true)
            supportsReleaseRoutes = report.supportsReleaseRoutes == true
            supportsPublishing = supportsReleaseRoutes || report.supportsRelease == true
        }
        guest = .init(macOS: report.macOS, xcode: report.xcode, iOSRuntimes: report.iOSRuntimes, preflight: usage)

        return wire
    }
}
#endif
