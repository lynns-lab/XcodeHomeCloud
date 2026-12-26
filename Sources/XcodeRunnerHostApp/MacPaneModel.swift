import Foundation
import Observation
import XcodeRunnerKit

/// Whether a paired Mac answers and, while it does not, when its settings were last read.
struct MacConnection {
    let macName: String
    let status: PairedMacs.Status
    /// When the Mac's settings were last read, for a Mac that does not answer.
    let settingsReadAt: Date?
    /// What the Mac that is paired with it does with it.
    let role: PairingRole
    let viaManagement: Bool
    /// The Mac that is paired with it: this Mac, or the coordinator that a paired Mac reaches it through.
    let pairedWith: MacReference

    @MainActor
    init(of mac: ListedMac, in macs: any MacList) {
        macName = mac.name
        status = macs.status(of: mac.id)
        settingsReadAt = status == .online ? nil : macs.settings(of: mac.id)?.readAt
        role = macs.role
        pairedWith = macs.pairedWith
        viaManagement = (macs as? PairedMacs)?.grantedHost?.id == mac.id
    }
}

extension PairedMacs {
    /// The current answer for operations that require a live connection.
    func answer(of host: HostPairing.ID) -> (settings: PairedMacSettings, report: HostSettingsReport, github: GitHubReport)? {
        guard status(of: host) == .online, let settings = settings(of: host), let report = settings.report,
              let github = settings.github else { return nil }
        return (settings, report, github)
    }
}

/// What a Mac's pane shows and does: this Mac in its own window, a Mac that this Mac paired with, or a Mac that a
/// client reaches through its coordinator.
@MainActor @Observable
final class MacPaneModel: PaneSaving {
    private enum Source {
        case thisMac(HostSettingsModel)
        case listed(any MacList, HostPairing.ID)
    }

    private let source: Source
    private let relay: (hosts: PairedMacs, host: HostPairing.ID)?
    private let registrationsChanged: @MainActor () async -> Void
    private let removed: @MainActor () -> Void
    private(set) var isRemoving = false

    init(settings: HostSettingsModel) {
        source = .thisMac(settings)
        relay = nil
        registrationsChanged = {}
        removed = {}
    }

    /// - Parameters:
    ///   - macs: The list that the Mac is in.
    ///   - relay: The coordinator that relays client requests to the runner.
    ///   - registrationsChanged: Called after the Mac saved a different job limit or different runner labels. A coordinator
    ///     that manages the Mac registers its runners, and updates them then.
    ///   - removed: Called after the pairing ended and the Mac left the list.
    init(
        macs: any MacList, id: HostPairing.ID, relay: (hosts: PairedMacs, host: HostPairing.ID)? = nil,
        registrationsChanged: @escaping @MainActor () async -> Void = {}, removed: @escaping @MainActor () -> Void
    ) {
        source = .listed(macs, id)
        self.relay = relay
        self.registrationsChanged = registrationsChanged
        self.removed = removed
    }

    private var thisMac: HostSettingsModel? {
        if case .thisMac(let settings) = source { settings } else { nil }
    }

    /// A listed Mac's settings as they were last read and as they are edited here.
    private var paired: PairedMacSettings? {
        if case .listed(let macs, let id) = source { macs.settings(of: id) } else { nil }
    }

    /// The paired Mac's runner list is only as current as the coordinator's last reply.
    private var relayAnswers: Bool { relay.map { $0.hosts.answer(of: $0.host) != nil } ?? true }

    /// The Mac in its list. `nil` for this Mac, and for a Mac that left the list.
    var listedMac: ListedMac? {
        if case .listed(let macs, let id) = source { macs.listedMacs.first { $0.id == id } } else { nil }
    }

    var mac: MacReference { thisMac == nil ? MacReference(name: listedMac?.name ?? "Mac") : .thisMac }

    /// Whether the Mac left its list, so that the pane has nothing to show.
    var isRemoved: Bool { thisMac == nil && relayAnswers && listedMac == nil }

    var publicVM: PublicRunnerStatus? { paired?.publicVM }
    var canAdminister: Bool {
        if let relay { return relay.hosts.settings(of: relay.host)?.report?.access == .admin }
        if case .listed(let macs, _) = source, macs.role == .client { return report?.access == .admin }
        return true
    }
    var isOnline: Bool { thisMac != nil || (relayAnswers && connection?.status == .online) }

    /// Show the coordinator's connection when it stops answering requests for a runner.
    var connection: MacConnection? {
        guard case .listed(let macs, _) = source else { return nil }
        if let relay, !relayAnswers {
            return relay.hosts.mac(relay.host).map { MacConnection(of: $0.listed, in: relay.hosts) }
        }
        return listedMac.map { MacConnection(of: $0, in: macs) }
    }

    /// Keep the last read visible alongside the connection failure.
    var report: HostSettingsReport? {
        switch source {
        case .thisMac(let settings): HostSettingsReport(settings)
        case .listed(let macs, let id): macs.settings(of: id)?.report
        }
    }

    /// One-second samples from the selected runner. Settings reports supply the graph while this read is unavailable.
    private var liveActivity: RunnerMetricHistory?
    var resourceHistory: RunnerMetricHistory {
        if let thisMac { return thisMac.resourceHistory }
        let settings = paired?.resourceHistory ?? RunnerMetricHistory()
        guard var history = liveActivity, history.samples.last?.clock?.session == settings.samples.last?.clock?.session else {
            return settings
        }
        for sample in settings.samples(after: history.samples.last?.clock) { history.append(sample) }
        return history
    }

    private let activity = RefreshTask()
    private(set) var activityError: String?

    func startActivity() {
        guard case .listed = source else { return }
        activity.start { [weak self] in await self?.watchActivity() }
    }

    func stopActivity() { activity.stop() }

    func watchActivity() async {
        guard case .listed(let macs, let id) = source else { return }
        while !Task.isCancelled {
            guard isOnline, publicVM?.details != nil || report?.resourceSample != nil else {
                do { try await Task.sleep(for: RunnerMetricSampler.interval) } catch { return }
                continue
            }
            do {
                let clock = liveActivity?.samples.last?.clock
                let samples = try await macs.readActivity(of: id, after: clock)
                guard !Task.isCancelled else { return }
                activityError = nil
                if !samples.isEmpty {
                    var history = liveActivity ?? RunnerMetricHistory()
                    for sample in samples { history.append(sample) }
                    liveActivity = history
                }
            } catch {
                guard !Task.isCancelled else { return }
                activityError = error.localizedDescription
            }
            do { try await Task.sleep(for: publicVM != nil ? PairedMacs.settingsInterval : RunnerMetricSampler.interval) } catch { return }
        }
    }

    func runtimes(_ request: SimulatorRuntimeRequest) async throws -> SimulatorRuntimeReply {
        switch source {
        case .thisMac(let settings): try await settings.simulatorRuntimes.answer(request, settings: settings)
        case .listed(let macs, let id): try await macs.runtimes(request, on: id)
        }
    }

    // MARK: Runner services

    var isChangingPause: Bool { paired?.isChangingPause ?? false }
    /// Why the Mac did not pause or resume.
    var pauseError: String? { thisMac?.pauseError ?? paired?.pauseError ?? report?.pausePublicationWarning }

    /// Pauses or resumes the Mac, which stops or starts its runner services without changing their registrations.
    func setPaused(_ isPaused: Bool) {
        switch source {
        case .thisMac(let settings): settings.setPaused(isPaused)
        case .listed(let macs, let id): Task { await macs.setPaused(isPaused, of: id) }
        }
    }

    func workloadPauseError(_ workload: RunnerWorkload) -> String? {
        thisMac?.workloadPauseErrors[workload] ?? paired?.workloadPauseErrors[workload]
    }

    func setWorkloadPaused(_ isPaused: Bool, workload: RunnerWorkload) {
        switch source {
        case .thisMac(let settings): settings.setWorkloadPaused(isPaused, workload: workload)
        case .listed(let macs, let id): Task { await macs.setWorkloadPaused(isPaused, workload: workload, of: id) }
        }
    }

    private(set) var vmPauseError: String?
    private(set) var vmStorageError: String?
    private(set) var changingVM = false

    func prepareVM(_ setup: VMSetupRequest) async throws {
        switch source {
        case .thisMac(let settings): try settings.prepareVM(setup)
        case .listed(let macs, let id): try await macs.prepareVM(setup, on: id)
        }
    }

    func changeVM(_ operation: PublicRunnerChange.Operation, target: PublicRunnerChange.Target) {
        guard !changingVM else { return }
        changingVM = true
        if case .saveStorage = operation { vmStorageError = nil } else { vmPauseError = nil }
        Task {
            defer { changingVM = false }
            do {
                switch source {
                case .thisMac(let settings): try await settings.changeVM(operation, target: target)
                case .listed(let macs, let id): try await macs.changePublic(operation, target: target, of: id)
                }
            } catch {
                if case .saveStorage = operation { vmStorageError = error.localizedDescription }
                else { vmPauseError = error.localizedDescription }
            }
        }
    }

    func setPublicPaused(_ paused: Bool, target: PublicRunnerChange.Target) {
        if report?.publicVM?.target == target {
            changeVM(.setPaused(paused), target: target)
            return
        }
        guard case .listed(let macs, let id) = source else { return }
        Task { await macs.setPublicPaused(paused, target: target, of: id) }
    }

    var draft: RunnerSettingsDraft? { thisMac?.runnerDraft ?? paired?.runnerDraft }

    /// A field waits for earlier writes in the same Save and stays disabled until its own write finishes.
    func isSaving(_ field: RunnerSetting) -> Bool {
        draft?.save.pending.contains(field) == true || (thisMac?.writes ?? paired?.writes)?.contains(field) == true
    }

    // MARK: Xcode

    /// An Xcode that the Mac's jobs can use.
    struct XcodeChoice: Identifiable, Equatable {
        // The picker reserves nil for System selection. A developer directory always has an absolute path.
        static let keepSaved = Self(id: "keep", title: "Keep saved Xcode")

        /// The developer directory for an Xcode, or the picker-only ID for keeping an unread record.
        let id: String
        let title: String
    }

    /// The Xcodes to choose from: the ones installed on the Mac and, so that the choices show what is saved, a saved
    /// one that is not among them.
    var xcodeChoices: [XcodeChoice] {
        guard let report else { return [] }
        var choices = report.installedXcodes.map {
            XcodeChoice(id: $0.developerDirectory.path(percentEncoded: false), title: $0.name)
        }
        if report.needsXcodePlaceholder { choices.insert(.keepSaved, at: 0) }
        if let savedXcode, !choices.contains(where: { $0.id == savedXcode }) {
            // People know an Xcode by its app, and a developer directory outside an app only by its path.
            let name = Self.xcodeApplication(at: savedXcode).map { URL(filePath: $0).deletingPathExtension().lastPathComponent }
                ?? savedXcode
            choices.append(XcodeChoice(id: savedXcode, title: report.savedXcodeIsMissing ? "\(name) (not installed)" : name))
        }
        return choices
    }

    /// The saved Xcode, as its choice names it.
    private var savedXcode: XcodeChoice.ID? { report?.savedDeveloperDirectory?.path(percentEncoded: false) }

    /// The Xcode app that holds a developer directory, or `nil` for a directory that is not inside an app.
    private static func xcodeApplication(at developerDirectory: String) -> String? {
        let inApplication = "/Contents/Developer"
        return developerDirectory.hasSuffix(inApplication) ? String(developerDirectory.dropLast(inApplication.count)) : nil
    }

    /// Why jobs that name no Xcode fail: the saved Xcode is no longer on the Mac.
    var savedXcodeProblem: String? {
        guard report?.savedXcodeIsMissing == true, let savedXcode else { return nil }
        let location = Self.xcodeApplication(at: savedXcode) ?? savedXcode
        return "The saved Xcode at \(location) is no longer installed on \(mac.object). Jobs that name no Xcode fail until another one is saved."
    }

    // MARK: Build service

    private var savedBuildService: String { report?.savedBuildService?.path(percentEncoded: false) ?? "" }

    var savedBuildServiceProblem: String? {
        guard report?.savedBuildServiceIsMissing == true else { return nil }
        if report?.jobOptions?.swiftBuild != nil {
            return "No file is at \(savedBuildService) on \(mac.object). Choose another file or clear this path before restoring runner defaults."
        }
        return "No file is at \(savedBuildService) on \(mac.object). Jobs that name no build service fail until another one is saved."
    }

    func chooseBuildService() {
        guard let thisMac else { return }
        Task { await thisMac.chooseBuildService() }
    }

    // MARK: Storage

    var canEditStorageDirectory: Bool { report?.canEditStorage == true && !isSaving(.storage) }

    /// Whether a panel can choose the storage folder and the build service. Another Mac's files are not shown in a
    /// panel on this Mac.
    var canChooseFiles: Bool { thisMac != nil }
    var isRestarting: Bool { thisMac.map { $0.hostState == .stopping } ?? paired?.isRestarting ?? false }
    /// Why the Mac refused to restart for a paired Mac, or why it did not confirm that it restarts.
    var restartError: String? { paired?.restartError }

    func chooseStorageDirectory() {
        guard let thisMac else { return }
        Task { await thisMac.chooseStorageDirectory() }
    }

    /// Restarts the service on that Mac, which applies its saved storage folder.
    func restart() {
        switch source {
        case .thisMac(let settings): settings.restart()
        case .listed(let macs, let id): Task { await macs.restart(id) }
        }
    }

    // MARK: Saving

    private(set) var changingVMCount = false
    private var vmCountFailure: (target: PublicRunnerChange.Target, message: String)?
    var vmCountError: String? { publicVM?.target == vmCountFailure?.target ? vmCountFailure?.message : nil }

    func setVMCount(_ count: Int, target: PublicRunnerChange.Target) {
        guard case .listed(let macs, let id) = source, publicVM?.target == target, !changingVMCount else { return }
        changingVMCount = true
        vmCountFailure = nil
        Task {
            defer { changingVMCount = false }
            do { try await macs.changePublic(.setVMCount(count), target: target, of: id) }
            catch { vmCountFailure = (target, error.localizedDescription) }
        }
    }

    var savingPublicStorage: Bool { paired?.savingPublicStorage == true }
    var storageSaveError: String? { hasEdits && publicVM?.details?.storage?.pending == nil ? paired?.storageFailure : nil }

    var publicStoragePath: String {
        if let storageEdit = paired?.storageEdit, storageEdit.target == publicVM?.target { return storageEdit.path }
        return publicVM?.details?.storage?.directory.path ?? ""
    }

    func editPublicStorage(_ path: String, target: PublicRunnerChange.Target) {
        guard publicVM?.target == target else { return }
        paired?.storageEdit = path == publicVM?.details?.storage?.directory.path ? nil : (target, path)
        paired?.storageFailure = nil
    }

    var canEditPublicStorage: Bool {
        publicVM != nil && showsSave && !savingPublicStorage && !isChangingPause && !changingVMCount
    }

    var saveProgress: (completed: Int, total: Int)? { savingPublicStorage ? (0, 1) : draft?.save.progress }

    /// An earlier write can return a new read error. Check the latest report again before each queued write.
    private static func requestedFields(in report: HostSettingsReport, draft: RunnerSettingsDraft) -> Set<RunnerSetting> {
        var fields = draft.editedFields(in: report)
        let retryPool = report.poolError != nil || report.defaultPoolError != nil || draft.errors[.pool] != nil
            || report.configurationCleanupError != nil || report.simulatorPoolError != nil
        if retryPool, report.canApplyPoolConfiguration { fields.insert(.pool) }
        // Only an edit can replace an unread record, even if an earlier write failed.
        if report.runnerLabelsReadError == nil, draft.errors[.runnerLabels] != nil { fields.insert(.runnerLabels) }
        if report.xcodeError == nil, draft.errors[.xcode] != nil { fields.insert(.xcode) }
        if report.storageReadError == nil, report.storageError != nil || draft.errors[.storage] != nil { fields.insert(.storage) }
        if !report.canEditStorage { fields.remove(.storage) }
        if !fields.isEmpty, report.isNewPool { fields.insert(.pool) }
        return fields
    }

    private var fieldsToSave: [RunnerSetting] {
        guard let report, let draft, !isSaving else { return [] }
        let fields = Self.requestedFields(in: report, draft: draft)
        if fields.contains(.pool), !report.canApplyPoolConfiguration || isSaving(.pool) { return [] }
        // The limit comes first because saving labels can start runner registration.
        return RunnerSetting.allCases.filter { fields.contains($0) && !isSaving($0) }
    }

    var showsSave: Bool {
        guard isOnline else { return false }
        guard let vm = publicVM else { return report != nil }
        guard let storage = vm.details?.storage else { return false }
        return vm.target != nil && vm.state != .offline && storage.pending == nil
    }
    var canSave: Bool { canAdminister && isOnline && (publicVM != nil ? canEditPublicStorage && hasEdits : !fieldsToSave.isEmpty) }

    var hasEdits: Bool {
        if let vm = publicVM {
            guard let storageEdit = paired?.storageEdit, storageEdit.target == vm.target else { return false }
            return storageEdit.path != vm.details?.storage?.directory.path
        }
        guard let report, let draft else { return false }
        return !draft.errors.isEmpty || !draft.editedFields(in: report).isEmpty
    }

    func revert() {
        paired?.storageEdit = nil
        paired?.storageFailure = nil
        guard let report else { return }
        draft?.revert(to: report)
    }

    func save() {
        guard isOnline else { return }
        if publicVM != nil {
            guard case .listed(let macs, let id) = source, canSave, let paired, let edit = paired.storageEdit else { return }
            paired.savingPublicStorage = true
            Task {
                defer { paired.savingPublicStorage = false }
                do {
                    try await macs.changePublic(.saveStorage(directory: edit.path), target: edit.target, of: id)
                    if paired.publicVM?.target == edit.target {
                        paired.storageEdit = nil
                        paired.storageFailure = nil
                    }
                } catch {
                    if paired.storageEdit?.target == edit.target { paired.storageFailure = error.localizedDescription }
                }
            }
            return
        }
        draft?.save.start(fieldsToSave) { [source, registrationsChanged] field in
            await AuditOperation.$current.withValue(.init()) {
                switch source {
                case .thisMac(let settings):
                    guard Self.requestedFields(in: HostSettingsReport(settings), draft: settings.runnerDraft).contains(field) else { return }
                    switch field {
                    case .pool: await settings.applyPoolConfiguration()
                    case .runnerLabels: await settings.saveRunnerLabelsInput()
                    case .xcode: await settings.saveXcodeSelection()
                    case .buildService: await settings.saveBuildServiceSelection()
                    case .storage: await settings.saveStorageSelection()
                    }
                case .listed(let macs, let id):
                    guard let settings = macs.settings(of: id), let report = settings.report,
                          Self.requestedFields(in: report, draft: settings.runnerDraft).contains(field) else { return }
                    var updateRegistrations = false
                    switch field {
                    case .pool: updateRegistrations = await macs.applyPoolConfiguration(of: id)
                    case .runnerLabels:
                        let changed = await macs.saveRunnerLabels(of: id)
                        updateRegistrations = changed || (report.runnerLabelsReadError != nil && settings.report?.runnerLabelsReadError == nil)
                    case .xcode:
                        await macs.saveXcodeSelection(of: id)
                        updateRegistrations = true
                    case .buildService: await macs.saveBuildService(of: id)
                    case .storage: await macs.saveStorageDirectory(of: id)
                    }
                    settings.runnerDraft.finishPairedSave(field)
                    if updateRegistrations { await registrationsChanged() }
                }
            }
        }
    }

    // MARK: Removal

    /// A public runner must go offline before its pairing can be removed.
    var removalCandidate: ListedMac? {
        if let vm = paired?.publicVM, vm.state != .offline { return nil }
        if case .listed(let macs as PairedMacs, let id) = source, macs.grantedHost?.id == id { return nil }
        return listedMac
    }

    var removalError: String? { paired?.removalError }

    var canRemove: Bool { removalCandidate != nil && relayAnswers && (relay == nil || canAdminister) }

    private let removalCheck = RefreshTask()
    private(set) var checkingRemoval = false
    var removalMessage: String?

    func checkRemoval() {
        checkingRemoval = true
        removalCheck.start { [weak self] in
            guard let self else { return }
            let message = await removalConsequence()
            guard !Task.isCancelled else { return }
            checkingRemoval = false
            removalMessage = message
        }
    }

    func cancelRemovalCheck() {
        removalCheck.stop()
        checkingRemoval = false
        removalMessage = nil
    }

    struct Removal {
        let mac: ListedMac
        let button: LocalizedStringResource
        let question: LocalizedStringResource
        let action: LocalizedStringResource
    }

    var removal: Removal? {
        guard case .listed(let macs, _) = source, let mac = removalCandidate else { return nil }
        return switch macs.role {
        case .coordinator:
            Removal(mac: mac, button: isRemoving ? "Removing…" : "Remove Runner…",
                    question: "Remove \(mac.name)?", action: "Remove")
        case .client:
            Removal(mac: mac, button: isRemoving ? "Disconnecting…" : "Disconnect Coordinator…",
                    question: "Disconnect \(mac.name)?", action: "Disconnect")
        }
    }

    /// What ending the pairing changes, for the question that confirms it.
    func removalConsequence() async -> String {
        guard case .listed(let macs, _) = source, let mac = listedMac else { return "" }
        let pairing = switch macs.role {
        case .coordinator: "\(macs.pairedWith.subject) will stop managing \(mac.name). To manage it again, pair the Macs again."
        case .client:
            (macs as? PairedMacs)?.continuingAccess(afterRemoving: mac.id)
                ?? "This Mac will disconnect from \(mac.name). To show it again, pair the Macs again."
        }
        let impact = await macs.removalImpact(of: mac)
        return [impact, pairing].compactMap { $0 }.joined(separator: " ")
    }

    /// Ends the pairing with the Mac.
    func remove() {
        guard case .listed(let macs, let id) = source else { return }
        isRemoving = true
        Task {
            await macs.remove(id)
            isRemoving = false
            if !macs.listedMacs.contains(where: { $0.id == id }) { removed() }
        }
    }
}
