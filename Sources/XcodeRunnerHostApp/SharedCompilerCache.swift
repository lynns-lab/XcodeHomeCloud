import CompilerCacheKit
import Compression
import Darwin
import Foundation
import Network
import OSLog
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

struct CompilerJobID: Codable, Hashable, Sendable {
    let run: Int64
    let runner: Int
    let name: String

    func isVM(on pairing: UUID) -> Bool {
        PublicRunnerStatus.supportedVMCounts.contains {
            name == PublicRunnerStatus.listenerName(pairing: pairing, slot: $0)
        }
    }

    func belongs(to pairing: UUID, scope: CompilerScope, runners: [RunnerSettingsRow]) -> Bool {
        if isVM(on: pairing) { return true }
        guard !scope.isPublic else { return false }
        return runners.contains { $0.jobName == name && $0.jobRepositoryID == scope.repository }
    }
}

struct CompilerManifest: Codable, Sendable {
    let job: CompilerJobID
    let keys: Set<CacheKey>
    // Only direct outputs with a single consumer can be omitted with that action.
    // Other objects can be needed through another output or a later batch.
    var soleConsumers: [CacheKey: CacheKey]?

    func requested(from missing: Set<CacheKey>) -> Set<CacheKey> {
        keys.filter { key in
            guard missing.contains(key) else { return false }
            guard let action = soleConsumers?[key] else { return true }
            return missing.contains(action)
        }
    }

    static func fits(_ manifests: [CompilerManifest], adding entries: Int? = nil) -> Bool {
        manifests.count + (entries == nil ? 0 : 1) <= 64
            && manifests.reduce(entries ?? 0) { $0 + $1.keys.count } <= CacheKey.maxEntries
    }
}

/// Compression lives on the paired Mac connection. Local reads return the
/// original compiler bytes and all identities and budgets refer to those bytes.
struct CompilerPayload: Codable, Sendable {
    let bytes: Data

    init(_ bytes: Data) {
        self.bytes = bytes
    }

    // Equal-length keys keep the property list overhead the same. A compressed
    // value also carries the original length as a big-endian UInt32.
    private enum CodingKeys: CodingKey { case bytes, lzfse }
    private static let headerSize = MemoryLayout<UInt32>.size

    func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        guard bytes.count <= CacheKey.maxBytes else { throw HostLinkError.messageTooLarge(limit: CacheKey.maxBytes) }
        if bytes.count > Self.headerSize,
           let compressed = Self.transform(bytes, capacity: bytes.count - Self.headerSize, using: compression_encode_buffer),
           compressed.count + Self.headerSize < bytes.count {
            let header = withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) }
            try container.encode(header + compressed, forKey: .lzfse)
        } else {
            try container.encode(bytes, forKey: .bytes)
        }
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let key: CodingKeys = container.contains(.lzfse) ? .lzfse : .bytes
        let payload = try container.decode(Data.self, forKey: key)
        guard payload.count <= CacheKey.maxBytes else { throw HostLinkError.messageTooLarge(limit: CacheKey.maxBytes) }
        guard key == .lzfse else {
            bytes = payload
            return
        }
        guard payload.count > Self.headerSize else { throw HostLinkError.unexpectedReply }
        let size = payload.prefix(Self.headerSize).reduce(0) { $0 << 8 | Int($1) }
        guard size > 0, size <= CacheKey.maxBytes else { throw HostLinkError.unexpectedReply }
        // The decoder reports the buffer size for truncated output. Leave one
        // extra byte so a longer expansion cannot look like an exact match.
        guard let decoded = Self.transform(payload.dropFirst(Self.headerSize), capacity: size + 1,
                                           using: compression_decode_buffer),
              decoded.count == size else { throw HostLinkError.unexpectedReply }
        bytes = decoded
    }

    private static func transform(
        _ data: Data, capacity: Int,
        using operation: (UnsafeMutablePointer<UInt8>, Int, UnsafePointer<UInt8>, Int,
                          UnsafeMutableRawPointer?, compression_algorithm) -> Int
    ) -> Data? {
        var result = Data(count: capacity)
        let written = result.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                guard let output = destination.bindMemory(to: UInt8.self).baseAddress,
                      let input = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return operation(output, destination.count, input, source.count, nil, COMPRESSION_LZFSE)
            }
        }
        guard written > 0 else { return nil }
        result.count = written
        return result
    }
}

enum CompilerRequest: Codable, Sendable {
    case openClient(String)
    case open(repository: Int, isPublic: Bool?, job: CompilerJobID?)
    case read(CompilerScope, CacheKey, hasObject: Bool? = nil)
    case offer(CompilerScope, [CompilerManifest])
    case upload(CacheKey, CompilerPayload)

    // VM uploads can arrive after the assignment ends. The coordinator verifies
    // each runner ID, name and job conclusion with GitHub before requesting data.
    func isVMOffer(from pairing: UUID) -> Bool {
        guard case .offer(_, let manifests) = self, !manifests.isEmpty else { return false }
        return manifests.allSatisfy { $0.job.isVM(on: pairing) }
    }
}

enum CompilerReply: Codable, Sendable {
    case client(CompilerScope, swiftBatchCount: Int?)
    case available(CompilerScope, writable: Bool)
    case review(CompilerScope)
    case data(CompilerPayload?)
    case objectPresent
    case missing(Set<CacheKey>)
}

/// Pipeline a job's concurrent Xcode lookups over one authenticated connection at a time.
actor CompilerReader {
    private enum Result: Sendable {
        case data(Data?)
        case objectPresent
    }
    private typealias Response = AsyncStream<Result>.Continuation

    private struct Lookup: Sendable {
        let key: CacheKey
        let hasObject: Bool
        let reply: Response
        let deadline: ContinuousClock.Instant
    }

    private struct Connection: Sendable {
        let requests: AsyncStream<Lookup>.Continuation
        let task: Task<Void, Never>
    }

    private final class Window: Sendable {
        let state = Mutex((active: 0, limit: 2, responded: false))
    }

    typealias Exchange = @Sendable (@escaping @Sendable (HostLink.Exchange) async throws -> Void) async throws -> Void
    private let exchange: Exchange
    private let scope: CompilerScope
    private var current: Connection?
    private var waiting: [UUID: Response] = [:]
    private var failure: (any Error)?

    init(coordinator: HostPairing, at endpoint: NWEndpoint, scope: CompilerScope) {
        self.init(scope: scope) { serve in
            try await HostLink.exchange(with: endpoint, key: coordinator.coordinatorKey, identity: coordinator.id.uuidString, serve)
        }
    }

    init(scope: CompilerScope, exchange: @escaping Exchange) {
        self.scope = scope
        self.exchange = exchange
    }

    private func requests() -> AsyncStream<Lookup>.Continuation {
        if let current { return current.requests }
        // Xcode can ask for every output of a Swift batch together. Dropping
        // an output leaves a stale action in Xcode.
        let (stream, requests) = AsyncStream<Lookup>.makeStream(bufferingPolicy: .bufferingOldest(CacheKey.maxEntries))
        let reject: @Sendable (HostLinkError) async -> Void = { [weak self] error in
            await self?.disconnected(error)
        }
        let task = Task { [weak self, exchange, scope] in
            let window = Window()
            do {
                try await exchange { link in
                    try await Self.transfer(stream, in: scope, over: link, window: window, reject: reject)
                }
            } catch {
                // Only reconnect after a real reply. An unreachable coordinator
                // must not cause a fresh connection attempt for each key.
                let recover = (error as? HostLinkError)?.isConnectionFailure == true && window.state.withLock { $0.responded }
                await self?.disconnected(recover ? nil : error)
            }
        }
        current = Connection(requests: requests, task: task)
        return requests
    }

    private func disconnected(_ error: (any Error)?) {
        guard failure == nil else { return }
        failure = error
        current?.requests.finish()
        current = nil
        for reply in waiting.values { reply.finish() }
        waiting.removeAll()
    }

    private static func transfer(
        _ stream: AsyncStream<Lookup>, in scope: CompilerScope, over exchange: HostLink.Exchange,
        window: Window, reject: @escaping @Sendable (HostLinkError) async -> Void
    ) async throws {
        // The coordinator replies in request order. Grow the window only while
        // a full window of reads fits in the caller's budget at the observed latency.
        let maximum = 16
        let (inFlight, pending) = AsyncStream<(Lookup, ContinuousClock.Instant)>.makeStream()
        let (changes, changed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                defer { pending.finish() }
                var capacity = changes.makeAsyncIterator()
                for await lookup in stream {
                    while !window.state.withLock({ state in
                        guard state.active < state.limit else { return false }
                        state.active += 1
                        return true
                    }) {
                        guard await capacity.next() != nil else { return }
                    }
                    let now = HostLink.clock.now
                    guard now < lookup.deadline else {
                        window.state.withLock { $0.active -= 1 }
                        lookup.reply.yield(.data(nil))
                        continue
                    }
                    pending.yield((lookup, now))
                    try await exchange.send(.compilerCache(.read(scope, lookup.key, hasObject: lookup.hasObject ? true : nil)))
                }
            }
            group.addTask {
                defer { changed.finish() }
                for await (lookup, sent) in inFlight {
                    // Even an expired caller owns the next reply. Drain it before
                    // delivering a later one to another caller.
                    let reply = try await HostLink.within(HostLink.requestTimeout, exchange.receive)
                    let result: Result
                    switch reply {
                    case .compilerCache(.data(let value)): result = .data(value?.bytes)
                    case .compilerCache(.objectPresent) where lookup.hasObject: result = .objectPresent
                    default:
                        // Refusal is final even if a concurrent send is still unwinding.
                        let error: HostLinkError = if case .refused(let reason) = reply { .refused(reason) } else { .unexpectedReply }
                        await reject(error)
                        throw error
                    }
                    // Only the wake-up can coalesce. Apply the latest latency before
                    // the caller can submit its next burst of reads.
                    let latency = sent.duration(to: HostLink.clock.now)
                    window.state.withLock { state in
                        state.responded = true
                        if latency * maximum >= CompilerStore.coordinatorTimeout {
                            state.limit = 1
                        } else if state.active == state.limit {
                            state.limit = min(state.limit + 1, maximum)
                        }
                        state.active -= 1
                    }
                    changed.yield(())
                    lookup.reply.yield(result)
                }
            }
            while try await group.next() != nil {}
        }
    }

    func read(_ key: CacheKey, localObject: Data? = nil) async throws -> Data? {
        let now = HostLink.clock.now
        let lastReply = (CompilerStore.lookupStartedAt ?? now) + CompilerStore.lookupTimeout - CompilerStore.diskTimeout
        let deadline = min(now + CompilerStore.coordinatorTimeout, lastReply)
        let id = UUID()
        defer { waiting[id] = nil }
        while true {
            try Task.checkCancellation()
            if let failure { throw failure }
            guard HostLink.clock.now < deadline else { return nil }
            let (response, reply) = AsyncStream<Result>.makeStream()
            waiting[id] = reply
            // Expired requests can remain in flight. Only the caller holds the bytes.
            let hasObject = key.kind == .object && localObject != nil
            let lookup = Lookup(key: key, hasObject: hasObject, reply: reply, deadline: deadline)
            if case .dropped = requests().yield(lookup) { return nil }
            do {
                let result = try await HostLink.before(deadline) {
                    var iterator = response.makeAsyncIterator()
                    return await iterator.next()
                }
                if let result {
                    switch result {
                    case .data(let value): return value
                    case .objectPresent: return localObject
                    }
                }
                // A closed stream wakes all remaining callers. The next iteration
                // sees the refusal or opens one new stream with the same deadline.
            } catch HostLinkError.timedOut {
                if let failure { throw failure }
                return nil
            }
        }
    }

    deinit {
        current?.requests.finish()
        current?.task.cancel()
    }
}

/// Reservations stay alive through staging, queuing and transfer. Equal payloads share one reservation.
final class CompilerBuffer: Sendable {
    fileprivate struct Record: Hashable, Sendable {
        let key: CacheKey
        let data: Data
        var size: Int { key.digest.count + data.count }
    }

    final class Entry: Sendable {
        private let buffer: CompilerBuffer
        private let record: Record
        var data: Data { record.data }
        var size: Int { record.size }
        let reused: Bool

        fileprivate init(_ record: Record, in buffer: CompilerBuffer, reused: Bool) {
            self.reused = reused
            self.record = record
            self.buffer = buffer
        }
        deinit { buffer.release(record) }
    }

    private struct State {
        var used = 0
        var counts: [Record: Int] = [:]
    }

    private let state = Mutex(State())
    fileprivate let capacity: Int
    fileprivate let batchLimit: Int
    private let memoryLimit: Int
    private let mapTemporary: @Sendable (Data) throws -> Data
    private let temporaryWriteRetry = Mutex<ContinuousClock.Instant?>(nil)

    // A cold app build can stage over 1 GiB before its test targets compile.
    // Concurrent jobs share the budget, with larger results backed by temporary files.
    init(capacity: Int = 8 * SharedCompilerCache.batchLimit, batchLimit: Int = SharedCompilerCache.batchLimit,
         memoryLimit: Int = 128 * 1024 * 1024, mapTemporary: @escaping @Sendable (Data) throws -> Data = CompilerBuffer.mappedData) {
        self.capacity = capacity
        self.batchLimit = batchLimit
        self.memoryLimit = memoryLimit
        self.mapTemporary = mapTemporary
    }

    func canReserve(_ key: CacheKey, _ data: Data) -> Bool {
        let record = Record(key: key, data: data)
        return state.withLock { $0.used + record.size <= capacity || $0.counts[record] != nil }
    }

    func reserve(_ key: CacheKey, _ data: Data, now: ContinuousClock.Instant = .now) -> Entry? {
        let record = Record(key: key, data: data)
        // Never hold the shared lock over file I/O. Another job may have reserved
        // this result, or used the remaining budget, before the mapping is ready.
        enum Reservation {
            case finished(Entry?)
            case needsFile
        }
        func insert(_ record: Record, mapped: Bool) -> Reservation {
            state.withLock { state in
                if let index = state.counts.index(forKey: record) {
                    let stored = state.counts[index].key
                    state.counts[stored, default: 0] += 1
                    return .finished(Entry(stored, in: self, reused: true))
                }
                guard state.used + record.size <= capacity else { return .finished(nil) }
                if !mapped && state.used + record.size > memoryLimit { return .needsFile }
                state.used += record.size
                state.counts[record] = 1
                return .finished(Entry(record, in: self, reused: false))
            }
        }
        if case .finished(let result) = insert(record, mapped: false) { return result }
        // Serialize the space check, write and publication. A job queued behind
        // another writer can reuse its entry even when new files cannot be created.
        return temporaryWriteRetry.withLock { retry in
            if case .finished(let result) = insert(record, mapped: false) { return result }
            if let retry, now < retry { return nil }
            let reservation: Reservation
            do {
                let mapped = try mapTemporary(data)
                retry = nil
                reservation = insert(Record(key: key, data: mapped), mapped: true)
            } catch {
                retry = now + .seconds(1)
                // A job may have freed enough memory to keep this result in RAM.
                reservation = insert(record, mapped: false)
            }
            if case .finished(let result) = reservation { return result }
            return nil
        }
    }

    // tmpfile unlinks the file immediately. Closing the descriptor leaves just
    // the mapping, which is released along with the last copy of the result.
    private static func mappedData(_ data: Data) throws -> Data {
        guard let file = tmpfile() else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { fclose(file) }
        let fd = fileno(file)
        var volume = statfs()
        guard fstatfs(fd, &volume) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard volume.f_bavail * UInt64(volume.f_bsize) >= UInt64(RunnerStorageSample.lowSpaceBytes) + UInt64(data.count) else {
            throw POSIXError(.ENOSPC)
        }
        try FileHandle(fileDescriptor: fd, closeOnDealloc: false).write(contentsOf: data)
        guard let start = mmap(nil, data.count, PROT_READ, MAP_PRIVATE, fd, 0), start != MAP_FAILED else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        return Data(bytesNoCopy: start, count: data.count, deallocator: .unmap)
    }

    private func release(_ record: Record) {
        state.withLock { state in
            if let count = state.counts[record], count > 1 { state.counts[record] = count - 1 }
            else {
                state.counts[record] = nil
                state.used -= record.size
            }
        }
    }
}

/// A session belongs to one listener job. Guest messages have no authority to select a scope or grant write access.
actor CompilerSession {
    struct Offer: Sendable {
        var entries: [CacheKey: CompilerBuffer.Entry] = [:]
        var soleConsumers: [CacheKey: CacheKey] = [:]
    }

    private let usesReplica: Bool
    private let read: @Sendable (CacheKey) async throws -> Data?
    private let submit: (@Sendable (Offer) async -> Void)?
    private var batchForKey: [CacheKey: Int] = [:]
    private var batches: [Offer] = []
    private var batchBytes = 0
    private var unreferenced: [CacheKey: (entry: CompilerBuffer.Entry, hasReferences: Bool)] = [:]
    private var resolvedObjects: Set<CacheKey> = []
    private let buffer: CompilerBuffer
    private var failed = false
    private var discarded = false
    private var committedBytes = 0
    private var underPressure = false
    private var ended = false

    init(buffer: CompilerBuffer = CompilerBuffer(), usesReplica: Bool = false,
         read: @escaping @Sendable (CacheKey) async throws -> Data?,
         submit: (@Sendable (Offer) async -> Void)?) {
        self.buffer = buffer
        self.usesReplica = usesReplica
        self.read = read
        self.submit = submit
    }

    var available: Bool { !ended && !failed }
    // This flag is cached by the guest. Temporary pressure must not revoke a job's write access.
    var acceptsWrites: Bool {
        available && !discarded && submit != nil && batchForKey.count < CacheKey.maxEntries
            && buffer.capacity - committedBytes > 32 // A digest and its payload must both fit.
    }

    func handle(_ operation: CacheOperation) async -> Data? {
        guard !ended, !failed else { return nil }
        switch operation {
        case .checkAccess:
            // A non-nil reply authorizes the temporary CAS for this job only.
            return acceptsWrites ? Data() : nil
        case .read(let key):
            guard key.digest.count == 32 else { return nil }
            do {
                let result = try await read(key)
                if result != nil, key.kind == .object, acceptsWrites, resolvedObjects.count < CacheKey.maxEntries {
                    resolvedObjects.insert(key)
                }
                return result
            } catch {
                guard !Task.isCancelled else { return nil }
                failed = true
                unreferenced.removeAll()
                batches.removeAll()
                SharedCompilerCache.log.notice("Compiler cache disconnected. Using the local cache for this job.")
                return nil
            }
        case .discard:
            discarded = true
            unreferenced.removeAll()
            batches.removeAll()
            return nil
        case .stage(let key, let data):
            guard acceptsWrites, batchForKey[key] == nil, unreferenced[key] == nil,
                  key.digest.count + data.count <= buffer.capacity - committedBytes else { return nil }
            // Reservations deduplicate against other jobs even if no free bytes remain.
            guard !underPressure || buffer.canReserve(key, data) else {
                unreferenced.removeAll()
                return nil
            }
            // Xcode gets an object ID from a save before referencing that output.
            guard key.accepts(data), let references = try? key.references(in: data),
                  references.allSatisfy({ batchForKey[$0] != nil || unreferenced[$0] != nil || resolvedObjects.contains($0) })
            else { return nil }
            guard let entry = buffer.reserve(key, data) else {
                unreferenced.removeAll()
                underPressure = true
                return nil
            }
            if !entry.reused { underPressure = false }
            if key.kind == .object {
                unreferenced[key] = (entry, !references.isEmpty)
            } else {
                // Promote each object once, when the first complete action needs it.
                var group = [key: entry]
                var bytes = entry.size
                guard bytes <= buffer.batchLimit else { return nil }
                var exclusive = Set(references)
                var shared: [CacheKey: Int] = [:]
                var needed = references
                while let object = needed.popLast() {
                    if let earlier = batchForKey[object] {
                        shared[object] = earlier
                        continue
                    }
                    if group[object] != nil { continue }
                    if let output = unreferenced[object] {
                        group[object] = output.entry
                        bytes += output.entry.size
                        if output.hasReferences {
                            guard let children = try? object.references(in: output.entry.data) else { return nil }
                            exclusive.subtract(children)
                            needed.append(contentsOf: children)
                        }
                    } else if usesReplica {
                        // A public Mac can retain an object after the coordinator evicts it.
                        // Offer only dependencies of new actions. The coordinator asks for missing bytes.
                        guard let data = try? await read(object), acceptsWrites, batchForKey[key] == nil,
                              object.accepts(data), let children = try? object.references(in: data),
                              let cached = buffer.reserve(object, data) else { return nil }
                        group[object] = cached
                        bytes += cached.size
                        exclusive.subtract(children)
                        needed.append(contentsOf: children)
                    } else if !resolvedObjects.contains(object) { return nil }
                    guard bytes <= buffer.batchLimit, batchForKey.count + group.count <= CacheKey.maxEntries else { return nil }
                }
                // Commit an action's outputs in this or an earlier offer.
                if batches.isEmpty || batchBytes + bytes > buffer.batchLimit {
                    batches.append(Offer())
                    batchBytes = 0
                }
                let index = batches.count - 1
                for (id, output) in group {
                    if let earlier = batchForKey[id] {
                        // A replica read can yield to another action in this session.
                        shared[id] = earlier
                        bytes -= output.size
                        continue
                    }
                    unreferenced[id] = nil
                    batchForKey[id] = index
                    batches[index].entries[id] = output
                    if exclusive.contains(id) { batches[index].soleConsumers[id] = key }
                }
                // Only an accepted action can need a previous batch's output.
                for (object, earlier) in shared { batches[earlier].soleConsumers[object] = nil }
                batchBytes += bytes
                committedBytes += bytes
            }
            if !acceptsWrites || batchForKey.count + unreferenced.count >= CacheKey.maxEntries {
                unreferenced.removeAll()
            }
            return nil
        }
    }

    func finish() async {
        guard !ended else { return }
        ended = true
        unreferenced.removeAll()
        batchForKey.removeAll()
        defer { batches.removeAll() }
        for batch in batches { await submit?(batch) }
    }
}

/// The first lookup binds the job to one authenticated scope until the listener exits.
actor CompilerJobSession {
    private let open: (@Sendable (Int64) async -> CompilerSession?)?
    private var opening: (task: Task<Void, Never>, started: ContinuousClock.Instant)?
    private var lastProgress: ContinuousClock.Instant?
    private var session: CompilerSession?
    private var disconnected = false
    private var canUpload = true
    private var ended = false

    init(open: @escaping @Sendable (Int64) async -> CompilerSession?) { self.open = open }

    init(client: CompilerSession) {
        open = nil
        session = client
    }

    private func opened(_ result: CompilerSession?, writable: Bool) {
        opening = nil
        guard !ended else { return }
        session = result
        lastProgress = HostLink.clock.now
        canUpload = writable
        disconnected = result == nil
    }

    func handle(_ message: CacheMessage) async -> Data? {
        guard available else { return nil }
        let started: ContinuousClock.Instant
        if let opening {
            switch message.operation {
            case .read:
                // Xcode asks for many keys at once. They share the first lookup's
                // deadline, so a slow GitHub check costs at most one wait.
                started = opening.started
                guard HostLink.clock.now < started + CompilerStore.lookupTimeout else { return nil }
            case .checkAccess:
                started = HostLink.clock.now
            case .stage, .discard:
                return nil
            }
        } else {
            started = HostLink.clock.now
            if let open, session == nil {
                guard let run = message.runID, run > 0 else { return nil }
                let task = Task { [weak self] in
                    let result = await open(run)
                    await self?.opened(result, writable: result?.acceptsWrites == true)
                }
                opening = (task, started)
            }
        }
        let deadline = started + CompilerStore.lookupTimeout
        let (responses, continuation) = AsyncStream<(Data?, Bool, Bool)>.makeStream()
        let task = Task { [opening] in
            await opening?.task.value
            guard !Task.isCancelled, !ended else {
                continuation.finish()
                return
            }
            let result = await CompilerStore.$lookupStartedAt.withValue(started) {
                await session?.handle(message.operation)
            }
            continuation.yield((result, await session?.available == true, await session?.acceptsWrites == true))
            continuation.finish()
        }
        let timeout = Task {
            do { try await HostLink.clock.sleep(until: deadline, tolerance: nil) } catch { return }
            continuation.finish()
        }
        defer {
            timeout.cancel()
            task.cancel()
        }
        for await (value, active, writable) in responses {
            if !active { disconnected = true }
            if case .read = message.operation, active { lastProgress = HostLink.clock.now }
            canUpload = canUpload && writable
            return disconnected || ended ? nil : value
        }
        guard !Task.isCancelled, opening == nil, available else { return nil }
        // Admission and replies to other reads can use the same serialized
        // backend. Only abandon a job after a full window without progress.
        if let lastProgress, lastProgress + CompilerStore.coordinatorTimeout > deadline { return nil }
        disconnected = true
        if let session {
            self.session = nil
            Task { _ = await session.handle(.discard) }
        }
        SharedCompilerCache.log.notice("Compiler cache timed out. Continuing locally.")
        return nil
    }

    // This check also runs on concurrent saves. Only the bounded exchange above waits for GitHub.
    var available: Bool { !disconnected && !ended }
    var acceptsWrites: Bool { open != nil && available && opening == nil && canUpload }

    func finish() async {
        ended = true
        opening?.task.cancel()
        if !disconnected { await session?.finish() }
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
    nonisolated static let log = CompilerStore.log
    nonisolated static let batchLimit = 256 * 1024 * 1024
    private weak var settings: HostSettingsModel?
    private let dedicatedCoordinator: HostPairing?
    private var currentCoordinator: HostPairing? { dedicatedCoordinator ?? settings?.management.coordinator }
    private var store: CompilerStore?
    private var queue: [Batch] = []
    private let buffer = CompilerBuffer()
    private(set) var upload: Task<Void, Never>?
    private var incomingContributions = 0
    var workForHostUpdate: Int { (upload == nil ? 0 : 1) + incomingContributions }

    struct Batch {
        let coordinator: HostPairing?
        let scope: CompilerScope
        private(set) var values: [CacheKey: CompilerBuffer.Entry] = [:]
        private(set) var manifests: [CompilerManifest] = []
        private(set) var bytes = 0

        // Equal entries need verification for each job but travel only once.
        mutating func append(_ offer: CompilerSession.Offer, from job: CompilerJobID,
                             limit: Int = SharedCompilerCache.batchLimit) -> Bool {
            let entries = offer.entries
            var total = bytes
            for (key, entry) in entries {
                if let existing = values[key] {
                    guard existing.data == entry.data else { return false }
                } else {
                    total += entry.size
                    guard total <= limit else { return false }
                }
            }
            manifests.append(.init(job: job, keys: Set(entries.keys), soleConsumers: offer.soleConsumers))
            values.merge(entries) { existing, _ in existing }
            bytes = total
            return true
        }
    }

    init(settings: HostSettingsModel) {
        self.settings = settings
        dedicatedCoordinator = nil
    }

    init(coordinator: HostPairing) { dedicatedCoordinator = coordinator }
    func attach(_ storage: HostInstallation.Storage,
                volume: @escaping @Sendable (URL) throws -> CacheVolume = CacheVolume.read) {
        store = CompilerStore(storage: storage, volume: volume)
    }

    func cleanIfNeeded(continuing: Bool) async {
        guard let store else { return }
        let standalone = HostInstallation.Storage(directory: (settings?.installation ?? HostInstallation()).hostRoot)
        let copiesOnly = currentCoordinator != nil
        do {
            try await store.onDisk { store in
                try store.cleanIfNeeded(continuing: continuing, copiesOnly: copiesOnly, standalone: standalone)
            }
        } catch is CancellationError { }
        catch { Self.log.notice("Could not check free space for the shared compiler cache.") }
    }

    // The coordinator resumes these checks after a restart. No listener waits
    // for the pull request to close.
    func publishMergedReviews() async {
        guard let settings, let store, currentCoordinator == nil else { return }
        for repository in settings.github.savedRepositoryIDs.sorted() {
            if Task.isCancelled { return }
            guard let scope = settings.github.compilerScope(repository: repository, isPublic: nil) else { continue }
            do {
                let reviews = try await store.onDisk { try await $0.reviews(in: scope) }
                settings.github.retainCompilerChecks(for: reviews, in: repository)
                for review in reviews {
                    if Task.isCancelled || self.store !== store { return }
                    do {
                        let access = try await settings.github.compilerAccess(for: review, in: scope)
                        guard accepts(scope), self.store === store else { break }
                        switch access {
                        case .read, .contribute:
                            let authorized = settings.github.compilerAuthorization(for: repository)
                            try await store.onDisk {
                                try await $0.finish(review, in: scope, publish: access == .contribute, authorized: authorized)
                            }
                            if access == .contribute {
                                Self.log.info("Published compiler results for merged pull request \(review.number), run \(review.run).")
                            }
                        case .denied, .pending, .review, .stage: break
                        }
                    } catch is CancellationError { return }
                    catch is GitHubClient.QueueQuota.Pause { return }
                    catch let error as POSIXError where error.code == .ENOSPC {
                        settings.github.deferCompilerCheck(for: review, in: repository)
                        Self.log.notice("Deferred publishing compiler results until cache space is available.")
                    } catch {
                        Self.log.notice("Could not verify staged compiler results for run \(review.run).")
                    }
                }
            } catch {
                Self.log.notice("Could not read staged compiler results for repository \(repository).")
            }
        }
    }

    private func accepts(_ scope: CompilerScope) -> Bool {
        guard let settings, settings.management.coordinator == nil else { return false }
        return settings.github.compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope
    }

    // CI chooses its fallback before Xcode starts. The job still needs a fresh grant after pickup.
    func hasCache(for repository: Int, isPublic: Bool) async -> Bool {
        let probe = CompilerRequest.open(repository: repository, isPublic: isPublic, job: nil)
        guard case .available(let scope, _) = try? await request(probe, coordinator: currentCoordinator) else { return false }
        return scope.repository == repository && scope.isPublic == isPublic
    }

    func open(repository: Int, isPublic: Bool?, job: CompilerJobID?) async -> CompilerSession? {
        let coordinator = currentCoordinator
        guard coordinator != nil || store != nil else { return nil }
        do {
            let grant = try await request(.open(repository: repository, isPublic: isPublic, job: job), coordinator: coordinator)
            let scope: CompilerScope
            let writable: Bool
            let refresh: Bool
            switch grant {
            case .available(let granted, let contributes):
                (scope, writable, refresh) = (granted, contributes, contributes)
            case .review(let granted):
                (scope, writable, refresh) = (granted, true, false)
            default: return nil
            }
            guard scope.repository == repository, isPublic == nil || scope.isPublic == isPublic else { return nil }
            let submit: (@Sendable (CompilerSession.Offer) async -> Void)?
            if writable, let job {
                submit = { [weak self] offer in await self?.enqueue(scope, coordinator: coordinator, job: job, offer: offer) }
            } else { submit = nil }
            let remoteRead = coordinator.map { pairing -> @Sendable (CacheKey) async throws -> Data? in
                let reader = CompilerReader(coordinator: pairing, at: pairing.coordinatorEndpoint, scope: scope)
                if job != nil, scope.isPublic, let store {
                    return store.publicReader(in: scope, from: pairing.id, canContribute: refresh) { key, copy in
                        try await reader.read(key, localObject: copy)
                    }
                }
                return { try await reader.read($0) }
            }
            let usesReplica = coordinator != nil && scope.isPublic && store != nil && !refresh
            return CompilerSession(buffer: buffer, usesReplica: usesReplica, read: { [weak self] key in
                if let remoteRead {
                    guard await self?.currentCoordinator == coordinator else { throw HostLinkError.rejected }
                    return try await remoteRead(key)
                }
                guard let self, case .data(let result) = try await self.request(.read(scope, key), coordinator: coordinator) else {
                    throw HostLinkError.unexpectedReply
                }
                return result?.bytes
            }, submit: submit)
        } catch {
            Self.log.notice("Shared cache unavailable for repository \(repository). Continuing locally.")
            return nil
        }
    }

    private func request(_ message: CompilerRequest, coordinator: HostPairing?) async throws -> CompilerReply {
        guard currentCoordinator == coordinator else { throw HostLinkError.rejected }
        if let coordinator {
            let timeout: Duration = if case .open(_, _, .some) = message { PairedMacs.changeTimeout } else { .seconds(3) }
            let reply = try await coordinator.sendToCoordinator(.compilerCache(message), timeout: timeout)
            guard case .compilerCache(let result) = reply else { throw HostLinkError.unexpectedReply }
            return result
        }
        return try await local(message)
    }

    /// A developer pairing can look up published results but cannot claim a CI job.
    func clientReply(_ operation: CompilerRequest) async throws -> CompilerReply {
        switch operation {
        case .openClient:
            let coordinator = currentCoordinator
            let reply = try await request(operation, coordinator: coordinator)
            guard currentCoordinator == coordinator else { throw HostLinkError.rejected }
            return reply
        case .read(_, _, nil) where currentCoordinator == nil:
            return try await local(operation)
        default: throw HostLinkError.rejected
        }
    }

    /// Each CompilerReader sends only reads for one scope over its connection.
    /// Keep the upstream reader alive exactly as long as that downstream stream.
    func serveClient(_ request: CompilerRequest, at endpoint: NWEndpoint? = nil, authorized: @MainActor () -> Bool,
                     reply: @Sendable (HostLinkReply) async throws -> Void,
                     next: @Sendable () async throws -> HostLinkRequest) async throws {
        guard case .read(let scope, let first, nil) = request, let coordinator = currentCoordinator else {
            let result = try await clientReply(request)
            guard authorized() else { throw HostLinkError.rejected }
            try await reply(.compilerCache(result))
            return
        }
        let reader = CompilerReader(coordinator: coordinator, at: endpoint ?? coordinator.coordinatorEndpoint, scope: scope)
        var key = first
        while authorized(), currentCoordinator == coordinator {
            let value = try await reader.read(key)
            guard authorized(), currentCoordinator == coordinator else { throw HostLinkError.rejected }
            try await reply(.compilerCache(.data(value.map(CompilerPayload.init))))
            guard case .compilerCache(.read(scope, let following, nil)) = try await next() else {
                throw HostLinkError.rejected
            }
            key = following
        }
        throw HostLinkError.rejected
    }

    private func local(_ request: CompilerRequest) async throws -> CompilerReply {
        guard let settings, let store else { throw HostLinkError.rejected }
        switch request {
        case .openClient(let name):
            guard let id = await settings.github.compilationCacheRepositoryID(for: name),
                  let scope = settings.github.compilerScope(repository: id, isPublic: nil) else { throw HostLinkError.rejected }
            return .client(scope, swiftBatchCount: settings.jobOptions?.swiftBatchCount)
        case .open(let id, let isPublic, let job):
            guard let scope = settings.github.compilerScope(repository: id, isPublic: isPublic) else { throw HostLinkError.rejected }
            var writable = false
            if let job {
                let access = try await settings.github.compilerAccess(job, in: scope, completed: false)
                guard access != .denied else { throw HostLinkError.rejected }
                if access == .stage { return .review(scope) }
                writable = access == .contribute
            }
            return .available(scope, writable: writable)
        case .read(let scope, let key, let hasObject):
            guard accepts(scope), key.digest.count == 32 else { throw HostLinkError.rejected }
            let reply = try await store.readForRunner(key, in: scope, hasObject: hasObject)
            guard accepts(scope) else { throw HostLinkError.rejected }
            return reply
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
        if try settings?.isUpdatingHost() == true { throw HostAvailability.busy }
        if currentCoordinator == nil, let settings, !settings.github.hasRestored || settings.github.isLoadingRepositories {
            throw HostAvailability.busy
        }
        incomingContributions += 1
        defer { incomingContributions -= 1 }
        try await receive(scope, manifests: manifests, paired: paired, ownsRunner: { ownsRunner($0, scope) }) { missing in
            try await reply(.compilerCache(.missing(missing)))
            var received: [CacheKey: Data] = [:]
            var bytes = 0
            for _ in missing {
                guard case .compilerCache(.upload(let key, let payload)) = try await HostLink.within(.seconds(30), next),
                      missing.contains(key), received[key] == nil else { throw HostLinkError.unexpectedReply }
                let data = payload.bytes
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
        let branch = settings.github.cacheBranch(for: scope.repository)
        @MainActor func authorized() -> Bool {
            paired() && self.store === store && accepts(scope) && settings.github.matchesCacheBranch(branch, for: scope.repository)
        }
        var verified: [CompilerReview?: [CompilerManifest]] = [:]
        func verify(_ offers: [CompilerManifest]) async throws -> [CompilerManifest] {
            var waiting: [CompilerManifest] = []
            for manifest in offers where ownsRunner(manifest.job) {
                do {
                    switch try await settings.github.compilerAccess(manifest.job, in: scope, completed: true) {
                    case .contribute: verified[nil, default: []].append(manifest)
                    case .review(let review): verified[review, default: []].append(manifest)
                    case .pending: waiting.append(manifest)
                    case .read, .denied, .stage: break
                    }
                } catch {
                    try Task.checkCancellation()
                    if error is GitHubClient.QueueQuota.Pause { return [] }
                    Self.log.notice("Skipping compiler results for unverified run \(manifest.job.run).")
                }
            }
            return waiting
        }
        // The listener can exit before GitHub reports completion. Recheck only
        // those runners, once per batch, at the coordinator's job refresh interval.
        let pending = try await verify(manifests)
        if !pending.isEmpty {
            try await HostLink.clock.sleep(for: .seconds(GitHubHostSettings.runningJobRefreshSeconds))
            guard authorized() else { throw HostLinkError.rejected }
            let remaining = try await verify(pending)
            if !remaining.isEmpty {
                Self.log.notice("Skipped compiler results for \(remaining.count) jobs still running on GitHub.")
            }
        }
        // A verified upload can reuse earlier batches of its own attempt. Other
        // attempts in the same transfer still need their own complete manifest.
        var requested: [CompilerReview?: [CompilerManifest]] = [:]
        var missing: Set<CacheKey> = []
        for (review, group) in verified {
            guard authorized() else { throw HostLinkError.rejected }
            let jobs = group.filter { ownsRunner($0.job) }
            let keys = jobs.reduce(into: Set<CacheKey>()) { $0.formUnion($1.keys) }
            let absent = try await store.missing(keys, in: scope, review: review)
            for job in jobs {
                let needed = job.requested(from: absent)
                guard !needed.isEmpty else { continue }
                missing.formUnion(needed)
                requested[review, default: []].append(.init(job: job.job, keys: needed))
            }
        }
        guard authorized() else { throw HostLinkError.rejected }
        let entries = try await collect(missing)
        guard authorized(), missing == Set(entries.keys) else { throw HostLinkError.rejected }
        for (review, manifests) in requested {
            guard authorized() else { throw HostLinkError.rejected }
            let jobs = manifests.filter { ownsRunner($0.job) }
            let rejected = try await store.commit(entries, jobs: jobs.map(\.keys), in: scope, review: review) {
                authorized() && jobs.allSatisfy { ownsRunner($0.job) }
            }
            if rejected > 0 {
                Self.log.notice("Skipped \(rejected) incomplete compiler cache contributions.")
            }
        }
    }

    private func enqueue(_ scope: CompilerScope, coordinator: HostPairing?, job: CompilerJobID, offer: CompilerSession.Offer) {
        guard currentCoordinator == coordinator else { return }
        // Identical payloads still need per-job keys. Bound the whole waiting queue while another upload runs.
        guard CompilerManifest.fits(queue.flatMap(\.manifests), adding: offer.entries.count) else {
            Self.log.notice("Skipped compiler results for run \(job.run) while the upload queue was full.")
            return
        }
        // Only extend the last offer for a scope so dependent batches stay in order.
        let last = queue.lastIndex { $0.coordinator == coordinator && $0.scope == scope }
        let merged = last.map { queue[$0].append(offer, from: job) } ?? false
        if !merged {
            var batch = Batch(coordinator: coordinator, scope: scope)
            guard batch.append(offer, from: job) else { return }
            queue.append(batch)
        }
        // Finish the job without waiting for the network. While the coordinator
        // verifies one offer, later jobs can still share the next transfer.
        guard upload == nil else { return }
        func takeBatches() -> [Batch] {
            defer { queue.removeAll() }
            return Array(queue.reversed())
        }
        var batches = takeBatches()
        upload = Task {
            defer { upload = nil }
            while let batch = batches.popLast() {
                do { try await send(batch) }
                catch { Self.log.notice("Compiler cache upload failed for repository \(batch.scope.repository).") }
                if batches.isEmpty { batches = takeBatches() }
            }
        }
    }

    func send(_ batch: Batch, to endpoint: NWEndpoint? = nil) async throws {
        guard currentCoordinator == batch.coordinator else { throw HostLinkError.rejected }
        if let coordinator = batch.coordinator {
            let endpoint = endpoint ?? NWEndpoint.service(name: PackageFetch.serviceName(coordinator.id), type: HostLink.managementService,
                                              domain: "local.", interface: nil)
            let deadline = HostLink.clock.now + .seconds(120)
            let acknowledged = Mutex(false)
            while true {
                try Task.checkCancellation()
                guard currentCoordinator == batch.coordinator else { throw HostLinkError.rejected }
                guard HostLink.clock.now < deadline else { throw HostLinkError.timedOut }
                do {
                    try await HostLink.before(deadline) {
                        try await HostLink.exchange(with: endpoint, key: coordinator.coordinatorKey, identity: coordinator.id.uuidString,
                                                    authenticationDeadline: deadline) { exchange in
                            try await exchange.send(.compilerCache(.offer(batch.scope, batch.manifests)))
                            let answer = try await exchange.receive()
                            if case .refused(let reason) = answer { throw HostSettingsError(reason) }
                            guard case .compilerCache(.missing(let keys)) = answer else { throw HostLinkError.unexpectedReply }
                            acknowledged.withLock { $0 = true }
                            for key in keys {
                                guard let data = batch.values[key] else { throw HostLinkError.unexpectedReply }
                                try await exchange.send(.compilerCache(.upload(key, CompilerPayload(data.data))))
                            }
                            guard case .completed = try await exchange.receive() else { throw HostLinkError.unexpectedReply }
                        }
                    }
                    return
                } catch {
                    try Task.checkCancellation()
                    guard !acknowledged.withLock({ $0 }), let failure = error as? HostLinkError,
                          failure.isConnectionFailure, HostLink.clock.now < deadline else { throw error }
                    try await HostLink.clock.sleep(until: min(deadline, HostLink.clock.now + .milliseconds(250)), tolerance: nil)
                }
            }
        } else {
            try await receive(batch.scope, manifests: batch.manifests) { keys in
                batch.values.filter { keys.contains($0.key) }.mapValues(\.data)
            }
        }
    }
}
