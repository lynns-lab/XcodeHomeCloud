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
}

struct CompilerManifest: Codable, Sendable {
    let job: CompilerJobID
    let keys: Set<CacheKey>
}

enum CompilerRequest: Codable, Sendable {
    case open(repository: Int, isPublic: Bool, job: CompilerJobID?)
    case read(CompilerScope, CacheKey)
    case offer(CompilerScope, [CompilerManifest])
    case upload(CacheKey, Data)
}

enum CompilerReply: Codable, Sendable {
    case available(CompilerScope, writable: Bool)
    case data(Data?)
    case missing(Set<CacheKey>)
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

    nonisolated var writable: Bool { submit != nil }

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

    nonisolated func serve(repository: Int, storage: HostInstallation.Storage?) async -> CompilerService? {
        guard let directory = storage?.compilationCacheDirectory.appending(component: String(repository)) else { return nil }
        do {
            return try await CompilerService.start(root: directory) { [self] in await handle($0) }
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
    nonisolated static let batchLimit = 256 * 1024 * 1024
    private weak var settings: HostSettingsModel?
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

    init(settings: HostSettingsModel) { self.settings = settings }
    func attach(_ storage: HostInstallation.Storage) { store = CompilerStore(storage: storage) }

    private func accepts(_ scope: CompilerScope) -> Bool {
        guard let settings, settings.management.manager == nil else { return false }
        return settings.github.compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope
    }

    func open(repository: Int, isPublic: Bool, job: CompilerJobID?) async -> CompilerSession? {
        guard let settings, store != nil else { return nil }
        let manager = settings.management.manager
        do {
            let grant = try await request(.open(repository: repository, isPublic: isPublic, job: job), manager: manager)
            guard case .available(let scope, let writable) = grant,
                  scope.repository == repository, scope.isPublic == isPublic else { return nil }
            let submit: (@Sendable ([CacheKey: Data]) async -> Void)?
            if writable, let job {
                submit = { [weak self] values in await self?.enqueue(scope, manager: manager, job: job, values: values) }
            } else { submit = nil }
            return CompilerSession(read: { [weak self] key in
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
        guard let settings, settings.management.manager == manager else { throw HostLinkError.rejected }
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
    func respond(to request: CompilerRequest, paired: () -> Bool, reply: @Sendable (HostLinkReply) async throws -> Void,
                 next: @escaping @Sendable () async throws -> HostLinkRequest) async throws {
        guard case .offer(let scope, let manifests) = request else {
            let result = try await local(request)
            guard paired() else { throw HostLinkError.rejected }
            try await reply(.compilerCache(result))
            return
        }
        try await receive(scope, manifests: manifests, paired: paired) { missing in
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
                         collect: (Set<CacheKey>) async throws -> [CacheKey: Data]) async throws {
        guard let settings, let store, accepts(scope), paired(), manifests.count <= 64,
              manifests.reduce(0, { $0 + $1.keys.count }) <= Self.entryLimit else { throw HostLinkError.rejected }
        var approved = Set<CacheKey>()
        for manifest in manifests {
            if try await settings.github.compilerAccess(manifest.job, in: scope, completed: true) == .contribute {
                approved.formUnion(manifest.keys)
            }
        }
        guard accepts(scope) else { throw HostLinkError.rejected }
        let missing = try await store.missing(approved, in: scope)
        let entries = try await collect(missing)
        guard paired(), accepts(scope), missing == Set(entries.keys) else { throw HostLinkError.rejected }
        try await store.commit(entries, expecting: approved, in: scope)
    }

    private func enqueue(_ scope: CompilerScope, manager: HostPairing?, job: CompilerJobID, values: [CacheKey: Data]) {
        guard let settings, settings.management.manager == manager else { return }
        let size = values.reduce(0) { $0 + $1.key.digest.count + $1.value.count }
        if queuedBytes + size > Self.batchLimit || queue.contains(where: {
            $0.manifests.count >= 64 || $0.manifests.reduce(0) { $0 + $1.keys.count } + values.count > Self.entryLimit
        }) {
            flush()
            if queuedBytes + size > Self.batchLimit {
                Self.log.notice("Compiler cache upload queue is full. Skipped one job.")
                return
            }
        }
        if !queue.contains(where: { $0.scope == scope && $0.manager == manager }) {
            queue.append(.init(manager: manager, scope: scope))
        }
        guard let index = queue.firstIndex(where: { $0.scope == scope && $0.manager == manager }) else { return }
        // Never accept a different job's payload solely because its action key is the same.
        let keys = values.keys.filter { key in
            guard let existing = queue[index].values[key] else { return true }
            return existing == values[key]
        }
        queue[index].manifests.append(.init(job: job, keys: Set(keys)))
        for (key, value) in values where queue[index].values[key] == nil {
            queue[index].values[key] = value
            queuedBytes += key.digest.count + value.count
        }
        if queuedBytes >= Self.batchLimit { flush() }
        else if timer == nil {
            timer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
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
        guard let settings, settings.management.manager == batch.manager else { throw HostLinkError.rejected }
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
