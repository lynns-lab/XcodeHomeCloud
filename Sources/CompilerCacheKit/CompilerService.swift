import CryptoKit
import Darwin
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2Posix
import SwiftProtobuf

/// The VM can ask about keys and opaque compiler objects. Only the host chooses the repository, store and permissions.
package struct CacheKey: Hashable, Codable, Sendable {
    package enum Kind: String, Codable, Sendable { case action, object }
    package let kind: Kind
    package let digest: Data
    package init(_ kind: Kind, hashing bytes: Data) {
        self.kind = kind
        digest = Data(SHA256.hash(data: bytes))
    }

    private init(objectID: Data) {
        kind = .object
        digest = objectID
    }

    package static let maxBytes = 16 * 1024 * 1024

    package func accepts(_ bytes: Data) -> Bool {
        guard digest.count == SHA256.byteCount, bytes.count <= Self.maxBytes else { return false }
        switch kind {
        case .action: return !bytes.isEmpty
        case .object:
            guard self == CacheKey(.object, hashing: bytes),
                  let object = try? CompilerObject(serializedBytes: bytes),
                  case .data = object.blob.contents else { return false }
            return object.references.allSatisfy { $0.data.count == SHA256.byteCount }
        }
    }

    static func object(_ id: Data) -> Self { .init(objectID: id) }
}

package enum CacheOperation: Codable, Sendable {
    case read(CacheKey)
    case stage(CacheKey, Data)
}

package typealias CacheExchange = @Sendable (CacheOperation) async -> Data?

/// A local socket owned by a single job. No TCP endpoint or extra listening port on the Mac.
package final class CompilerService: Sendable {
    package static let variable = "XCODE_RUNNER_CACHE_SOCKET"
    package let socket: URL
    private let server: GRPCServer<HTTP2ServerTransport.Posix>
    private let serving: Task<Void, Error>

    private init(folder: URL, root: URL, exchange: @escaping CacheExchange) {
        socket = folder.appending(path: "cache.sock")
        let server = GRPCServer(
            transport: .http2NIOPosix(address: .unixDomainSocket(path: socket.path), transportSecurity: .plaintext,
                                     config: .defaults { $0.rpc.maxRequestPayloadSize = CacheKey.maxBytes }),
            services: [Endpoints(plugin: root.appending(path: "plugin"), exchange: exchange)]
        )
        self.server = server
        serving = Task { try await server.serve() }
    }

    package static func start(root: URL, exchange: @escaping CacheExchange) async throws -> CompilerService {
        // The per-user temporary directory plus a UUID can exceed sockaddr_un.sun_path.
        let folder = URL(filePath: "/private/tmp").appending(component: "xhr-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let service = CompilerService(folder: folder, root: root, exchange: exchange)
        _ = try await service.server.listeningAddress
        return service
    }

    deinit {
        server.beginGracefulShutdown()
        serving.cancel()
        let folder = socket.deletingLastPathComponent()
        let serving = serving
        Task {
            _ = await serving.result
            do { try FileManager.default.removeItem(at: folder) }
            catch { NSLog("Compiler cache socket cleanup failed: %@", error.localizedDescription) }
        }
    }
}

private struct Endpoints: RegistrableRPCService {
    let plugin: URL
    let exchange: CacheExchange

    private struct Codec<Message: SwiftProtobuf.Message>: MessageSerializer, MessageDeserializer {
        func serialize<Bytes: GRPCContiguousBytes>(_ message: Message) throws -> Bytes {
            try Bytes(message.serializedBytes() as [UInt8])
        }
        func deserialize<Bytes: GRPCContiguousBytes>(_ bytes: Bytes) throws -> Message {
            try bytes.withUnsafeBytes { try Message(serializedBytes: Data($0)) }
        }
    }

    func registerMethods<Transport: ServerTransport>(with router: inout RPCRouter<Transport>) {
        func register<Input: SwiftProtobuf.Message, Output: SwiftProtobuf.Message>(
            _ service: String, _ method: String, _ handler: @escaping @Sendable (Input) async throws -> Output
        ) {
            router.registerHandler(
                forMethod: MethodDescriptor(fullyQualifiedService: "compilation_cache_service." + service, method: method),
                deserializer: Codec<Input>(), serializer: Codec<Output>()
            ) { stream, _ in
                let request = try await ServerRequest(stream: stream)
                let result = try await handler(request.message)
                return StreamingServerResponse(single: ServerResponse(message: result, metadata: [:]))
            }
        }
        register("keyvalue.v1.KeyValueDB", "GetValue", action)
        register("keyvalue.v1.KeyValueDB", "PutValue", record)
        for method in ["Save", "Put"] { register("cas.v1.CASDBService", method, save) }
        for method in ["Load", "Get"] { register("cas.v1.CASDBService", method, load) }
    }

    private func action(_ request: CompilerBlob) async -> CompilerResult {
        await lookup(CacheKey(.action, hashing: request.data))
    }

    private func load(_ request: CompilerLookup) async -> CompilerResult {
        await lookup(.object(request.identifier.data))
    }

    private func lookup(_ key: CacheKey) async -> CompilerResult {
        var response = CompilerResult()
        response.outcome = 1 // Not found. Xcode compiles locally.
        if key.digest.count == SHA256.byteCount, let data = await exchange(.read(key)), key.accepts(data) {
            response.outcome = 2
            response.payload = data
        }
        return response
    }

    private func record(_ request: CompilerEntry) async -> CompilerSaved {
        _ = await exchange(.stage(CacheKey(.action, hashing: request.key), request.value))
        return CompilerSaved()
    }

    private func save(_ request: CompilerSave) async throws -> CompilerSaved {
        var object = request.data
        // Xcode passes large outputs as temporary files. A path never leaves this machine.
        if case .filePath(let path) = object.blob.contents {
            let file = URL(filePath: path)
            let parent = plugin.resolvingSymlinksInPath()
            guard file.deletingLastPathComponent().resolvingSymlinksInPath().path == parent.path,
                  file.lastPathComponent.hasPrefix("temp-") else { throw POSIXError(.EACCES) }
            let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_size <= CacheKey.maxBytes else { throw POSIXError(.EACCES) }
            object.blob.data = try handle.read(upToCount: CacheKey.maxBytes + 1) ?? Data()
        }
        let data = try object.serializedData()
        let key = CacheKey(.object, hashing: data)
        if key.accepts(data) { _ = await exchange(.stage(key, data)) }
        var response = CompilerSaved()
        response.identifier.data = key.digest
        return response
    }
}
