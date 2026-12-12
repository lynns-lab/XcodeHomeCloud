#if arch(arm64)
import Darwin
import Foundation
import Virtualization
import XcodeRunnerHostSupport

enum VMTask: Codable {
    case sealCache, writeMarkers, checkIsolation
    case run(jit: String)
}

struct VMReport: Codable {
    var usage: CompilationCacheUsage?
    var macOS: String?
    var xcode: String?
    var error: String?
    var exitStatus: Int32?
    var supportsClockResync: Bool?
}

/// The guest gets one job after preflight. No path, executable or host operation is selected by the guest.
struct VMWire: Sendable {
    static let clock: UInt32 = 7402
    static let control: UInt32 = 7403
    static let worker: UInt32 = 7405
    let fd: Int32

    init(_ fd: Int32) throws {
        self.fd = fd
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    var isWaiting: Bool {
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        return poll(&event, 1, 0) == 0
    }

    func send(_ message: some Encodable) async throws {
        var bytes = try JSONEncoder().encode(message)
        bytes.append(10)
        let deadline = ContinuousClock.now + .seconds(10)
        while !bytes.isEmpty {
            try Task.checkCancellation()
            let n = bytes.withUnsafeBytes { Darwin.send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if n > 0 { bytes.removeFirst(n) }
            else if n < 0, errno == EAGAIN, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(25)) }
            else { throw HostSettingsError("Failed to send a VM message.") }
        }
    }

    func receive<T: Decodable>(_ type: T.Type, timeout: Duration?) async throws -> T {
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        let deadline = timeout.map { ContinuousClock.now + $0 }
        while bytes.count < 256 * 1024 {
            if let deadline, ContinuousClock.now >= deadline { break }
            try Task.checkCancellation()
            let n = recv(fd, &buffer, buffer.count, MSG_DONTWAIT)
            if n > 0 {
                bytes.append(contentsOf: buffer.prefix(n))
                if bytes.last == 10 { return try JSONDecoder().decode(type, from: bytes) }
            } else if n < 0, errno == EAGAIN {
                try await Task.sleep(for: .milliseconds(100))
            } else { throw HostSettingsError("The VM closed its control connection.") }
        }
        throw HostSettingsError("The VM exceeded its message limit or deadline.")
    }
}

@MainActor final class VMListener: NSObject, @MainActor VZVirtioSocketListenerDelegate {
    private let listener = VZVirtioSocketListener()
    private(set) var guest: PublicRunnerStatus.Guest?
    private var clock: VZVirtioSocketConnection?
    private var control: VZVirtioSocketConnection?

    private(set) var workerStarted = false
    private var tunnels: [UUID: VZVirtioSocketConnection] = [:]

    func attach(to device: VZVirtioSocketDevice, allowsHTTPS: Bool) {
        if allowsHTTPS {
            device.setSocketListener(listener, forPort: VMEgress.port)
            device.setSocketListener(listener, forPort: VMWire.worker)
        }
        listener.delegate = self
        device.setSocketListener(listener, forPort: VMWire.clock)
        device.setSocketListener(listener, forPort: VMWire.control)
    }

    func listener(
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
        case VMWire.worker where !workerStarted:
            workerStarted = true
            Task { @MainActor in connection.close() }
        case VMEgress.port where tunnels.count < 32:
            let id = UUID()
            tunnels[id] = connection
            Task { @MainActor [self] in
                defer { tunnels[id] = nil }
                let fd = connection.fileDescriptor
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        // A malformed or interrupted tunnel fails only that client connection.
                        try? VMEgress.serve(fd)
                        continuation.resume()
                    }
                }
                connection.close()
            }
        default: return false
        }
        return true
    }

    private weak var machine: VZVirtualMachine?

    private var resumeClock: VMWire?

    func pauseWhileWaiting() async throws {
        // Images with a one-shot clock daemon must keep running between preflight and dispatch.
        guard resumeClock != nil else { return }
        guard let machine else { throw HostSettingsError("The VM is no longer available.") }
        try await machine.pause()
    }

    func resumeForJob() async throws {
        guard let resumeClock else { return }
        guard let machine else { throw HostSettingsError("The VM is no longer available.") }
        try await machine.resume()
        let now = Int(Date().timeIntervalSince1970)
        try await resumeClock.send(now)
        guard try await resumeClock.receive(Int.self, timeout: .seconds(10)) == now else {
            throw HostSettingsError("The guest did not confirm the updated clock.")
        }
        print("Resumed the VM and synchronized its clock.")
    }

    func retire() async throws {
        if let machine, machine.canStop { try await machine.stop() }
    }

    func ready(on machine: VZVirtualMachine) async throws -> VMWire {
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
        if report.supportsClockResync == true {
            guard let clock else { throw HostSettingsError("The guest clock is unavailable.") }
            resumeClock = try VMWire(clock.fileDescriptor)
        }
        guest = .init(macOS: report.macOS, xcode: report.xcode, preflight: usage)
        print("VM ready. Preflight cache hits \(usage.summary)")
        return wire
    }
}
#endif
