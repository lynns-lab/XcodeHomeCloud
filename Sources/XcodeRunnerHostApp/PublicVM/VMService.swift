import CompilerCacheKit
import Darwin
import Foundation
import Network
import Observation
import OSLog
import SecretsManagerKit
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostService
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM

@MainActor @Observable
final class VMGuestCleanup {
    struct Guest: Hashable {
        let device: dev_t
        let inode: ino_t
        let slot: Int
    }
    struct Failure {
        let directory: URL
        let image: VMFiles.GuestFolder
        let message: String
    }
    private(set) var failures: [Guest: Failure] = [:]

    #if arch(arm64)
    @available(macOS 27, *)
    func discardInterruptedGuest(in image: VMImage, slot: Int, checking storage: () throws -> Void = {}) throws {
        try storage()
        let record = try observer(imageRoot: image.root, slot: slot)
        try image.discardInterruptedGuest(slot: slot, cleanedUp: record)
    }
    #endif

    /// The caller holds the image lock and has established ownership of its directory.
    func discardGuest(inOwnedImage root: URL, slot: Int) throws {
        let record = try observer(imageRoot: root, slot: slot)
        do { try VMFiles.discardGuest(at: root.appending(path: VMGuestInfo.directoryName(slot))); record(.success(())) }
        catch { record(.failure(error)); throw error }
    }

    func recoverFailures() { recoverFailures(ownedRoot: nil) }

    #if arch(arm64)
    @available(macOS 27, *)
    func recoverFailures(holding image: VMImage, checking storage: () throws -> Void) {
        recoverFailures(ownedRoot: image.root, checking: storage)
    }
    #endif

    private func recoverFailures(ownedRoot: URL?, checking storage: () throws -> Void = {}) {
        for (guest, failure) in failures {
            do {
                let root = try failure.image.resolve()
                defer { root.stopAccessingSecurityScopedResource() }
                let owned = ownedRoot.map { (try? failure.image.check($0)) != nil } ?? false
                if owned { try storage() }
                let lock = try owned ? nil : VMFiles.lock(root)
                defer { withExtendedLifetime(lock) {} }
                try failure.image.check(root)
                try VMFiles.discardGuest(at: root.appending(path: VMGuestInfo.directoryName(guest.slot)))
                failures[guest] = nil
            } catch {
                failures[guest] = Failure(directory: failure.directory, image: failure.image, message: error.localizedDescription)
            }
        }
    }

    func observer(imageRoot: URL, slot: Int) throws -> @MainActor (Result<Void, any Error>) -> Void {
        var attributes = stat()
        guard stat(imageRoot.path, &attributes) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let guest = Guest(device: attributes.st_dev, inode: attributes.st_ino, slot: slot)
        let directory = imageRoot.appending(path: VMGuestInfo.directoryName(slot))
        let image = try VMFiles.GuestFolder(imageRoot)
        // Capture identity before starting a guest; cleanup can fail after a directory is moved.
        return { [self] result in
            switch result {
            case .success: failures[guest] = nil
            case .failure(let error): failures[guest] = Failure(directory: directory, image: image, message: error.localizedDescription)
            }
        }
    }
}

@MainActor @Observable
final class PublicRunnerControls {
    struct Paused: Error {}

    let installation: HostInstallation
    private(set) var isPaused: Bool
    private(set) var receipt: PublicRunnerChange.Receipt?

    let pinnedRepositoryID: Int?
    private(set) var repositories: [GitHubRepository] = []
    var incompatibleCoordinator = false
    var coordinatorChanged = false
    private(set) var plan: PublicRunnerPlan?
    var hasLoadedRepositories: Bool { plan != nil && plan?.isRestoringRepositories != true }
    var repositoryIDs: Set<Int> { Set(repositories.map(\.id)) }
    var waitingForMemory: Bool { memoryPressure == 4 }

    func update(_ plan: PublicRunnerPlan) {
        self.plan = plan
        updateRepositories(plan.repositories)
    }

    func planUnavailable() {
        plan?.readySlots.removeAll()
    }

    #if arch(arm64)
    @available(macOS 27, *)
    func update(_ plan: PublicRunnerPlan, requestedAt: ContinuousClock.Instant, slots: [PublicVMSlot]) {
        update(plan)
        for slot in slots {
            slot.offer.reconcile(slot: slot.number, registered: plan.registeredSlots, requestedAt: requestedAt)
        }
    }
    #endif

    func updateRepositories(_ selected: [GitHubRepository]) {
        let eligible = selected.filter {
            RepositoryScope($0) != .other && (pinnedRepositoryID == nil || $0.id == pinnedRepositoryID)
        }
        if repositories != eligible { repositories = eligible }
    }

    var storage: VMStorage?
    let replacement = VMImageReplacement()
    let pairingID: UUID?
    var activeSlots: Set<Int> = []
    var activeGuestSlots: Set<Int> = []
    var finishingReports: [Int: HostSettingsModel.GitHubFinishReport] = [:]
    var finishingSlots: Set<Int> { Set(finishingReports.keys) }
    let guestCleanup: VMGuestCleanup
    var recoverGuestCleanup: (@MainActor () -> Void)?
    var activeGuestWorkers: Int { activeGuestSlots.count }
    var pendingFinishReports: Int { finishingSlots.count }
    var memoryPressure: Int32?
    var hostedCount: Int?
    weak var host: HostSettingsModel?
    var vmCount: Int {
        if let hostedCount, let host { return min(hostedCount, host.maximumVMCount) }
        return hostedCount ?? storage?.vmCount ?? 1
    }
    // Off disables public admission, while an explicit setup still needs one verification guest.
    var replacementSlotCapacity: Int { max(1, vmCount) }
    var slotForImageReplacement: Int {
        slotForImageReplacement(upTo: replacementSlotCapacity)
    }
    func slotForImageReplacement(upTo capacity: Int) -> Int {
        let count = max(1, min(replacementSlotCapacity, capacity))
        let retained = replacement.reservedSlot.flatMap { $0 <= count ? $0 : nil }
        if let retained, !activeSlots.contains(retained) { return retained }
        return (1...count).first { !activeSlots.contains($0) } ?? retained ?? count
    }
    var vmPauseFile: URL { installation.hostRoot.appending(path: "public-vm-paused") }
    func attach(to settings: HostSettingsModel, count: Int) {
        host = settings
        hostedCount = count
        isPaused = FileManager.default.fileExists(atPath: vmPauseFile.path)
    }
    var shouldDrain: Bool {
        host?.hasAcceptedRestart == true || host?.isPaused == true || isPaused || storage?.pending != nil || incompatibleCoordinator || coordinatorChanged
    }

    init(installation: HostInstallation, storage: VMStorage? = nil, pinnedRepositoryID: Int? = nil, pairingID: UUID? = nil, guestCleanup: VMGuestCleanup = .init()) {
        self.pinnedRepositoryID = pinnedRepositoryID
        self.pairingID = pairingID
        self.guestCleanup = guestCleanup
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
                            throw HostSettingsError("The VM service cannot verify native runner removal.")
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
                guard try !installation.isUpdatingHost() else { throw HostAvailability.busy }
                guard let storage else { throw HostSettingsError("VM storage is unavailable.") }
                guard !replacement.isPreparing, !replacement.isSwitching else { throw HostSettingsError("Finish replacing the VM image first.") }
                try storage.request(path)
            }
            receipt = .init(id: change.id, error: nil, nativeRepositoryIDs: remaining)
        } catch {
            receipt = .init(id: change.id, error: error.localizedDescription)
        }
    }

    // The service holds the native service lock. Only the paired coordinator needs these IDs.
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
        if try installation.isUpdatingHost() { throw Paused() }
        if shouldDrain || replacement.blocks(slot) || waitingForMemory || slot > vmCount { throw Paused() }
        // A saved reduction takes effect even while the service is cleaning up retired Simulators.
        if let host, slot > (try host.pool.configuration()?.vmCount ?? 0) { throw Paused() }
    }

    func reportedState(_ state: RunnerServiceState) -> RunnerServiceState {
        if storage?.isCopying == true { return .movingStorage }
        guard shouldDrain else { return state }
        return state == .running || state == .startingJob || state == .finishing ? .finishing : .paused
    }
}

#if arch(arm64)
@available(macOS 27, *)
@MainActor @Observable final class PublicVMSlot {
    let number: Int
    let controls: PublicRunnerControls
    fileprivate let offer = RunnerOffer()
    var state: RunnerServiceState = .preparingVM
    weak var worker: VMWorker?
    var failure: String?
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

    private var finishRetry: Task<Void, Never>?
    private var nextOffer: ContinuousClock.Instant?

    func backOff(discardedJob: Bool) async throws {
        let deadline = HostLink.clock.now + .seconds(15)
        if discardedJob {
            // A fresh VM can boot during backoff. Do not offer it to GitHub any earlier.
            nextOffer = deadline
        } else {
            try await HostLink.clock.sleep(until: deadline, tolerance: nil)
        }
    }

    func stopFinishRetry() async {
        finishRetry?.cancel()
        await finishRetry?.value
    }

    func reportFinish(id: UUID, error: String?, usage: CompilationCacheUsage? = nil, send: @escaping @MainActor (HostLinkRequest) async throws -> HostLinkReply) async throws {
        let request = HostLinkRequest.publicVMFinished(slot: number, id: id, error: error, usage: usage)
        func notify() async throws {
            let reply = try await send(request)
            if case .refused(let reason) = reply { throw HostSettingsError(reason) }
            guard case .completed = reply else { throw HostLinkError.unexpectedReply }
        }
        do { try await notify() }
        catch let refusal as HostSettingsError { throw refusal }
        catch {
            // The slot can be paused or disabled before it ever offers another guest.
            controls.finishingReports[number] = .init(retrying: error)
            let number = number
            finishRetry = Task { [weak self, controls] in
                defer {
                    self?.finishRetry = nil
                    controls.finishingReports[number] = nil
                }
                while !Task.isCancelled {
                    do { try await HostLink.clock.sleep(for: PairedMacs.settingsInterval) } catch { return }
                    do { try await notify(); return }
                    catch let refusal as HostSettingsError {
                        self?.failure = refusal.localizedDescription
                        return
                    } catch {
                        controls.finishingReports[number] = .init(retrying: error)
                        continue
                    }
                }
            }
            throw error
        }
    }

    func waitForJob(on wire: VMWire, at location: GitHubJobDispatch.Slot, coordinator: HostPairing?,
                    endpoint: NWEndpoint? = nil) async throws -> GitHubRunnerJob? {
        guard canWait(on: wire) else { return nil }
        return try await withThrowingTaskGroup(of: GitHubRunnerJob?.self) { group in
            group.addTask { try await self.requestJob(at: location, coordinator: coordinator, endpoint: endpoint) }
            group.addTask {
                try await self.waitUntilUnavailable(on: wire)
                return nil
            }
            defer { group.cancelAll() }
            return try await group.next() ?? nil
        }
    }

    private func canWait(on wire: VMWire) -> Bool {
        !draining && !controls.waitingForMemory && !controls.repositoryIDs.isEmpty && wire.isWaiting
    }

    private func waitUntilUnavailable(on wire: VMWire) async throws {
        while claimed != nil || canWait(on: wire) {
            try await Task.sleep(for: .milliseconds(250))
        }
    }

    private func requestJob(at location: GitHubJobDispatch.Slot, coordinator: HostPairing?,
                            endpoint: NWEndpoint?) async throws -> GitHubRunnerJob {
        if let nextOffer {
            try await HostLink.clock.sleep(until: nextOffer, tolerance: nil)
            self.nextOffer = nil
        }
        let pinned = controls.pinnedRepositoryID
        let supportsSwiftBuild = worker?.supportsSwiftBuild == true
        while true {
            try controls.checkAdmission(slot: number)
            state = .waitingForJob
            do {
                if let coordinator {
                    return try await HostLink.exchange(with: endpoint ?? coordinator.coordinatorEndpoint,
                                                       key: coordinator.coordinatorKey, identity: coordinator.id.uuidString,
                                                       forOperation: true) { link in
                        let request = HostLinkRequest.publicVMReady(slot: location.number, repositoryID: pinned,
                                                                    supportsSwiftBuild: supportsSwiftBuild, supportsPrivateVM: true)
                        guard case .runnerJob(let job) = try await self.offer.send(request, over: link) else {
                            throw HostLinkError.unexpectedReply
                        }
                        try await self.claim(job.repositoryID, name: job.repository)
                        try await HostLink.within(PairedMacs.changeTimeout) {
                            try await job.acknowledge(over: link, root: self.controls.installation.hostRoot)
                        }
                        return job
                    }
                }
                guard let host = controls.host else { throw HostLinkError.unexpectedReply }
                return try await host.github.dispatch.offer(location, pinned: pinned, supportsSwiftBuild: supportsSwiftBuild) { job in
                    try await self.claim(job.repositoryID, name: job.repository)
                }
            } catch let pause as PublicRunnerControls.Paused {
                throw pause
            } catch let failure as HostSettingsError {
                release()
                throw failure
            } catch {
                release()
                try Task.checkCancellation()
                // Reconnect with the same preflighted guest when the coordinator returns.
                state = .preparingVM
                try await Task.sleep(for: PairedMacs.settingsInterval)
            }
        }
    }

    func monitor(_ job: GitHubRunnerJob, audit: RunnerAudit? = nil, started: () -> Bool, observed: () -> Void) async throws {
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
            if !running && controls.plan?.withdrawn.contains(job.id) == true {
                audit?.withdrew()
                return
            }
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
        if !consumed {
            jobReservation = nil
            controls.activeSlots.remove(number)
        }
        claimed = nil
        serving = nil
        state = consumed ? .finishing : .waitingForJob
    }

    func discardInterruptedGuest(in image: VMImage, storage: VMStorage) throws {
        try controls.guestCleanup.discardInterruptedGuest(in: image, slot: number, checking: storage.checkActive)
    }

    func withFreshGuest(_ operation: () async throws -> Void) async rethrows {
        controls.activeGuestSlots.insert(number)
        defer { controls.activeGuestSlots.remove(number) }
        release()
        state = .preparingVM
        // A job consumes the guest until the worker has stopped and discarded its files.
        defer {
            controls.activeSlots.remove(number)
            jobActivity = nil
            jobReservation = nil
            if state == .finishing { state = .preparingVM }
        }
        try await operation()
    }

    /// Hold the guest reservation until the worker has stopped, including a cancelled preflight.
    func runIfAvailable(_ operation: @escaping @MainActor @Sendable () async throws -> Void) async throws {
        // A new offer retires the previous registration. Keep the slot free of
        // new offers until the coordinator has received that registration's report.
        if finishRetry != nil {
            state = .finishing
            try await HostLink.clock.sleep(for: PairedMacs.settingsInterval)
            return
        }
        guard let pool = controls.host?.pool else {
            return try await withFreshGuest { try await self.runAdmittedGuest(operation) }
        }
        guard let guest = try await pool.reserveVM(number, forJob: false) else {
            state = .waitingForSlot
            try await Task.sleep(for: .seconds(1))
            return
        }
        defer { withExtendedLifetime(guest) {} }
        try controls.checkAdmission(slot: number)
        try await withFreshGuest {
            try await withThrowingTaskGroup(of: Void.self) { group in
                group.addTask { try await self.runAdmittedGuest(operation) }
                group.addTask { try await self.waitForSimulator(in: pool) }
                defer { group.cancelAll() }
                _ = try await group.next()
                group.cancelAll()
                do { try await group.waitForAll() }
                catch is CancellationError { try Task.checkCancellation() }
            }
        }
    }

    private func runAdmittedGuest(_ operation: @MainActor @Sendable () async throws -> Void) async throws {
        try controls.checkAdmission(slot: number)
        try await operation()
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

    func imageDidChange() {
        failure = nil
        state = finishRetry == nil ? .preparingVM : .finishing
    }

    static func directoryName(_ slot: Int) -> String { VMGuestInfo.directoryName(slot) }
    var draining: Bool { controls.shouldDrain || controls.replacement.blocks(number) || number > controls.vmCount }

    var report: PublicRunnerStatus.Slot? {
        let current = state == .startingJob && worker?.workerStarted == true ? .running : state
        let busy = current == .running || current == .startingJob
        let finishing = controls.finishingSlots.contains(number)
        if (number > controls.vmCount || controls.repositoryIDs.isEmpty) && !busy && !finishing && failure == nil { return nil }
        let unavailable = !busy && !controls.repositoryIDs.isEmpty && controls.repositoryIDs.allSatisfy { controls.plan?.errors[$0] != nil }
        let status: RunnerServiceState = if finishing { .finishing }
        else if failure != nil || (unavailable && !draining) { .failed }
        else if draining { busy ? .finishing : .paused }
        else if current == .waitingForJob && !controls.repositories.contains(where: { isReady(for: $0.id) }) { .waitingForCoordinator }
        else { current }
        let issues = [failure, controls.pinnedRepositoryID.flatMap { controls.plan?.errors[$0] }].compactMap { $0 }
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
            throw HostSettingsError("Stop the native service before serving VMs on this Mac.")
        }
        let store = KeychainSecretStore.managingHost(hostRoot: installation.hostRoot)
        let coordinator = try HostManagement.dedicatedCoordinator(in: store)
        let delivery = Task {
            while !Task.isCancelled {
                do {
                    try installation.auditQueue.bindAudit(to: coordinator.id)
                    await installation.auditQueue.forwardAudit(to: coordinator)
                    return
                } catch {
                    do { try await Task.sleep(for: .seconds(15)) }
                    catch { return }
                }
            }
        }
        defer {
            delivery.cancel()
            await delivery.value
        }
        let selected = try VMDeployment.load(in: installation)
        let reference = selected?.storageReference(for: initial, repositoryID: repositoryID, pairing: coordinator.id)
        let path = VMDeployment.storageRecord(initial, repositoryID: repositoryID, pairing: coordinator.id, storageID: reference?.storageID, installation: installation)
        let storage = try reference?.storage(in: installation) ?? VMStorage(initial: initial, record: path)
        try await serve(storage: storage, repositoryID: repositoryID, coordinator: coordinator, pairing: coordinator.id, settings: nil)
    }

    static func serve(storage initialStorage: VMStorage, repositoryID: Int?, coordinator: HostPairing?, pairing: UUID,
                      settings: HostSettingsModel?, deployment: VMDeployment? = nil) async throws {
        // The heartbeat retries transient failures, but cannot acquire a new pairing key.
        guard coordinator?.needsPairing != true else { throw HostLinkError.rejected }
        let installation = settings?.installation ?? HostInstallation()
        let cache = settings?.sharedCompilerCache ?? coordinator.map { SharedCompilerCache(coordinator: $0) }
        if settings == nil, let cache {
            // A dedicated VM service can run without a native pool or a selected build volume.
            do {
                cache.attach(try installation.storage() ?? HostInstallation.Storage(directory: installation.hostRoot))
            } catch {
                SharedCompilerCache.log.notice("Runner storage unavailable. Using the coordinator cache when available.")
            }
        }
        var storage = initialStorage
        let controls = PublicRunnerControls(installation: installation, storage: storage, pinnedRepositoryID: repositoryID, pairingID: pairing, guestCleanup: settings?.vmGuestCleanup ?? .init())
        try storage.checkActive()
        var image = try VMImage(root: storage.directory)
        controls.recoverGuestCleanup = { [weak controls] in
            controls?.guestCleanup.recoverFailures(holding: image, checking: storage.checkActive)
        }
        let timeline = GitHubJobTimeline(logsDirectory: installation.logsDirectory)
        // Status is independent of admission. Losing a paired Mac update must not abort a running job.
        let slots = PublicRunnerStatus.supportedVMCounts.map { PublicVMSlot($0, controls: controls) }
        for slot in slots { try slot.discardInterruptedGuest(in: image, storage: storage) }
        if let settings {
            let count = try settings.pool.configuration()?.vmCount ?? 0
            settings.maximumVMCount = VMDeployment.capacity(memory: image.memoryBytes)
            controls.attach(to: settings, count: count)
            settings.vmControls = controls
            settings.vmError = nil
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
        let maintenance = Task {
            guard settings == nil, let cache else { return }
            while !Task.isCancelled {
                await cache.cleanIfNeeded(continuing: false)
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
            }
        }
        @MainActor func report() -> PublicRunnerStatus? {
            guard let sample = history.samples.last else { return nil }
            let usage = volumeSample?.folder == storage.directory ? volumeSample : nil
            let disk = usage?.disk?.recent
            let reports = slots.compactMap(\.report)
            let states = reports.map(\.state)
            let priority: [RunnerServiceState] = [.running, .startingJob, .finishing, .failed, .waitingForJob, .waitingForCoordinator, .waitingForMemory, .waitingForSlot]
            let current = priority.first(where: states.contains) ?? (controls.vmCount == 0 ? .off : controls.hasLoadedRepositories && controls.repositoryIDs.isEmpty
                ? .waitingForRepositories : .preparingVM)
            let repositories: [PublicRunnerStatus.Repository]? = repositoryID == nil && controls.hasLoadedRepositories ? controls.repositories.map { repository in
                let active = slots.filter { $0.number <= controls.vmCount }
                return .init(id: repository.id, fullName: repository.fullName,
                             error: controls.plan?.errors[repository.id],
                             readyCount: active.filter { $0.isReady(for: repository.id) }.count)
            } : nil
            let details = PublicRunnerStatus.Details(
                cpuCount: image.cpuCount, memoryBytes: image.memoryBytes, volumeFreeBytes: disk?.freeBytes,
                volumeTotalBytes: disk?.totalBytes, volumeUUID: disk?.volumeUUID,
                guest: reports.compactMap(\.guest).first, hostSample: sample,
                macFamily: settings == nil ? RunnerMacFamily.current?.rawValue : nil,
                isPaused: controls.isPaused, receipt: controls.receipt, storage: storage.status(volumes: usage?.volumes),
                vmCount: controls.vmCount, slots: reports, repositories: repositories, hosted: settings == nil ? nil : true, supportsPrivateVM: true
            )
            let name = repositoryID.flatMap { id in controls.repositories.first { $0.id == id }?.fullName }
            return .init(repositoryID: repositoryID ?? PublicRunnerStatus.poolTarget,
                         repository: repositoryID == nil ? PublicRunnerStatus.poolTitle(repositories ?? []) : name,
                         state: controls.reportedState(current), details: details)
        }
        let replacement = Task {
            guard let settings, let deployment else { return }
            await VMDeployment.watchForReplacement(settings, deployment: deployment, coordinator: coordinator, controls: controls) { prepared in
                storage = prepared.storage
                image = prepared.image
                controls.storage = prepared.storage
                for slot in slots { slot.imageDidChange() }
                settings.maximumVMCount = VMDeployment.capacity(memory: image.memoryBytes)
                // Public image edits use this sample session. A new generation invalidates old edits.
                sampler = RunnerMetricSampler()
                history.append(sampler.sample())
                controls.memoryPressure = history.samples.last?.memory?.pressure
                volumeSample = nil
                settings.publicVM = report()
            }
        }
        defer {
            replacement.cancel()
            controls.recoverGuestCleanup = nil
            settings?.maximumVMCount = 0
            settings?.vmControls = nil
            settings?.publicVM = nil
        }

        let updates = Task {
            var delivered: RunnerMetricSample.SampleClock?
            while !Task.isCancelled {
                guard let status = report(), let details = status.details else { return }
                let reported = status.state
                do {
                    if let settings {
                        settings.publicVM = status
                        try await Task.sleep(for: PairedMacs.settingsInterval)
                        continue
                    }
                    guard let coordinator else { return }
                    let requestedAt = HostLink.clock.now
                    let reply = try await coordinator.sendToCoordinator(.publicRunnerReport(
                        repositoryID: repositoryID, state: reported, details: details, activity: history.samples(after: delivered)
                    ))
                    guard case .publicRunnerPlan(let plan, let change) = reply else { throw HostLinkError.unexpectedReply }
                    controls.update(plan, requestedAt: requestedAt, slots: slots)
                    delivered = details.hostSample.clock
                    if let change {
                        let repeated = controls.receipt?.id == change.id
                        await controls.apply(change)
                        if repeated { continue }
                        if case .checkNativeRunners = change.operation { continue }
                        let receipt = AuditObservation(id: change.id, operation: change.id, name: "runner.settingsAcknowledged",
                                                       outcome: controls.receipt?.error == nil ? "acknowledged" : "refused", source: .vm)
                        do { try installation.auditQueue.enqueue(receipt, for: coordinator.id) }
                        catch {
                            Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Could not queue a VM receipt.")
                        }
                        continue
                    }
                } catch HostLinkError.incompatible(.older) {
                    controls.incompatibleCoordinator = true
                    return
                } catch {
                    controls.planUnavailable()
                    // The next heartbeat includes undelivered samples still in the two-minute history.
                }
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
        let plans = Task {
            guard let settings else { return }
            while !Task.isCancelled {
                do {
                    guard settings.management.coordinator == coordinator else {
                        controls.coordinatorChanged = true
                        settings.maximumVMCount = 0
                        settings.vmError = "The coordinator changed. Reattach the VM image to confirm the new pairing."
                        return
                    }
                    let requestedAt = HostLink.clock.now
                    let selected: PublicRunnerPlan
                    if let coordinator {
                        let response = try await coordinator.sendToCoordinator(.publicRepositories(repositoryID: repositoryID, supportsPrivateVM: true))
                        guard case .publicRunnerPlan(let repositories, _) = response else { throw HostLinkError.unexpectedReply }
                        selected = repositories
                    } else { selected = settings.github.publicPlan(for: pairing) }
                    controls.update(selected, requestedAt: requestedAt, slots: slots)
                    settings.vmError = nil
                } catch {
                    if Task.isCancelled { return }
                    controls.planUnavailable()
                    settings.vmError = error.localizedDescription
                }
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
        defer {
            plans.cancel()
            disks.cancel()
            maintenance.cancel()
            updates.cancel()
            sampling.cancel()
        }

        @MainActor @Sendable func run(_ slot: PublicVMSlot, on image: VMImage, storage: VMStorage) async {
            while !Task.isCancelled && !controls.incompatibleCoordinator && storage.pending == nil && !controls.replacement.isSwitching {
                var discardedJob = false
                do {
                    if controls.replacement.reservedSlot == slot.number {
                        do {
                            try slot.discardInterruptedGuest(in: image, storage: storage)
                        } catch {
                            controls.replacement.failedToRetire(error)
                            throw error
                        }
                        slot.failure = nil
                        slot.state = .paused
                        try await controls.replacement.park(slot.number)
                        continue
                    }
                    if slot.draining || controls.repositoryIDs.isEmpty {
                        if slot.failure != nil {
                            try slot.discardInterruptedGuest(in: image, storage: storage)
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
                        var admission: RunnerAudit?
                        let recordCleanup = try controls.guestCleanup.observer(imageRoot: image.root, slot: slot.number)
                        try await VMWorker.withGuest(image: image, slot: slot.number, cleanedUp: { result in
                            recordCleanup(result.map { _ in () })
                            switch result {
                            case .success(let success):
                                discardedJob = success == true && slot.consumed
                                if success == false { admission?.cleanupFailed = true }
                                admission?.cleanedUp(confirmed: success != nil)
                            case .failure:
                                admission?.cleanupFailed = true
                                admission?.cleanedUp(confirmed: true)
                            }
                        }) { wire, listener in
                            slot.worker = listener
                            slot.failure = nil
                            defer {
                                slot.state = .preparingVM
                                slot.worker = nil
                            }
                            let location = GitHubJobDispatch.Slot(mac: pairing, number: slot.number)
                            guard let job = try await slot.waitForJob(on: wire, at: location, coordinator: coordinator) else { return }
                            defer { slot.release() }
                            let audit = RunnerAudit(job: job, slot: slot.number, coordinator: coordinator?.id,
                                                    installation: installation, settings: settings)
                            admission = audit
                            do { try slot.consume(job.repositoryID) }
                            catch {
                                audit.ended(failed: true, withdrawn: controls.plan?.withdrawn.contains(job.id) == true,
                                            cancelled: Task.isCancelled)
                                throw error
                            }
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
                            var usage: CompilationCacheUsage?
                            let result: (any Error)?
                            do {
                                try await listener.resumeForJob()
                                async let _: Void = { @MainActor in
                                    while !listener.workerStarted {
                                        if Task.isCancelled { return }
                                        try? await Task.sleep(for: .milliseconds(250))
                                    }
                                    let signing = ReleaseSigning(repository: job.repositoryID, runner: job.runnerID, publicVM: true)
                                    await signing.serve(listener.signingWire, coordinator: coordinator, settings: settings, localVM: pairing)
                                }()
                                try await Self.dispatchJob(on: wire, job: job, root: installation.hostRoot, cacheWire: listener.cacheWire, openCache: { runner in
                                    let isPublic = job.privateVM != true
                                    guard let cache, await cache.hasCache(for: job.repositoryID, isPublic: isPublic) else { return nil }
                                    return CompilerJobSession { run in
                                        let identity = CompilerJobID(run: run, runner: runner, name: location.name)
                                        return await cache.open(repository: job.repositoryID, isPublic: isPublic, job: identity)
                                    }
                                }, measured: { usage = $0 }, audit: audit, launched: { record(.runnerLaunched) }, monitor: {
                                    try await slot.monitor(job, audit: audit, started: { listener.workerStarted }) {
                                        if let time = listener.workerStartedAt { audit.workerObserved(at: time) }
                                        record(.workerObserved)
                                    }
                                }, retire: { try await listener.retire() })
                                result = nil
                            } catch { result = error }
                            audit.ended(failed: result != nil, withdrawn: false,
                                        cancelled: result is CancellationError || (Task.isCancelled && result != nil &&
                                            audit.exitStatus == nil && audit.guestStatus == nil && audit.signal == nil && !audit.guestError))
                            record(.admissionEnded, result == nil ? .finished : .failed)
                            try await Self.withCleanup {
                                if let result { throw result }
                            } cleanup: {
                                if let coordinator {
                                    try await slot.reportFinish(id: job.id, error: result?.localizedDescription, usage: usage) {
                                        try await coordinator.sendToCoordinator($0, timeout: PairedMacs.changeTimeout)
                                    }
                                } else if let settings {
                                    try await settings.github.dispatch.finish(location, id: job.id, error: result?.localizedDescription, usage: usage)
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
                    do { try await slot.backOff(discardedJob: discardedJob) } catch { return }
                }
            }
        }

        try await Self.withCleanup {
            try await withTaskCancellationHandler {
                while !Task.isCancelled {
                    if controls.incompatibleCoordinator {
                        throw HostSettingsError("Update XcodeHomeRunner on the coordinator before serving VMs.")
                    }
                    controls.replacement.activateIfReady {
                        for slot in slots { try slot.discardInterruptedGuest(in: image, storage: storage) }
                    }
                    if storage.pending != nil {
                        let verified = await storage.moveIfNeeded(prepare: {
                            for slot in slots { try slot.discardInterruptedGuest(in: image, storage: storage) }
                        }, discardInterruptedGuest: { root, slot in
                            try controls.guestCleanup.discardGuest(inOwnedImage: root, slot: slot)
                        }) { url, lock in
                            let copy = try VMImage(root: url, holding: lock)
                            let recordCleanup = try controls.guestCleanup.observer(imageRoot: copy.root, slot: 1)
                            try await VMWorker.verify(copy, cleanedUp: { recordCleanup($0.map { _ in () }) })
                            return copy
                        }
                        if let verified { image = verified }
                        continue
                    }
                    // Both workers return after their last acquisition. Moving never cancels a guest.
                    let active = image
                    let activeStorage = storage
                    await withTaskGroup(of: Void.self) { group in
                        for slot in slots {
                            group.addTask { await run(slot, on: active, storage: activeStorage) }
                        }
                    }
                }
            } onCancel: { replacement.cancel() }
        } cleanup: {
            replacement.cancel()
            await replacement.value
            controls.replacement.activateIfReady { throw CancellationError() }
            var failures = [String]()
            for slot in slots {
                if let failure = slot.failure { failures.append("VM \(slot.number): \(failure)") }
                await slot.stopFinishRetry()
            }
            if !failures.isEmpty { throw HostSettingsError(failures.joined(separator: "\n")) }
        }
    }

    nonisolated static func serveCompiler(_ session: CompilerJobSession?, on wire: VMWire?) async {
        guard let session, let wire else { return }
        do {
            // Retain only this job's untransmitted outputs. Starting any new
            // exchange drops the remainder of a cancelled or expired group.
            var pending: [Data?] = []
            @Sendable func receive() async throws -> VMCacheRequest {
                try await wire.receive(VMCacheRequest.self, timeout: nil, limit: VMWire.cacheLimit)
            }
            while !Task.isCancelled {
                let request: VMCacheRequest
                if pending.isEmpty {
                    request = try await receive()
                } else {
                    // All remaining readers can expire without another request.
                    // Release their bytes but keep positions for a late .next.
                    request = try await withThrowingTaskGroup(of: VMCacheRequest?.self) { group in
                        group.addTask { try await receive() }
                        group.addTask {
                            try await HostLink.clock.sleep(for: CompilerService.guestRequestTimeout)
                            return nil
                        }
                        defer { group.cancelAll() }
                        for try await message in group {
                            if let message { return message }
                            pending = Array(repeating: nil, count: pending.count)
                        }
                        throw CancellationError()
                    }
                }
                switch request {
                case .finish:
                    // A closed socket can mean a partial frame. Only an explicit finish submits staged results.
                    await session.finish()
                    try await wire.send(VMCacheReply(nil, available: false, acceptsWrites: false))
                    return
                case .exchange(let message):
                    pending = [await session.handle(message)]
                case .read(let keys, let runID):
                    guard !keys.isEmpty, keys.count <= VMCacheRequest.readLimit else { throw HostLinkError.rejected }
                    pending = []
                    pending = await withTaskGroup(of: (Int, Data?).self) { group in
                        for (index, key) in keys.enumerated() {
                            group.addTask { (index, await session.handle(CacheMessage(.read(key), runID: runID))) }
                        }
                        var values = [Data?](repeating: nil, count: keys.count)
                        for await (index, result) in group { values[index] = result }
                        return values
                    }
                case .next(let skipped):
                    guard pending.indices.contains(skipped) else { throw HostLinkError.unexpectedReply }
                    pending.removeFirst(skipped)
                }

                let first = pending.removeFirst()
                var bytes = first?.count ?? 0
                var additional: [Data?] = []
                for result in pending {
                    bytes += result?.count ?? 0
                    guard bytes <= CacheKey.maxBytes else { break }
                    additional.append(result)
                }
                pending.removeFirst(additional.count)
                let reply = await VMCacheReply(first, available: session.available, acceptsWrites: session.acceptsWrites,
                                               additionalValues: additional)
                try await wire.send(reply, limit: VMWire.cacheLimit)
                if !reply.available { return }
            }
        } catch {
            shutdown(wire.fd, SHUT_RDWR)
        }
    }

    static func dispatchJob(
        on wire: VMWire, job: GitHubRunnerJob, root: URL = HostInstallation().hostRoot,
        cacheWire: VMWire? = nil, openCache: @MainActor (Int) async -> CompilerJobSession? = { _ in nil },
        measured: (CompilationCacheUsage) -> Void = { _ in }, audit: RunnerAudit? = nil,
        launched: @escaping @MainActor @Sendable () -> Void, monitor: @escaping @MainActor @Sendable () async throws -> Void,
        retire: @escaping @MainActor @Sendable () async throws -> Void
    ) async throws {
        try await withCleanup {
            let session = cacheWire == nil ? nil : await openCache(job.runnerID)
            async let _: Void = serveCompiler(session, on: cacheWire)
            let access = session != nil
            let swiftBuild = try job.swiftBuild.map { try VMSwiftBuild($0, in: root) }
            if let policy = job.policy {
                let task = VMTask.networkJob(jit: job.jit, repositoryID: job.repositoryID, policy: policy, cache: access, swiftBatchCount: job.swiftBatchCount, swiftBuild: swiftBuild)
                try await wire.send(task, limit: VMWire.jobLimit, clock: .suspending)
            } else {
                try await wire.send(VMTask.run(jit: job.jit, cache: access, swiftBatchCount: job.swiftBatchCount, swiftBuild: swiftBuild), limit: VMWire.jobLimit, clock: .suspending)
            }
            // GitHub permits five days of execution in addition to listener startup and pickup.
            let outcome = try await withThrowingTaskGroup(of: (VMReport, TimeInterval)?.self) { group in
                group.addTask {
                    let first = try await wire.receive(VMReport.self, timeout: .seconds(6 * 24 * 3600))
                    guard first.forwarded == true else { return (first, ProcessInfo.processInfo.systemUptime) }
                    await MainActor.run {
                        audit?.launched()
                        launched()
                    }
                    try await wire.send(true)
                    let result = try await wire.receive(VMReport.self, timeout: .seconds(6 * 24 * 3600))
                    return (result, ProcessInfo.processInfo.systemUptime)
                }
                group.addTask { try await monitor(); return nil }
                defer { group.cancelAll() }
                return try await group.next() ?? nil
            }
            guard let (outcome, time) = outcome else { return }
            audit?.listenerStopped(at: time)
            if let message = outcome.error {
                audit?.guestError = outcome.lostGuestReport != true
                let description = String(message.unicodeScalars.prefix(512).filter { !CharacterSet.controlCharacters.contains($0) })
                throw HostSettingsError("The guest Actions listener could not start. \(description)")
            }
            if let usage = outcome.usage { measured(usage) }
            guard let status = outcome.exitStatus else {
                throw HostSettingsError("The guest Actions listener failed.")
            }
            switch outcome.signaled {
            case true: audit?.signal = status
            case false: audit?.exitStatus = status
            case nil: audit?.guestStatus = status
            }
            if status != 0 {
                throw HostSettingsError("The guest Actions listener ended with status \(status).")
            }
        } cleanup: {
            audit?.listenerStopped()
            do { try await retire() }
            catch { audit?.cleanupFailed = true; throw error }
        }
    }
}
#endif
