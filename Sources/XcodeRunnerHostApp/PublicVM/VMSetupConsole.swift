#if arch(arm64)
import ABIBridge
import CoreGraphics
import Foundation
import RFB
import Synchronization
import Virtualization
import XcodeRunnerHostProtocol
import XcodeRunnerVM

/// A private console for first boot only. Neither the worker nor a job guest starts a VNC server.
@available(macOS 27, *)
final class VMSetupConsole: Sendable {
    private let client: RFBClient
    private let frame = Mutex<CGImage?>(nil)

    private init(client: RFBClient) { self.client = client }

    @MainActor static func withConsole(
        for machine: VZVirtualMachine, perform: @escaping @Sendable (VMSetupConsole) async throws -> Void
    ) async throws {
        let runtime = ABIRuntime.shared
        func allocate(_ name: String) throws -> AnyObject {
            guard let type = NSClassFromString(name) else {
                throw HostSettingsError("Virtualization does not provide \(name) for macOS 26 setup.")
            }
            let alloc = try runtime.object(type as AnyObject).resolveAndWait(.objc(.method("alloc", as: (() -> AnyObject).self)))
            return try unsafe alloc.unsafeInvoke()
        }
        let password = String(decoding: (0..<8).map { _ in UInt8.random(in: 33...126) }, as: UTF8.self)
        let auth = try runtime.object(allocate("_VZVNCAuthenticationSecurityConfiguration")).resolveAndWait(
            .objc(.method("initWithPassword:", as: ((String) -> AnyObject).self))
        )
        let security = try unsafe auth.unsafeInvoke(password)
        let create = try runtime.object(allocate("_VZVNCServer")).resolveAndWait(
            .objc(.method("initWithPort:queue:securityConfiguration:", as: ((UInt16, AnyObject, AnyObject) -> AnyObject).self))
        )
        let server = runtime.object(try unsafe create.unsafeInvoke(0, DispatchQueue.global(), security))
        let attach = try server.resolveAndWait(.objc(.method("setVirtualMachine:", as: ((AnyObject) -> Void).self)))
        let start = try server.resolveAndWait(.objc(.method("start", as: (() -> Void).self)))
        let stop = try server.resolveAndWait(.objc(.method("stop", as: (() -> Void).self)))
        let readPort = try server.resolveAndWait(.objc(.method("port", as: (() -> UInt16).self)))

        // The server listens on all interfaces. Accept the local client with no VM
        // attached, then stop listening before sending any frames or keystrokes.
        try unsafe start.unsafeInvoke()
        let transport = try await VMImage.withCleanup {
            let deadline = ContinuousClock.now + .seconds(10)
            var port = try unsafe readPort.unsafeInvoke()
            while port == 0 && .now < deadline {
                try await Task.sleep(for: .milliseconds(50))
                port = try unsafe readPort.unsafeInvoke()
            }
            guard port != 0 else { throw HostSettingsError("The macOS setup console did not start.") }
            return try await VMSetupTransport(port: port, deadline: deadline)
        } cleanup: {
            try unsafe stop.unsafeInvoke()
        }
        guard try unsafe readPort.unsafeInvoke() == 0 else {
            throw HostSettingsError("The macOS setup console is still accepting connections.")
        }
        defer { withExtendedLifetime(server) {} }
        try unsafe attach.unsafeInvoke(machine)
        try await machine.start()

        var options = RFBClient.Configuration()
        options.password = password
        options.shared = false
        options.encodings = [.raw]
        options.jpegQuality = nil
        options.continuousUpdates = false
        options.maxUndrawn = 1
        options.requestInterval = nil
        let console = VMSetupConsole(client: RFBClient(transport: transport, configuration: options))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                do {
                    try await console.client.run { event in
                        switch event {
                        case .connected:
                            console.client.refresh()
                        case .updated(let buffer, _):
                            let snapshot = buffer.makeImage()
                            console.frame.withLock { $0 = snapshot }
                        default: break
                        }
                    }
                } catch {
                    throw HostSettingsError("The macOS setup console disconnected: \(error)")
                }
                throw HostSettingsError("The macOS setup console closed unexpectedly.")
            }
            group.addTask { try await perform(console) }
            defer { group.cancelAll() }
            try await group.next()
        }
    }

    func screen() async throws -> VMSetupScreen? {
        // Request changes only when we need to read the screen. During animations an
        // unthrottled client would copy the entire framebuffer for every update.
        client.framebufferConsumed()
        try await Task.sleep(for: .milliseconds(250))
        guard let image = frame.withLock({ $0 }) else { return nil }
        return try VMSetupScreen.recognize(image)
    }

    func click(_ bounds: CGRect) async throws {
        try await click(x: Int(bounds.midX), y: Int(bounds.midY))
    }

    func click(x: Int, y: Int) async throws {
        client.pointer(x: x, y: y, buttons: [])
        try await Task.sleep(for: .milliseconds(140))
        client.pointer(x: x, y: y, buttons: .left)
        try await Task.sleep(for: .milliseconds(120))
        client.pointer(x: x, y: y, buttons: [])
        try await Task.sleep(for: .milliseconds(200))
    }

    // The Virtualization VNC server maps Alt to Command on the Mac keyboard.
    private static let commandKey: UInt32 = 0xffe9
    static let shift: UInt32 = 0xffe1
    static let space: UInt32 = 0x20
    static let delete: UInt32 = 0xff08

    func command(_ key: Unicode.Scalar, shift: Bool = false) async throws {
        if shift { try await press(Self.commandKey, Self.shift, key.value) }
        else { try await press(Self.commandKey, key.value) }
    }

    func press(_ keys: UInt32...) async throws {
        for key in keys { client.key(key, down: true) }
        for key in keys.reversed() { client.key(key, down: false) }
        try await Task.sleep(for: .milliseconds(100))
    }

    // The US keyboard selected by Setup Assistant can type these keys with Shift.
    private static let shifted = Dictionary(uniqueKeysWithValues: zip(
        "ABCDEFGHIJKLMNOPQRSTUVWXYZ~!@#$%^&*()_+{}|:\"<>?".utf8,
        "abcdefghijklmnopqrstuvwxyz`1234567890-=[]\\;',./".utf8
    ))

    func type(_ text: String) async throws {
        for key in text.utf8 {
            if let base = Self.shifted[key] { try await press(Self.shift, UInt32(base)) }
            else { try await press(UInt32(key)) }
        }
    }
}

// swift-rfb 0.1 requests a 65535 × 65535 rectangle before receiving ServerInit.
// Virtualization returns that rectangle verbatim. Defer the request until refresh()
// knows the display size. Remove this adapter when the client can defer its first update.
final class VMSetupTransport: RFBTransport {
    private let tcp: RFBTCPTransport
    private let banner: Mutex<Data?>
    private static let initialUpdate = Data([3, 0, 0, 0, 0, 0, 255, 255, 255, 255])

    init(port: UInt16, deadline: ContinuousClock.Instant) async throws {
        let tcp = RFBTCPTransport(host: "127.0.0.1", port: port)
        let greeting = try await withThrowingTaskGroup(of: Data.self) { group in
            group.addTask {
                try await tcp.connect()
                // TCP can connect before the server accepts the client. Wait for its RFB greeting.
                return try await withTaskCancellationHandler {
                    guard let data = try await tcp.receive(expecting: 12) else { throw RFBError.connectionClosed }
                    return data
                } onCancel: { tcp.close() }
            }
            group.addTask {
                try await Task.sleep(until: deadline, clock: .continuous)
                throw HostSettingsError("Timed out connecting to the macOS setup console.")
            }
            defer { group.cancelAll() }
            guard let greeting = try await group.next() else { throw CancellationError() }
            return greeting
        }
        self.tcp = tcp
        banner = Mutex(greeting)
    }

    func send(_ data: Data) {
        let request = Self.initialUpdate
        tcp.send(data.suffix(request.count) == request ? data.dropLast(request.count) : data)
    }

    func receive(expecting count: Int) async throws -> Data? {
        let greeting = banner.withLock { bytes in
            defer { bytes = nil }
            return bytes
        }
        if let greeting { return greeting }
        return try await tcp.receive(expecting: count)
    }

    func close() { tcp.close() }
}
#endif
