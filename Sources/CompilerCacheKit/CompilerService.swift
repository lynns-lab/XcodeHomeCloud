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
        case .action: return (try? references(in: bytes)) != nil
        case .object:
            guard self == CacheKey(.object, hashing: bytes),
                  let object = try? CompilerObject(serializedBytes: bytes),
                  case .data = object.blob.contents else { return false }
            return object.references.allSatisfy { $0.data.count == SHA256.byteCount }
        }
    }

    package func references(in bytes: Data) throws -> [Self] {
        if kind == .object {
            return try CompilerObject(serializedBytes: bytes).references.map { .object($0.data) }
        }
        let action = try CompilerActionValue(serializedBytes: bytes)
        guard let value = action.entries["value"] else { throw POSIXError(.EINVAL) }
        // An embedded result can be exactly the length of an object ID.
        guard let result = try? CompilerActionResult(serializedBytes: value),
              result.hasPrimary || !result.outputs.isEmpty else {
            guard value.count == SHA256.byteCount else { throw POSIXError(.EINVAL) }
            return [.object(value)]
        }
        let outputs = result.hasPrimary ? [result.primary] + result.outputs : result.outputs
        return try outputs.compactMap { output in
            switch output.contents {
            case .embedded: return nil
            case .reference(let reference):
                guard reference.id.count == SHA256.byteCount else { throw POSIXError(.EINVAL) }
                return .object(reference.id)
            case nil: throw POSIXError(.EINVAL)
            }
        }
    }

    static func object(_ id: Data) -> Self { .init(objectID: id) }
}

package enum CacheOperation: Codable, Sendable {
    case read(CacheKey)
    case stage(CacheKey, Data)
    case discard
}

package struct CacheMessage: Codable, Sendable {
    package let operation: CacheOperation
    package let runID: Int64?
    package init(_ operation: CacheOperation, runID: Int64? = nil) {
        self.operation = operation
        self.runID = runID
    }
}

package typealias CacheExchange = @Sendable (CacheMessage) async -> Data?

/// GitHub can hand a registered listener a different job than the one that caused it to launch.
/// This hook supplies a lookup hint only. The manager verifies contributions against GitHub.
private actor Pickup {
    private let file: URL
    private var job: (run: Int64, branchPush: Bool)?

    init(file: URL) { self.file = file }

    func current() -> (run: Int64, branchPush: Bool)? {
        if job == nil {
            let descriptor = open(file.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard descriptor >= 0 else { return nil }
            let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            guard let data = try? handle.read(upToCount: 128) else { return nil }
            let fields = String(decoding: data, as: UTF8.self).split(separator: " ")
            guard fields.count == 2, let run = Int64(fields[0]), run > 0 else { return nil }
            job = (run, fields[1] == "branch")
        }
        return job
    }

    func message(_ operation: CacheOperation) -> CacheMessage? {
        guard let job = current() else { return nil }
        if case .stage = operation, !job.branchPush { return nil }
        return CacheMessage(operation, runID: job.run)
    }
}

/// A local socket owned by a single job. No TCP endpoint or extra listening port on the Mac.
package final class CompilerService: Sendable {
    package static let variable = "XCODE_RUNNER_CACHE_SOCKET"
    package let socket: URL
    package var startHook: URL { socket.deletingLastPathComponent().appending(component: "started.sh") }
    private let server: GRPCServer<HTTP2ServerTransport.Posix>
    private let serving: Task<Void, Error>

    private init(folder: URL, root: URL, acceptsWrites: @escaping @Sendable () async -> Bool, exchange: @escaping CacheExchange) {
        socket = folder.appending(path: "cache.sock")
        let server = GRPCServer(
            transport: .http2NIOPosix(address: .unixDomainSocket(path: socket.path), transportSecurity: .plaintext,
                                     // Leave room for the key and protobuf framing before enforcing the object limit.
                                     config: .defaults { $0.rpc.maxRequestPayloadSize = 2 * CacheKey.maxBytes }),
            services: [Endpoints(plugin: root.appending(path: "plugin"), acceptsWrites: acceptsWrites, exchange: exchange)]
        )
        self.server = server
        serving = Task { try await server.serve() }
    }

    package static func start(root: URL, github: Bool = false,
                              acceptsWrites: @escaping @Sendable () async -> Bool = { false },
                              exchange: @escaping CacheExchange) async throws -> CompilerService {
        // The per-user temporary directory plus a UUID can exceed sockaddr_un.sun_path.
        let folder = URL(filePath: "/private/tmp").appending(component: "xhr-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let file = folder.appending(component: "job")
        let pickup = github ? Pickup(file: file) : nil
        let service = CompilerService(folder: folder, root: root, acceptsWrites: {
            if let pickup, await pickup.current()?.branchPush != true { return false }
            return await acceptsWrites()
        }) { request in
            guard let pickup else { return await exchange(request) }
            guard let message = await pickup.message(request.operation) else { return nil }
            return await exchange(message)
        }
        if github {
            let script = """
            #!/bin/bash
            case "$GITHUB_EVENT_NAME/$GITHUB_REF" in
                push/refs/heads/*) mode=branch ;;
                pull_request/*) mode=read ;;
                *) exit 0 ;;
            esac
            printf '%s %s' "$GITHUB_RUN_ID" "$mode" > '\(file.path)' || true
            """
            try script.write(to: service.startHook, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: service.startHook.path)
        }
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
    let acceptsWrites: @Sendable () async -> Bool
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
        if key.digest.count == SHA256.byteCount, let data = await exchange(CacheMessage(.read(key))), key.accepts(data) {
            response.outcome = 2
            response.payload = data
        }
        return response
    }

    private func record(_ request: CompilerEntry) async -> CompilerSaved {
        guard await acceptsWrites() else { return CompilerSaved() }
        guard request.value.count <= CacheKey.maxBytes else { return await skipUpload() }
        _ = await exchange(CacheMessage(.stage(CacheKey(.action, hashing: request.key), request.value)))
        return CompilerSaved()
    }

    // The plugin expects an opaque identifier even for read-only jobs. Keep this ID local to
    // the job and drop its whole contribution so no action referring to it can be published.
    private func skipUpload(discard: Bool = true) async -> CompilerSaved {
        if discard { _ = await exchange(CacheMessage(.discard)) }
        var response = CompilerSaved()
        response.identifier.data = CacheKey(.object, hashing: Data(UUID().uuidString.utf8)).digest
        return response
    }

    private func save(_ request: CompilerSave) async throws -> CompilerSaved {
        guard await acceptsWrites() else { return await skipUpload(discard: false) }
        var object = request.data
        // Xcode passes large outputs as temporary files. A path never leaves this machine.
        if case .filePath(let path) = object.blob.contents {
            let file = URL(filePath: path)
            let parent = plugin.resolvingSymlinksInPath()
            guard file.deletingLastPathComponent().resolvingSymlinksInPath().path == parent.path,
                  file.lastPathComponent.hasPrefix("temp-") else { throw POSIXError(.EACCES) }
            let directory = open(plugin.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard directory >= 0 else { throw POSIXError(.EACCES) }
            defer { close(directory) }
            let fd = openat(directory, file.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(.EIO) }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid()
            else { throw POSIXError(.EACCES) }
            if info.st_size > CacheKey.maxBytes { return await skipUpload() }
            object.blob.data = try handle.read(upToCount: CacheKey.maxBytes + 1) ?? Data()
        }
        let data = try object.serializedData()
        let key = CacheKey(.object, hashing: data)
        // The serialized object includes the envelope and references in addition to the file bytes.
        guard key.accepts(data) else { return await skipUpload() }
        _ = await exchange(CacheMessage(.stage(key, data)))
        var response = CompilerSaved()
        response.identifier.data = key.digest
        return response
    }
}
