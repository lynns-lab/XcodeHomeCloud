import DistributionKit
import Foundation
import Observation
import ParameterStoreKit
import SecretsManagerKit
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// A window's settings and runners. A remote source stays bound to one pairing even if a command
/// replaces the dashboard's host while a pane is saving.
@MainActor
enum ManagerSource {
    case local(HostSettingsModel)
    case remote(PairedMacs, PairedMac)

    var localSettings: HostSettingsModel? {
        if case .local(let settings) = self { settings } else { nil }
    }

    var managedMacs: any MacList {
        switch self {
        case .local(let settings): settings.managedMacs
        case .remote(let hosts, let host): hosts.macsManaged(by: host.id)
        }
    }

    /// Whether the Mac can pair with a Mac for it to manage. A Mac that another Mac manages cannot.
    var canAddManagedMac: Bool {
        switch self {
        case .local(let settings): settings.canAddMacs
        case .remote(let hosts, let host): hosts.macsManaged(by: host.id).canAddMacs
        }
    }

    var publicRunners: [PublicRunnerStatus]? {
        switch self {
        case .local(let settings):
            let macs = settings.managedMacs
            return [settings.publicVM].compactMap { $0 } + macs.listedMacs.compactMap { macs.runnerStatus(of: $0).publicVM }
        case .remote(let hosts, let host): return hosts.macsManaged(by: host.id).runnerMacs?.compactMap(\.publicVM)
        }
    }

    func repositoryEntries(_ request: RepositoryEnvironmentRequest) async throws -> [RepositoryEntry] {
        switch self {
        case .local(let settings): return try settings.repositoryEntries(request)
        case .remote(let hosts, let host):
            guard case .repositoryEntries(let entries) = try await hosts.dashboardReply(.repositoryEntries(request), from: host)
            else { throw HostLinkError.unexpectedReply }
            return entries
        }
    }

    func distribution(_ request: DistributionRequest) async throws -> DistributionReport {
        switch self {
        case .local(let settings):
            try settings.management.prepareLocalSubmission()
            return try await settings.distribution.answer(request, from: submitterID, settings: settings)
        case .remote(let hosts, let host): return try await hosts.distribution(request, on: host)
        }
    }

    var mac: MacReference {
        switch self {
        case .local: .thisMac
        case .remote(_, let host): MacReference(name: host.name)
        }
    }

    /// Keep repositories visible while the manager is unreachable.
    var github: GitHubReport? {
        switch self {
        case .local(let settings): settings.github.report
        case .remote(let hosts, let host): hosts.settings(of: host.id)?.github
        }
    }

    /// The connection failure shown alongside the last report.
    var connection: MacConnection? {
        guard case .remote(let hosts, let host) = self, hosts.answer(of: host.id) == nil else { return nil }
        return MacConnection(of: host.listed, in: hosts)
    }

    /// Problems reading or changing the host and its runners.
    var notices: [String] {
        switch self {
        case .local(let settings): settings.managedMacs.settingsSyncErrors()
        case .remote(let hosts, let host):
            [hosts.paneMessage, hosts.answer(of: host.id)?.settings.githubError, managedMacs.paneMessage].compactMap { $0 }
        }
    }

    var selectedRepositoryIDs: Set<Int> {
        get {
            switch self {
            case .local(let settings): settings.github.selectedRepositoryIDs
            case .remote(let hosts, let host): hosts.settings(of: host.id)?.selectedRepositoryIDs ?? []
            }
        }
        nonmutating set {
            switch self {
            case .local(let settings): settings.github.selectedRepositoryIDs = newValue
            case .remote(let hosts, let host): hosts.settings(of: host.id)?.selectedRepositoryIDs = newValue
            }
        }
    }

    /// Whether the GitHub controls wait: for a host to answer a request, or for this Mac to apply a job limit, which
    /// changes the runners that it registers.
    var isWaitingForGitHub: Bool {
        switch self {
        case .local(let settings): settings.isApplyingPoolConfiguration
        case .remote(let hosts, let host): hosts.settings(of: host.id)?.isChangingGitHub ?? false
        }
    }

    /// Starts the sign-in, whose code the pane then shows.
    func signIn() {
        switch self {
        case .local(let settings): settings.github.signIn()
        case .remote(let hosts, let host): Task { await hosts.signIn(to: host.id) }
        }
    }

    func cancelSignIn() {
        switch self {
        case .local(let settings): settings.github.cancelConnection()
        case .remote(let hosts, let host): Task { await hosts.cancelSignIn(to: host.id) }
        }
    }

    func signOut(confirmedLogin: String) {
        switch self {
        case .local(let settings): Task { await settings.github.signOut(confirmedLogin: confirmedLogin) }
        case .remote(let hosts, let host): Task { await hosts.signOut(of: host.id, confirmedLogin: confirmedLogin) }
        }
    }

    /// Opens the page that chooses the GitHub App's repositories. A host's page opens in this Mac's browser.
    func addRepositories() {
        switch self {
        case .local(let settings): settings.github.installApp()
        case .remote(let hosts, let host): hosts.addRepositories(to: host.id)
        }
    }

    func reloadRepositories() {
        switch self {
        case .local(let settings): Task { await settings.github.reloadRepositories() }
        case .remote(let hosts, let host): Task { await hosts.reloadRepositories(of: host.id) }
        }
    }

    var jobOptions: HostJobOptions? {
        switch self {
        case .local(let settings): settings.management.manager == nil ? settings.jobOptions : nil
        case .remote(let hosts, let host): github?.managerName == nil ? hosts.settings(of: host.id)?.report?.jobOptions : nil
        }
    }

    var draft: HostSettingsDraft? {
        switch self {
        case .local(let settings): settings.hostDraft
        case .remote(let hosts, let host): hosts.settings(of: host.id)?.hostDraft
        }
    }

    var jobOptionsError: String? {
        if let error = draft?.jobOptionsError { return error }
        switch self {
        case .local(let settings): return settings.jobOptionsReadError
        case .remote(let hosts, let host): return hosts.settings(of: host.id)?.report?.jobOptionsReadError
        }
    }

    func saveJobOptions(_ edits: HostJobOptions.Edits) async throws {
        switch self {
        case .local(let settings):
            try settings.saveJobOptions(edits)
            await settings.managedMacs.distributeJobOptions()
            if edits[.environment] != nil { await settings.github.synchronize() }
        case .remote(let hosts, let host):
            try await hosts.saveJobOptions(edits, of: host.id)
        }
    }

    func applyRepositorySelection(_ selection: RepositoryEdits?) async {
        switch self {
        case .local(let settings): settings.github.applyRepositorySelection(selection)
        case .remote(let hosts, let host): await hosts.applyRepositorySelection(selection, of: host.id)
        }
    }
}

/// What the Settings pane shows and does for a Mac: this Mac in its own window, or a host on a dashboard. It has the
/// Mac's roles, GitHub sign-in, repositories, and pairings.
@MainActor @Observable
final class OverviewModel: PaneSaving {
    let manager: ManagerSource
    let scope: RepositoryScope
    var editsEnvironment = false

    enum EnvironmentSelection: Hashable {
        case shared(HostJobOptions.Kind)
        case repository(Int)
    }

    var selectedEnvironment: EnvironmentSelection? = .shared(.buildSettings)
    var selectedEntries: [HostJobOptions.Kind: HostJobOptions.Entry.ID] = [:]
    private(set) var repositoryEnvironment: RepositoryEnvironmentModel?

    var environmentRepositories: [GitHubRepository] {
        guard let github else { return [] }
        return github.environmentRepositories(in: .privateRunners) + github.environmentRepositories(in: .publicRunners)
    }

    func updateEnvironment(visible: Bool) {
        if let current = repositoryEnvironment,
           current.login != github?.accountLogin || !environmentRepositories.contains(current.repository) {
            current.stop()
            repositoryEnvironment = nil
        }
        guard visible, connection == nil, let login = github?.accountLogin, case .repository(let id) = selectedEnvironment,
              let repository = environmentRepositories.first(where: { $0.id == id }) else {
            repositoryEnvironment?.stop()
            return
        }
        if repositoryEnvironment?.repository != repository {
            repositoryEnvironment?.stop()
            repositoryEnvironment = RepositoryEnvironmentModel(repository: repository, login: login)
        }
        repositoryEnvironment?.update(using: self)
    }

    var query = ""
    var owner = ""
    var showRunners: (@MainActor () -> Void)?

    func publicAvailability(for id: Int) -> String? {
        guard scope == .publicRunners, let publicRunners else { return nil }
        let matches = publicRunners.filter {
            ($0.details?.vmCount ?? 1) > 0 && ($0.repositoryID == id || $0.details?.repositories?.contains(where: { $0.id == id }) == true)
        }
        guard !matches.isEmpty else { return "Waiting for a VM runner" }
        let ready = matches.reduce(0) { total, vm in
            guard vm.state != .offline, vm.details?.isPaused != true else { return total }
            let repository = vm.details?.repositories?.first { $0.id == id }
            return total + (repository?.readyCount ?? (repository?.error == nil ? vm.readyCount : 0))
        }
        if ready > 0 { return ready == 1 ? "1 VM ready" : "\(ready) VMs ready" }
        let errors = matches.compactMap { vm in vm.details?.repositories?.first { $0.id == id }?.error }
        return errors.first ?? matches.map {
            $0.state == .waitingForJob ? "Waiting for a VM listener" : $0.state.rawValue
        }.sorted().first
    }

    private let pairManagedMac: @MainActor () -> Void

    init(manager: ManagerSource, scope: RepositoryScope = .other, addMac: @escaping @MainActor () -> Void) {
        self.manager = manager
        self.scope = scope
        pairManagedMac = addMac
    }

    var localManager: HostSettingsModel? {
        guard let settings = manager.localSettings, settings.management.manager == nil else { return nil }
        return settings
    }

    var github: GitHubReport? { manager.github }
    var connection: MacConnection? { manager.connection }
    var publicRunners: [PublicRunnerStatus]? { manager.publicRunners }

    // MARK: GitHub

    var repositories: [GitHubRepository] { github?.repositories(in: scope) ?? [] }
    private var visibleIDs: Set<Int> { Set(repositories.map(\.id)) }
    var savedSelection: Set<Int> { github?.savedRepositoryIDs.intersection(visibleIDs) ?? [] }

    var selection: Set<Int> {
        get { manager.selectedRepositoryIDs.intersection(visibleIDs) }
        set {
            let visible = visibleIDs
            manager.selectedRepositoryIDs = manager.selectedRepositoryIDs.subtracting(visible).union(newValue.intersection(visible))
        }
    }

    var canRetryRegistration: Bool {
        guard let github, github.accountLogin != nil, github.managerName == nil, github.configurationReadError == nil, !github.isBusy,
              !isSaving, !github.isLoadingRepositories, !manager.isWaitingForGitHub, selection == savedSelection else { return false }
        if github.errorMessage != nil { return true }
        let visible = visibleIDs
        return github.runnerStatuses.contains { status in
            status.errorMessage != nil && (visible.contains(status.id) ||
                (scope == .other && !github.selectableRepositories.contains { $0.id == status.id }))
        }
    }

    var jobOptions: HostJobOptions? { manager.jobOptions }
    private var draft: HostSettingsDraft? { manager.draft }
    var jobOptionsError: String? { manager.jobOptionsError }

    subscript(jobOptions kind: HostJobOptions.Kind) -> [HostJobOptions.Entry] {
        get { draft?.jobOptions[kind] ?? jobOptions?[kind] ?? [] }
        set {
            draft?.jobOptions[kind] = newValue == jobOptions?[kind] ? nil : newValue
            draft?.jobOptionsError = nil
        }
    }

    private var canSaveSelection: Bool {
        guard !editsEnvironment, hasEdits, let github else { return false }
        return !github.isBusy && !github.isLoadingRepositories && !manager.isWaitingForGitHub
    }

    private var canSaveOptions: Bool { editsEnvironment && jobOptions != nil && draft?.jobOptions.isEmpty == false }
    var canSave: Bool { connection == nil && !isSaving && (canSaveOptions || canSaveSelection) }

    var isSavingJobOptions: Bool { draft?.save.pending.contains(.jobOptions) == true }
    var isSavingRepositories: Bool { draft?.save.pending.contains(.repositories) == true }
    var saveProgress: (completed: Int, total: Int)? { draft?.save.progress }

    var hasEdits: Bool {
        if editsEnvironment { return canSaveOptions }
        guard let github, github.accountLogin != nil, github.managerName == nil, github.configurationReadError == nil else { return false }
        return selection != savedSelection
    }

    func revert() {
        if !editsEnvironment, github != nil { selection = savedSelection }
        if editsEnvironment {
            draft?.jobOptions = [:]
            draft?.jobOptionsError = nil
        }
    }

    func retryRegistration() {
        guard canRetryRegistration else { return }
        apply([.repositories])
    }

    func save() {
        guard canSave else { return }
        var fields: [HostSettingsDraft.Field] = []
        if canSaveOptions { fields.append(.jobOptions) }
        if canSaveSelection { fields.append(.repositories) }
        apply(fields)
    }

    private func apply(_ fields: [HostSettingsDraft.Field]) {
        guard let draft else { return }
        let editedSelection: RepositoryEdits?
        if let login = github?.accountLogin, selection != savedSelection {
            editedSelection = RepositoryEdits(scope: scope, login: login, added: selection.subtracting(savedSelection),
                                             removed: savedSelection.subtracting(selection))
        } else {
            editedSelection = nil
        }
        draft.save.start(fields) { [manager] field in
            switch field {
            case .jobOptions: await draft.saveJobOptions { try await manager.saveJobOptions($0) }
            case .repositories: await manager.applyRepositorySelection(editedSelection)
            }
        }
    }

    // MARK: Other Macs

    var managedMacCount: Int { manager.managedMacs.listedMacs.count }

    /// Pairs the Mac with a Mac for it to manage.
    func addManagedMac() { pairManagedMac() }

    /// This Mac's pairings with the Macs that manage and show it. Another Mac's pairings are changed on that Mac.
    var management: HostManagement? {
        manager.localSettings?.management
    }

    // MARK: Roles

    /// Whether this Mac is a host, which signs in to GitHub and registers runners for itself and the Macs that it
    /// manages. It is none once a host on another Mac manages it, or while it waits for one. A host on a dashboard
    /// has no roles here, because they are changed on that Mac.
    var isHost: Bool? {
        guard let management else { return nil }
        return management.manager == nil && management.pairingWindow?.role != .manager
    }

    /// Whether this Mac can stop being a host now. A Mac that manages Macs cannot, and one wait for a Mac runs at a
    /// time.
    var canStopHosting: Bool {
        guard let settings = manager.localSettings else { return false }
        return settings.canAllowManagement && settings.management.pairingWindow == nil
    }

    /// Waits for a host on another Mac to pair with this Mac and manage it.
    func stopHosting() {
        guard canStopHosting else { return }
        management?.allowManagement()
    }

    /// Makes this Mac a host again: it stops waiting for a host, or ends its management by one.
    func becomeHost() {
        guard let management else { return }
        if management.manager != nil { management.stopManagement() } else { management.cancelPairing() }
    }

    /// Whether this Mac is a runner, which takes jobs. A host that is none still registers the runners of the Macs
    /// that it manages.
    var isRunner: Bool? {
        manager.localSettings.map { !$0.isPaused }
    }

    /// Resumes or pauses this Mac, which starts or stops its runner services without changing their registrations.
    func setRunner(_ isRunner: Bool) {
        manager.localSettings?.setPaused(!isRunner)
    }

    /// Why this Mac did not pause or resume.
    var runnerError: String? {
        manager.localSettings?.pauseError
    }

    /// What this Mac's last changes to the Macs that it manages left to tell.
    var managedMacsMessage: String? {
        manager.localSettings?.managedMacs.paneMessage
    }
}
