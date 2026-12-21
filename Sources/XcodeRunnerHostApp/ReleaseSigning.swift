import CryptoKit
import DistributionKit
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerVM

/// The upload is removed before packaging, so only the next copy needs space.
struct SigningStorage {
    private var pending: [UUID: Int64] = [:]
    var activeCount: Int { pending.count }

    mutating func begin() -> UUID {
        let id = UUID()
        pending[id] = 0
        return id
    }

    mutating func reserve(_ id: UUID, bytes: Int, free: Int64) throws {
        let others = pending.reduce(0) { $0 + ($1.key == id ? 0 : $1.value) }
        guard bytes == 0 || bytes <= free - others else {
            throw HostSettingsError("Not enough room for the release package on the manager’s build volume.")
        }
        pending[id] = Int64(bytes)
    }

    mutating func release(_ id: UUID) { pending[id] = nil }
}

/// One request per connection. Only the enrolled job's runner opens the connection to the manager.
struct ReleaseSigning: Sendable {
    let repository: Int
    let runner: Int
    let publicVM: Bool

    typealias Send = @Sendable (SigningFrame) async throws -> Void
    typealias Receive = @Sendable () async throws -> SigningFrame

    @MainActor
    func respond(to request: SigningFrame, on host: HostSettingsModel, mac: UUID, paired: Bool,
                 send: @escaping Send, receive: @escaping Receive) async throws {
        @MainActor func checkJob() throws {
            try Task.checkCancellation()
            guard host.management.manager == nil, host.hostState != .stopping,
                  !paired || host.managedMacs.mac(mac) != nil else { throw HostLinkError.rejected }
            let queues = publicVM ? [host.github.dispatch] : Array(host.github.native.values)
            guard queues.contains(where: { $0.owns(repository: repository, runner: runner, mac: mac) }) else {
                throw HostLinkError.rejected
            }
        }
        do {
            try checkJob()
            let repo = try host.github.signingRepository(repository, publicVM: publicVM)
            guard let team = request.team, let digest = request.digest, digest.count == 64,
                  digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw HostLinkError.rejected }
            let registry = host.releaseKeys
            let key = try await registry.signingKey(for: repo, team: team)
            guard let policy = key.signing else { throw HostLinkError.rejected }
            let audience = "urn:xcodehomecloud:sign:\(UUID().uuidString):\(team):\(digest)"
            try await send(SigningFrame(challenge: audience))
            guard let token = try await receive().token else { throw HostLinkError.rejected }
            let keysURL = URL(string: "https://token.actions.githubusercontent.com/.well-known/jwks")!
            let (keys, response) = try await URLSession.shared.data(from: keysURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == keysURL else { throw HostLinkError.rejected }
            let claims = try ReleaseClaims.verify(token, audience: audience, keys: keys, now: Date())

            @MainActor func checkAccess() async throws {
                guard try await registry.signingKey(for: repo, team: team) == key,
                      try host.github.signingRepository(repository, publicVM: publicVM) == repo else {
                    throw HostLinkError.rejected
                }
                try checkJob()
            }
            @MainActor func authorize() async throws {
                try await host.github.checkSigningRun(claims, repository: repo, runner: runner, policy: policy)
                try await checkAccess()
            }
            try await authorize()
            let endActivity = host.beginActivity()
            let reservation = host.signingStorage.begin()
            defer {
                host.signingStorage.release(reservation)
                endActivity()
            }
            try await host.operations.withArchiveWorkspace { root, lease in
                let input = root.appending(path: "request")
                let size = try await Self.upload(input, expected: digest, send: send, receive: receive) { size, incoming in
                    try await checkAccess()
                    try host.signingStorage.reserve(reservation, bytes: size + incoming,
                                                    free: CacheVolume.read(root).available - Int64(incoming))
                }
                try await authorize()
                // Both the periodic liveness check and stage changes can request an
                // acknowledgement. Share the in-flight round trip on this ordered stream.
                var pending: Task<Void, any Error>?
                @MainActor func confirm() async throws {
                    try checkJob()
                    if let pending { return try await pending.value }
                    let pulse = Task {
                        try await send(SigningFrame(bytes: Data()))
                        _ = try await receive()
                    }
                    pending = pulse
                    defer { pending = nil }
                    try await pulse.value
                }
                let output = try await Self.whileAssigned(confirm) {
                    try await registry.sign(input, with: key, in: root, lease: lease) { step in
                        let needsZip = step == .sign(diskImage: false) || step == .repackage
                        try host.signingStorage.reserve(reservation, bytes: needsZip ? size : 0, free: CacheVolume.read(root).available)
                        try await confirm()
                        if step == .notarize { try await authorize() }
                        else { try await checkAccess() }
                    }
                }
                try host.signingStorage.reserve(reservation, bytes: 0, free: 0)
                try await authorize()
                try await Self.download(output, send: send, receive: receive, checkAccess: checkAccess)
            }
            try await checkAccess()
            try await send(SigningFrame(done: true))
        } catch {
            // Never reflect GitHub responses, token contents or local paths into Actions logs.
            try await send(SigningFrame(error: (error as? HostSettingsError)?.message ?? "The manager could not authorize or complete signing.", done: true))
        }
    }

    static func whileAssigned(_ check: @escaping @MainActor @Sendable () async throws -> Void,
                              perform: @escaping @MainActor @Sendable () async throws -> URL) async throws -> URL {
        try await withThrowingTaskGroup(of: URL.self) { group in
            group.addTask { try await perform() }
            group.addTask {
                while true {
                    try await Task.sleep(for: .seconds(1))
                    try await check()
                }
            }
            defer { group.cancelAll() }
            guard let result = try await group.next() else { throw CancellationError() }
            return result
        }
    }

    private static func upload(_ file: URL, expected: String, send: Send, receive: Receive,
                               reserve: @MainActor @Sendable (Int, Int) async throws -> Void) async throws -> Int {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw HostLinkError.rejected }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var digest = SHA256()
        var total = 0
        while true {
            try await send(SigningFrame())
            let frame = try await receive()
            guard let bytes = frame.bytes else { throw HostLinkError.unexpectedReply }
            try await reserve(total, bytes.count)
            total += bytes.count
            if bytes.isEmpty { break }
            digest.update(data: bytes)
            try handle.write(contentsOf: bytes)
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
            throw HostSettingsError("The release package changed in transit.")
        }
        return total
    }

    static func download(_ file: URL, send: Send, receive: Receive,
                         checkAccess: @MainActor @Sendable () async throws -> Void) async throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        while let bytes = try handle.read(upToCount: 1024 * 1024), !bytes.isEmpty {
            try await checkAccess()
            try await send(SigningFrame(bytes: bytes))
            _ = try await receive()
        }
    }

    @MainActor
    func serve(_ wire: VMWire, manager: HostPairing?, settings: HostSettingsModel?, localVM: UUID? = nil) async {
        let send: Send = { try await wire.send($0, limit: VMWire.cacheLimit) }
        let receive: Receive = {
            let frame = try await wire.receive(SigningFrame.self, timeout: publicVM ? nil : .seconds(120), limit: VMWire.cacheLimit)
            guard frame.done != true else { throw HostLinkError.rejected }
            return frame
        }
        do {
            repeat {
                let request = try await wire.receive(SigningFrame.self, timeout: nil, limit: VMWire.cacheLimit)
                do {
                    if let manager {
                        try await HostLink.exchange(with: manager.managerEndpoint, key: manager.managerKey,
                                                    identity: manager.id.uuidString) { connection in
                            try await connection.send(.signingJob(repository: repository, runner: runner, publicVM: publicVM, request: request))
                            while true {
                                guard case .signingFrame(let response) = try await connection.receive() else { throw HostLinkError.rejected }
                                try await send(response)
                                if response.done == true { break }
                                try await connection.send(.signingFrame(try await receive()))
                            }
                        }
                    } else if let settings {
                        try await respond(to: request, on: settings, mac: localVM ?? settings.management.hostID,
                                          paired: false, send: send, receive: receive)
                    } else { throw HostLinkError.rejected }
                } catch {
                    try Task.checkCancellation()
                    try await send(SigningFrame(error: "The signing connection closed.", done: true))
                }
            } while publicVM
        } catch {
            shutdown(wire.fd, SHUT_RDWR)
        }
    }
}

/// Private native jobs connect to a socket that lives only as long as their one-job listener.
final class NativeSigningSocket: Sendable {
    let directory = URL(filePath: "/tmp").appending(path: UUID().uuidString)
    var path: String { directory.appending(path: "sign").path }
    private let socket: FileHandle

    init() throws {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        socket = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        let result = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard result == 0, listen(fd, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    @MainActor func serve(job: GitHubRunnerJob, manager: HostPairing?, settings: HostSettingsModel) async {
        while !Task.isCancelled {
            let fd = accept(socket.fileDescriptor, nil, nil)
            if fd < 0 {
                guard errno == EAGAIN || errno == EINTR else { return }
                try? await Task.sleep(for: .milliseconds(250))
                continue
            }
            defer { close(fd) }
            guard let wire = try? VMWire(fd) else { continue }
            let signing = ReleaseSigning(repository: job.repositoryID, runner: job.runnerID, publicVM: false)
            await signing.serve(wire, manager: manager, settings: settings)
        }
    }
}
