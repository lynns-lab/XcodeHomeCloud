import CompilerCacheKit
import Darwin
import Foundation
import RunnerBuildKit
import Network
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// A socket lives across IDE builds. Keep answering misses during outages,
/// and share one discovery attempt across a batch of compiler queries.
@MainActor
final class LocalCompilerConnection {
    struct Reader: Sendable {
        let coordinator: String
        let batchCount: Int?
        let read: @Sendable (CacheKey) async throws -> Data?
    }

    private let open: @MainActor () async throws -> Reader
    private let destination: @MainActor () -> UUID?
    private var pairing: UUID?
    private var generation = UUID()
    private var reader: Reader?
    private var opening: Task<Reader, Error>?
    private var retryAfter: ContinuousClock.Instant?
    private var failure: String?
    private var hits = 0
    private var lookups = 0
    var batchChanged: ((Int?) -> Void)?

    init(destination: @escaping @MainActor () -> UUID?, open: @escaping @MainActor () async throws -> Reader) {
        self.destination = destination
        self.open = open
    }

    static func connect(_ name: String, to host: PairedMac, at endpoint: NWEndpoint) async throws -> Reader {
        let key = try host.pairing.symmetricKey
        let identity = host.id.uuidString
        let reply = try await HostLink.send(.compilerCache(.openClient(name)), to: endpoint, key: key, identity: identity)
        if case .refused(let message) = reply { throw HostSettingsError(message) }
        guard case .compilerCache(.client(let scope, let batchCount)) = reply else { throw HostLinkError.unexpectedReply }
        let remote = CompilerReader(scope: scope) { body in
            try await HostLink.exchange(with: endpoint, key: key, identity: identity, body)
        }
        return Reader(coordinator: host.name, batchCount: batchCount) { try await remote.read($0) }
    }

    private func disconnected(_ error: any Error) {
        failure = error.localizedDescription
        reader = nil
        retryAfter = HostLink.clock.now + .seconds(5)
    }

    private func ready(refresh: Bool) async -> Reader? {
        let id = destination()
        if pairing != id {
            opening?.cancel()
            opening = nil
            pairing = id
            generation = UUID()
            hits = 0
            lookups = 0
            reader = nil
            retryAfter = nil
        }
        if !refresh, let reader { return reader }
        let current = generation
        if let opening {
            let ready = try? await opening.value
            return current == generation && id == destination() ? ready : nil
        }
        if !refresh, let retryAfter, HostLink.clock.now < retryAfter { return nil }
        let task = Task { [open] in
            try await HostLink.within(.seconds(3)) { try await open() }
        }
        opening = task
        let result = await task.result
        guard generation == current else { return nil }
        opening = nil
        guard destination() == id else { return nil }
        switch result {
        case .success(let connected):
            reader = connected
            failure = nil
            batchChanged?(connected.batchCount)
            return connected
        case .failure(let error):
            disconnected(error)
            return nil
        }
    }

    func handle(_ message: CacheMessage) async -> Data? {
        guard case .read(let key) = message.operation else { return nil }
        let start = HostLink.clock.now
        guard let reader = await ready(refresh: false), pairing == destination() else { return nil }
        let current = generation
        do {
            let result = try await CompilerStore.$lookupStartedAt.withValue(start) { try await reader.read(key) }
            guard current == generation, pairing == destination() else { return nil }
            if key.kind == .action {
                lookups += 1
                if result != nil { hits += 1 }
            }
            return result
        } catch {
            guard current == generation, pairing == destination() else { return nil }
            disconnected(error)
            return nil
        }
    }

    func initialBatchCount() async -> Int? {
        await ready(refresh: false)?.batchCount
    }

    func status() async throws -> Data {
        let current = await ready(refresh: true)
        return try JSONEncoder().encode(LocalCompilationCache.Status(
            coordinator: current?.coordinator, error: failure,
            lookups: CompilationCacheUsage(hits: hits, cacheableTasks: lookups)))
    }
}

/// Only the signed app uses pairing credentials. The CLI registers checkouts
/// and the app publishes an optional xcconfig only after its socket is ready.
@MainActor
final class LocalCompilerServices: NSObject {
    private let locations: LocalCompilationCache.Locations
    private var services: [URL: (name: String, service: CompilerService)] = [:]
    private var monitors: [URL: [DispatchSourceFileSystemObject]] = [:]
    private var refresh: Task<Void, Never>?
    private weak var paired: PairedMacs?
    private weak var settings: HostSettingsModel?

    init(locations: LocalCompilationCache.Locations = .init()) {
        self.locations = locations
    }

    func start(_ paired: PairedMacs, settings: HostSettingsModel? = nil) {
        self.paired = paired
        self.settings = settings
        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(changed(_:)), name: LocalCompilationCache.changed, object: nil)
        changed(nil)
    }

    @objc private func changed(_ notification: Notification?) {
        refresh?.cancel()
        refresh = Task { await synchronize() }
    }

    func stop() {
        DistributedNotificationCenter.default().removeObserver(self)
        refresh?.cancel()
        for sources in monitors.values { sources.forEach { $0.cancel() } }
        monitors.removeAll()
        for root in services.keys { removeConnection(root) }
        services.removeAll()
    }

    private func removeConnection(_ root: URL) {
        do { try FileManager.default.removeItem(at: locations.connection(root)) }
        catch CocoaError.fileNoSuchFile {}
        catch { NSLog("Could not remove the local compiler connection: %@", error.localizedDescription) }
    }

    /// Git replaces config on remote changes. Watch the files rather than
    /// starting a Git process for each compilation key.
    private func monitor(_ root: URL) async throws {
        let paths = try await Checkout.git(["rev-parse", "--path-format=absolute", "--git-path", "config",
                                            "--git-path", "config.worktree"], in: root)
        try Task.checkCancellation()
        monitors[root]?.forEach { $0.cancel() }
        monitors[root] = []
        for path in paths.split(separator: "\n") {
            let fd = Darwin.open(String(path), O_EVTONLY | O_CLOEXEC)
            if fd < 0 && errno == ENOENT { continue }
            guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            let source = DispatchSource.makeFileSystemObjectSource(
                fileDescriptor: fd, eventMask: [.write, .rename, .delete], queue: .main)
            source.setEventHandler { [weak self] in
                MainActor.assumeIsolated { self?.changed(nil) }
            }
            source.setCancelHandler { close(fd) }
            source.resume()
            monitors[root]?.append(source)
        }
    }

    func synchronize() async {
        let files: [URL]
        do { files = try FileManager.default.contentsOfDirectory(at: locations.registrations, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return }
        catch {
            NSLog("Could not read local compiler registrations: %@", error.localizedDescription)
            return
        }
        var keep: Set<URL> = []
        var registered: Set<URL> = []
        for url in files where url.pathExtension == "json" {
            guard !Task.isCancelled else { return }
            do {
                let record = try JSONDecoder().decode(LocalCompilationCache.self, from: Data(contentsOf: url))
                guard locations.registration(record.root).lastPathComponent == url.lastPathComponent, let name = record.repository else { continue }
                guard try record.isCurrentCheckout(), try record.hasLocalConfiguration() else {
                    removeConnection(record.root)
                    continue
                }
                registered.insert(record.root)
                try await monitor(record.root)
                let checkout = try await Checkout.containing(record.root)
                try Task.checkCancellation()
                guard checkout.githubRepository?.lowercased() == name.lowercased() else {
                    removeConnection(record.root)
                    continue
                }
                keep.insert(record.root)
                if services[record.root]?.name == name { continue }
                removeConnection(record.root)
                services[record.root] = nil
                let connection = LocalCompilerConnection(destination: { [weak self] in
                    self?.host?.id
                }, open: { [weak self] in
                    guard let self else { throw CancellationError() }
                    return try await self.open(name)
                })
                let initialBatch = await connection.initialBatchCount()
                guard !Task.isCancelled else { return }
                let service = try await CompilerService.start(root: locations.directory(record), status: {
                    try await connection.status()
                }) { await connection.handle($0) }
                guard !Task.isCancelled else { return }
                let socket = service.socket.path
                connection.batchChanged = { [weak self] count in
                    guard let self, services[record.root]?.service.socket.path == socket else { return }
                    do { try publish(socket, for: record.root, batch: count) }
                    catch { NSLog("Could not update local compiler settings: %@", error.localizedDescription) }
                }
                try publish(socket, for: record.root, batch: initialBatch)
                services[record.root] = (name, service)
            } catch {
                if Task.isCancelled { return }
                NSLog("Could not start a local compiler connection: %@", error.localizedDescription)
            }
        }
        for root in monitors.keys where !registered.contains(root) {
            monitors.removeValue(forKey: root)?.forEach { $0.cancel() }
        }
        for root in services.keys where !keep.contains(root) {
            removeConnection(root)
            services[root] = nil
        }
    }

    private func publish(_ socket: String, for root: URL, batch: Int?) throws {
        let file = locations.connection(root)
        var text = LocalCompilationCache.Locations.serviceSetting + socket + "\n"
        if let batch { text += GitHubBuildCache.swiftBatchSetting(batch) + "\n" }
        if (try? String(contentsOf: file, encoding: .utf8)) != text {
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
    }

    private var host: PairedMac? { paired?.clientHost ?? paired?.grantedHost }

    private func open(_ name: String) async throws -> LocalCompilerConnection.Reader {
        if let host {
            return try await LocalCompilerConnection.connect(name, to: host, at: RemoteOperationClient.find(host))
        }
        guard let settings, settings.management.coordinator == nil else {
            throw HostSettingsError("Pair with a coordinator in XcodeHomeRunner first.")
        }
        let cache = settings.sharedCompilerCache
        guard case .client(let scope, let batch) = try await cache.clientReply(.openClient(name)) else {
            throw HostLinkError.unexpectedReply
        }
        guard let session = await cache.open(repository: scope.repository, isPublic: scope.isPublic, job: nil) else {
            throw HostLinkError.rejected
        }
        let job = CompilerJobSession(client: session)
        return .init(coordinator: HostPane.macName, batchCount: batch) { key in
            let result = await job.handle(CacheMessage(.read(key)))
            guard await job.available else { throw HostLinkError.timedOut }
            return result
        }
    }
}
