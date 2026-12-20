import CompilerCacheKit
import Darwin
import Foundation
import Observation
import SecretsManagerKit
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostService
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM

@MainActor @Observable
final class PublicRunnerControls {
    struct Paused: Error {}
    let installation: HostInstallation
    private(set) var isPaused: Bool
    private(set) var receipt: PublicRunnerChange.Receipt?

    let pinnedRepositoryID: Int?
    private(set) var repositories: [GitHubRepository] = []
    private(set) var receivedPlan = false
    var incompatibleManager = false
    var managerChanged = false
    var usesLegacyPin: Bool { hostedCount == nil && pinnedRepositoryID != nil }
    var repositoryIDs: Set<Int> {
        if usesLegacyPin, let pinnedRepositoryID { return [pinnedRepositoryID] }
        return Set(repositories.map(\.id))
    }

    func updateRepositories(_ selected: [GitHubRepository]) {
        let eligible = selected.filter {
            RepositoryScope($0) == .publicRunners && (pinnedRepositoryID == nil || $0.id == pinnedRepositoryID)
        }
        if repositories != eligible { repositories = eligible }
        receivedPlan = true
    }

    let storage: VMStorage?
    var activeSlots: Set<Int> = []
    var memoryPressure: Int32?
    var hostedCount: Int?
    weak var host: HostSettingsModel?
    var vmCount: Int {
        if let hostedCount, let host { return min(hostedCount, host.maximumVMCount) }
        return hostedCount ?? storage?.vmCount ?? 1
    }
    var vmPauseFile: URL { installation.hostRoot.appending(path: "public-vm-paused") }
    func attach(to settings: HostSettingsModel, count: Int) {
        host = settings
        hostedCount = count
        isPaused = FileManager.default.fileExists(atPath: vmPauseFile.path)
    }
    var shouldDrain: Bool {
        host?.hasAcceptedRestart == true || host?.isPaused == true || isPaused || storage?.pending != nil || incompatibleManager || managerChanged
    }

    init(installation: HostInstallation, storage: VMStorage? = nil, pinnedRepositoryID: Int? = nil) {
        self.pinnedRepositoryID = pinnedRepositoryID
        self.storage = storage
        self.installation = installation
        isPaused = installation.isPaused()
    }

    func apply(_ change: PublicRunnerChange) async {
        guard receipt?.id != change.id else { return }
        do {
            var remaining: Set<Int>?
            switch change.operation {
            case .checkNativeRunners(let ids):
                let installation = installation
                // A native installer can hold the lock across network requests. Keep reporting VM status.
                remaining = try await HostLink.within(PairedMacs.settingsInterval) {
                    try await installation.withStorageLock {
                        guard let native = try Self.nativeRepositoryIDs(in: installation) else {
                            throw HostSettingsError("The public VM service cannot verify native runner removal.")
                        }
                        return native.intersection(ids)
                    }
                }
            case .setPaused(let paused):
                if hostedCount != nil {
                    if paused { try Data().write(to: vmPauseFile, options: .atomic) }
                    else {
                        do { try FileManager.default.removeItem(at: vmPauseFile) }
                        catch CocoaError.fileNoSuchFile {}
                    }
                } else { try installation.savePaused(paused) }
                isPaused = paused
            case .setVMCount(let count):
                guard let storage else { throw HostSettingsError("VM settings are unavailable.") }
                try storage.setVMCount(count)
            case .saveStorage(let path):
                guard let storage else { throw HostSettingsError("VM storage is unavailable.") }
                try storage.request(path)
            }
            receipt = .init(id: change.id, error: nil, nativeRepositoryIDs: remaining)
        } catch {
            receipt = .init(id: change.id, error: error.localizedDescription)
        }
    }

    // The service holds the native service lock. Only the paired manager needs these IDs.
    // A legacy registration without an ID or an unreadable folder cannot prove absence.
    private nonisolated static func nativeRepositoryIDs(in installation: HostInstallation) throws -> Set<Int>? {
        try installation.storage()?.requireAvailableParent()
        let scan = try installation.runnerDirectories()
        guard scan.unreadable.isEmpty else { return nil }
        var ids = Set<Int>()
        for directory in scan.directories where try !directory.isRemoved() {
            for marker in try [directory.incompleteInstallationOwner(), directory.unregisteringRepository()] {
                if let marker {
                    guard let id = Int(marker) else { return nil }
                    ids.insert(id)
                }
            }
            if let job = try directory.jobRegistration() {
                ids.insert(job.repositoryID)
            } else if try directory.hasRegistration() {
                return nil
            }
        }
        return ids
    }

    func checkAdmission(slot: Int = 1) throws {
        try Task.checkCancellation()
        if shouldDrain || slot > vmCount { throw Paused() }
        // A saved reduction takes effect even while the service is cleaning up retired Simulators.
        if let host, slot > (try host.pool.configuration()?.vmCount ?? 0) { throw Paused() }
    }

    func reportedState(_ state: RunnerServiceState) -> RunnerServiceState {
        if storage?.isCopying == true { return .init(rawValue: "Moving storage") }
        guard shouldDrain else { return state }
        return state == .running || state == .startingJob || state == .finishing ? .finishing : .paused
    }
}

#if arch(arm64)
@available(macOS 27, *)
@MainActor @Observable final class PublicVMSlot {
    let number: Int
    let controls: PublicRunnerControls
    var state: RunnerServiceState = .preparingVM
    weak var worker: VMWorker?
    var failure: String?
    var activeSets: [Int: GitHubRunnerScaleSet] = [:]
    private(set) var registered: Set<Int> = []
    var dispatchFailure: (any Error)?
    var retryCleanupAfter: [Int: ContinuousClock.Instant] = [:]
    var problems: [Int: String] = [:]
    private(set) var serving: String?
    private(set) var claimed: Int?
    private let beginActivity: RunActivity.Begin
    private var jobActivity: RunActivity?
    private var jobReservation: HostExecutionPool.VMReservation?
    var consumed: Bool { jobActivity != nil }
    var readyRepositories = Set<Int>()
    func isReady(for id: Int) -> Bool {
        !draining && !listenerEnded && !consumed && claimed == nil && state == .waitingForJob &&
            readyRepositories.contains(id) && problems[id] == nil
    }
    var listening: Set<Int> = []
    var listenerEnded = false
    var desired: Set<Int> { controls.managerChanged || number > controls.vmCount ? [] : controls.repositoryIDs }

    // Cleanup touches only the manager and session records. Only a listener reopening the
    // same registration needs to wait for it. Shutdown joins every outstanding deletion.
    private(set) var retirements: [Int: Task<Void, Never>] = [:]

    func reconcile(retire: @escaping @MainActor (Int) async throws -> Void) {
        let selected = desired
        let obsolete = registered.subtracting(selected)
        problems = problems.filter { selected.contains($0.key) || obsolete.contains($0.key) }
        for id in obsolete where !listening.contains(id) && retirements[id] == nil {
            if let retry = retryCleanupAfter[id], retry > .now { continue }
            retirements[id] = Task {
                defer { retirements[id] = nil }
                guard !desired.contains(id) else { return }
                do { try await retire(id) }
                catch {
                    retryCleanupAfter[id] = .now.advanced(by: .seconds(60))
                    problems[id] = error.localizedDescription
                }
            }
        }
    }

    func finishRetirements() async {
        for task in retirements.values { await task.value }
    }

    /// Keep the guest's only slot occupied until each repository has queued its initial demand.
    static func listen(
        to repositories: Set<Int>, pool: HostExecutionPool,
        _ listen: @escaping @MainActor @Sendable (Int, @Sendable () -> Void) async throws -> Void
    ) async throws {
        let reservation = repositories.count > 1 ? try await pool.reserveAvailableSlot() : nil
        let (reads, completed) = AsyncStream<Int>.makeStream()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for id in repositories {
                group.addTask {
                    defer { completed.yield(id) }
                    try await listen(id) { completed.yield(id) }
                }
            }
            try await reservation?.withDescriptor { _ in
                do {
                    try await HostLink.within(.seconds(3)) {
                        var remaining = repositories
                        for await id in reads {
                            remaining.remove(id)
                            if remaining.isEmpty { break }
                        }
                    }
                } catch HostLinkError.timedOut {
                    // A stalled connection can still offer work to an idle guest later.
                }
            }
            completed.finish()
            try await group.waitForAll()
        }
    }

    /// All listeners for this slot compete for one preflighted guest. A withdrawn offer leaves it reusable.
    func claim(_ id: Int, name: String) async throws {
        let reservation: HostExecutionPool.VMReservation?
        if let pool = controls.host?.pool {
            guard let job = try await pool.reserveVM(number, forJob: true) else { throw PublicRunnerControls.Paused() }
            reservation = job
        } else { reservation = nil }
        try controls.checkAdmission(slot: number)
        guard !listenerEnded, !consumed, claimed == nil, controls.repositoryIDs.contains(id) else { throw PublicRunnerControls.Paused() }
        jobReservation = reservation
        claimed = id
        controls.activeSlots.insert(number)
        serving = name
        state = .startingJob
    }

    func consume(_ id: Int) throws {
        guard claimed == id, !consumed else { throw PublicRunnerControls.Paused() }
        jobActivity = RunActivity(beginActivity)
    }

    func release() {
        if !consumed { jobReservation = nil }
        claimed = nil
        controls.activeSlots.remove(number)
        serving = nil
        state = consumed ? .preparingVM : .waitingForJob
    }

    func withFreshGuest(_ operation: () async throws -> Void) async rethrows {
        listenerEnded = false
        dispatchFailure = nil
        release()
        state = .preparingVM
        // A job consumes the guest until the worker has stopped and discarded its files.
        defer { jobActivity = nil; jobReservation = nil }
        try await operation()
    }

    /// Hold the guest reservation until the worker has stopped, including a cancelled preflight.
    func runIfAvailable(_ operation: @escaping @MainActor @Sendable () async throws -> Void) async throws {
        guard let pool = controls.host?.pool else { return try await withFreshGuest(operation) }
        guard let guest = try await pool.reserveVM(number, forJob: false) else {
            state = .waitingForSlot
            try await Task.sleep(for: .seconds(1))
            return
        }
        defer { withExtendedLifetime(guest) {} }
        try await withFreshGuest {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await operation() }
                group.addTask { try await self.waitForSimulator(in: pool) }
                defer { group.cancelAll() }
                _ = try await group.next()
                group.cancelAll()
                do { try await group.waitForAll() }
                catch is CancellationError { try Task.checkCancellation() }
            }
        }
    }

    private func waitForSimulator(in pool: HostExecutionPool) async throws {
        while true {
            try await Task.sleep(for: .milliseconds(250))
            guard claimed == nil, !consumed else { continue }
            do {
                guard try await pool.excessVMs().contains(number) else { continue }
            } catch {
                guard claimed == nil, !consumed else { continue }
                listenerEnded = true
                throw error
            }
            // A claim may have won the coordinator while the check was suspended.
            guard claimed == nil, !consumed else { continue }
            listenerEnded = true
            return
        }
    }

    init(_ number: Int, controls: PublicRunnerControls, beginActivity: @escaping RunActivity.Begin = RunActivity.begin) {
        self.number = number
        self.controls = controls
        self.beginActivity = beginActivity
    }

    var suffix: String { number == 1 ? "" : "-\(number)" }
    static func directoryName(_ slot: Int) -> String { VMGuestInfo.directoryName(slot) }
    var draining: Bool { controls.shouldDrain || number > controls.vmCount }

    // A GitHub session is short-lived. The scale set survives between sessions and across crashes.
    func registration(at file: URL) -> URL { file.appendingPathExtension("registered") }

    func restoreRegistrations(in root: URL, pairing: UUID, image: URL) throws {
        let prefix = PublicRunnerStatus.listenerName(pairing: pairing, slot: number) + "-"
        if number == 1 {
            // Before movable storage the pinned listener kept its session beside the image.
            for file in try FileManager.default.contentsOfDirectory(atPath: image.path) where file.hasPrefix("Session-") {
                guard let id = Int(file.dropFirst("Session-".count).dropLast(".json".count)), id > 0,
                      file == "Session-\(id).json" else { continue }
                if let pinned = controls.pinnedRepositoryID, id != pinned { continue }
                let session = root.appending(path: "\(prefix)\(id).json")
                if !FileManager.default.fileExists(atPath: session.path) {
                    try FileManager.default.moveItem(at: image.appending(path: file), to: session)
                }
            }
        }
        for file in try FileManager.default.contentsOfDirectory(atPath: root.path) where file.hasPrefix(prefix) {
            // The first slot on an older pinned runner persisted only the session file.
            let suffix = file.hasSuffix(".json.registered") ? ".json.registered" : ".json"
            guard let id = Int(file.dropFirst(prefix.count).dropLast(suffix.count)), id > 0,
                  file == "\(prefix)\(id)\(suffix)" else { continue }
            if let pinned = controls.pinnedRepositoryID, id != pinned { continue }
            try markRegistration(id, at: root.appending(path: "\(prefix)\(id).json"))
        }
    }

    func markRegistration(_ id: Int, at file: URL) throws {
        guard !registered.contains(id) else { return }
        try Data().write(to: registration(at: file), options: .atomic)
        registered.insert(id)
    }

    func retire(repositoryID: Int, file: URL, removeByName: () async throws -> Void) async throws {
        // A deselected repository can no longer renew its credentials on this Mac.
        if let set = activeSets[repositoryID], controls.repositoryIDs.contains(repositoryID) {
            try await set.removeScaleSet()
        } else if (number == 1 && controls.usesLegacyPin) || registered.contains(repositoryID) {
            try await removeByName()
        } else {
            return
        }
        for record in [file, registration(at: file)] {
            do { try FileManager.default.removeItem(at: record) }
            catch CocoaError.fileNoSuchFile {}
        }
        registered.remove(repositoryID)
        activeSets[repositoryID] = nil
        problems[repositoryID] = nil
        retryCleanupAfter[repositoryID] = nil
    }

    var report: PublicRunnerStatus.Slot? {
        let current = state == .startingJob && worker?.workerStarted == true ? .running : state
        let busy = current == .running || current == .startingJob
        let cleanup = problems.filter { registered.contains($0.key) && !desired.contains($0.key) }
            .map { "Repository \($0.key) cleanup: \($0.value)" }.sorted()
        if (number > controls.vmCount || controls.repositoryIDs.isEmpty) && !busy && failure == nil && cleanup.isEmpty { return nil }
        let unavailable = !busy && !controls.repositoryIDs.isEmpty && controls.repositoryIDs.allSatisfy { problems[$0] != nil }
        let status: RunnerServiceState = if failure != nil || (!cleanup.isEmpty && !busy) || (unavailable && !draining) { .init(rawValue: "Needs attention") }
        else if draining { busy ? .finishing : .paused }
        else { current }
        let issues = [failure, controls.pinnedRepositoryID.flatMap { problems[$0] }].compactMap { $0 } + cleanup
        let error = issues.isEmpty ? nil : issues.joined(separator: "\n")
        return .init(number: number, state: status, guest: worker?.guest, error: error, repository: serving)
    }
}

@available(macOS 27, *)
extension VMImage {
    static func serve(initial: URL, repositoryID: Int?) async throws {
        let installation = HostInstallation()
        let fd = open(installation.ownershipLock.path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            throw HostSettingsError("Stop the native service before serving public VMs on this Mac.")
        }
        let store = KeychainSecretStore.managingHost(hostRoot: installation.hostRoot)
        let manager = try HostManagement.dedicatedManager(in: store)
        let path = VMDeployment.storageRecord(initial, repositoryID: repositoryID, pairing: manager.id, installation: installation)
        let storage = try VMStorage(initial: initial, record: path)
        try await serve(storage: storage, repositoryID: repositoryID, manager: manager, pairing: manager.id, settings: nil)
    }

    static func serve(storage: VMStorage, repositoryID: Int?, manager: HostPairing?, pairing: UUID, settings: HostSettingsModel?) async throws {
        // The heartbeat retries transient failures, but cannot acquire a new pairing key.
        guard manager?.needsPairing != true else { throw HostLinkError.rejected }
        let installation = settings?.installation ?? HostInstallation()
        let cache = settings?.sharedCompilerCache ?? manager.map { SharedCompilerCache(manager: $0) }
        let controls = PublicRunnerControls(installation: installation, storage: storage, pinnedRepositoryID: repositoryID)
        try storage.checkActive()
        var image = try VMImage(root: storage.directory)
        for number in PublicRunnerStatus.supportedVMCounts { try image.discardInterruptedGuest(slot: number) }
        let timeline = GitHubJobTimeline(logsDirectory: installation.logsDirectory)
        let baseName = PublicRunnerStatus.listenerName(pairing: pairing, slot: 1)
        // Status is independent of admission. Losing a dashboard update must not abort a running job.
        let slots = PublicRunnerStatus.supportedVMCounts.map { PublicVMSlot($0, controls: controls) }
        for slot in slots { try slot.restoreRegistrations(in: installation.hostRoot, pairing: pairing, image: image.root) }
        if let settings {
            let count = try settings.pool.configuration()?.vmCount ?? 0
            settings.maximumVMCount = VMDeployment.capacity(memory: image.memoryBytes)
            controls.attach(to: settings, count: count)
            settings.vmControls = controls
            settings.vmError = nil
        }
        defer {
            settings?.maximumVMCount = 0
            settings?.vmControls = nil
            settings?.publicVM = nil
        }

        var sampler = RunnerMetricSampler()
        var history = RunnerMetricHistory()
        history.append(sampler.sample())
        controls.memoryPressure = history.samples.last?.memory?.pressure
        let sampling = Task {
            while !Task.isCancelled {
                do { try await Task.sleep(for: RunnerMetricSampler.interval) } catch { return }
                history.append(sampler.sample())
                controls.memoryPressure = history.samples.last?.memory?.pressure
            }
        }
        var volumeSample: (folder: URL, volumes: [RunnerVolume]?, disk: RunnerStorageSample?)?
        let disks = Task {
            while !Task.isCancelled {
                let folder = storage.directory
                let volumes = await RunnerVolume.mountedExternalVolumes(storageDirectory: folder)
                let disk = await RunnerStorageSample.read(in: folder)
                volumeSample = (folder, volumes, disk)
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
        let updates = Task {
            var delivered: RunnerMetricSample.SampleClock?
            while !Task.isCancelled, let sample = history.samples.last {
                let usage = volumeSample?.folder == storage.directory ? volumeSample : nil
                let disk = usage?.disk?.recent
                let reports = slots.compactMap(\.report)
                let states = reports.map(\.state)
                let priority: [RunnerServiceState] = [.running, .startingJob, .finishing, .init(rawValue: "Needs attention"), .waitingForJob, .waitingForMemory, .waitingForSlot]
                let current = priority.first(where: states.contains) ?? (controls.vmCount == 0 ? RunnerServiceState(rawValue: "Off") : controls.repositoryIDs.isEmpty
                    ? RunnerServiceState(rawValue: "Waiting for repositories") : .preparingVM)
                let repositories: [PublicRunnerStatus.Repository]? = repositoryID == nil ? controls.repositories.map { repository in
                    let active = slots.filter { $0.number <= controls.vmCount }
                    return .init(id: repository.id, fullName: repository.fullName,
                                 error: active.compactMap { $0.problems[repository.id] }.first,
                                 readyCount: active.filter { $0.isReady(for: repository.id) }.count)
                } : nil
                let details = PublicRunnerStatus.Details(
                    cpuCount: image.cpuCount, memoryBytes: image.memoryBytes, volumeFreeBytes: disk?.freeBytes,
                    volumeUUID: disk?.volumeUUID,
                    guest: reports.compactMap(\.guest).first, hostSample: sample,
                    isPaused: controls.isPaused, receipt: controls.receipt, storage: storage.status(volumes: usage?.volumes),
                    vmCount: controls.vmCount, slots: reports, repositories: repositories, hosted: settings == nil ? nil : true
                )
                let reported = controls.reportedState(current)
                do {
                    if let settings {
                        let name = repositoryID.flatMap { id in controls.repositories.first { $0.id == id }?.fullName }
                        settings.publicVM = .init(repositoryID: repositoryID ?? PublicRunnerStatus.poolTarget,
                                                  repository: repositoryID == nil ? PublicRunnerStatus.poolTitle(repositories ?? []) : name,
                                                  state: reported, details: details)
                        try await Task.sleep(for: PairedMacs.settingsInterval)
                        continue
                    }
                    guard let manager else { return }
                    let reply = try await manager.sendToManager(.publicRunnerReport(
                        repositoryID: repositoryID, state: reported, details: details, activity: history.samples(after: delivered)
                    ))
                    if case .publicRunnerPlan(let selected, let change) = reply {
                        controls.updateRepositories(selected)
                        delivered = sample.clock
                        if let change {
                            await controls.apply(change)
                            continue
                        }
                    }
                    if case .publicRunnerChange(let change) = reply {
                        await controls.apply(change)
                        delivered = sample.clock
                        continue
                    }
                    if case .completed = reply { delivered = sample.clock }
                } catch HostLinkError.incompatible(.older) {
                    if let repositoryID, let manager {
                        _ = try? await manager.sendToManager(.publicRunner(repositoryID: repositoryID, state: reported))
                    } else {
                        controls.incompatibleManager = true
                        return
                    }
                } catch {
                    // The next heartbeat includes undelivered samples still in the two-minute history.
                }
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
        let plans = Task {
            guard let settings else { return }
            while !Task.isCancelled {
                do {
                    guard settings.management.manager == manager else {
                        controls.managerChanged = true
                        settings.maximumVMCount = 0
                        settings.vmError = "The manager changed. Reattach the VM image to confirm the new pairing."
                        return
                    }
                    let selected: [GitHubRepository]
                    if let manager {
                        let response = try await manager.sendToManager(.publicRepositories)
                        guard case .publicRunnerPlan(let repositories, _) = response else { throw HostLinkError.unexpectedReply }
                        selected = repositories
                    } else { selected = settings.github.selectedPublicRepositories }
                    controls.updateRepositories(selected)
                    settings.vmError = nil
                } catch {
                    if Task.isCancelled { return }
                    settings.vmError = error.localizedDescription
                }
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
        defer {
            plans.cancel()
            disks.cancel()
            updates.cancel()
            sampling.cancel()
        }

        @MainActor func sessionFile(_ slot: PublicVMSlot, id: Int) -> URL {
            installation.hostRoot.appending(path: "\(baseName)\(slot.suffix)-\(id).json")
        }

        @MainActor @Sendable func admission(_ id: Int, _ access: GitHubRunnerAccess) async throws -> HostLinkReply {
            if let settings {
                guard settings.management.manager == manager else { throw HostLinkError.unexpectedReply }
                return try await settings.github.runnerAdmission(repositoryID: id, access: access)
            }
            guard let manager else { throw HostLinkError.unexpectedReply }
            return try await GitHubHostSettings.requestAdmission(from: manager, repositoryID: id, access: access)
        }

        @MainActor @Sendable func grant(for id: Int) async throws -> GitHubRunnerScaleSet.Grant {
            try Task.checkCancellation()
            let reply = try await admission(id, .connectPublicVM)
            guard case .runnerGrant(let grant) = reply else { throw HostLinkError.unexpectedReply }
            return grant
        }

        @MainActor @Sendable func retire(_ slot: PublicVMSlot, id: Int) async throws {
            try await slot.retire(repositoryID: id, file: sessionFile(slot, id: id)) {
                if let settings, manager == nil {
                    try await settings.github.retirePublicRunner(repositoryID: id, pairing: pairing, slot: slot.number)
                    return
                }
                if !controls.usesLegacyPin, let manager {
                    let reply = try await manager.sendToManager(
                        .retirePublicRunner(repositoryID: id, slot: slot.number), timeout: PairedMacs.changeTimeout
                    )
                    if case .refused(let message) = reply { throw HostSettingsError(message) }
                    guard case .completed = reply else { throw HostLinkError.unexpectedReply }
                    return
                }
                let registration = try await grant(for: id)
                try await GitHubRunnerScaleSet.remove(name: baseName + slot.suffix, repository: registration.repository,
                    registrationToken: registration.registrationToken, transport: { try await URLSession.shared.data(for: $0) })
            }
        }

        @MainActor @Sendable func listen(
            to id: Int, selection: Set<Int>, slot: PublicVMSlot, pool: HostExecutionPool, wire: VMWire, listener: VMWorker,
            initialRead: @Sendable () -> Void
        ) async {
            let name = baseName + slot.suffix
            let file = sessionFile(slot, id: id)
            // A quick resume must not leave a partially stopped group serving only some repositories.
            slot.listening.insert(id)
            defer {
                slot.listening.remove(id)
                slot.listenerEnded = true
            }
            let stopped: @MainActor @Sendable () -> Bool = {
                slot.listenerEnded || slot.draining || slot.consumed || selection != controls.repositoryIDs || !wire.isWaiting
            }
            await slot.retirements[id]?.value
            while !Task.isCancelled && !stopped() {
                var handedOff = false
                do {
                    let registration = try await grant(for: id)
                    guard !stopped() else { break }
                    try slot.markRegistration(id, at: file)
                    slot.activeSets[id] = nil
                    let check: @MainActor @Sendable (GitHubRunnerAccess) async throws -> VMNetworkPolicy? = { access in
                        if access == .acceptJob {
                            guard case .publicVMNetwork(let policy) = try await admission(id, .acceptPublicVMJob) else {
                                throw HostLinkError.unexpectedReply
                            }
                            if let policy, policy.ownerID != registration.ownerID {
                                throw HostSettingsError("The repository owner changed before VM dispatch.")
                            }
                            return policy
                        }
                        guard case .completed = try await admission(id, .checkConnection) else {
                            throw HostLinkError.unexpectedReply
                        }
                        return nil
                    }
                    let set = try await GitHubRunnerScaleSet.connect(
                        grant: registration, name: name, labels: ["self-hosted", "macOS", "ARM64", PublicRunnerStatus.label],
                        owner: name, sessionFile: file, renewGrant: { try await grant(for: id) }, serviceOwned: true
                    )
                    slot.activeSets[id] = set
                    slot.problems[id] = nil
                    let trace = GitHubJobTimeline.Context(timeline: timeline, repositoryID: id, workload: .macOS, listener: .init(name: name))
                    try await Self.withCleanup {
                        guard !stopped() else { return }
                        slot.readyRepositories.insert(id)
                        defer { slot.readyRepositories.remove(id) }
                        if slot.claimed == nil { slot.state = .waitingForJob }
                        print("Waiting for one public job in \(registration.repository).")
                        try await set.listen(
                            pool: pool, trace: trace, hasCapacity: { !stopped() && slot.claimed == nil },
                            isolatedGuest: true, initialRead: initialRead, stopWhenIdle: stopped, workerIsRunning: { listener.workerStarted },
                            whileAuthorized: { access in
                                guard !stopped() else { throw PublicRunnerControls.Paused() }
                                _ = try await check(access)
                            },
                            begin: {
                                guard !stopped() else { throw PublicRunnerControls.Paused() }
                                try await slot.claim(id, name: registration.repository)
                            },
                            finish: { slot.release() },
                            run: { _, registered, launched in
                                // GitHub has assigned the job. Draining stops the next claim, never this handoff.
                                try slot.consume(id)
                                handedOff = true
                                try await listener.resumeForJob()
                                try await Self.dispatchJob(on: wire, set: set, name: name, cacheWire: listener.cacheWire, openCache: { runner in
                                    guard let cache, await cache.hasPublicCache(for: id) else { return nil }
                                    return CompilerJobSession { run in
                                        let job = CompilerJobID(run: run, runner: runner, name: name)
                                        return await cache.open(repository: id, isPublic: true, job: job)
                                    }
                                }, registered: registered, launched: launched, retire: { try await listener.retire() }) {
                                    try await check(.acceptJob).map { (id, $0) }
                                }
                            }
                        )
                    } cleanup: {
                        try await set.close()
                    }
                } catch is PublicRunnerControls.Paused {
                    return
                } catch {
                    initialRead()
                    if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) { return }
                    if handedOff { slot.dispatchFailure = error }
                    slot.problems[id] = error.localizedDescription
                    FileHandle.standardError.write(Data("VM \(slot.number), repository \(id): \(error.localizedDescription)\n".utf8))
                    // A repository without the required fork policy must not block the other listeners.
                    for _ in 0..<60 {
                        if stopped() { return }
                        do { try await Task.sleep(for: .seconds(1)) } catch { return }
                    }
                }
            }
        }

        // Reconcile between heartbeats even when a different repository owns a long-running job.
        let cleanup = Task {
            while !Task.isCancelled {
                if controls.usesLegacyPin || controls.receivedPlan {
                    for slot in slots { slot.reconcile { try await retire(slot, id: $0) } }
                }
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }

        @MainActor @Sendable func run(_ slot: PublicVMSlot, on image: VMImage) async {
            while !Task.isCancelled && !controls.incompatibleManager && storage.pending == nil {
                do {
                    let selected = controls.repositoryIDs
                    if !controls.usesLegacyPin && !controls.receivedPlan {
                        try await Task.sleep(for: .seconds(1))
                        continue
                    }
                    slot.reconcile { try await retire(slot, id: $0) }
                    guard selected == controls.repositoryIDs else { continue }
                    if slot.draining || selected.isEmpty {
                        if slot.failure != nil {
                            try storage.checkActive()
                            try image.discardInterruptedGuest(slot: slot.number)
                        }
                        slot.failure = nil
                        try await Task.sleep(for: .seconds(1))
                        continue
                    }
                    try storage.checkActive()
                    if let pressure = controls.memoryPressure, pressure == 2 || pressure == 4 {
                        slot.state = .waitingForMemory
                        try await Task.sleep(for: .seconds(5))
                        continue
                    }
                    try await slot.runIfAvailable {
                        let pool = HostExecutionPool(directory: installation.hostRoot.appending(path: "PublicVM/Pool" + slot.suffix))
                        _ = try await pool.configure(maximumConcurrentJobs: 1)
                        try await VMWorker.withGuest(image: image, slot: slot.number) { wire, listener in
                            slot.worker = listener
                            slot.failure = nil
                            defer {
                                slot.state = .preparingVM
                                slot.worker = nil
                            }
                            // One slot, one admission pool and one disposable guest, regardless of repository count.
                            let selection = controls.repositoryIDs
                            try await PublicVMSlot.listen(to: selection, pool: pool) { id, initialRead in
                                await listen(to: id, selection: selection, slot: slot, pool: pool, wire: wire, listener: listener,
                                             initialRead: initialRead)
                            }
                            if let error = slot.dispatchFailure { throw error }
                        }
                    }
                } catch {
                    // A failed boot or listener must not cancel another slot's assigned job.
                    if Task.isCancelled && error is CancellationError { return }
                    slot.failure = error.localizedDescription
                    guard !Task.isCancelled else { return }
                    FileHandle.standardError.write(Data("VM \(slot.number): \(error.localizedDescription)\n".utf8))
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                }
            }
        }

        try await Self.withCleanup {
            while !Task.isCancelled {
                if controls.incompatibleManager {
                    throw HostSettingsError("Update XcodeHomeRunner on the manager before using --selected-repositories.")
                }
                if storage.pending != nil {
                    let verified = await storage.moveIfNeeded(prepare: {
                        for slot in slots { try image.discardInterruptedGuest(slot: slot.number) }
                    }) { url, lock in
                        let copy = try VMImage(root: url, holding: lock)
                        try await VMWorker.verify(copy)
                        return copy
                    }
                    if let verified { image = verified }
                    continue
                }
                // Both workers return after their last acquisition. Moving never cancels a guest.
                let active = image
                await withTaskGroup(of: Void.self) { group in
                    for slot in slots {
                        group.addTask { await run(slot, on: active) }
                    }
                }
            }
        } cleanup: {
            cleanup.cancel()
            await cleanup.value
            var failures = [String]()
            for slot in slots {
                if let failure = slot.failure { failures.append("VM \(slot.number): \(failure)") }
                await slot.finishRetirements()
                for id in controls.repositoryIDs.union(slot.registered) {
                    do { try await retire(slot, id: id) }
                    catch { failures.append("VM \(slot.number), repository \(id): \(error.localizedDescription)") }
                }
            }
            if !failures.isEmpty { throw HostSettingsError(failures.joined(separator: "\n")) }
        }
    }

    nonisolated static func serveCompiler(_ session: CompilerJobSession?, on wire: VMWire?) async {
        guard let session, let wire else { return }
        do {
            while !Task.isCancelled {
                let request = try await wire.receive(VMCacheRequest.self, timeout: nil, limit: VMWire.cacheLimit)
                // A closed socket can mean a partial frame. Only an explicit finish submits staged results.
                guard case .exchange(let message) = request else {
                    await session.finish()
                    try await wire.send(VMCacheReply(nil, available: false, acceptsWrites: false))
                    return
                }
                let response = await session.handle(message)
                let reply = await VMCacheReply(response, available: session.available, acceptsWrites: session.acceptsWrites)
                try await wire.send(reply, limit: VMWire.cacheLimit)
            }
        } catch {
            shutdown(wire.fd, SHUT_RDWR)
        }
    }

    static func dispatchJob(
        on wire: VMWire, set: GitHubRunnerScaleSet, name: String,
        cacheWire: VMWire? = nil, openCache: @MainActor (Int) async -> CompilerJobSession? = { _ in nil },
        registered: (Int) -> Void, launched: () -> Void,
        retire: @escaping @MainActor @Sendable () async throws -> Void, authorize: () async throws -> (Int, VMNetworkPolicy)?
    ) async throws {
        let configuration = try await set.configuration(name: name, workFolder: "_work")
        registered(configuration.runner.id)
        try await withCleanup {
            let session = cacheWire == nil ? nil : await openCache(configuration.runner.id)
            async let _: Void = serveCompiler(session, on: cacheWire)
            let access = session != nil
            if let (id, policy) = try await authorize() {
                let task = VMTask.networkJob(jit: configuration.encodedJITConfig, repositoryID: id, policy: policy, cache: access)
                try await wire.send(task, limit: VMWire.jobLimit)
            } else {
                try await wire.send(VMTask.run(jit: configuration.encodedJITConfig, cache: access))
            }
            launched()
            // GitHub permits five days of execution in addition to listener startup and pickup.
            let outcome = try await wire.receive(VMReport.self, timeout: .seconds(6 * 24 * 3600))
            if let message = outcome.error {
                let description = String(message.unicodeScalars.prefix(512).filter { !CharacterSet.controlCharacters.contains($0) })
                throw HostSettingsError("The guest Actions listener could not start. \(description)")
            }
            guard let status = outcome.exitStatus else {
                throw HostSettingsError("The guest Actions listener failed.")
            }
            if status != 0 {
                // The guest reports only the termination status, which is a signal number after an uncaught signal.
                throw HostSettingsError("The guest Actions listener ended with status \(status).")
            }
        } cleanup: {
            try await withCleanup {
                try await retire()
            } cleanup: {
                try await set.removeRunner(configuration.runner.id)
            }
        }
    }
}
#endif
