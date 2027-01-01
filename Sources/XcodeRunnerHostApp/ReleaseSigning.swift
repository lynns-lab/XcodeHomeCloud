import CryptoKit
import DistributionKit
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerVM

/// One request per connection. Only the enrolled job's runner opens the connection to the coordinator.
struct ReleaseSigning: Sendable {
    let repository: Int
    let runner: Int
    let publicVM: Bool

    typealias Send = @Sendable (SigningFrame) async throws -> Void
    typealias Receive = @Sendable () async throws -> SigningFrame

    @MainActor
    func respond(to request: SigningFrame, on host: HostSettingsModel, mac: UUID, paired: Bool,
                 send: @escaping Send, receive: @escaping Receive) async throws {
        guard try !host.isUpdatingHost() else { throw HostSettingsError("The coordinator is being updated. Retry when it returns.") }
        host.signingRequests += 1
        defer { host.signingRequests -= 1 }
        let audit = SigningAudit(self, on: host, mac: mac, paired: paired)
        audit.record("request", "requested")
        @MainActor func checkJob() throws {
            try Task.checkCancellation()
            guard host.management.coordinator == nil, host.hostState != .stopping,
                  !paired || host.managedMacs.mac(mac) != nil else {
                audit.revoked = true
                audit.reason = "coordinatorOrPairingChanged"
                throw HostLinkError.rejected
            }
            let queues = publicVM ? [host.github.dispatch] : Array(host.github.native.values)
            for queue in queues {
                if let job = queue.assignment(repository: repository, runner: runner, mac: mac) {
                    audit.assignment(job.id, slot: job.slot)
                    return
                }
            }
            audit.revoked = true
            audit.reason = "assignmentMissing"
            throw HostLinkError.rejected
        }
        do {
            try checkJob()
            audit.reason = "repositoryUnavailable"
            let repo = try host.github.signingRepository(repository, publicVM: publicVM)
            audit.reason = "invalidRequest"
            if let id = request.authorization {
                try await host.keyJobs.connect(id, repository: repo, host: host, runner: runner, audit: audit,
                                               send: send, receive: receive, assignment: checkJob)
                return
            }
            if let alias = request.secret {
                let claims = try await Self.proof(for: alias, send: send, receive: receive)
                let options = try await host.releaseKeys.shared(repo, alias: alias)
                guard let access = options.first(where: { $0.grant.matchesJob(claims) }) else { throw HostLinkError.rejected }
                try await host.github.checkSigningRun(claims, repository: repo, runner: runner, policy: access.policy,
                                                      grant: access.grant, verified: audit.verified)
                let value = try await host.releaseKeys.value(for: access)
                try checkJob()
                guard claims.exp > Date().timeIntervalSince1970,
                      try host.github.signingRepository(repository, publicVM: publicVM) == repo else { throw HostLinkError.rejected }
                for key in access.keys { audit.allowed(key: key.id) }
                audit.stage = "receipt"
                audit.reason = "receiptSendFailed"
                try await send(SigningFrame(bytes: value, done: true))
                audit.record("receipt")
                return
            }
            guard let team = request.team, let digest = request.digest, digest.count == 64,
                  digest.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { throw HostLinkError.rejected }
            audit.reason = "keyUnavailable"
            let registry = host.releaseKeys
            let decision = try await registry.signingAuthorization(for: repo, team: team)
            audit.reason = "noAuthorizedKey"
            let key = try decision.get()
            guard let policy = key.signing else { throw HostLinkError.rejected }
            audit.reason = "challengeFailed"
            let audience = "urn:xcodehomecloud:sign:\(UUID().uuidString):\(team):\(digest)"
            try await send(SigningFrame(challenge: audience))
            guard let token = try await receive().token else { throw HostLinkError.rejected }
            audit.reason = "verificationKeysUnavailable"
            let keysURL = URL(string: "https://token.actions.githubusercontent.com/.well-known/jwks")!
            let (keys, response) = try await URLSession.shared.data(from: keysURL)
            guard (response as? HTTPURLResponse)?.statusCode == 200, response.url == keysURL else { throw HostLinkError.rejected }
            audit.reason = "claimsNotVerified"
            var claims = try ReleaseClaims.verify(token, audience: audience, keys: keys, now: Date())

            @MainActor func checkAccess() async throws {
                let current: Result<ReleaseKey, HostSettingsError>
                do { current = try await registry.signingAuthorization(for: repo, team: team) }
                catch {
                    audit.reason = "keyUnavailable"
                    throw error
                }
                do {
                    guard try current.get() == key,
                          try host.github.signingRepository(repository, publicVM: publicVM) == repo else {
                        throw HostLinkError.rejected
                    }
                } catch {
                    audit.revoked = true
                    audit.reason = "keyOrRepositoryAccessChanged"
                    throw error
                }
                try checkJob()
            }
            @MainActor func authorize(renew: Bool = false) async throws {
                if renew, claims.exp < Date().timeIntervalSince1970 + 30 {
                    let challenge = "urn:xcodehomecloud:sign:\(UUID().uuidString):\(team):\(digest)"
                    try await send(SigningFrame(challenge: challenge, bytes: Data()))
                    guard let response = try await receive().token else {
                        throw HostSettingsError("Update sign-release.swift to renew GitHub OIDC authorization.")
                    }
                    let fresh = try ReleaseClaims.verify(response, audience: challenge, keys: keys, now: Date())
                    guard fresh.run_id == claims.run_id, fresh.run_attempt == claims.run_attempt,
                          fresh.sha == claims.sha, fresh.actor_id == claims.actor_id else { throw HostLinkError.rejected }
                    claims = fresh
                }
                audit.reason = "githubAccessNotConfirmed"
                try await host.github.checkSigningRun(claims, repository: repo, runner: runner, policy: policy,
                                                      verified: audit.verified)
                try await checkAccess()
                guard claims.exp > Date().timeIntervalSince1970 else { throw HostLinkError.rejected }
                audit.allowed(key: key.id)
            }
            try await authorize()
            audit.stage = "input"
            audit.reason = "workspaceUnavailable"
            let endActivity = host.beginActivity()
            defer { endActivity() }
            let receipt = try await host.operations.withArchiveWorkspace { root, lease in
                let input = root.appending(path: "request")
                audit.reason = "inputTransferFailed"
                try await Self.upload(input, expected: digest, send: send, receive: receive, checkAccess: checkAccess)
                audit.record("input")
                audit.stage = "recheck"
                try await authorize(renew: true)
                audit.stage = "sign"
                audit.reason = "signingFailed"
                // Both the periodic liveness check and stage changes can request an
                // acknowledgement. Share the in-flight round trip on this ordered stream.
                var pending: Task<Void, any Error>?
                @MainActor func confirm() async throws {
                    try checkJob()
                    if let pending { return try await pending.value }
                    let pulse = Task {
                        if claims.exp < Date().timeIntervalSince1970 + 30 {
                            try await authorize(renew: true)
                        } else {
                            try await send(SigningFrame(bytes: Data()))
                            _ = try await receive()
                        }
                    }
                    pending = pulse
                    defer { pending = nil }
                    try await pulse.value
                }
                let output = try await Self.whileAssigned(confirm) {
                    try await registry.sign(input, with: key, in: root, lease: lease, progress: audit.progress) { step in
                        try await confirm()
                        if step == .sign, claims.exp <= Date().timeIntervalSince1970 { throw HostLinkError.rejected }
                        if step == .notarize {
                            audit.stage = "recheck"
                            try await authorize()
                            audit.stage = "notarize"
                            audit.reason = "notarizationFailed"
                        } else {
                            if step == .repackage {
                                audit.stage = "repackage"
                                audit.reason = "packagingFailed"
                            }
                            try await checkAccess()
                        }
                    }
                }
                audit.stage = "recheck"
                try await authorize(renew: true)
                audit.stage = "product"
                audit.reason = "productTransferFailed"
                try await Self.download(output.file, send: send, receive: receive, checkAccess: checkAccess)
                audit.record("product")
                audit.stage = "cleanup"
                audit.reason = "workspaceCleanupFailed"
                return SigningFrame(done: true, submissionID: output.submissionID, certificateSHA1: output.certificateSHA1)
            }
            audit.stage = "receipt"
            audit.reason = "receiptSendFailed"
            try await checkAccess()
            try await send(receipt)
            audit.record("receipt")
        } catch {
            audit.failed(error)
            // Never reflect GitHub responses, token contents or local paths into Actions logs.
            try await send(SigningFrame(error: (error as? HostSettingsError)?.message ?? "The coordinator could not authorize or complete signing.", done: true))
        }
    }

    static func whileAssigned<Value: Sendable>(_ check: @escaping @MainActor @Sendable () async throws -> Void,
                              perform: @escaping @MainActor @Sendable () async throws -> Value) async throws -> Value {
        try await withThrowingTaskGroup(of: Value.self) { group in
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
                               checkAccess: @MainActor @Sendable () async throws -> Void) async throws {
        guard FileManager.default.createFile(atPath: file.path, contents: nil) else { throw HostLinkError.rejected }
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        var digest = SHA256()
        var total: Int64 = 0
        while true {
            try await send(SigningFrame())
            let frame = try await receive()
            guard let bytes = frame.bytes else { throw HostLinkError.unexpectedReply }
            try await checkAccess()
            // Leave room to unpack the uncompressed stream. Concurrent jobs and
            // filesystem allocation are reflected in the actual available space.
            total += Int64(bytes.count)
            guard try CacheVolume.read(file).available - Int64(bytes.count) >= total else {
                throw HostSettingsError("Not enough room for the release package on the coordinator’s build volume.")
            }
            if bytes.isEmpty { break }
            digest.update(data: bytes)
            try handle.write(contentsOf: bytes)
        }
        guard digest.finalize().map({ String(format: "%02x", $0) }).joined() == expected else {
            throw HostSettingsError("The release package changed in transit.")
        }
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
    func serve(_ wire: VMWire, coordinator: HostPairing?, settings: HostSettingsModel?, localVM: UUID? = nil) async {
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
                    if let coordinator {
                        try await HostLink.exchange(with: coordinator.coordinatorEndpoint, key: coordinator.coordinatorKey,
                                                    identity: coordinator.id.uuidString) { connection in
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

    @MainActor func serve(job: GitHubRunnerJob, coordinator: HostPairing?, settings: HostSettingsModel) async {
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
            await signing.serve(wire, coordinator: coordinator, settings: settings)
        }
    }
}

extension NativeSigningSocket {
    /// Only the runner handles the identity. Workflow steps can request a
    /// signing lifetime, never the archive, password or Keychain handle.
    @MainActor func serveDevelopment(_ assignment: @escaping @MainActor @Sendable () -> DevelopmentSigningJob?,
                                     on host: HostSettingsModel?, coordinator: HostPairing?, runner: String) async {
        guard let host else { return }
        let files = host.developmentSigningFiles
        await withTaskGroup(of: Void.self) { group in
            defer { group.cancelAll() }
            while !Task.isCancelled {
                let fd = accept(socket.fileDescriptor, nil, nil)
                if fd < 0 {
                    guard errno == EAGAIN || errno == EINTR else { return }
                    try? await Task.sleep(for: .milliseconds(100))
                    continue
                }
                group.addTask {
                    defer { close(fd) }
                    guard let wire = try? VMWire(fd) else { return }
                    do {
                        guard let job = await assignment() else { throw HostLinkError.rejected }
                        let signing = try await job.load(on: host, coordinator: coordinator)
                        guard wire.isWaiting else { return }
                        try await signing.withIdentity(on: runner, files: files) {
                            try await wire.send(DevelopmentSigningStatus.ready(signing.selection))
                            _ = try await wire.receive(Bool.self, timeout: nil)
                        }
                        try await wire.send(DevelopmentSigningStatus.finished)
                    } catch {
                        if let cleanup = error as? DevelopmentSigning.CleanupFailure { await host.recordSigningCleanup(cleanup) }
                        try? await wire.send(DevelopmentSigningStatus.failure(error.localizedDescription))
                    }
                }
            }
        }
    }
}
