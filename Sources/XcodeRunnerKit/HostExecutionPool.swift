import Darwin
import Foundation
import OSLog

/// The routing label is part of the registration: GitHub must select the queue before sending a job.
package enum RunnerWorkload: String, CaseIterable, Codable, Sendable {
    case simulator = "xcode-runnerkit-simulator"
    case macOS = "xcode-runnerkit-macos"
    case checks = "xcode-runnerkit-checks"

    package var commandName: String {
        switch self {
        case .simulator: "simulator"
        case .macOS: "macos"
        case .checks: "checks"
        }
    }

    package init?(commandName: String) {
        guard let workload = Self.allCases.first(where: { $0.commandName == commandName }) else { return nil }
        self = workload
    }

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

    private static func platform(of destination: String) -> String? {
        destination.split(separator: ",").compactMap { part -> String? in
            let field = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard field.count == 2, field[0] == "platform" || field[0] == "generic/platform" else { return nil }
            return field[1]
        }.first
    }

    package static func isMacDestination(_ destination: String) -> Bool {
        platform(of: destination) == "macOS"
    }

    // A name or ID alone can select a Mac or a Simulator. Let Xcode
    // resolve the platform before deciding whether to request an identity.
    package static func mayTargetMac(_ destination: String) -> Bool {
        guard let platform = platform(of: destination) else { return true }
        return platform.caseInsensitiveCompare("macOS") == .orderedSame
    }

    package func pool(in base: HostExecutionPool) -> HostExecutionPool {
        self == .simulator ? base : HostExecutionPool(root: base.directory, workload: self)
    }

}

/// The service and local pool users must see the same pause when deciding whose turn it is.
package struct RunnerIntake: Codable, Sendable {
    private let hostRoot: URL

    package init(hostRoot: URL) { self.hostRoot = hostRoot }

    package var pausedRecord: URL { hostRoot.appending(path: "paused") }
    package var updatePauseRecord: URL { hostRoot.appending(path: "host-update-pause") }
    package var isUpdating: Bool { FileManager.default.fileExists(atPath: updatePauseRecord.path) }
    package var savedPaused: Bool { FileManager.default.fileExists(atPath: pausedRecord.path(percentEncoded: false)) }
    package var isPaused: Bool { savedPaused || isUpdating }

    package func pausedRecord(for workload: RunnerWorkload) -> URL {
        hostRoot.appending(path: "paused-" + workload.commandName)
    }

    package var pausedWorkloads: Set<RunnerWorkload> {
        Set(RunnerWorkload.allCases.filter { FileManager.default.fileExists(atPath: pausedRecord(for: $0).path(percentEncoded: false)) })
    }

    package func isPaused(for workload: RunnerWorkload) -> Bool {
        isPaused || FileManager.default.fileExists(atPath: pausedRecord(for: workload).path(percentEncoded: false))
    }

    /// A command can open the same Pool through a different symlink. Only the writer knows which host admitted it.
    package enum Work: Codable, Sendable {
        case continuingWork
        case paired(RunnerWorkload, intake: RunnerIntake)
        case standalone(RunnerIntake)

        // Older pool users treat standalone waiters as continuing work. Keep that case on
        // disk and extend its container; only updated readers apply the update pause.
        private enum Record: Codable {
            case continuingWork(intake: RunnerIntake? = nil)
            case paired(RunnerWorkload, intake: RunnerIntake)
        }

        package init(from decoder: any Decoder) throws {
            switch try Record(from: decoder) {
            case .continuingWork(let intake): self = intake.map(Self.standalone) ?? .continuingWork
            case .paired(let workload, let intake): self = .paired(workload, intake: intake)
            }
        }

        package func encode(to encoder: any Encoder) throws {
            let record: Record = switch self {
            case .continuingWork: .continuingWork()
            case .standalone(let intake): .continuingWork(intake: intake)
            case .paired(let workload, let intake): .paired(workload, intake: intake)
            }
            try record.encode(to: encoder)
        }

        var isPaused: Bool {
            switch self {
            case .continuingWork: false
            case .paired(let workload, let intake): intake.isPaused(for: workload)
            case .standalone(let intake): intake.isUpdating
            }
        }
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
    private var updateIntake: RunnerIntake?

    package func respectingHostUpdates(in hostRoot: URL) -> Self {
        var result = self
        result.updateIntake = RunnerIntake(hostRoot: hostRoot)
        return result
    }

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
        // Standalone execution pools have no separate workload limits.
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
        // Only the runner inventory carries waiter identities. The public pool JSON reports counts.
        private enum CodingKeys: String, CodingKey {
            case configuration, activeJobCount, waitingJobCount, admissionWaitingJobCount, sharedVMJobs
        }

        public let configuration: Configuration
        public let activeJobCount: Int
        public let waitingJobCount: Int
        package var waitingJobIDs: [UUID]?
        package var admissionWaitingJobCount: Int?
        package var sharedVMJobs: Int?
        package var usedSlots: Int { activeJobCount + (sharedVMJobs ?? 0) }
        package var freeSlots: Int { max(0, configuration.maximumConcurrentJobs - usedSlots) }
        package var availableSlots: Int { max(0, freeSlots - (admissionWaitingJobCount ?? waitingJobCount)) }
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
        return try readWorkloadStatuses(configuration)
    }

    /// An update pause is saved before this read. Serialize with any admission that started before it.
    package func workloadStatusesForUpdate() async throws -> [RunnerWorkload: Status] {
        guard try configurationForStatus() != nil else { return [:] }
        return try await withCoordinator { _ in
            guard let configuration = try configuration() else { return [:] }
            return try readWorkloadStatuses(configuration)
        }
    }

    private func readWorkloadStatuses(_ configuration: Configuration) throws -> [RunnerWorkload: Status] {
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
        let waiting: [(name: String, id: UUID)]
        do {
            waiting = try entryNames().compactMap { name in
                guard let location = WaiterLocation(name: name), location != .claimed else { return nil }
                let entry = directory.appending(path: name)
                guard try Self.isLocked(entry) else { return nil }
                return (name, try Self.waiterIdentity(in: name, at: entry).id)
            }
        } catch let error as CocoaError where workload != .simulator && error.code == .fileReadNoSuchFile {
            return Status(configuration: configuration, activeJobCount: 0, waitingJobCount: 0)
        }
        // Observe waiters first. A job that takes a slot during the sample can
        // be counted twice, but does not disappear from both counts.
        let slots = try inspectSlots(in: entryNames())
        let admissionWaiting = waiting.count { name, _ in
            WaiterLocation(name: name) == .published && !Self.isPausedWaiter(directory.appending(path: name))
        }
        return Status(configuration: configuration, activeJobCount: slots.activeJobCount, waitingJobCount: waiting.count,
                      waitingJobIDs: waiting.isEmpty ? nil : waiting.map(\.id),
                      admissionWaitingJobCount: admissionWaiting == waiting.count ? nil : admissionWaiting,
                      sharedVMJobs: try sharedVMJobs(configuration)?.count)
    }

    private static func isPausedWaiter(_ file: URL) -> Bool {
        // Status is a sample, without registration locks. A disappearing or partially written
        // record remains conservatively counted as waiting; strict admission validates it.
        guard let data = try? Data(contentsOf: file), !data.isEmpty,
              let work = try? JSONDecoder().decode(RunnerIntake.Work.self, from: data) else { return false }
        return work.isPaused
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

    private enum WaiterLocation {
        case published, retained, claimed

        init?(name: String) {
            if HostExecutionPool.isWaiterName(name) { self = .published }
            else if name.hasPrefix("retained-"), HostExecutionPool.isWaiterName(String(name.dropFirst(9))) { self = .retained }
            else if name.hasPrefix("claimed-"), HostExecutionPool.isWaiterName(String(name.dropFirst(8))) { self = .claimed }
            else { return nil }
        }

        func name(_ canonical: String) -> String {
            switch self {
            case .published: canonical
            case .retained: "retained-" + canonical
            case .claimed: "claimed-" + canonical
            }
        }

        func canonical(_ name: String) -> String {
            switch self {
            case .published: name
            case .retained: String(name.dropFirst(9))
            case .claimed: String(name.dropFirst(8))
            }
        }
    }

    /// Reads saved settings without creating the pool.
    public func configuration() throws -> Configuration? {
        if workload != .simulator {
            guard var shared = try HostExecutionPool(directory: root).configuration(),
                  shared.macOSJobs != nil || shared.checkJobs != nil else { return nil }
            shared.maximumConcurrentJobs = shared.limit(for: workload)
            return shared
        }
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
    /// ConfigurationCleanupFailure preserves the saved settings if cleanup fails.
    @discardableResult
    public func configure(
        maximumConcurrentJobs: Int? = nil, simulatorRetention: SimulatorRetention? = nil
    ) async throws -> Configuration {
        try await configure(.init(maximumConcurrentJobs: maximumConcurrentJobs, simulatorRetention: simulatorRetention))
    }

    @discardableResult
    package func configureHosted(
        _ update: ConfigurationUpdate = .init(), defaultMaximum: Int? = nil,
        isolation: isolated (any Actor)? = #isolation,
        onSave: (Configuration?, Configuration) -> Void = { _, _ in }
    ) async throws -> Configuration {
        try await configure(update, hosted: true, defaultMaximum: defaultMaximum, isolation: isolation, onSave: onSave)
    }

    @discardableResult
    package func configure(
        _ update: ConfigurationUpdate, executableURL: URL = URL(filePath: "/usr/bin/xcrun"),
        hosted: Bool = false, defaultMaximum: Int? = nil,
        isolation: isolated (any Actor)? = #isolation,
        onSave: (Configuration?, Configuration) -> Void = { _, _ in }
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
                simulatorRetention: update.simulatorRetention ?? current?.simulatorRetention ?? .idleTimeout(minutes: 20)
            )
            saved.macOSJobs = update.macOSJobs ?? current?.macOSJobs ?? (hosted ? 0 : nil)
            saved.checkJobs = update.checkJobs ?? current?.checkJobs ?? (hosted ? 0 : nil)
            saved.vmCount = update.vmCount ?? current?.vmCount
            saved.shareSimulatorSlots = update.shareSimulatorSlots ?? current?.shareSimulatorSlots
            try saved.validate()
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            try encoder.encode(saved).write(to: directory.appending(path: "configuration.json"), options: .atomic)
            onSave(current, saved)
        } catch {
            return try Self.withHandle(coordinator) { throw error }
        }
        var cleanupErrors: [any Error] = []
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
        try await withLocalSlot { _ in try await operation() }
    }

    /// Only the current process holds this slot.
    package func withLocalSlot<Result: Sendable>(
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
        requestedAt: Date, operation: @Sendable (HostExecutionContext?) async -> Value
    ) async -> CleanupOutcome<Value> {
        guard updateIntake != nil else {
            return await slotOutcomeWithDescriptor(requestedAt: requestedAt) { _ in await operation(nil) }
        }
        let slot = await slotOutcomeWithDescriptor(requestedAt: requestedAt) { descriptor in
            let marker: FileHandle
            let token: String
            do { (marker, token) = try await Self.openExecutionContext(slot: descriptor, kind: .localBuild) }
            catch { return CleanupOutcome<Value>(value: .failure(error)) }
            let context = HostExecutionContext.slot(kind: .localBuild, token: token, poolDirectory: root)
            var outcome = CleanupOutcome(value: .success(await operation(context)))
            do { try marker.close() } catch { outcome.cleanupErrors.append(error) }
            return outcome
        }
        switch slot.value {
        case .success(var operation):
            operation.cleanupErrors.append(contentsOf: slot.cleanupErrors)
            return operation
        case .failure(let error):
            return CleanupOutcome(value: .failure(error), cleanupErrors: slot.cleanupErrors)
        }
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

    /// Darwin drops close-on-fork descriptors before applying even explicit spawn actions.
    /// Permit inheritance only for the worker launch, then protect the parent's copy again.
    package enum SlotInheritance: Sendable {
        case localOnly
        case worker

        package func apply(to descriptor: Int32) throws {
            let flags = self == .localOnly ? FD_CLOEXEC | FD_CLOFORK : FD_CLOEXEC
            guard fcntl(descriptor, F_SETFD, flags) == 0 else { throw HostExecutionPool.posixError() }
        }
    }

    /// An execution slot held while a runner receives a checkout and runs the CLI.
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

    /// Keeps a request and its queue order between client retries, including while unpublished.
    /// Dropping the handle releases ownership. Admission and registration remove abandoned records.
    package struct WaitingJob: Sendable {
        package enum Publication: Sendable { case published, retained }
        fileprivate let waiter: Waiter
        fileprivate let ownership: FileHandle
        package var identifier: String { waiter.url.lastPathComponent }

        /// Withdraw this waiter even if an admission attempt still holds a copy of its handle.
        package func withdraw() throws {
            guard let file = try currentFile() else { return }
            try HostExecutionPool.removeWaiter(file)
        }

        /// Older pool readers only see published names. A claimed waiter belongs to the ongoing
        /// acceptance attempt and is returned to the queue only if that attempt does not finish.
        @discardableResult package func setPublication(_ publication: Publication) throws -> Bool {
            try relocate(publication, includingClaimed: false)
        }

        @discardableResult package func returnToQueue(_ publication: Publication) throws -> Bool {
            try relocate(publication, includingClaimed: true)
        }

        private func currentFile() throws -> URL? {
            var info = stat()
            guard fstat(ownership.fileDescriptor, &info) == 0 else { throw HostExecutionPool.posixError() }
            guard info.st_nlink != 0 else { return nil }
            do { return try HostExecutionPool.slotFile(ownership.fileDescriptor) }
            catch let error as NSError where error.domain == NSPOSIXErrorDomain && error.code == Int(ENOENT) { return nil }
        }

        private func relocate(_ publication: Publication, includingClaimed: Bool) throws -> Bool {
            guard let current = try currentFile() else { return false }
            guard let location = WaiterLocation(name: current.lastPathComponent) else {
                throw ConfigurationError.invalidStoredWaiter(current)
            }
            if location == .claimed, !includingClaimed { return false }
            let desired: WaiterLocation = publication == .published ? .published : .retained
            let target = current.deletingLastPathComponent().appending(path: desired.name(waiter.url.lastPathComponent))
            guard current != target else { return false }
            if renamex_np(current.path, target.path, UInt32(RENAME_EXCL)) == 0 { return true }
            if errno == ENOENT { return false }
            throw HostExecutionPool.posixError()
        }
    }

    package func enqueue(requestedAt: Date, id: UUID = UUID(), work: RunnerIntake.Work = .continuingWork,
                         publication: WaitingJob.Publication = .published) async throws -> WaitingJob {
        let (waiter, ownership) = try await registerWaiter(requestedAt: requestedAt, id: id, work: work, publication: publication)
        return WaitingJob(waiter: waiter, ownership: ownership)
    }

    /// Paired acceptance keeps ownership until the client receives its receipt, so a failed
    /// attempt can return the original waiter to its original place.
    package func reserve(_ job: WaitingJob, preservingWaiter: Bool = false) async throws -> Reservation? {
        try await claimSlot(for: job.waiter, preservingWaiter: preservingWaiter)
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
        let (marker, token) = try await openExecutionContext(slot: slot, kind: .gitHub)
        return try await withHandle(marker) { try await operation(token) }
    }

    private static func openExecutionContext(slot: Int32, kind: HostExecutionContext.SlotKind) async throws -> (FileHandle, String) {
        let file = try slotFile(slot)
        let name = file.deletingPathExtension().lastPathComponent
        // Keep the existing file and GitHub token format: installed job supervisors also read these records.
        let marker = try open(file.deletingLastPathComponent().appending(path: "github-" + name))
        let token = (kind == .localBuild ? "local:" : "") + UUID().uuidString
        do {
            // The caller already holds the unique slot lock. Publish its new token before marking it active.
            try marker.truncate(atOffset: 0)
            try marker.write(contentsOf: Data(token.utf8))
            try await lock(marker)
            return (marker, name + ":" + token)
        } catch {
            return try withHandle(marker) { throw error }
        }
    }

    package func hasGitHubJob(_ value: String) throws -> Bool {
        try hasExecutionContext(value, kind: .gitHub)
    }

    private func hasExecutionContext(_ value: String, kind: HostExecutionContext.SlotKind) throws -> Bool {
        let parts = value.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, Self.isSlotName(String(parts[0])), kind.accepts(String(parts[1])),
              try Self.isLocked(directory.appending(path: String(parts[0]) + ".lock")),
              let marker = try Self.openIfPresent(directory.appending(path: "github-" + parts[0])) else { return false }
        return try Self.withHandle(marker) {
            if flock(marker.fileDescriptor, LOCK_SH | LOCK_NB) == 0 { return false }
            guard errno == EWOULDBLOCK else { throw Self.posixError() }
            return try marker.readToEnd() == Data(parts[1].utf8)
        }
    }

    private static func isSlotName(_ name: String) -> Bool {
        guard let index = Int(name.dropFirst(5)), index >= 0 else { return false }
        return name == "slot-\(index)"
    }

    /// An executing local build can still submit nested work. Let it finish before stopping intake.
    package func hasLocalBuildsForUpdate() throws -> Bool {
        for workload in RunnerWorkload.allCases {
            let pool = workload.pool(in: self)
            let entries: [String]
            do { entries = try pool.entryNames() }
            catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == CocoaError.fileReadNoSuchFile.rawValue { continue }
            for entry in entries where entry.hasPrefix("github-slot-") {
                let name = String(entry.dropFirst(7))
                guard Self.isSlotName(name), let marker = try Self.openIfPresent(pool.directory.appending(path: entry)) else { continue }
                let token = try Self.withHandle(marker) {
                    String(decoding: try marker.readToEnd() ?? Data(), as: UTF8.self)
                }
                if try pool.hasExecutionContext(name + ":" + token, kind: .localBuild) { return true }
            }
        }
        return false
    }

    package func workloadForLocalBuild(_ token: String) throws -> RunnerWorkload? {
        try RunnerWorkload.allCases.first { try $0.pool(in: self).hasExecutionContext(token, kind: .localBuild) }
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
        guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { throw Self.posixError() }
        try SlotInheritance.localOnly.apply(to: descriptor)
    }

    // The runner owns the guest lock through teardown, including boot and idle time. The job
    // lock protects a GitHub handoff from preemption. Both survive a live change of sharing mode.
    package struct VMReservation: Sendable {
        fileprivate let handle: FileHandle
        fileprivate var maintenance: FileHandle? = nil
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
        try await withCoordinator { _ in
            guard let configuration = try configuration(), number <= (configuration.vmCount ?? 0) else { return nil }
            if let jobs = try sharedVMJobs(configuration) {
                let native = try inspectSlots(in: entryNames()).activeJobCount
                let occupied = try forJob ? jobs.count : Set(guestNumbers()).union(jobs).count
                guard native + occupied < configuration.maximumConcurrentJobs else { return nil }
            }
            let name = forJob ? "vm-job-\(number).lock" : "vm-guest-\(number).lock"
            let handle = try Self.open(directory.appending(path: name))
            guard try Self.tryLock(handle) else { return nil }
            return VMReservation(handle: handle)
        }
    }

    package func configurationForVMMaintenance() throws -> Configuration {
        guard let configuration = try configuration() else {
            throw ConfigurationError.notConfigured(directory: directory)
        }
        if workload == .simulator, configuration.shareSimulatorSlots == true,
           configuration.maximumConcurrentJobs == 0 { throw ConfigurationError.disabled(directory) }
        return configuration
    }

    /// Verification uses the same guest and sharing locks even when public job admission is off.
    /// The job lock prevents a new Simulator reservation from reclaiming a verification guest.
    /// The caller has retired this slot before requesting capacity from other idle guests.
    package func reserveVMForMaintenance(_ number: Int, whileRequested: @Sendable () async throws -> Bool = { true }) async throws -> VMReservation? {
        guard try await whileRequested() else { return nil }
        let job = try await withCoordinator { _ throws -> FileHandle? in
            let configuration = try configurationForVMMaintenance()
            if let jobs = try sharedVMJobs(configuration) {
                let entries = try entryNames()
                let native = try inspectSlots(in: entries).activeJobCount
                let waiting = try inspectWaiters(in: entries, removingAbandoned: true).count
                guard native + jobs.count + waiting < configuration.maximumConcurrentJobs else { return nil }
            }
            let job = try Self.open(directory.appending(path: "vm-job-\(number).lock"))
            guard try Self.tryLock(job) else { return nil }
            return job
        }
        guard let job else { return nil }
        // A protected job requests the normal idle-guest handoff before its own VM starts.
        // Count that reservation in warm-guest admission so it cannot be repeatedly overtaken.
        while true {
            try Task.checkCancellation()
            guard try await whileRequested() else { return nil }
            let reservation = try await withCoordinator { _ throws -> VMReservation? in
                let configuration = try configurationForVMMaintenance()
                if let jobs = try sharedVMJobs(configuration) {
                    let native = try inspectSlots(in: entryNames()).activeJobCount
                    let occupied = try Set(guestNumbers()).union(jobs).subtracting([number]).count
                    guard native + occupied < configuration.maximumConcurrentJobs else { return nil }
                }
                let guest = try Self.open(directory.appending(path: "vm-guest-\(number).lock"))
                guard try Self.tryLock(guest) else { return nil }
                return VMReservation(handle: guest, maintenance: job)
            }
            if let reservation { return reservation }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    // A Simulator reservation requests the handoff. Prefer keeping the lowest-numbered idle guests.
    package func excessVMs() async throws -> [Int] {
        try await withCoordinator { _ in
            guard let configuration = try configuration(), let jobs = try sharedVMJobs(configuration) else { return [] }
            let native = try inspectSlots(in: entryNames()).activeJobCount
            let keep = max(0, configuration.maximumConcurrentJobs - native - jobs.count)
            return try Array(guestNumbers().filter { !jobs.contains($0) }.dropFirst(keep))
        }
    }

    private func claimSlot(for waiter: Waiter?, preservingWaiter: Bool = false) async throws -> Reservation? {
        // A full pool or an earlier waiter does not need another turn at the
        // coordinator. Repeat the admission decision under the lock before claiming.
        if let waiter {
            try Task.checkCancellation()
            guard try mayClaimSlot(for: waiter) else { return nil }
        }
        return try await withCoordinator { _ in
            guard updateIntake?.isUpdating != true else { return nil }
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
            if let waiter {
                guard waiters.prefix(free).contains(where: { $0.url.lastPathComponent == waiter.url.lastPathComponent }) else { return nil }
            } else if waiters.count >= free { return nil }
            let handle = try Self.open(directory.appending(path: "slot-\(slots.availableIndex).lock"))
            do {
                if try Self.tryLock(handle) {
                    if let waiter {
                        if preservingWaiter {
                            let claimed = waiter.url.deletingLastPathComponent().appending(path: WaiterLocation.claimed.name(waiter.url.lastPathComponent))
                            if renamex_np(waiter.url.path, claimed.path, UInt32(RENAME_EXCL)) != 0 {
                                if errno != ENOENT { throw Self.posixError() }
                                try handle.close()
                                return nil
                            }
                        } else { try Self.removeWaiter(waiter.url) }
                        recordSlot(for: waiter, index: slots.availableIndex)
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
    private var admissionsFile: URL { directory.appending(path: "slot-admissions.jsonl") }

    /// Includes commands that use the pool directly without submitting a run to the host.
    @concurrent package func latestAdmission() async throws -> Date? {
        var latest: Date?
        for kind in RunnerWorkload.allCases {
            let url = kind.pool(in: self).admissionsFile
            do {
                if let date = try url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   date > (latest ?? .distantPast) { latest = date }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                continue
            }
        }
        return latest
    }

    private func recordSlot(for waiter: Waiter, index: Int) {
        struct Admission: Encodable {
            let requestedAt: Date
            let slotAcquiredAt = Date()
            let waiter: String
            let slot: Int
            let reason = "oldestEligible"
        }
        let url = admissionsFile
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
        let requestedAt: Date
        let sequence: Int
        let url: URL
    }

    private func registerWaiter(requestedAt: Date, id: UUID = UUID(), work: RunnerIntake.Work = .continuingWork,
                                publication: WaitingJob.Publication = .published) async throws -> (waiter: Waiter, ownership: FileHandle) {
        let admission: RunnerIntake.Work
        if case .continuingWork = work, let updateIntake { admission = .standalone(updateIntake) }
        else { admission = work }
        return try await withCoordinator { coordinator in
            guard try configuration() != nil else { throw ConfigurationError.notConfigured(directory: directory) }
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let previousSequence = try inspectWaiters(in: entryNames(), removingAbandoned: true, includingPaused: true)
                .map(\.sequence).max() ?? -1
            let sequence = try allocateWaiterSequence(after: previousSequence, coordinator: coordinator)
            let url = directory.appending(path: "waiter-\(sequence)-\(id.uuidString).lock")
            let location: WaiterLocation = publication == .published ? .published : .retained
            let stored = directory.appending(path: location.name(url.lastPathComponent))
            let handle = try Self.open(stored)
            do {
                guard try Self.tryLock(handle) else {
                    throw NSError(domain: NSPOSIXErrorDomain, code: Int(EAGAIN))
                }
                if case .continuingWork = admission {} else {
                    try handle.write(contentsOf: JSONEncoder().encode(admission))
                }
                try FileManager.default.setAttributes([.modificationDate: requestedAt], ofItemAtPath: stored.path)
                return (Waiter(requestedAt: requestedAt, sequence: sequence, url: url), handle)
            } catch {
                return try Self.withHandle(handle) { throw error }
            }
        }
    }

    /// The coordinator is already held. Its inode remains unchanged for older CLI processes.
    private func allocateWaiterSequence(after observed: Int, coordinator handle: FileHandle) throws -> Int {
        let file = root.appending(path: "pool.lock")
        let bytes = try handle.read(upToCount: 32) ?? Data()
        let values: [Int?] = (0..<2).map { index in
            let offset = index * 16
            guard bytes.count >= offset + 16 else { return nil }
            return bytes.withUnsafeBytes { buffer in
                let value = UInt64(littleEndian: buffer.loadUnaligned(fromByteOffset: offset, as: UInt64.self))
                let inverse = UInt64(littleEndian: buffer.loadUnaligned(fromByteOffset: offset + 8, as: UInt64.self))
                guard value == ~inverse else { return nil }
                return Int(exactly: value)
            }
        }
        if bytes.count >= 16, values.allSatisfy({ $0 == nil }) {
            throw CocoaError(.fileReadCorruptFile, userInfo: [NSFilePathErrorKey: file.path])
        }
        let previous = max(observed, values.compactMap { $0 }.max() ?? -1)
        let (sequence, overflow) = previous.addingReportingOverflow(1)
        guard !overflow else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(EOVERFLOW)) }
        // Keep the newest complete record while replacing the older one. A short write
        // leaves either its old value, the new value, or an invalid pair; the other survives.
        let index = (values[0] ?? -1) <= (values[1] ?? -1) ? 0 : 1
        let value = UInt64(sequence)
        let words = [value.littleEndian, (~value).littleEndian]
        let data = words.withUnsafeBufferPointer { Data(buffer: $0) }
        try handle.seek(toOffset: UInt64(index * 16))
        try handle.write(contentsOf: data)
        return sequence
    }

    private func inspectWaiters(in entries: [String], removingAbandoned: Bool, includingPaused: Bool = false) throws -> [Waiter] {
        var waiters: [Waiter] = []
        for name in entries {
            guard let location = WaiterLocation(name: name) else { continue }
            let entry = directory.appending(path: name)
            // Cancellation can remove a record after the directory listing.
            guard let handle = try Self.openIfPresent(entry) else { continue }
            try Self.withHandle(handle) {
                if try !Self.isLocked(handle) {
                    if removingAbandoned { try Self.removeWaiter(entry) }
                } else {
                    if !includingPaused, location != .published { return }
                    let sequence = try Self.waiterIdentity(in: name, at: entry).sequence
                    var info = stat()
                    guard fstat(handle.fileDescriptor, &info) == 0 else { throw Self.posixError() }
                    if !includingPaused, info.st_size > 0 {
                        let work = try JSONDecoder().decode(RunnerIntake.Work.self, from: handle.readToEnd() ?? Data())
                        if work.isPaused { return }
                    }
                    let modified = info.st_mtimespec
                    let date = Date(timeIntervalSince1970: Double(modified.tv_sec) + Double(modified.tv_nsec) / 1e9)
                    waiters.append(Waiter(requestedAt: date, sequence: sequence, url: entry))
                }
            }
        }
        return waiters.sorted {
            return ($0.requestedAt, $0.sequence) < ($1.requestedAt, $1.sequence)
        }
    }

    private static func waiterIdentity(in name: String, at url: URL) throws -> (sequence: Int, id: UUID) {
        let canonical = WaiterLocation(name: name)?.canonical(name) ?? name
        let parts = canonical.dropFirst(7).dropLast(5).split(separator: "-", maxSplits: 1)
        guard parts.count == 2, let sequence = Int(parts[0]), sequence >= 0,
              let id = UUID(uuidString: String(parts[1])) else {
            throw ConfigurationError.invalidStoredWaiter(url)
        }
        return (sequence, id)
    }

    private static func removeWaiter(_ url: URL) throws {
        do { try FileManager.default.removeItem(at: url) }
        catch let error as CocoaError where error.code == .fileNoSuchFile { }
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
            case .invalidStoredWaiter(let url):
                return "The waiting record at \(url.path(percentEncoded: false)) has an invalid sequence or identifier."
            }
        }
    }

    private static func open(_ url: URL, create: Bool = true) throws -> FileHandle {
        let flags = O_RDWR | O_CLOEXEC | O_CLOFORK | (create ? O_CREAT : 0)
        let descriptor = Darwin.open(url.path(percentEncoded: false), flags, S_IRUSR | S_IWUSR)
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

    private func withCoordinator<Result: Sendable>(_ operation: @Sendable (FileHandle) throws -> Result) async throws -> Result {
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
        return try Self.withHandle(coordinator) { try operation(coordinator) }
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

    package init(operationError: (any Error)?, cleanupError: any Error) {
        self.init(operationError: operationError, cleanupErrors: [cleanupError])
    }

    public var errorDescription: String? {
        let original = operationError.map { "Operation failed: \($0.localizedDescription) " } ?? ""
        let cleanup = cleanupErrors.map(\.localizedDescription).joined(separator: " ")
        return original + "Releasing the execution lock failed: \(cleanup)"
    }
}
