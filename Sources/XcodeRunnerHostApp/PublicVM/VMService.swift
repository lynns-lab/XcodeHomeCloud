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
    var incompatibleManager = false
    var managerChanged = false
    private(set) var plan: PublicRunnerPlan?
    var repositoryIDs: Set<Int> { Set(repositories.map(\.id)) }
    var waitingForMemory: Bool { memoryPressure == 2 || memoryPressure == 4 }

    func update(_ plan: PublicRunnerPlan) {
        self.plan = plan
        updateRepositories(plan.repositories)
    }

    func updateRepositories(_ selected: [GitHubRepository]) {
        let eligible = selected.filter {
            RepositoryScope($0) == .publicRunners && (pinnedRepositoryID == nil || $0.id == pinnedRepositoryID)
        }
        if repositories != eligible { repositories = eligible }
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
        if shouldDrain || waitingForMemory || slot > vmCount { throw Paused() }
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
    private(set) var registered: Set<Int> = []
    var retryCleanupAfter: [Int: ContinuousClock.Instant] = [:]
    var problems: [Int: String] = [:]
    private(set) var serving: String?
    private(set) var claimed: Int?
    private let beginActivity: RunActivity.Begin
    private var jobActivity: RunActivity?
    private var jobReservation: HostExecutionPool.VMReservation?
    var consumed: Bool { jobActivity != nil }
    func isReady(for id: Int) -> Bool {
        !draining && !controls.waitingForMemory && claimed == nil && state == .waitingForJob &&
            controls.plan?.readySlots.contains(number) == true && controls.plan?.listening.contains(id) == true
    }

    private(set) var retirements: [Int: Task<Void, Never>] = [:]
    private var finishRetry: Task<Void, Never>?

    func reconcile(retire: @escaping @MainActor (Int) async throws -> Void) {
        // Even a still-selected repository now uses the manager's scale set.
        for id in registered where retirements[id] == nil {
            if let retry = retryCleanupAfter[id], retry > .now { continue }
            retirements[id] = Task {
                defer { retirements[id] = nil }
                do { try await retire(id) }
                catch {
                    retryCleanupAfter[id] = .now.advanced(by: .seconds(60))
                    problems[id] = error.localizedDescription
                }
            }
        }
    }

    func finishRetirements() async {
        finishRetry?.cancel()
        await finishRetry?.value
        for task in retirements.values { await task.value }
    }

    func reportFinish(id: UUID, error: String?, send: @escaping @MainActor (HostLinkRequest) async throws -> HostLinkReply) async throws {
        // A new job on this slot means the manager already released its previous reservation.
        finishRetry?.cancel()
        let request = HostLinkRequest.publicVMFinished(slot: number, id: id, error: error)
        func notify() async throws {
            let reply = try await send(request)
            if case .refused(let reason) = reply { throw HostSettingsError(reason) }
            guard case .completed = reply else { throw HostLinkError.unexpectedReply }
        }
        do { try await notify() }
        catch {
            // The slot can be paused or disabled before it ever offers another guest.
            finishRetry = Task {
                while !Task.isCancelled {
                    do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
                    if (try? await notify()) != nil { return }
                }
            }
            throw error
        }
    }

    func waitForJob(on wire: VMWire, at location: GitHubJobDispatch.Slot, manager: HostPairing?) async throws -> GitHubRunnerJob? {
        try await withThrowingTaskGroup(of: GitHubRunnerJob?.self) { group in
            group.addTask { try await self.requestJob(at: location, manager: manager) }
            group.addTask {
                try await self.waitUntilUnavailable(on: wire)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private func waitUntilUnavailable(on wire: VMWire) async throws {
        while claimed != nil || (!draining && !controls.waitingForMemory && !controls.repositoryIDs.isEmpty && wire.isWaiting) {
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private func requestJob(at location: GitHubJobDispatch.Slot, manager: HostPairing?) async throws -> GitHubRunnerJob {
        let pinned = controls.pinnedRepositoryID
        while true {
            try controls.checkAdmission(slot: number)
            state = .waitingForJob
            do {
                if let manager {
                    return try await HostLink.exchange(with: manager.managerEndpoint, key: manager.managerKey, identity: manager.id.uuidString) { link in
                        try await link.send(.publicVMReady(slot: location.number, repositoryID: pinned))
                        guard case .runnerJob(let job) = try await link.receive() else { throw HostLinkError.unexpectedReply }
                        try await self.claim(job.repositoryID, name: job.repository)
                        try await link.send(.runnerReceived(job.id))
                        guard case .completed = try await link.receive() else { throw HostLinkError.unexpectedReply }
                        return job
                    }
                }
                guard let host = controls.host else { throw HostLinkError.unexpectedReply }
                return try await host.github.dispatch.offer(location, pinned: pinned) { job in
                    try await self.claim(job.repositoryID, name: job.repository)
                }
            } catch is PublicRunnerControls.Paused {
                throw PublicRunnerControls.Paused()
            } catch {
                release()
                try Task.checkCancellation()
                // Reconnect with the same preflighted guest when the manager returns.
                state = .preparingVM
                try await Task.sleep(for: PairedMacs.settingsInterval)
            }
        }
    }

    func monitor(_ job: GitHubRunnerJob, started: () -> Bool, observed: () -> Void) async throws {
        var running = false
        defer { if !running && started() { observed() } }
        while true {
            if !running && started() {
                running = true
                observed()
            }
            if controls.plan?.completed.contains(job.id) == true {
                // Allow the compiler cache handshake to finish before retiring a stuck guest.
                try await Task.sleep(for: .seconds(10))
                return
            }
            if !running && controls.plan?.withdrawn.contains(job.id) == true { return }
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    func claim(_ id: Int, name: String) async throws {
        let reservation: HostExecutionPool.VMReservation?
        if let pool = controls.host?.pool {
            guard let job = try await pool.reserveVM(number, forJob: true) else { throw PublicRunnerControls.Paused() }
            reservation = job
        } else { reservation = nil }
        try controls.checkAdmission(slot: number)
        guard !consumed, claimed == nil, controls.repositoryIDs.contains(id) else { throw PublicRunnerControls.Paused() }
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
                throw error
            }
            // A claim may have won the coordinator while the check was suspended.
            guard claimed == nil, !consumed else { continue }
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

    // Released services left either a session file or a .registered marker beside it.
    func restoreRegistrations(in root: URL, pairing: UUID, image: URL) throws {
        let prefix = PublicRunnerStatus.listenerName(pairing: pairing, slot: number) + "-"
        if number == 1 {
            // Before movable storage the pinned listener kept its session beside the image.
            for file in try FileManager.default.contentsOfDirectory(atPath: image.path) where file.hasPrefix("Session-") {
                guard let id = Int(file.dropFirst("Session-".count).dropLast(".json".count)), id > 0,
                      file == "Session-\(id).json" else { continue }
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
            registered.insert(id)
        }
    }

    func retire(repositoryID: Int, file: URL, removeByName: () async throws -> Void) async throws {
        guard registered.contains(repositoryID) else { return }
        try await removeByName()
        for record in [file, file.appendingPathExtension("registered")] {
            do { try FileManager.default.removeItem(at: record) }
            catch CocoaError.fileNoSuchFile {}
        }
        registered.remove(repositoryID)
        problems[repositoryID] = nil
        retryCleanupAfter[repositoryID] = nil
    }

    var report: PublicRunnerStatus.Slot? {
        let current = state == .startingJob && worker?.workerStarted == true ? .running : state
        let busy = current == .running || current == .startingJob
        let cleanup = problems
            .map { "Repository \($0.key) cleanup: \($0.value)" }.sorted()
        if (number > controls.vmCount || controls.repositoryIDs.isEmpty) && !busy && failure == nil && cleanup.isEmpty { return nil }
        let unavailable = !busy && !controls.repositoryIDs.isEmpty && controls.repositoryIDs.allSatisfy { controls.plan?.errors[$0] != nil }
        let status: RunnerServiceState = if failure != nil || (!cleanup.isEmpty && !busy) || (unavailable && !draining) { .init(rawValue: "Needs attention") }
        else if draining { busy ? .finishing : .paused }
        else { current }
        let issues = [failure, controls.pinnedRepositoryID.flatMap { controls.plan?.errors[$0] }].compactMap { $0 } + cleanup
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
                                 error: controls.plan?.errors[repository.id],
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
                    guard case .publicRunnerPlan(let plan, let change) = reply else { throw HostLinkError.unexpectedReply }
                    controls.update(plan)
                    delivered = sample.clock
                    if let change {
                        await controls.apply(change)
                        continue
                    }
                } catch HostLinkError.incompatible(.older) {
                    controls.incompatibleManager = true
                    return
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
                    let selected: PublicRunnerPlan
                    if let manager {
                        let response = try await manager.sendToManager(.publicRepositories)
                        guard case .publicRunnerPlan(let repositories, _) = response else { throw HostLinkError.unexpectedReply }
                        selected = repositories
                    } else { selected = settings.github.publicPlan(for: pairing) }
                    controls.update(selected)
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

        @MainActor @Sendable func retire(_ slot: PublicVMSlot, id: Int) async throws {
            try await slot.retire(repositoryID: id, file: sessionFile(slot, id: id)) {
                if let settings, manager == nil {
                    try await settings.github.retirePublicRunner(repositoryID: id, pairing: pairing, slot: slot.number)
                    return
                }
                guard let manager else { throw HostLinkError.unexpectedReply }
                let reply = try await manager.sendToManager(
                    .retirePublicRunner(repositoryID: id, slot: slot.number), timeout: PairedMacs.changeTimeout
                )
                if case .refused(let message) = reply { throw HostSettingsError(message) }
                guard case .completed = reply else { throw HostLinkError.unexpectedReply }
            }
        }

        // Reconcile between heartbeats even when a different repository owns a long-running job.
        let cleanup = Task {
            while !Task.isCancelled {
                for slot in slots { slot.reconcile { try await retire(slot, id: $0) } }
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }

        @MainActor @Sendable func run(_ slot: PublicVMSlot, on image: VMImage) async {
            while !Task.isCancelled && !controls.incompatibleManager && storage.pending == nil {
                do {
                    if slot.draining || controls.repositoryIDs.isEmpty {
                        if slot.failure != nil {
                            try storage.checkActive()
                            try image.discardInterruptedGuest(slot: slot.number)
                        }
                        slot.failure = nil
                        try await Task.sleep(for: .seconds(1))
                        continue
                    }
                    try storage.checkActive()
                    if controls.waitingForMemory {
                        slot.state = .waitingForMemory
                        try await Task.sleep(for: .seconds(5))
                        continue
                    }
                    try await slot.runIfAvailable {
                        try await VMWorker.withGuest(image: image, slot: slot.number) { wire, listener in
                            slot.worker = listener
                            slot.failure = nil
                            defer {
                                slot.state = .preparingVM
                                slot.worker = nil
                            }
                            let location = GitHubJobDispatch.Slot(mac: pairing, number: slot.number)
                            guard let job = try await slot.waitForJob(on: wire, at: location, manager: manager) else { return }
                            defer { slot.release() }
                            try slot.consume(job.repositoryID)
                            let trace = GitHubJobTimeline.Context(timeline: timeline, repositoryID: job.repositoryID,
                                                                  workload: .macOS, listener: .init(name: location.name))
                            @MainActor func record(_ event: GitHubJobTimeline.Event, _ outcome: GitHubJobTimeline.Outcome? = nil) {
                                trace.record(event) {
                                    $0.macID = pairing
                                    $0.vmSlot = slot.number
                                    $0.dispatchID = job.id
                                    $0.runnerID = job.runnerID
                                    $0.outcome = outcome
                                }
                            }
                            let result: (any Error)?
                            do {
                                try await listener.resumeForJob()
                                try await Self.dispatchJob(on: wire, job: job, cacheWire: listener.cacheWire, openCache: { runner in
                                    guard let cache, await cache.hasPublicCache(for: job.repositoryID) else { return nil }
                                    return CompilerJobSession { run in
                                        let identity = CompilerJobID(run: run, runner: runner, name: location.name)
                                        return await cache.open(repository: job.repositoryID, isPublic: true, job: identity)
                                    }
                                }, launched: { record(.runnerLaunched) }, monitor: {
                                    try await slot.monitor(job, started: { listener.workerStarted }) { record(.workerObserved) }
                                }, retire: { try await listener.retire() })
                                result = nil
                            } catch { result = error }
                            record(.admissionEnded, result == nil ? .finished : .failed)
                            try await Self.withCleanup {
                                if let result { throw result }
                            } cleanup: {
                                if let manager {
                                    try await slot.reportFinish(id: job.id, error: result?.localizedDescription) {
                                        try await manager.sendToManager($0, timeout: PairedMacs.changeTimeout)
                                    }
                                } else if let settings {
                                    try await settings.github.dispatch.finish(location, id: job.id, error: result?.localizedDescription)
                                }
                            }
                        }
                    }
                } catch is PublicRunnerControls.Paused {
                    continue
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
                    throw HostSettingsError("Update XcodeHomeRunner on the manager before serving public VMs.")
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
                for id in slot.registered {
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
        on wire: VMWire, job: GitHubRunnerJob,
        cacheWire: VMWire? = nil, openCache: @MainActor (Int) async -> CompilerJobSession? = { _ in nil },
        launched: () -> Void, monitor: @escaping @MainActor @Sendable () async throws -> Void,
        retire: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws {
        try await withCleanup {
            let session = cacheWire == nil ? nil : await openCache(job.runnerID)
            async let _: Void = serveCompiler(session, on: cacheWire)
            let access = session != nil
            if let policy = job.policy {
                let task = VMTask.networkJob(jit: job.jit, repositoryID: job.repositoryID, policy: policy, cache: access)
                try await wire.send(task, limit: VMWire.jobLimit)
            } else {
                try await wire.send(VMTask.run(jit: job.jit, cache: access))
            }
            launched()
            // GitHub permits five days of execution in addition to listener startup and pickup.
            let outcome = try await withThrowingTaskGroup(of: VMReport?.self) { group in
                group.addTask { try await wire.receive(VMReport.self, timeout: .seconds(6 * 24 * 3600)) }
                group.addTask { try await monitor(); return nil }
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
            guard let outcome else { return }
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
        } cleanup: { try await retire() }
    }
}
#endif
