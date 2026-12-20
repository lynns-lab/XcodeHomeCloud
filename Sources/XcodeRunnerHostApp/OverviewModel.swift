import DistributionKit
import Foundation
import Observation
import ParameterStoreKit
import SecretsManagerKit
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// A window's settings and runners. A remote source stays bound to one pairing even if a command
/// replaces the dashboard's manager while a pane is saving.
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

    /// Only a manager can add runners.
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

    var githubActionError: String? {
        guard case .remote(let hosts, let host) = self else { return nil }
        return hosts.settings(of: host.id)?.githubError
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

    /// Whether the GitHub controls wait: for a manager to answer a request, or for this Mac to apply a job limit, which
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

    /// Opens the page that chooses the GitHub App's repositories. A manager's page opens in this Mac's browser.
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

    func applyRepositorySelection(_ selection: [RepositoryEdits]) async {
        switch self {
        case .local(let settings): settings.github.applyRepositorySelection(selection)
        case .remote(let hosts, let host): await hosts.applyRepositorySelection(selection, of: host.id)
        }
    }
}

/// The window groups repositories by pane. The manager still checks edits against each registration scope.
enum RepositoryPane {
    case privateRunners, publicRunners

    var title: String {
        switch self {
        case .privateRunners: "Private Repositories"
        case .publicRunners: "Public Repositories"
        }
    }

    var scopes: [RepositoryScope] {
        switch self {
        case .privateRunners: [.privateRunners, .other]
        case .publicRunners: [.publicRunners]
        }
    }
}

/// General, the repository panes and Environments each keep their own selection in the window.
@MainActor @Observable
final class OverviewModel: PaneSaving {
    let manager: ManagerSource
    let pane: HostPane

    var repositoryPane: RepositoryPane? {
        if case .repositories(let pane) = pane { pane } else { nil }
    }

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
        guard repositoryPane == .publicRunners, let publicRunners else { return nil }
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

    init(manager: ManagerSource, pane: HostPane, addMac: @escaping @MainActor () -> Void = {}) {
        self.manager = manager
        self.pane = pane
        pairManagedMac = addMac
    }

    var localManager: HostSettingsModel? {
        guard let settings = manager.localSettings, settings.management.manager == nil else { return nil }
        return settings
    }

    var github: GitHubReport? { manager.github }
    var connection: MacConnection? { manager.connection }
    var waitingForSettings: Bool {
        if manager.awaitingFirstGroupReport { return true }
        guard github == nil, connection?.status == .checking, manager.connectionFailure == nil else { return false }
        return pane != .environments || (jobOptions == nil && jobOptionsError == nil)
    }
    var publicRunners: [PublicRunnerStatus]? { manager.publicRunners }

    // MARK: GitHub

    // A connected account also reports registration problems. Only show a failure of Disconnect here.
    private var disconnectError: String?

    var accountErrors: [String] {
        guard let github else { return [] }
        if github.accountLogin != nil && github.managerName == nil {
            guard let disconnectError, disconnectError == manager.githubActionError || disconnectError == github.errorMessage else { return [] }
            return [disconnectError]
        }
        let error = manager.githubActionError
        return [error, github.errorMessage == error ? nil : github.errorMessage].compactMap { $0 }
    }

    func signOut(confirmedLogin: String) {
        Task {
            switch manager {
            case .local(let settings): await settings.github.signOut(confirmedLogin: confirmedLogin)
            case .remote(let hosts, let host): await hosts.signOut(of: host.id, confirmedLogin: confirmedLogin)
            }
            disconnectError = manager.githubActionError ?? github?.errorMessage
        }
    }

    var repositories: [GitHubRepository] {
        guard let github, let repositoryPane else { return [] }
        return repositoryPane.scopes.flatMap { github.repositories(in: $0) }
    }

    var unlisted: [RepositoryRunnerReport] {
        guard repositoryPane == .privateRunners, let github else { return [] }
        let listed = Set(github.selectableRepositories.map(\.id))
        return github.runnerStatuses.filter { !listed.contains($0.id) }
    }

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
        guard repositoryPane != nil, showsSave, let github, !github.isBusy,
              !isSaving, !github.isLoadingRepositories, !manager.isWaitingForGitHub, selection == savedSelection else { return false }
        if github.errorMessage != nil { return true }
        let visible = visibleIDs.union(unlisted.map(\.id))
        return github.runnerStatuses.contains { visible.contains($0.id) && $0.errorMessage != nil }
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

    var showsSave: Bool {
        switch pane {
        case .environments:
            guard case .shared = selectedEnvironment else { return false }
            return jobOptions != nil
        case .repositories:
            guard let github else { return false }
            return github.accountLogin != nil && github.managerName == nil && github.configurationReadError == nil
        default: return false
        }
    }

    var canSave: Bool {
        guard showsSave, hasEdits, connection == nil, !isSaving else { return false }
        if pane == .environments { return true }
        guard let github else { return false }
        return !github.isBusy && !github.isLoadingRepositories && !manager.isWaitingForGitHub
    }

    var isSavingJobOptions: Bool { draft?.save.pending.contains(.jobOptions) == true }
    var isSavingRepositories: Bool { draft?.save.pending.contains(.repositories) == true }
    var saveProgress: (completed: Int, total: Int)? { draft?.save.progress }

    var hasEdits: Bool {
        if pane == .environments { return draft?.jobOptions.isEmpty == false }
        return showsSave && selection != savedSelection
    }

    func revert() {
        guard showsSave else { return }
        if pane == .environments {
            draft?.jobOptions = [:]
            draft?.jobOptionsError = nil
        } else {
            selection = savedSelection
        }
    }

    func retryRegistration() {
        guard canRetryRegistration else { return }
        apply([])
    }

    func save() {
        guard canSave, let draft else { return }
        if pane == .environments {
            draft.save.start([.jobOptions]) { [manager] _ in
                await draft.saveJobOptions { try await manager.saveJobOptions($0) }
            }
        } else if let repositoryPane, let github, let login = github.accountLogin {
            let added = selection.subtracting(savedSelection)
            let removed = savedSelection.subtracting(selection)
            let edits = repositoryPane.scopes.compactMap { scope -> RepositoryEdits? in
                let ids = Set(github.repositories(in: scope).map(\.id))
                guard !ids.isDisjoint(with: added) || !ids.isDisjoint(with: removed) else { return nil }
                return RepositoryEdits(scope: scope, login: login, added: added.intersection(ids), removed: removed.intersection(ids))
            }
            apply(edits)
        }
    }

    private func apply(_ edits: [RepositoryEdits]) {
        draft?.save.start([.repositories]) { [manager] _ in
            await manager.applyRepositorySelection(edits)
        }
    }

    // MARK: Other Macs

    /// Pairs the Mac with a Mac for it to manage.
    func addManagedMac() { pairManagedMac() }
}
