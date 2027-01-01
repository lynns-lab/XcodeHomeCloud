import ArgumentParser
import Darwin
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerKit

extension Host {
    struct AuthorizeKey: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Authorize one pending Coordinator Keychain operation from GitHub Actions.")
        @Argument var requestID: String

        func run() async throws {
            guard let id = UUID(uuidString: requestID) else { throw ValidationError("Expected a coordinator request UUID.") }
            _ = try await KeyClient.exchange(.init(authorization: id), subject: id.uuidString)
        }
    }

    struct SharedSecret: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Write an approved shared secret to a new private file in this GitHub Actions job.")
        @Argument var name: String
        @Option var output: String

        func run() async throws {
            let reply = try await KeyClient.exchange(.init(secret: name), subject: name)
            guard let bytes = reply.bytes else { throw ValidationError("The coordinator did not return a secret.") }
            let fd = open(output, O_CREAT | O_EXCL | O_WRONLY | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            do {
                try file.write(contentsOf: bytes)
                try file.close()
            } catch {
                if unlink(output) != 0 { throw ValidationError("\(error.localizedDescription) Remove the incomplete file at \(output).") }
                throw error
            }
        }
    }
}

enum KeyClient {
    // FileHandle.read(upToCount:) can wait for the whole buffer on a socket.
    // The runner keeps the connection open while it waits for our next frame.
    private static func receive<T: Decodable>(_ type: T.Type, from socket: FileHandle, timeout: Duration? = nil) async throws -> T {
        let deadline = timeout.map { ContinuousClock.now.advanced(by: $0) }
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while reply.last != 10 {
            try Task.checkCancellation()
            if let deadline, ContinuousClock.now >= deadline {
                throw HostSettingsError("Timed out waiting for development signing on the runner.")
            }
            let count = recv(socket.fileDescriptor, &buffer, buffer.count, MSG_DONTWAIT)
            if count == -1 && errno == EINTR { continue }
            if count == -1 && errno == EAGAIN {
                try await Task.sleep(for: .milliseconds(50))
                continue
            }
            guard count > 0, reply.count < 32 * 1024 * 1024 else {
                throw HostSettingsError("Lost connection to Coordinator Keychain.")
            }
            reply.append(contentsOf: buffer.prefix(count))
        }
        return try JSONDecoder().decode(type, from: reply)
    }

    static func prepareDevelopmentSigning(at path: String, timeout: Duration = .seconds(300)) async throws -> DevelopmentSigningSession {
        let socket = try connectToRunner(path)
        let fd = socket.fileDescriptor
        guard fcntl(fd, F_SETFD, FD_CLOEXEC) == 0, fcntl(fd, F_SETNOSIGPIPE, 1) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        @Sendable func status() async throws -> DevelopmentSigningStatus {
            let status = try await receive(DevelopmentSigningStatus.self, from: socket, timeout: timeout)
            if case .failure(let message) = status { throw HostSettingsError(message) }
            return status
        }
        guard case .ready(let profiles) = try await status() else { throw HostSettingsError("The development identity is unavailable.") }
        return DevelopmentSigningSession(profiles: profiles) {
            defer { try? socket.close() }
            if Task.isCancelled { return }
            try socket.write(contentsOf: Data("true\n".utf8))
            guard case .finished = try await status() else { throw HostSettingsError("Development signing cleanup was not confirmed.") }
        }
    }

    struct Frame: Codable {
        var authorization: UUID?
        var secret: String?
        var challenge: String?
        var token: String?
        var bytes: Data?
        var done: Bool?
        var error: String?
    }

    static func exchange(_ request: Frame, subject: String) async throws -> Frame {
        let env = ProcessInfo.processInfo.environment
        guard let base = env["ACTIONS_ID_TOKEN_REQUEST_URL"].flatMap(URL.init(string:)),
              base.scheme == "https", base.host?.hasSuffix(".actions.githubusercontent.com") == true,
              let bearer = env["ACTIONS_ID_TOKEN_REQUEST_TOKEN"] else { throw ValidationError("This GitHub job needs id-token: write.") }
        let path = env["XCODE_HOME_SIGNING_SOCKET"]
        let socket = try connectToRunner(path)
        defer { try? socket.close() }
        let configuration = URLSessionConfiguration.ephemeral
        if path == nil { configuration.connectionProxyDictionary = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 8744] }
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        var frame = request
        while true {
            try Task.checkCancellation()
            var data = try JSONEncoder().encode(frame)
            data.append(10)
            try socket.write(contentsOf: data)
            let result = try await receive(Frame.self, from: socket)
            if result.error != nil { throw ValidationError("Coordinator Keychain declined or stopped the operation. Check Runs.") }
            if result.done == true { return result }
            guard let audience = result.challenge else { frame = Frame(); continue }
            guard audience.hasPrefix("urn:xcodehomecloud:keys:"), audience.hasSuffix(":" + subject) else {
                throw ValidationError("Unexpected coordinator challenge.")
            }
            var query = URLRequest(url: base.appending(queryItems: [.init(name: "audience", value: audience)]))
            query.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
            let (body, response) = try await session.data(for: query)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw ValidationError("GitHub declined the OIDC request.") }
            struct Token: Decodable { let value: String }
            frame = Frame(token: try JSONDecoder().decode(Token.self, from: body).value)
        }
    }

    static func connectToRunner(_ path: String?) throws -> FileHandle {
        func open<Address>(_ address: inout Address, domain: Int32) throws -> FileHandle {
            let fd = Darwin.socket(domain, SOCK_STREAM, 0)
            guard fd >= 0 else { throw HostSettingsError("No XcodeHomeCloud runner available.") }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            let status = withUnsafePointer(to: &address) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<Address>.size)) }
            }
            guard status == 0 else { throw HostSettingsError("Cannot connect to Coordinator Keychain.") }
            return handle
        }
        if let path {
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
            guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw HostSettingsError("Invalid signing socket.") }
            withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
            return try open(&address, domain: AF_UNIX)
        }
        var address = sockaddr_vm()
        address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        address.svm_family = sa_family_t(AF_VSOCK)
        address.svm_cid = UInt32(VMADDR_CID_HOST)
        address.svm_port = 7408
        return try open(&address, domain: AF_VSOCK)
    }
}
