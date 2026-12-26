import Darwin
import Foundation
import Network
import SecretsManagerKit
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// Keeps the GitHub user token inside the coordinator and its bundled read-only Git relay.
actor GitHubPackageAccess {
    private let installation: HostInstallation
    private var config: URL { installation.packageGitConfiguration }
    private let authentication: GitHubAuthentication
    private var requests: Task<Void, Never>?
    private var process: Process?
    var isRunning: Bool { process?.isRunning == true }
    private var activeCoordinator: UUID?
    private var input: FileHandle?

    init(installation: HostInstallation, authentication: GitHubAuthentication) {
        self.authentication = authentication
        self.installation = installation
    }

    func start(coordinator: UUID? = nil) throws {
        if isRunning, coordinator == activeCoordinator { return }
        stop()
        guard let relay = Bundle.module.url(forResource: "github-package-access", withExtension: "py") else {
            throw CocoaError(.fileNoSuchFile)
        }
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let child = Process()
        child.executableURL = URL(filePath: "/usr/bin/python3")
        child.arguments = ["-I", relay.path, config.path]
        if let coordinator {
            guard let app = Bundle.main.executableURL else { throw CocoaError(.executableNotLoadable) }
            child.arguments? += [coordinator.uuidString, app.path(percentEncoded: false)]
        }
        child.currentDirectoryURL = URL(filePath: "/")
        child.environment = ["PATH": "/usr/bin:/bin"]
        let commands = Pipe()
        guard fcntl(commands.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        let replies = Pipe()
        child.standardInput = commands
        child.standardOutput = replies
        let events = Pipe()
        child.standardError = events
        try child.run()
        commands.fileHandleForReading.closeFile()
        replies.fileHandleForWriting.closeFile()
        events.fileHandleForWriting.closeFile()
        process = child
        activeCoordinator = coordinator
        input = commands.fileHandleForWriting
        requests = Task {
            let reader = events.fileHandleForReading
            defer { reader.closeFile() }
            do {
                for try await event in reader.bytes.lines where coordinator == nil && event == "credential" {
                    let token = (try? await authentication.accessToken()) ?? ""
                    guard process === child, !Task.isCancelled else { return }
                    try commands.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(["credential": token]) + Data([10]))
                }
            } catch {
                if process === child { stop() }
            }
        }
        guard replies.fileHandleForReading.readData(ofLength: 6) == Data("ready\n".utf8) else {
            stop()
            throw HostSettingsError("GitHub package access did not start.")
        }
    }

    func stop() {
        requests?.cancel()
        requests = nil
        input?.closeFile()
        if isRunning { process?.terminate() }
        process = nil
        input = nil
        // An include for a missing file is ignored by Git.
        try? FileManager.default.removeItem(at: config)
        try? FileManager.default.removeItem(at: config.deletingPathExtension().appendingPathExtension("json"))
    }
}

/// One HTTP exchange in Git's read-only smart HTTP protocol. Bodies travel in chunks on the pairing connection.
struct PackageFetch: Codable, Sendable {
    enum Operation: String, Codable, Sendable { case refs, uploadPack }
    struct Response: Codable, Sendable {
        let status: Int
        let length: Int64?
        let contentType: String?
    }

    let repository: String
    let operation: Operation
    let protocolV2: Bool
    let gzip: Bool

    static let idleTimeout: TimeInterval = 120

    static func serviceName(_ pairing: UUID) -> String { "packages-" + pairing.uuidString }

    /// Git's loopback HTTP helper invokes the signed app so the pairing key stays in Keychain.
    func run(coordinator id: UUID, root: URL, input: FileHandle, output: FileHandle) async throws {
        let store = KeychainSecretStore.managingHost(hostRoot: root)
        guard let data = try store.read(),
              let coordinator = try JSONDecoder().decode(HostManagement.Record.self, from: data).coordinator,
              coordinator.id == id else { throw HostSettingsError("This Mac has lost its pairing with the coordinator providing package access.") }
        let endpoint = NWEndpoint.service(name: Self.serviceName(id), type: HostLink.managementService, domain: "local.", interface: nil)
        try await transfer(to: endpoint, coordinator: coordinator, input: input, output: output)
    }

    static let connectionRetryDelay = Duration.milliseconds(250)

    func transfer(to endpoint: NWEndpoint, coordinator: HostPairing, input: FileHandle, output: FileHandle) async throws {
        let deadline = HostLink.clock.now + .seconds(Self.idleTimeout)
        let admitted = Mutex(false)
        while true {
            try Task.checkCancellation()
            guard HostLink.clock.now < deadline else { throw HostLinkError.timedOut }
            do {
                try await HostLink.exchange(with: endpoint, key: coordinator.coordinatorKey, identity: coordinator.id.uuidString, authenticationDeadline: deadline) { connection in
                    let exchange = HostLink.Exchange(
                        send: { message in try await HostLink.within(.seconds(Self.idleTimeout)) { try await connection.send(message) } },
                        receive: { try await HostLink.within(.seconds(Self.idleTimeout), connection.receive) }
                    )
                    try await HostLink.before(min(deadline, HostLink.clock.now + HostLink.requestTimeout)) {
                        try await exchange.send(.fetchPackage(self))
                        let reply = try await exchange.receive()
                        if case .refused(let reason) = reply { throw HostSettingsError(reason) }
                        guard case .completed = reply else { throw HostLinkError.unexpectedReply }
                    }
                    admitted.withLock { $0 = true }
                    // Once acknowledged, neither input nor output may be replayed.
                    while let chunk = try input.read(upToCount: 64 * 1024), !chunk.isEmpty {
                        try await exchange.send(.packageData(chunk))
                    }
                    try await exchange.send(.packageEnd)
                    let first = try await exchange.receive()
                    if case .refused(let reason) = first { throw HostSettingsError(reason) }
                    guard case .packageResponse(let headers) = first else { throw HostLinkError.unexpectedReply }
                    try output.write(contentsOf: JSONEncoder().encode(headers) + Data([10]))
                    while true {
                        switch try await exchange.receive() {
                        case .packageData(let chunk): try output.write(contentsOf: chunk)
                        case .packageEnd: return
                        case .refused(let reason): throw HostSettingsError(reason)
                        default: throw HostLinkError.unexpectedReply
                        }
                    }
                }
                return
            } catch {
                try Task.checkCancellation()
                guard !admitted.withLock({ $0 }), let failure = error as? HostLinkError,
                      failure.isConnectionFailure, HostLink.clock.now < deadline else { throw error }
                try await HostLink.clock.sleep(until: min(deadline, HostLink.clock.now + Self.connectionRetryDelay), tolerance: nil)
            }
        }
    }
}

extension PackageFetch {
    /// Git's http-backend defaults to 10 MiB for ref negotiation. Pack data flows in the response.
    static let maximumRequestSize = 10 * 1024 * 1024

    @concurrent func receiveBody(next: @escaping @Sendable () async throws -> HostLinkRequest) async throws -> Data? {
        try await HostLink.within(.seconds(120)) {
            var body = Data()
            while true {
                switch try await next() {
                case .packageEnd: return operation == .refs ? nil : body
                case .packageData(let data) where operation == .uploadPack:
                    guard data.count <= Self.maximumRequestSize - body.count else {
                        throw HostSettingsError("Git's ref negotiation request exceeds 10 MiB.")
                    }
                    body.append(data)
                default: throw HostLinkError.unexpectedReply
                }
            }
        }
    }

    /// Answers the fetch with HTTP 403 and `reason` as its text. Git prints both, and the CLI on the runner adds its
    /// guidance for the status, whatever `reason` says.
    func sendDenial(_ reason: String, reply: @escaping @Sendable (HostLinkReply) async throws -> Void) async throws {
        let body = Data(reason.utf8)
        try await reply(.packageResponse(.init(status: 403, length: Int64(body.count), contentType: "text/plain; charset=utf-8")))
        try await reply(.packageData(body))
        try await reply(.packageEnd)
    }

    @concurrent func sendResponse(
        to request: URLRequest, reply: @escaping @Sendable (HostLinkReply) async throws -> Void
    ) async throws {
        let (events, continuation) = AsyncThrowingStream<HostLinkReply, any Error>.makeStream()
        let session = URLSession(configuration: .ephemeral, delegate: PackageResponseDelegate(continuation), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let task = session.dataTask(with: request)
        task.resume()
        for try await event in events {
            if case .packageData(let data) = event {
                var start = data.startIndex
                while start < data.endIndex {
                    let end = start + min(64 * 1024, data.endIndex - start)
                    try await reply(.packageData(data[start..<end]))
                    start = end
                }
                task.resume()
            } else {
                try await reply(event)
            }
        }
        try Task.checkCancellation()
        try await reply(.packageEnd)
    }
}

/// Forwards each delivery as it arrives, including Git progress while the server prepares a pack.
private final class PackageResponseDelegate: NSObject, URLSessionDataDelegate {
    private let events: AsyncThrowingStream<HostLinkReply, any Error>.Continuation

    init(_ events: AsyncThrowingStream<HostLinkReply, any Error>.Continuation) { self.events = events }

    func urlSession(
        _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            events.finish(throwing: URLError(.badServerResponse))
            completionHandler(.cancel)
            return
        }
        let length = http.expectedContentLength
        events.yield(.packageResponse(.init(status: http.statusCode, length: length < 0 ? nil : length,
                                            contentType: http.value(forHTTPHeaderField: "Content-Type"))))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        // The consumer resumes the task when the runner has taken this data. A slow runner cannot buffer a whole pack.
        dataTask.suspend()
        events.yield(.packageData(data))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        events.finish(throwing: error)
    }
}
