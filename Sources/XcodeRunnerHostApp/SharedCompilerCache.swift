import CompilerCacheKit
import Foundation
import Network
import OSLog
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

struct CompilerJobID: Codable, Hashable, Sendable {
    let run: Int64
    let runner: Int
    let name: String

    func belongs(to pairing: UUID, scope: CompilerScope, runners: [RunnerSettingsRow]) -> Bool {
        if scope.isPublic {
            return PublicRunnerStatus.supportedVMCounts.contains {
                name == PublicRunnerStatus.listenerName(pairing: pairing, slot: $0)
            }
        }
        return runners.contains { $0.jobName == name && $0.jobRepositoryID == scope.repository }
    }
}

struct CompilerManifest: Codable, Sendable {
    let job: CompilerJobID
    let keys: Set<CacheKey>

    static func fits(_ manifests: [CompilerManifest], adding entries: Int? = nil) -> Bool {
        manifests.count + (entries == nil ? 0 : 1) <= 64
            && manifests.reduce(entries ?? 0) { $0 + $1.keys.count } <= SharedCompilerCache.entryLimit
    }
}

enum CompilerRequest: Codable, Sendable {
    case open(repository: Int, isPublic: Bool?, job: CompilerJobID?)
    case read(CompilerScope, CacheKey)
    case offer(CompilerScope, [CompilerManifest])
    case upload(CacheKey, Data)
}

enum CompilerReply: Codable, Sendable {
    case available(CompilerScope, writable: Bool)
    case data(Data?)
    case missing(Set<CacheKey>)
}

/// Keep one authenticated connection for a job's misses. The stream serializes concurrent Xcode lookups.
private final class CompilerReader: Sendable {
    private struct Lookup: Sendable {
        let key: CacheKey
        let reply: AsyncStream<Data?>.Continuation
    }
    private let requests: AsyncStream<Lookup>.Continuation
    private let connection: Task<Void, Never>

    init(manager: HostPairing, scope: CompilerScope) {
        let (stream, requests) = AsyncStream<Lookup>.makeStream()
        self.requests = requests
        connection = Task {
            let endpoint = NWEndpoint.service(name: PackageFetch.serviceName(manager.id), type: HostLink.managementService,
                                              domain: "local.", interface: nil)
            do {
                try await HostLink.exchange(with: endpoint, key: manager.managerKey, identity: manager.id.uuidString) { exchange in
                    for await lookup in stream {
                        defer { lookup.reply.finish() }
                        try await exchange.send(.compilerCache(.read(scope, lookup.key)))
                        guard case .compilerCache(.data(let value)) = try await exchange.receive() else {
                            throw HostLinkError.unexpectedReply
                        }
                        lookup.reply.yield(value)
                    }
                }
            } catch {
                requests.finish()
                for await lookup in stream { lookup.reply.finish() }
            }
        }
    }

    func read(_ key: CacheKey) async throws -> Data? {
        let (response, reply) = AsyncStream<Data?>.makeStream()
        guard case .enqueued = requests.yield(Lookup(key: key, reply: reply)) else { throw HostLinkError.rejected }
        do {
            return try await HostLink.within(.seconds(4)) {
                for await value in response { return value }
                throw HostLinkError.unexpectedReply
            }
        } catch {
            close()
            throw error
        }
    }

    private func close() {
        requests.finish()
        connection.cancel()
    }

    deinit { close() }
}

/// A session belongs to one listener job. Guest messages have no authority to select a scope or grant write access.
actor CompilerSession {
    private let read: @Sendable (CacheKey) async throws -> Data?
    private let submit: (@Sendable ([CacheKey: Data]) async -> Void)?
    private var pending: [CacheKey: Data] = [:]
    private var size = 0
    private var failed = false
    private var skippedUpload = false
    private var ended = false

    init(read: @escaping @Sendable (CacheKey) async throws -> Data?,
         submit: (@Sendable ([CacheKey: Data]) async -> Void)?) {
        self.read = read
        self.submit = submit
    }

    var available: Bool { !ended && !failed }
    var acceptsWrites: Bool { available && !skippedUpload && submit != nil }

    func handle(_ operation: CacheOperation) async -> Data? {
        guard !ended, !failed else { return nil }
        switch operation {
        case .read(let key):
            guard key.digest.count == 32 else { return nil }
            do { return try await read(key) }
            catch {
                failed = true
                pending.removeAll()
                SharedCompilerCache.log.notice("Compiler cache disconnected. Using the local cache for this job.")
                return nil
            }
        case .discard:
            skippedUpload = true
            pending.removeAll()
            return nil
        case .stage(let key, let data):
            guard !skippedUpload, submit != nil, pending[key] == nil else { return nil }
            size += data.count + key.digest.count
            guard size <= SharedCompilerCache.batchLimit, pending.count < SharedCompilerCache.entryLimit, key.accepts(data) else {
                skippedUpload = true
                pending.removeAll()
                SharedCompilerCache.log.notice("Discarded an oversized or invalid compiler cache submission.")
                return nil
            }
            pending[key] = data
            return nil
        }
    }

    func finish() async {
        guard !ended else { return }
        ended = true
        defer { pending.removeAll() }
        if !failed, !pending.isEmpty { await submit?(pending) }
    }
}

/// The first lookup binds the job to one authenticated scope until the listener exits.
actor CompilerJobSession {
    private let open: (@Sendable (Int64) async -> CompilerSession?)?
    private var opening: Task<CompilerSession?, Never>?
    private var disconnected = false
    private var canUpload = true
    private var ended = false

    init(open: @escaping @Sendable (Int64) async -> CompilerSession?) { self.open = open }

    init(dashboard: CompilerSession) {
        open = nil
        opening = Task { dashboard }
    }

    func handle(_ message: CacheMessage) async -> Data? {
        guard !ended, !disconnected else { return nil }
        if let open, opening == nil {
            guard let run = message.runID, run > 0 else { return nil }
            opening = Task { await open(run) }
        }
        // A slow volume or an API lookup can outlive cancellation. Never make the VM wait for it.
        let (responses, continuation) = AsyncStream<(Data?, Bool, Bool)>.makeStream()
        let task = Task { [opening] in
            let session = await opening?.value
            guard !Task.isCancelled else { return }
            let result = await session?.handle(message.operation)
            continuation.yield((result, await session?.available == true, await session?.acceptsWrites == true))
            continuation.finish()
        }
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(5)) } catch { return }
            continuation.finish()
        }
        defer {
            timeout.cancel()
            task.cancel()
        }
        for await (value, active, writable) in responses {
            if !active { disconnected = true }
            canUpload = canUpload && writable
            return disconnected || ended ? nil : value
        }
        disconnected = true
        opening?.cancel()
        SharedCompilerCache.log.notice("Compiler cache timed out. Continuing locally.")
        return nil
    }

    // This check also runs on concurrent saves. Only the bounded exchange above waits for GitHub.
    var available: Bool { !disconnected && !ended }
    var acceptsWrites: Bool { open != nil && available && canUpload }

    func finish() async {
        ended = true
        if !disconnected { await opening?.value?.finish() }
    }

    nonisolated func serve(repository: Int, storage: HostInstallation.Storage?) async -> CompilerService? {
        guard let directory = storage?.compilationCacheDirectory.appending(component: String(repository)) else { return nil }
        do {
            return try await CompilerService.start(root: directory, github: open != nil, acceptsWrites: { [self] in
                await acceptsWrites
            }) { [self] in await handle($0) }
        } catch {
            SharedCompilerCache.log.notice("Compiler cache socket unavailable. Continuing with the local cache.")
            return nil
        }
    }
}

@MainActor
final class SharedCompilerCache {
    nonisolated static let log = Logger(subsystem: "lynnpd.xcodehomerunner", category: "Shared compiler cache")
    nonisolated static let entryLimit = 100_000
    nonisolated static let batchInterval: TimeInterval = 600
    nonisolated static let batchLimit = 256 * 1024 * 1024
    private weak var settings: HostSettingsModel?
    private let dedicatedManager: HostPairing?
    private var currentManager: HostPairing? { dedicatedManager ?? settings?.management.manager }
    private var store: CompilerStore?
    private var queue: [Batch] = []
    private var queuedBytes = 0
    private var timer: Task<Void, Never>?
    private var sending = false

    private struct Batch {
        let manager: HostPairing?
        let scope: CompilerScope
        var values: [CacheKey: Data] = [:]
        var manifests: [CompilerManifest] = []
    }

    init(settings: HostSettingsModel) {
        self.settings = settings
        dedicatedManager = nil
    }

    init(manager: HostPairing) { dedicatedManager = manager }
    func attach(_ storage: HostInstallation.Storage) { store = CompilerStore(storage: storage) }

    func cleanIfNeeded() async {
        guard let settings, settings.management.manager == nil, let store else { return }
        do { try await store.cleanIfNeeded() }
        catch is CancellationError { }
        catch { Self.log.notice("Could not check free space for the shared compiler cache.") }
    }

    private func accepts(_ scope: CompilerScope) -> Bool {
        guard let settings, settings.management.manager == nil else { return false }
        return settings.github.compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope
    }

    func open(repository: Int, isPublic: Bool?, job: CompilerJobID?) async -> CompilerSession? {
        let manager = currentManager
        guard manager != nil || store != nil else { return nil }
        do {
            let grant = try await request(.open(repository: repository, isPublic: isPublic, job: job), manager: manager)
            guard case .available(let scope, let writable) = grant,
                  scope.repository == repository, isPublic == nil || scope.isPublic == isPublic else { return nil }
            let submit: (@Sendable ([CacheKey: Data]) async -> Void)?
            if writable, let job {
                submit = { [weak self] values in await self?.enqueue(scope, manager: manager, job: job, values: values) }
            } else { submit = nil }
            let reader = manager.map { CompilerReader(manager: $0, scope: scope) }
            return CompilerSession(read: { [weak self] key in
                if let reader {
                    guard await self?.currentManager == manager else { throw HostLinkError.rejected }
                    return try await reader.read(key)
                }
                guard let self, case .data(let result) = try await self.request(.read(scope, key), manager: manager) else {
                    throw HostLinkError.unexpectedReply
                }
                return result
            }, submit: submit)
        } catch {
            Self.log.notice("Shared cache unavailable for repository \(repository). Continuing locally.")
            return nil
        }
    }

    private func request(_ message: CompilerRequest, manager: HostPairing?) async throws -> CompilerReply {
        guard currentManager == manager else { throw HostLinkError.rejected }
        if let manager {
            let reply = try await manager.sendToManager(.compilerCache(message), timeout: .seconds(3))
            guard case .compilerCache(let result) = reply else { throw HostLinkError.unexpectedReply }
            return result
        }
        return try await local(message)
    }

    private func local(_ request: CompilerRequest) async throws -> CompilerReply {
        guard let settings, let store else { throw HostLinkError.rejected }
        switch request {
        case .open(let id, let isPublic, let job):
            guard let scope = settings.github.compilerScope(repository: id, isPublic: isPublic) else { throw HostLinkError.rejected }
            var writable = false
            if let job {
                let access = try await settings.github.compilerAccess(job, in: scope, completed: false)
                guard access != .denied else { throw HostLinkError.rejected }
                writable = access == .contribute
            }
            return .available(scope, writable: writable)
        case .read(let scope, let key):
            guard accepts(scope), key.digest.count == 32 else { throw HostLinkError.rejected }
            let data = try await store.read(key, in: scope)
            guard accepts(scope) else { throw HostLinkError.rejected }
            return .data(data)
        case .offer, .upload: throw HostLinkError.unexpectedReply
        }
    }

    /// Called only by the reverse service authenticated with a managed runner's pairing key.
    func respond(to request: CompilerRequest, paired: () -> Bool, ownsRunner: (CompilerJobID, CompilerScope) -> Bool,
                 reply: @Sendable (HostLinkReply) async throws -> Void,
                 next: @escaping @Sendable () async throws -> HostLinkRequest) async throws {
        guard case .offer(let scope, let manifests) = request else {
            let result = try await local(request)
            guard paired() else { throw HostLinkError.rejected }
            try await reply(.compilerCache(result))
            return
        }
        try await receive(scope, manifests: manifests, paired: paired, ownsRunner: { ownsRunner($0, scope) }) { missing in
            try await reply(.compilerCache(.missing(missing)))
            var received: [CacheKey: Data] = [:]
            var bytes = 0
            for _ in missing {
                guard case .compilerCache(.upload(let key, let data)) = try await HostLink.within(.seconds(30), next),
                      missing.contains(key), received[key] == nil else { throw HostLinkError.unexpectedReply }
                bytes += data.count + key.digest.count
                guard bytes <= Self.batchLimit, key.accepts(data) else { throw HostLinkError.rejected }
                received[key] = data
            }
            return received
        }
        try await reply(.completed)
    }

    private func receive(_ scope: CompilerScope, manifests: [CompilerManifest], paired: () -> Bool = { true },
                         ownsRunner: (CompilerJobID) -> Bool = { _ in true },
                         collect: (Set<CacheKey>) async throws -> [CacheKey: Data]) async throws {
        guard let settings, let store, accepts(scope), CompilerManifest.fits(manifests), paired() else { throw HostLinkError.rejected }
        var verified: [CompilerManifest] = []
        for manifest in manifests where ownsRunner(manifest.job) {
            do {
                if try await settings.github.compilerAccess(manifest.job, in: scope, completed: true) == .contribute {
                    verified.append(manifest)
                }
            } catch {
                try Task.checkCancellation()
                if error is GitHubClient.QueueQuota.Pause { break }
                Self.log.notice("Skipping compiler results for unverified run \(manifest.job.run).")
            }
        }
        func eligible() -> Set<CacheKey> {
            verified.reduce(into: Set<CacheKey>()) { keys, manifest in
                if ownsRunner(manifest.job) { keys.formUnion(manifest.keys) }
            }
        }
        guard paired(), accepts(scope) else { throw HostLinkError.rejected }
        let missing = try await store.missing(eligible(), in: scope)
        let entries = try await collect(missing)
        guard paired(), accepts(scope), missing == Set(entries.keys) else { throw HostLinkError.rejected }
        let jobs = verified.filter { ownsRunner($0.job) }
        let rejected = try await store.commit(entries, jobs: jobs, in: scope)
        if rejected > 0 {
            Self.log.notice("Skipped \(rejected) incomplete compiler cache contributions.")
        }
    }

    private func enqueue(_ scope: CompilerScope, manager: HostPairing?, job: CompilerJobID, values: [CacheKey: Data]) {
        guard currentManager == manager else { return }
        // Different payloads for one action need separate offers until both jobs are verified.
        func destination() -> (index: Int, added: Int) {
            for (index, batch) in queue.enumerated() where batch.manager == manager && batch.scope == scope {
                guard CompilerManifest.fits(batch.manifests, adding: values.count) else { continue }
                var added = 0
                let compatible = values.allSatisfy { key, value in
                    if let existing = batch.values[key] { return existing == value }
                    added += key.digest.count + value.count
                    return true
                }
                if compatible { return (index, added) }
            }
            return (queue.count, values.reduce(0) { $0 + $1.key.digest.count + $1.value.count })
        }
        var target = destination()
        if queuedBytes + target.added > Self.batchLimit {
            flush()
            target = destination()
            guard queuedBytes + target.added <= Self.batchLimit else {
                Self.log.notice("Compiler cache upload queue is full. Skipped one job.")
                return
            }
        }
        if target.index == queue.count { queue.append(.init(manager: manager, scope: scope)) }
        queue[target.index].manifests.append(.init(job: job, keys: Set(values.keys)))
        queue[target.index].values.merge(values) { existing, _ in existing }
        queuedBytes += target.added
        if queuedBytes >= Self.batchLimit { flush() }
        else if timer == nil {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(Self.batchInterval)) } catch { return }
                self?.timer = nil
                self?.flush()
            }
        }
    }

    private func flush() {
        guard !sending else { return }
        timer?.cancel()
        timer = nil
        guard !queue.isEmpty else { return }
        sending = true
        let batches = queue
        queue.removeAll()
        queuedBytes = 0
        Task {
            for batch in batches {
                do { try await send(batch) }
                catch { Self.log.notice("Compiler cache upload failed for repository \(batch.scope.repository).") }
            }
            sending = false
            if timer == nil || timer?.isCancelled == true || queuedBytes >= Self.batchLimit { flush() }
        }
    }

    private func send(_ batch: Batch) async throws {
        guard currentManager == batch.manager else { throw HostLinkError.rejected }
        if let manager = batch.manager {
            let endpoint = NWEndpoint.service(name: PackageFetch.serviceName(manager.id), type: HostLink.managementService,
                                              domain: "local.", interface: nil)
            try await HostLink.within(.seconds(120)) {
                try await HostLink.exchange(with: endpoint, key: manager.managerKey, identity: manager.id.uuidString) { exchange in
                    try await exchange.send(.compilerCache(.offer(batch.scope, batch.manifests)))
                    guard case .compilerCache(.missing(let keys)) = try await exchange.receive() else {
                        throw HostLinkError.unexpectedReply
                    }
                    for key in keys {
                        guard let data = batch.values[key] else { throw HostLinkError.unexpectedReply }
                        try await exchange.send(.compilerCache(.upload(key, data)))
                    }
                    guard case .completed = try await exchange.receive() else { throw HostLinkError.unexpectedReply }
                }
            }
        } else {
            try await receive(batch.scope, manifests: batch.manifests) { keys in
                batch.values.filter { keys.contains($0.key) }
            }
        }
    }
}
