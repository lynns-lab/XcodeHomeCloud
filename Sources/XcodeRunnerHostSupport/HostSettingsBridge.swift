import Foundation
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerKit

package typealias HostServiceReply = @Sendable (Data?, String?) -> Void

@objc package protocol HostSettingsBridgeProtocol {
    func settings(_ request: Data, withReply reply: @escaping HostServiceReply)
    func link(_ request: Data, withReply reply: @escaping HostServiceReply)
    func pairing(_ request: Data, withReply reply: @escaping HostServiceReply)
}

package struct HostSettingsBridge: Sendable {
    package static let serviceName = "lynnpd.xcodehomerunner.settings"
    private let endpoint: NSXPCListenerEndpoint?

    package init(endpoint: NSXPCListenerEndpoint? = nil) { self.endpoint = endpoint }

    package func request(_ request: HostSettingsBridgeRequest) async throws -> HostSettingsBridgeResponse {
        try await send(request) { $0.settings($1, withReply: $2) }
    }

    package func send<Response: Decodable>(
        _ request: some Encodable,
        using perform: @Sendable (any HostSettingsBridgeProtocol, Data, @escaping HostServiceReply) -> Void
    ) async throws -> Response {
        let data = try JSONEncoder().encode(request)
        let connection = endpoint.map { NSXPCConnection(listenerEndpoint: $0) } ?? NSXPCConnection(machServiceName: Self.serviceName)
        connection.remoteObjectInterface = NSXPCInterface(with: HostSettingsBridgeProtocol.self)
        let pending = PendingBridgeReply(connection: connection)
        let response = try await withCheckedThrowingContinuation { continuation in
            pending.continuation.withLock { $0 = continuation }
            connection.invalidationHandler = { pending.finish(.failure(HostSettingsError("The XcodeHomeRunner settings service is unavailable."))) }
            connection.interruptionHandler = { pending.finish(.failure(HostSettingsError("The XcodeHomeRunner settings connection was interrupted."))) }
            connection.resume()
            let proxy = connection.remoteObjectProxyWithErrorHandler { error in pending.finish(.failure(error)) }
            guard let remote = proxy as? any HostSettingsBridgeProtocol else {
                pending.finish(.failure(HostSettingsError("The XcodeHomeRunner settings service has an incompatible interface.")))
                return
            }
            perform(remote, data) { response, error in
                if let response { pending.finish(.success(response)) }
                else { pending.finish(.failure(HostSettingsError(error ?? "XcodeHomeRunner did not reply."))) }
            }
        }
        return try JSONDecoder().decode(Response.self, from: response)
    }
}

private final class PendingBridgeReply: @unchecked Sendable {
    let connection: NSXPCConnection
    let continuation = Mutex<CheckedContinuation<Data, any Error>?>(nil)

    init(connection: NSXPCConnection) { self.connection = connection }

    func finish(_ result: Result<Data, any Error>) {
        let continuation = continuation.withLock { value in
            let saved = value
            value = nil
            return saved
        }
        guard let continuation else { return }
        connection.invalidationHandler = nil
        connection.interruptionHandler = nil
        connection.invalidate()
        continuation.resume(with: result)
    }
}
