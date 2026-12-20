import Darwin
import Foundation
import OSLog

/// The routing label is part of the registration: GitHub must select the queue before sending a job.
package enum RunnerWorkload: String, CaseIterable, Sendable {
    case simulator = "xcode-runnerkit-simulator"
    case macOS = "xcode-runnerkit-macos"
    case checks = "xcode-runnerkit-checks"

    package init(labels: [String]) {
        self = labels.compactMap { Self(rawValue: $0.lowercased()) }.first ?? .simulator
    }

    package init(destination: String, additionalArguments: [String]) {
        let destinations = [destination] + Self.forwardedDestinations(in: additionalArguments)
        self = destinations.allSatisfy(Self.isMacDestination) ? .macOS : .simulator
    }

    package static func forwardedDestinations(in additionalArguments: [String]) -> [String] {
        additionalArguments.indices.compactMap { index -> String? in
            let argument = additionalArguments[index]
            if argument.hasPrefix("-destination=") { return String(argument.dropFirst("-destination=".count)) }
            guard argument == "-destination", index + 1 < additionalArguments.count else { return nil }
            return additionalArguments[index + 1]
        }
    }

    private static func isMacDestination(_ destination: String) -> Bool {
        let platform = destination.split(separator: ",").compactMap { part -> String? in
            let field = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard field.count == 2, field[0] == "platform" || field[0] == "generic/platform" else { return nil }
            return field[1]
        }.first
        return platform == "macOS"
    }

    package func pool(in base: HostExecutionPool) -> HostExecutionPool {
        self == .simulator ? base : HostExecutionPool(root: base.directory, workload: self)
    }

}

/// Shares an execution limit between cooperating processes on one Mac.
///
/// Repository runners share one local directory. Its saved maximum limits new
/// operations. Do not remove the directory or its lock files while jobs are running.
public struct HostExecutionPool: Sendable {
    /// The shared directory, with symlinks resolved when the pool is created.
    public let directory: URL
    private let root: URL
    private let workload: RunnerWorkload

    fileprivate init(root: URL, workload: RunnerWorkload) {
        self.root = root
        self.workload = workload
        directory = root.appending(path: workload.rawValue, directoryHint: .isDirectory)
    }

    /// Refers to a pool directory without reading or configuring it.
    public init(directory: URL) {
        root = directory.resolvingSymlinksInPath()
        self.directory = root
        workload = .simulator
    }

    /// How long a normally returned Simulator remains available for reuse.
    public enum SimulatorRetention: Sendable, Equatable, Codable {
        case forever
        case idleTimeout(minutes: Int)

        private enum CodingKeys: String, CodingKey { case mode, minutes }
        private enum Mode: String, Codable { case forever, idleTimeout }

        public init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            switch try values.decode(Mode.self, forKey: .mode) {
            case .forever: self = .forever
            case .idleTimeout: self = .idleTimeout(minutes: try values.decode(Int.self, forKey: .minutes))
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var values = encoder.container(keyedBy: CodingKeys.self)
            switch self {
            case .forever: try values.encode(Mode.forever, forKey: .mode)
            case .idleTimeout(let minutes):
                try values.encode(Mode.idleTimeout, forKey: .mode)
                try values.encode(minutes, forKey: .minutes)
            }
        }
    }

    /// A partial update. A missing limit keeps the saved value, including when another client just changed it.
    package struct ConfigurationUpdate: Codable, Equatable, Sendable {
        package enum CodingKeys: String, CodingKey, CaseIterable {
            case maximumConcurrentJobs, simulatorRetention, macOSJobs, checkJobs, vmCount, shareSimulatorSlots, expected
        }

        package let maximumConcurrentJobs: Int?
        package let simulatorRetention: SimulatorRetention?
        package let macOSJobs: Int?
        package let checkJobs: Int?
        package let vmCount: Int?
        package let shareSimulatorSlots: Bool?
        package let expected: Configuration?

        package init(
            maximumConcurrentJobs: Int? = nil, simulatorRetention: SimulatorRetention? = nil,
            macOSJobs: Int? = nil, checkJobs: Int? = nil, vmCount: Int? = nil, shareSimulatorSlots: Bool? = nil,
            expected: Configuration? = nil
        ) {
            self.maximumConcurrentJobs = maximumConcurrentJobs
            self.simulatorRetention = simulatorRetention
            self.macOSJobs = macOSJobs
            self.checkJobs = checkJobs
            self.vmCount = vmCount
            self.shareSimulatorSlots = shareSimulatorSlots
            self.expected = expected
        }

        package var changesLimits: Bool { maximumConcurrentJobs != nil || macOSJobs != nil || checkJobs != nil }
        package var isEmpty: Bool { !changesLimits && simulatorRetention == nil && vmCount == nil && shareSimulatorSlots == nil }

        func checkForConflicts(with current: Configuration?) throws {
            guard let expected else { return }
            guard let current,
                  maximumConcurrentJobs == nil || expected.maximumConcurrentJobs == current.maximumConcurrentJobs,
                  macOSJobs == nil || expected.macOSJobs == current.macOSJobs,
                  checkJobs == nil || expected.checkJobs == current.checkJobs,
                  simulatorRetention == nil || expected.simulatorRetention == current.simulatorRetention,
                  vmCount == nil || (expected.vmCount ?? 0) == (current.vmCount ?? 0),
                  shareSimulatorSlots == nil || (expected.shareSimulatorSlots ?? false) == (current.shareSimulatorSlots ?? false) else {
                throw ConfigurationError.changed
            }
        }
    }

    /// Settings shared by every client of this execution pool.
    public struct Configuration: Sendable, Equatable, Codable {
        public var maximumConcurrentJobs: Int
        public var simulatorRetention: SimulatorRetention
        // Absent in older pool files and in standalone execution pools.
        package var macOSJobs: Int?
        package var checkJobs: Int?
        package var vmCount: Int?
        package var shareSimulatorSlots: Bool?
        package static let supportedVMCounts = 0...2

        package func limit(for workload: RunnerWorkload) -> Int {
            switch workload {
            case .simulator: maximumConcurrentJobs
            case .macOS: macOSJobs ?? 0
            case .checks: checkJobs ?? 0
            }
        }

        public init(maximumConcurrentJobs: Int, simulatorRetention: SimulatorRetention = .idleTimeout(minutes: 20)) {
            self.maximumConcurrentJobs = maximumConcurrentJobs
            self.simulatorRetention = simulatorRetention
        }

        fileprivate func validate() throws {
            if let vmCount, !Self.supportedVMCounts.contains(vmCount) { throw ConfigurationError.invalidVMCount }
            if macOSJobs != nil || checkJobs != nil {
                let (builds, overflow) = maximumConcurrentJobs.addingReportingOverflow(macOSJobs ?? 0)
                guard maximumConcurrentJobs >= 0, (macOSJobs ?? 0) >= 0, (checkJobs ?? 0) >= 0,
                      !overflow, !builds.addingReportingOverflow(checkJobs ?? 0).overflow else {
                    throw ConfigurationError.invalidWorkloadLimits
                }
            } else if maximumConcurrentJobs <= 0 { throw ConfigurationError.invalidMaximumConcurrentJobs }
            if case .idleTimeout(let minutes) = simulatorRetention, minutes <= 0 {
                throw ConfigurationError.invalidSimulatorRetention
            }
        }
    }

    /// The configured limit, slots observed in use, and waiting operation count.
    public struct Status: Sendable, Equatable, Codable {
        public let configuration: Configuration
        public let activeJobCount: Int
        public let waitingJobCount: Int
        package var sharedVMJobs: Int?
        package var usedSlots: Int { activeJobCount + (sharedVMJobs ?? 0) }
        package var freeSlots: Int { max(0, configuration.maximumConcurrentJobs - usedSlots) }
    }

    /// Reads the pool without initializing an unconfigured directory.
    ///
    /// Counts are sampled without taking admission locks. Jobs can arrive,
    /// start, or finish while the snapshot is being read.
    @concurrent
    public func status() async throws -> Status? {
        guard let configuration = try configurationForStatus() else { return nil }
        return try readStatus(configuration)
    }

    /// Read all workload limits from the same saved configuration.
    @concurrent
    package func workloadStatuses() async throws -> [RunnerWorkload: Status] {
        guard let configuration = try configurationForStatus() else { return [:] }
        var statuses: [RunnerWorkload: Status] = [.simulator: try readStatus(configuration)]
        if configuration.macOSJobs != nil || configuration.checkJobs != nil {
            for kind in RunnerWorkload.allCases where kind != .simulator {
                var settings = configuration
                settings.maximumConcurrentJobs = settings.limit(for: kind)
                statuses[kind] = try kind.pool(in: self).readStatus(settings)
            }
        }
        return statuses
    }

    private func configurationForStatus() throws -> Configuration? {
        try Task.checkCancellation()
        guard let coordinator = try Self.openIfPresent(root.appending(path: "pool.lock")) else { return nil }
        return try Self.withHandle(coordinator) { try configuration() }
    }

    private func readStatus(_ configuration: Configuration) throws -> Status {
        let waitingJobCount: Int
        do {
            waitingJobCount = try entryNames().count { name in
                guard Self.isWaiterName(name) else { return false }
                let entry = directory.appending(path: name)
                guard try Self.isLocked(entry) else { return false }
                _ = try Self.waiterSequence(in: name, at: entry)
                return true
            }
        } catch let error as CocoaError where workload != .simulator && error.code == .fileReadNoSuchFile {
            return Status(configuration: configuration, activeJobCount: 0, waitingJobCount: 0)
        }
        // Observe waiters first. A job that takes a slot during the sample can
        // be counted twice, but does not disappear from both counts.
        let slots = try inspectSlots(in: entryNames())
        return Status(configuration: configuration, activeJobCount: slots.activeJobCount, waitingJobCount: waitingJobCount,
                      sharedVMJobs: try sharedVMJobs(configuration)?.count)
    }

    /// Darwin can query a flock without acquiring a conflicting lock, including
    /// one held through an inherited descriptor. A waiter may disappear during a scan.
    private static func isLocked(_ url: URL) throws -> Bool {
        guard let handle = try openIfPresent(url) else { return false }
        return try withHandle(handle) { try isLocked(handle) }
    }

    private static func isLocked(_ handle: FileHandle) throws -> Bool {
        var query = Darwin.flock(l_start: 0, l_len: 0, l_pid: 0, l_type: Int16(F_WRLCK), l_whence: Int16(SEEK_SET))
        guard fcntl(handle.fileDescriptor, F_GETLK, &query) == 0 else { throw posixError() }
        return query.l_type != F_UNLCK
    }

    private func entryNames() throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false))
    }

    private static func isWaiterName(_ name: String) -> Bool {
        name.hasPrefix("waiter-") && name.hasSuffix(".lock")
    }

    /// Reads saved settings without creating the pool or migrating its files.
    public func configuration() throws -> Configuration? {
        if workload != .simulator {
            guard var shared = try HostExecutionPool(directory: root).configuration(),
                  shared.macOSJobs != nil || shared.checkJobs != nil else { return nil }
            shared.maximumConcurrentJobs = shared.limit(for: workload)
            return shared
        }
        if let saved = try savedConfiguration() { return saved }
        let legacy = try legacyCapacity().map { capacity in
            try Configuration(
                maximumConcurrentJobs: capacity,
                simulatorRetention: legacySimulatorRetention() ?? .idleTimeout(minutes: 20)
            )
        }
        // An update publishes JSON before removing the legacy files. A reader
        // that overlapped that cleanup may have missed part of the legacy settings.
        return try savedConfiguration() ?? legacy
    }

    private func savedConfiguration() throws -> Configuration? {
        let data: Data
        do {
            data = try Data(contentsOf: directory.appending(path: "configuration.json"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        let configuration = try JSONDecoder().decode(Configuration.self, from: data)
        try configuration.validate()
        return configuration
    }

    /// Updates only the supplied settings and returns the saved configuration.
    ///
    /// A new pool requires an explicit maximum. Existing operations finish normally;
    /// subsequent admissions and Simulator maintenance read the new settings.
    /// Legacy settings are migrated on the first update. ConfigurationCleanupFailure
    /// preserves the saved settings if removing legacy files or Simulators fails.
    @discardableResult
    public func configure(
        maximumConcurrentJobs: Int? = nil, simulatorRetention: SimulatorRetention? = nil
    ) async throws -> Configuration {
        try await configure(.init(maximumConcurrentJobs: maximumConcurrentJobs, simulatorRetention: simulatorRetention))
    }

    @discardableResult
    package func configureHosted(_ update: ConfigurationUpdate = .init(), defaultMaximum: Int? = nil) async throws -> Configuration {
        try await configure(update, hosted: true, defaultMaximum: defaultMaximum)
    }

    @discardableResult
    func configure(
        _ update: ConfigurationUpdate, executableURL: URL = URL(filePath: "/usr/bin/xcrun"),
        hosted: Bool = false, defaultMaximum: Int? = nil
    ) async throws -> Configuration {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let coordinator = try Self.open(root.appending(path: "pool.lock"))
        var saved: Configuration
        do {
            try await Self.lock(coordinator)
            let current = try configuration()
            try update.checkForConflicts(with: current)
            guard let capacity = update.maximumConcurrentJobs ?? current?.maximumConcurrentJobs ?? defaultMaximum else {
                throw ConfigurationError.notConfigured(directory: directory)
            }
            saved = Configuration(
                maximumConcurrentJobs: capacity,
                simulatorRetention: try update.simulatorRetention ?? current?.simulatorRetention
                    ?? legacySimulatorRetention() ?? .idleTimeout(minutes: 20)
            )
            saved.macOSJobs = update.macOSJobs ?? current?.macOSJobs ?? (hosted ? 0 : nil)
            saved.checkJobs = update.checkJobs ?? current?.checkJobs ?? (hosted ? 0 : nil)
            saved.vmCount = update.vmCount ?? current?.vmCount
            saved.shareSimulatorSlots = update.shareSimulatorSlots ?? current?.shareSimulatorSlots
            try saved.validate()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(saved).write(to: directory.appending(path: "configuration.json"), options: .atomic)
        } catch {
            return try Self.withHandle(coordinator) { throw error }
        }
        var cleanupErrors: [any Error] = []
        for name in ["capacity", "simulator-idle-retention-minutes"] {
            do { try FileManager.default.removeItem(at: directory.appending(path: name)) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            catch { cleanupErrors.append(error) }
        }
        do { try coordinator.close() } catch { cleanupErrors.append(error) }
        do { try await removeExcessSimulators(executableURL: executableURL) }
        catch { cleanupErrors.append(error) }
        guard cleanupErrors.isEmpty else {
            throw ConfigurationCleanupFailure(
                savedConfiguration: saved,
                underlyingError: HostExecutionCleanupFailure(operationError: nil, cleanupErrors: cleanupErrors)
            )
        }
        return saved
    }

    /// Removes abandoned Simulators, expired idle devices, and idle devices above
    /// the saved limit across the default and associated custom registries.
    /// Active devices finish normally. Indefinite retention applies only to clean idle devices.
    public func removeExcessSimulators() async throws {
        try await removeExcessSimulators(executableURL: URL(filePath: "/usr/bin/xcrun"))
    }

    func removeExcessSimulators(executableURL: URL, now: Date = Date()) async throws {
        var pool = simulatorPool
        pool.now = { now }
        try await pool.removeExcessSimulators(executableURL: executableURL)
    }

    /// The settings were saved, but subsequent cleanup failed.
    public struct ConfigurationCleanupFailure: Error, LocalizedError {
        public let savedConfiguration: Configuration
        public let underlyingError: any Error

        public var errorDescription: String? {
            "The pool configuration was saved, but cleanup failed: \(underlyingError.localizedDescription)"
        }
    }

    /// Holds an execution slot until the operation, including its cleanup, finishes.
    ///
    /// Waiting is cancellable. Lock or configuration failures never bypass
    /// the limit. Processes use kernel locks, so no stale PID files are needed.
    /// Waiting operations share slots in request-time order, with registration order breaking ties.
    /// Failing to release the slot or its waiting record throws HostExecutionCleanupFailure.
    public func withSlot<Result: Sendable>(
        operation: @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withSlotDescriptor { _ in try await operation() }
    }

    /// Gives a job supervisor the live descriptor so a surviving child keeps the job's slot.
    package func withSlotDescriptor<Result: Sendable>(
        requestedAt: Date = Date(), waiting job: WaitingJob? = nil,
        _ operation: @Sendable (Int32) async throws -> Result
    ) async throws -> Result {
        let outcome = await slotOutcomeWithDescriptor(requestedAt: requestedAt, waiting: job) { descriptor async -> Swift.Result<Result, any Error> in
            do { return .success(try await operation(descriptor)) }
            catch { return .failure(error) }
        }
        let operationResult = outcome.value.flatMap { $0 }
        guard outcome.cleanupErrors.isEmpty else {
            throw HostExecutionCleanupFailure(operationError: operationResult.failure, cleanupErrors: outcome.cleanupErrors)
        }
        return try operationResult.get()
    }

    /// Runs the operation in a slot and reports releasing failures without discarding its value.
    ///
    /// The value is a failure only when the operation did not start.
    func slotOutcome<Value: Sendable>(
        requestedAt: Date, operation: @Sendable () async -> Value
    ) async -> CleanupOutcome<Value> {
        await slotOutcomeWithDescriptor(requestedAt: requestedAt) { _ in await operation() }
    }

    private func slotOutcomeWithDescriptor<Value: Sendable>(
        requestedAt: Date = Date(), waiting job: WaitingJob? = nil,
        operation: @Sendable (Int32) async -> Value
    ) async -> CleanupOutcome<Value> {
        let waiter: Waiter
        let ownership: FileHandle
        do {
            try Task.checkCancellation()
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            if let job {
                waiter = job.waiter
                ownership = job.ownership
            } else {
                (waiter, ownership) = try await registerWaiter(requestedAt: requestedAt)
            }
        } catch {
            return CleanupOutcome(value: .failure(error))
        }
        var outcome = await runWaiting(waiter, operation: operation)
        do { try Self.removeWaiter(waiter.url) } catch { outcome.cleanupErrors.append(error) }
        do { try ownership.close() } catch { outcome.cleanupErrors.append(error) }
        return outcome
    }

    private func runWaiting<Value: Sendable>(
        _ waiter: Waiter, operation: @Sendable (Int32) async -> Value
    ) async -> CleanupOutcome<Value> {
        while true {
            let slot: Reservation?
            do {
                try Task.checkCancellation()
                slot = try await claimSlot(for: waiter)
                if slot == nil { try await Task.sleep(for: .milliseconds(100)) }
            } catch {
                return CleanupOutcome(value: .failure(error))
            }
            guard let slot else { continue }
            var outcome: CleanupOutcome<Value>
            do {
                try await slot.waitUntilReady()
                outcome = CleanupOutcome(value: .success(await operation(slot.handle.fileDescriptor)))
            } catch {
                outcome = CleanupOutcome(value: .failure(error))
            }
            do { try slot.handle.close() } catch { outcome.cleanupErrors.append(error) }
            return outcome
        }
    }

    /// An execution slot held while a runner receives a checkout and runs the CLI. The CLI inherits
    /// the lock so that it keeps its slot even if the runner exits.
    package struct Reservation: Sendable {
        fileprivate let handle: FileHandle
        package let workload: RunnerWorkload
        package let index: Int
        fileprivate let sharedPool: HostExecutionPool?

        /// Accept a remote checkout as soon as its slot is reserved. Only execution needs
        /// to wait for the displaced guests to finish closing their sessions and stop.
        package func waitUntilReady() async throws {
            try Task.checkCancellation()
            guard let sharedPool else { return }
            while try await !sharedPool.excessVMs().isEmpty { try await Task.sleep(for: .milliseconds(100)) }
        }

        package func withDescriptor(_ operation: @Sendable (Int32) async throws -> Void) async throws {
            try await HostExecutionPool.withHandle(handle) { try await operation(handle.fileDescriptor) }
        }
    }

    /// Keeps a request visible between dashboard retries or while a listener waits for GitHub.
    /// Dropping the handle releases ownership. Admission and registration remove abandoned records.
    package struct WaitingJob: Sendable {
        fileprivate let waiter: Waiter
        fileprivate let ownership: FileHandle
        package var identifier: String { waiter.url.lastPathComponent }

        /// Withdraw this waiter even if an admission attempt still holds a copy of its handle.
        package func withdraw() throws { try HostExecutionPool.removeWaiter(waiter.url) }
    }

    /// An assignment bound to this pool precedes offers that other runners can still take.
    package func enqueue(requestedAt: Date, assigned: Bool = false) async throws -> WaitingJob {
        let (waiter, ownership) = try await registerWaiter(requestedAt: requestedAt, assigned: assigned)
        return WaitingJob(waiter: waiter, ownership: ownership)
    }

    /// GitHub can supply the assignment or its queue time while the listener is waiting.
    package func markAssigned(_ job: WaitingJob, requestedAt: Date) async throws {
        try await withCoordinator {
            let url = job.waiter.url
            guard let handle = try Self.openIfPresent(url) else { return }
            try Self.withHandle(handle) {
                try Self.setPriority(handle, at: url, requestedAt: requestedAt, assigned: true)
            }
        }
    }

    package func eligibleWaitingJobs() async throws -> Set<String> {
        try await withCoordinator {
            guard let configuration = try configuration() else { return [] }
            let entries = try entryNames()
            let free = try configuration.maximumConcurrentJobs - inspectSlots(in: entries).activeJobCount - (sharedVMJobs(configuration)?.count ?? 0)
            guard free > 0 else { return [] }
            return try Set(inspectWaiters(in: entries, removingAbandoned: true).prefix(free).map { $0.url.lastPathComponent })
        }
    }

    package func reserve(_ job: WaitingJob) async throws -> Reservation? {
        try await claimSlot(for: job.waiter)
    }

    /// Returns immediately when the pool is full or an earlier job is waiting.
    package func reserveAvailableSlot() async throws -> Reservation? {
        try await claimSlot(for: nil)
    }

    /// The official runner closes unrelated descriptors before starting workflow steps. Its supervisor
    /// holds a separate lock so a nested CLI can verify that this particular job is still running.
    package static func withGitHubJob<Result: Sendable>(
        slot: Int32, operation: @Sendable (String) async throws -> Result
    ) async throws -> Result {
        let file = try slotFile(slot)
        let name = file.deletingPathExtension().lastPathComponent
        let marker = try open(file.deletingLastPathComponent().appending(path: "github-" + name))
        let token = UUID().uuidString
        return try await withHandle(marker) {
            // The caller already holds the unique slot lock. Publish its new token before marking it active.
            try marker.truncate(atOffset: 0)
            try marker.write(contentsOf: Data(token.utf8))
            try await lock(marker)
            return try await operation(name + ":" + token)
        }
    }

    package func hasGitHubJob(_ value: String) throws -> Bool {
        let parts = value.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, let index = Int(parts[0].dropFirst(5)), index >= 0,
              parts[0] == "slot-\(index)", UUID(uuidString: String(parts[1])) != nil else { return false }
        let marker: FileHandle
        do { marker = try Self.open(directory.appending(path: "github-" + parts[0]), create: false) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return false }
        return try Self.withHandle(marker) {
            if flock(marker.fileDescriptor, LOCK_SH | LOCK_NB) == 0 { return false }
            guard errno == EWOULDBLOCK else { throw Self.posixError() }
            return try marker.readToEnd() == Data(parts[1].utf8)
        }
    }

    private static func slotFile(_ descriptor: Int32) throws -> URL {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else { throw posixError() }
        return URL(filePath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
    }

    /// A direct submission may reserve any of this runner's queues. Validate the descriptor in the owning pool.
    package func useHostedSlot(_ descriptor: Int32) throws {
        let directory = try Self.slotFile(descriptor).deletingLastPathComponent().standardizedFileURL.path
        guard let owner = RunnerWorkload.allCases.map({ $0.pool(in: self) }).first(where: { $0.directory.standardizedFileURL.path == directory }) else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        try owner.useInheritedSlot(descriptor)
    }

    package func workloadForGitHubJob(_ job: String) throws -> RunnerWorkload? {
        try RunnerWorkload.allCases.first { try $0.pool(in: self).hasGitHubJob(job) }
    }

    /// Confirms that the inherited descriptor holds a slot of this pool before using it for the build.
    package func useInheritedSlot(_ descriptor: Int32) throws {
        let file = try Self.slotFile(descriptor)
        let name = file.lastPathComponent
        guard file.deletingLastPathComponent().standardizedFileURL.path == directory.standardizedFileURL.path,
              let index = Int(name.dropFirst(5).dropLast(5)), index >= 0, name == "slot-\(index).lock" else {
            throw CocoaError(.fileReadInvalidFileName)
        }
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0, fcntl(descriptor, F_SETFD, FD_CLOEXEC) == 0 else {
            throw Self.posixError()
        }
    }

    // The runner owns the guest lock through teardown, including boot and idle time. The job
    // lock protects a GitHub handoff from preemption. Both survive a live change of sharing mode.
    package struct VMReservation: Sendable {
        fileprivate let handle: FileHandle
    }

    private func sharedVMJobs(_ configuration: Configuration) throws -> [Int]? {
        guard workload == .simulator, configuration.shareSimulatorSlots == true else { return nil }
        return try Configuration.supportedVMCounts.dropFirst().filter {
            try Self.isLocked(directory.appending(path: "vm-job-\($0).lock"))
        }
    }

    private func guestNumbers() throws -> [Int] {
        try Configuration.supportedVMCounts.dropFirst().filter {
            try Self.isLocked(directory.appending(path: "vm-guest-\($0).lock"))
        }
    }

    package func reserveVM(_ number: Int, forJob: Bool) async throws -> VMReservation? {
        try await withCoordinator {
            guard let configuration = try configuration(), number <= (configuration.vmCount ?? 0) else { return nil }
            if let jobs = try sharedVMJobs(configuration) {
                let native = try inspectSlots(in: entryNames()).activeJobCount
                let occupied = try forJob ? jobs.count : guestNumbers().count
                guard native + occupied < configuration.maximumConcurrentJobs else { return nil }
            }
            let name = forJob ? "vm-job-\(number).lock" : "vm-guest-\(number).lock"
            let handle = try Self.open(directory.appending(path: name))
            guard try Self.tryLock(handle) else { return nil }
            return VMReservation(handle: handle)
        }
    }

    // Prefer keeping the lowest-numbered idle guests. An actual Simulator reservation,
    // not a speculative GitHub discovery waiter, requests the handoff.
    package func excessVMs() async throws -> [Int] {
        try await withCoordinator {
            guard let configuration = try configuration(), let jobs = try sharedVMJobs(configuration) else { return [] }
            let native = try inspectSlots(in: entryNames()).activeJobCount
            let keep = max(0, configuration.maximumConcurrentJobs - native - jobs.count)
            return try Array(guestNumbers().filter { !jobs.contains($0) }.dropFirst(keep))
        }
    }

    private func claimSlot(for waiter: Waiter?) async throws -> Reservation? {
        // A full pool or an earlier waiter does not need another turn at the
        // coordinator. Repeat the admission decision under the lock before claiming.
        if let waiter {
            try Task.checkCancellation()
            guard try mayClaimSlot(for: waiter) else { return nil }
        }
        return try await withCoordinator {
            guard let configuration = try configuration() else {
                throw ConfigurationError.notConfigured(directory: directory)
            }
            if configuration.maximumConcurrentJobs == 0 {
                if waiter != nil { throw ConfigurationError.disabled(directory) }
                return nil
            }
            if workload != .simulator { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
            let entries = try entryNames()
            let slots = try inspectSlots(in: entries)
            let free = try configuration.maximumConcurrentJobs - slots.activeJobCount - (sharedVMJobs(configuration)?.count ?? 0)
            guard free > 0 else { return nil }
            let waiters = try inspectWaiters(in: entries, removingAbandoned: true)
            let selected: Waiter?
            if let waiter {
                selected = waiters.prefix(free).first { $0.url.lastPathComponent == waiter.url.lastPathComponent }
                guard selected != nil else { return nil }
            } else {
                guard waiters.count < free else { return nil }
                selected = nil
            }
            let handle = try Self.open(directory.appending(path: "slot-\(slots.availableIndex).lock"))
            do {
                if try Self.tryLock(handle) {
                    if let selected {
                        try Self.removeWaiter(selected.url)
                        recordSlot(for: selected, index: slots.availableIndex)
                    }
                    let shared = workload == .simulator && configuration.shareSimulatorSlots == true
                    return Reservation(handle: handle, workload: workload, index: slots.availableIndex, sharedPool: shared ? self : nil)
                }
            } catch {
                return try Self.withHandle(handle) { throw error }
            }
            try handle.close()
            return nil
        }
    }

    private func mayClaimSlot(for waiter: Waiter) throws -> Bool {
        guard let configuration = try configuration(), configuration.maximumConcurrentJobs > 0 else { return true }
        let limit = configuration.maximumConcurrentJobs
        // Slots are allocated from the lowest index. In the common full case,
        // polling these locks avoids listing a directory full of waiting jobs.
        if try (0..<limit).allSatisfy({ index in
            try Self.isLocked(directory.appending(path: "slot-\(index).lock"))
        }) { return false }

        let entries = try entryNames()
        // After a limit reduction, jobs may still hold slots above the new limit.
        let free = try limit - inspectSlots(in: entries).activeJobCount - (sharedVMJobs(configuration)?.count ?? 0)
        guard free > 0 else { return false }
        return try inspectWaiters(in: entries, removingAbandoned: false).prefix(free).contains {
            $0.url.lastPathComponent == waiter.url.lastPathComponent
        }
    }

    /// The coordinator lock serializes appends and rotation across the runner and standalone CLI processes.
    private func recordSlot(for waiter: Waiter, index: Int) {
        struct Admission: Encodable {
            let requestedAt: Date
            let slotAcquiredAt = Date()
            let waiter: String
            let slot: Int
            let reason = "oldestEligible"
        }
        let url = directory.appending(path: "slot-admissions.jsonl")
        do {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .custom { date, encoder in
                var value = encoder.singleValueContainer()
                try value.encode(date.ISO8601Format(.init(includingFractionalSeconds: true)))
            }
            var line = try encoder.encode(Admission(requestedAt: waiter.requestedAt, waiter: waiter.url.lastPathComponent, slot: index))
            line.append(0x0a)
            let file = try Self.open(url)
            try Self.withHandle(file) {
                if try file.seekToEnd() > 1024 * 1024 {
                    let previous = directory.appending(path: "slot-admissions.previous.jsonl")
                    guard rename(url.path, previous.path) == 0 else { throw Self.posixError() }
                    let next = try Self.open(url)
                    try Self.withHandle(next) { try next.write(contentsOf: line) }
                } else {
                    try file.write(contentsOf: line)
                }
            }
        } catch {
            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Admission").error("Could not record a pool admission: \(error.localizedDescription)")
        }
    }

    fileprivate struct Waiter: Sendable {
        let assigned: Bool
        let requestedAt: Date
        let sequence: Int
        let url: URL
    }

    // Empty waiter files are ordinary requests. A one-byte file marks an assignment without
    // changing the locked file's identity. Resizing changes mtime, so restore the queue time last.
    private static func setPriority(_ handle: FileHandle, at url: URL, requestedAt: Date, assigned: Bool) throws {
        if assigned { try handle.truncate(atOffset: 1) }
        try FileManager.default.setAttributes([.modificationDate: requestedAt], ofItemAtPath: url.path)
    }

    private func registerWaiter(requestedAt: Date, assigned: Bool = false) async throws -> (waiter: Waiter, ownership: FileHandle) {
        try await withCoordinator {
            guard try configuration() != nil else { throw ConfigurationError.notConfigured(directory: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let previousSequence = try inspectWaiters(in: entryNames(), removingAbandoned: true).map(\.sequence).max() ?? -1
            let (sequence, overflow) = previousSequence.addingReportingOverflow(1)
            guard !overflow else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EOVERFLOW)) }
            let url = directory.appending(path: "waiter-\(sequence)-\(UUID().uuidString).lock")
            let handle = try Self.open(url)
            do {
                guard try Self.tryLock(handle) else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
                }
                try Self.setPriority(handle, at: url, requestedAt: requestedAt, assigned: assigned)
                return (Waiter(assigned: assigned, requestedAt: requestedAt, sequence: sequence, url: url), handle)
            } catch {
                return try Self.withHandle(handle) { throw error }
            }
        }
    }

    private func inspectWaiters(in entries: [String], removingAbandoned: Bool) throws -> [Waiter] {
        var waiters: [Waiter] = []
        for name in entries where Self.isWaiterName(name) {
            let entry = directory.appending(path: name)
            // Cancellation can remove a record after the directory listing.
            guard let handle = try Self.openIfPresent(entry) else { continue }
            try Self.withHandle(handle) {
                if try !Self.isLocked(handle) {
                    if removingAbandoned { try Self.removeWaiter(entry) }
                } else {
                    let sequence = try Self.waiterSequence(in: name, at: entry)
                    var info = stat()
                    guard fstat(handle.fileDescriptor, &info) == 0 else { throw Self.posixError() }
                    let modified = info.st_mtimespec
                    let date = Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
                    waiters.append(Waiter(assigned: info.st_size == 1, requestedAt: date, sequence: sequence, url: entry))
                }
            }
        }
        return waiters.sorted {
            if $0.assigned != $1.assigned { return $0.assigned }
            return ($0.requestedAt, $0.sequence) < ($1.requestedAt, $1.sequence)
        }
    }

    private static func waiterSequence(in name: String, at url: URL) throws -> Int {
        let parts = name.dropFirst(7).dropLast(5).split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let sequence = Int(parts[0]), sequence >= 0,
              UUID(uuidString: String(parts[1])) != nil else {
            throw ConfigurationError.invalidStoredWaiter(url)
        }
        return sequence
    }

    private static func removeWaiter(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
    }

    private func legacyCapacity() throws -> Int? {
        let stored: Data
        do {
            stored = try Data(contentsOf: directory.appending(path: "capacity"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard let value = String(data: stored, encoding: .utf8),
              let capacity = Int(value), capacity > 0 else {
            throw ConfigurationError.invalidStoredConfiguration(directory: directory)
        }
        return capacity
    }

    private func legacySimulatorRetention() throws -> SimulatorRetention? {
        let stored: Data
        do {
            stored = try Data(contentsOf: directory.appending(path: "simulator-idle-retention-minutes"))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
        guard let value = String(data: stored, encoding: .utf8), let minutes = Int(value), minutes > 0 else {
            throw ConfigurationError.invalidStoredConfiguration(directory: directory)
        }
        return .idleTimeout(minutes: minutes)
    }

    private func inspectSlots(in entries: [String]) throws -> (activeJobCount: Int, availableIndex: Int) {
        let indices = Set(entries.compactMap { name -> Int? in
            guard name.hasPrefix("slot-"), name.hasSuffix(".lock"),
                  let index = Int(name.dropFirst(5).dropLast(5)), index >= 0 else { return nil }
            return index
        })
        var activeJobCount = 0
        var availableIndex: Int?
        for index in indices.sorted() {
            if try !Self.isLocked(directory.appending(path: "slot-\(index).lock")) {
                if availableIndex == nil { availableIndex = index }
            } else {
                activeJobCount += 1
            }
        }
        if let availableIndex { return (activeJobCount, availableIndex) }
        var nextIndex = 0
        while indices.contains(nextIndex) { nextIndex += 1 }
        return (activeJobCount, nextIndex)
    }

    public enum ConfigurationError: Error, LocalizedError {
        case invalidMaximumConcurrentJobs
        case invalidWorkloadLimits
        case invalidVMCount, changed
        case invalidSimulatorRetention
        case disabled(URL)
        case notConfigured(directory: URL)
        case invalidStoredConfiguration(directory: URL)
        case invalidStoredWaiter(URL)

        public var errorDescription: String? {
            switch self {
            case .disabled(let directory): return "Jobs are disabled in the pool at \(directory.path)."
            case .invalidVMCount: return "Choose zero, one or two public VMs."
            case .changed: return "Another client changed this limit. Review the current limits and try again."
            case .invalidWorkloadLimits: return "Job limits must be nonnegative and their total must fit in an integer."
            case .invalidMaximumConcurrentJobs:
                return "The maximum concurrent job count must be positive."
            case .invalidSimulatorRetention:
                return "The Simulator idle retention period must be a positive whole number of minutes."
            case .notConfigured(let directory):
                return "The pool at \(directory.path(percentEncoded: false)) has no maximum concurrent job count. Configure the pool before starting jobs."
            case .invalidStoredConfiguration(let directory):
                return "The pool at \(directory.path(percentEncoded: false)) has invalid saved settings."
            case .invalidStoredWaiter(let url):
                return "The waiting record at \(url.path(percentEncoded: false)) has an invalid sequence or identifier."
            }
        }
    }

    private static func open(_ url: URL, create: Bool = true) throws -> FileHandle {
        let descriptor = Darwin.open(url.path(percentEncoded: false), O_RDWR | O_CLOEXEC | (create ? O_CREAT : 0), S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw posixError() }
        return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    }

    private static func openIfPresent(_ url: URL) throws -> FileHandle? {
        do { return try open(url, create: false) }
        catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return nil }
    }

    private static func tryLock(_ handle: FileHandle) throws -> Bool {
        if flock(handle.fileDescriptor, LOCK_EX | LOCK_NB) == 0 { return true }
        if errno == EWOULDBLOCK { return false }
        throw posixError()
    }

    private func withCoordinator<Result: Sendable>(_ operation: @Sendable () throws -> Result) async throws -> Result {
        let coordinator = try Self.open(root.appending(path: "pool.lock"))
        do {
            // Run the critical section and close the handle before the next suspension.
            while true {
                try Task.checkCancellation()
                if try Self.tryLock(coordinator) { break }
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            return try Self.withHandle(coordinator) { throw error }
        }
        return try Self.withHandle(coordinator, operation: operation)
    }

    private static func lock(_ handle: FileHandle) async throws {
        while true {
            try Task.checkCancellation()
            if try tryLock(handle) { return }
            try await Task.sleep(for: .milliseconds(100))
        }
    }

    private static func withHandle<Result: Sendable>(
        _ handle: FileHandle,
        operation: @Sendable () async throws -> Result
    ) async throws -> Result {
        let result: Swift.Result<Result, any Error>
        do { result = .success(try await operation()) }
        catch { result = .failure(error) }
        return try withHandle(handle) { try result.get() }
    }

    private static func withHandle<Result>(
        _ handle: FileHandle,
        operation: () throws -> Result
    ) throws -> Result {
        let result: Swift.Result<Result, any Error>
        do { result = .success(try operation()) }
        catch { result = .failure(error) }
        do { try handle.close() }
        catch {
            let operationError: (any Error)?
            switch result {
            case .success: operationError = nil
            case .failure(let error): operationError = error
            }
            throw HostExecutionCleanupFailure(operationError: operationError, cleanupError: error)
        }
        return try result.get()
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
}

private extension Swift.Result {
    var failure: Failure? {
        if case .failure(let error) = self { return error }
        return nil
    }
}

/// An operation's result and the failures from releasing what it held.
struct CleanupOutcome<Value: Sendable>: Sendable {
    var value: Result<Value, any Error>
    var cleanupErrors: [any Error] = []
}

/// Failures releasing an execution slot, with any preceding operation failure preserved.
public struct HostExecutionCleanupFailure: Error, LocalizedError {
    public let operationError: (any Error)?
    public let cleanupErrors: [any Error]

    init(operationError: (any Error)?, cleanupErrors: [any Error]) {
        self.operationError = operationError
        self.cleanupErrors = cleanupErrors
    }

    init(operationError: (any Error)?, cleanupError: any Error) {
        self.init(operationError: operationError, cleanupErrors: [cleanupError])
    }

    public var errorDescription: String? {
        let original = operationError.map { "Operation failed: \($0.localizedDescription) " } ?? ""
        let cleanup = cleanupErrors.map(\.localizedDescription).joined(separator: " ")
        return original + "Releasing the execution lock failed: \(cleanup)"
    }
}
