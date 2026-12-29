import DistributionKit
import Foundation
import Observation
import ParameterStoreKit
import SecretsManagerKit
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// A window's settings and runners. A remote source stays bound to one pairing even if a command
/// replaces the paired Mac's coordinator while a pane is saving.
@MainActor
enum CoordinatorSource {
    case local(HostSettingsModel)
    case remote(PairedMacs, PairedMac)

    var localSettings: HostSettingsModel? {
        if case .local(let settings) = self { settings } else { nil }
    }

    var accessReport: AccessReport? {
        switch self {
        case .local(let settings): settings.management.accessReport(admin: true)
        case .remote(let hosts, let host): hosts.settings(of: host.id)?.report?.accessReport
        }
    }

    var canAdminister: Bool {
        switch self {
        case .local: true
        case .remote(let hosts, let host): hosts.settings(of: host.id)?.report?.access == .admin
        }
    }

    func access(_ request: AccessRequest) async throws -> AccessReport {
        switch self {
        case .local(let settings): return try settings.management.access(request)
        case .remote(let hosts, let host):
            guard case .access(let report) = try await hosts.clientReply(.access(request), from: host)
            else { throw HostLinkError.unexpectedReply }
            // Reads are point-in-time checks. Only settings refreshes and confirmed edits update the pane.
            if case .set = request { hosts.settings(of: host.id)?.updateAccess(report) }
            return report
        }
    }

    var managedMacs: any MacList {
        switch self {
        case .local(let settings): settings.managedMacs
        case .remote(let hosts, let host): hosts.macsManaged(by: host.id)
        }
    }

    /// Only a coordinator can add runners.
    var canAddManagedMac: Bool {
        guard canAdminister else { return false }
        return switch self {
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
        case .local(let settings): return try await settings.repositoryEntries(request)
        case .remote(let hosts, let host):
            guard case .repositoryEntries(let entries) = try await hosts.clientReply(.repositoryEntries(request), from: host)
            else { throw HostLinkError.unexpectedReply }
            return entries
        }
    }

    func releaseKeys(_ request: ReleaseKeyRequest) async throws -> ReleaseKeyReport {
        switch self {
        case .local(let settings): return try await settings.manageReleaseKeys(request)
        case .remote(let hosts, let host):
            guard case .releaseKeys(let result) = try await hosts.keyReply(.keys(request), on: host)
            else { throw HostLinkError.unexpectedReply }
            return result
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

    /// Keep repositories visible while the coordinator is unreachable.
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

    /// Whether the GitHub controls wait: for a coordinator to answer a request, or for this Mac to apply a job limit, which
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

    /// Opens the page that chooses the GitHub App's repositories. A coordinator's page opens in this Mac's browser.
    func addRepositories(organization: Bool = false) {
        switch self {
        case .local(let settings): settings.github.installApp(organization: organization)
        case .remote(let hosts, let host): hosts.addRepositories(to: host.id, organization: organization)
        }
    }

    func reloadRepositories() async {
        switch self {
        case .local(let settings): await settings.github.reloadRepositories()
        case .remote(let hosts, let host): await hosts.reloadRepositories(of: host.id)
        }
    }

    var jobOptions: HostJobOptions? {
        switch self {
        case .local(let settings): settings.management.coordinator == nil ? settings.jobOptions : nil
        case .remote(let hosts, let host): github?.coordinatorName == nil ? hosts.settings(of: host.id)?.report?.jobOptions : nil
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
            try await AuditOperation.$current.withValue(.init()) {
                do { try await settings.saveJobOptions(edits) }
                catch {
                    settings.recordChange("configuration.jobDefaults", "failed")
                    throw error
                }
                settings.managedMacs.distributeJobOptions()
                if edits.entries[.environment] != nil { await settings.github.synchronize() }
            }
        case .remote(let hosts, let host):
            try await hosts.saveJobOptions(edits, of: host.id)
        }
    }

    func setCacheBranch(_ branch: String?, repository: Int, login: String) async throws {
        switch self {
        case .local(let settings): try await settings.github.setCacheBranch(branch, repository: repository, login: login)
        case .remote(let hosts, let host): try await hosts.setCacheBranch(branch, repository: repository, login: login, of: host.id)
        }
    }

    func applyRepositorySelection(_ selection: RepositoryEdits?) async {
        switch self {
        case .local(let settings): settings.github.applyRepositorySelection(selection)
        case .remote(let hosts, let host): await hosts.applyRepositorySelection(selection, of: host.id)
        }
    }
}

/// Each repository scope keeps its own filter and unsaved selection.
@MainActor @Observable
final class OverviewModel: PaneSaving {
    let coordinator: CoordinatorSource
    let pane: HostPane

    var scope: RepositoryScope? {
        if case .repositories(let scope) = pane { scope } else { nil }
    }

    var sharedKind = HostJobOptions.Kind.buildSettings
    var selectedKeyID: UUID?
    var selectedRepositoryID: Int?
    @ObservationIgnored weak var windowPanes: WindowPanes?

    func openRepository(_ id: Int, section: RepositoryEnvironmentModel.Section) {
        guard let repository = environmentRepositories.first(where: { $0.id == id }) else { return }
        let scope = RepositoryScope(repository)
        if let list = windowPanes?.repositories(scope), !list.repositoryRows.contains(where: { $0.id == id }) {
            list.query = ""
            list.owner = ""
        }
        selectedRepositoryID = id
        windowPanes?.open(.repositories(scope))
        updateEnvironment(repositoryVisible: true)
        selectedRepositoryEnvironment?.section = section
    }

    func openKey(_ id: UUID) {
        selectedKeyID = id
        windowPanes?.open(.releaseKeys)
    }

    var editingOption: HostJobOptions.Entry? {
        didSet { optionsAtEditStart = editingOption == nil ? nil : coordinator.jobOptions }
    }
    private var optionsAtEditStart: HostJobOptions?
    private(set) var repositoryEnvironment: RepositoryEnvironmentModel?
    let keychain = ReleaseKeychainModel()

    var environmentRepositories: [GitHubRepository] {
        guard let github else { return [] }
        return github.environmentRepositories(in: .privateRunners) + github.environmentRepositories(in: .publicRunners)
    }

    var selectedKey: ReleaseKey? {
        keychain.keys.first { $0.id == selectedKeyID }
    }

    var selectedRepositoryEnvironment: RepositoryEnvironmentModel? {
        guard let id = selectedRepositoryID, let current = repositoryEnvironment,
              current.repository.id == id, current.login == github?.accountLogin,
              environmentRepositories.contains(current.repository) else { return nil }
        return current
    }

    func environmentMessages(for pane: HostPane) -> [String] {
        if case .repositories = pane, let current = selectedRepositoryEnvironment {
            guard current.section == .entries else { return [] }
            return [current.actions ? current.scopeError : nil, current.entries?.error].compactMap { $0 }
        }
        guard pane == .buildSettings, let jobOptionsError else { return [] }
        return [jobOptionsError]
    }

    var accessError: String?
    private(set) var changingAccess = false

    func setAccess(_ value: MacAccess, for id: UUID) {
        guard !changingAccess, coordinator.canAdminister else { return }
        changingAccess = true
        Task {
            defer { changingAccess = false }
            do { _ = try await coordinator.access(.set(id, value)) }
            catch { accessError = error.localizedDescription }
        }
    }

    func updateEnvironment(repositoryVisible: Bool, releaseKeysVisible: Bool = false, refresh: Bool = false) {
        defer {
            let section = repositoryVisible ? selectedRepositoryEnvironment?.section : nil
            let needsKeys = releaseKeysVisible || section == .entries || section == .distribution
            keychain.update(coordinator, visible: needsKeys && connection == nil, refresh: refresh)
        }
        if let current = repositoryEnvironment,
           current.login != github?.accountLogin || !environmentRepositories.contains(current.repository) {
            current.stop()
            repositoryEnvironment = nil
        }
        guard repositoryVisible, connection == nil, let login = github?.accountLogin, let id = selectedRepositoryID,
              let repository = environmentRepositories.first(where: { $0.id == id }) else {
            repositoryEnvironment?.stop()
            return
        }
        if repositoryEnvironment?.repository != repository {
            repositoryEnvironment?.stop()
            repositoryEnvironment = RepositoryEnvironmentModel(repository: repository, login: login)
        }
        repositoryEnvironment?.update(using: self, refresh: refresh)
    }

    var showingIssue = false
    var query = ""
    var owner = ""
    var owners: [String] {
        let names = repositories.map(\.fullName) + unlisted.map(\.fullName)
        return Set(names.map { String($0.prefix { $0 != "/" }) }).sorted()
    }

    var selectedOwner: String { owners.contains(owner) ? owner : "" }

    struct RepositoryRow: Identifiable {
        let id: Int
        let name: String
        let selected: Bool?
        var labels: [String] = []
        var guidance: String?
        var error: String?

        var status: String? { labels.isEmpty ? error : labels.joined(separator: " · ") }
        var details: [String] { [guidance, error].compactMap { $0 } }
        var warning: String? { labels.isEmpty ? nil : error }

        mutating func showRegistration(_ registration: RepositoryRunnerReport?, vmError: String? = nil) {
            if let registration, registration.isUnlinked && registration.registeredCount > 0 {
                labels.append("Removing…")
            }
            error = registration?.errorMessage ?? vmError
        }
    }

    var repositoryRows: [RepositoryRow] {
        guard let github else { return [] }
        let owner = selectedOwner
        let query = self.query
        func matches(_ name: String) -> Bool {
            (owner.isEmpty || name.hasPrefix(owner + "/")) && (query.isEmpty || name.localizedStandardContains(query))
        }
        let statuses = Dictionary(github.runnerStatuses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let vmErrors = publicRepositoryErrors
        let selected = selection
        var rows: [RepositoryRow] = []
        for repository in repositories where matches(repository.fullName) {
            let id = repository.id
            var row = RepositoryRow(id: id, name: repository.fullName, selected: selected.contains(id))
            if scope == .other {
                row.labels.append(repository.visibility == "internal" ? "Internal" : "Visibility unverified")
            }
            if github.changedVisibility.contains(id) {
                row.labels.append("Visibility changed")
                if scope != .other {
                    row.guidance = "Deselect and save, then select the repository and save again to authorize jobs."
                }
            }
            row.showRegistration(statuses[id], vmError: row.selected == true ? vmErrors[id] : nil)
            rows.append(row)
        }
        for status in unlisted where matches(status.fullName) {
            var row = RepositoryRow(id: status.id, name: status.fullName, selected: nil)
            row.showRegistration(status)
            rows.append(row)
        }
        return rows
    }

    var needsPublicVM: Bool {
        guard scope == .publicRunners, !selection.isEmpty, let publicRunners else { return false }
        return publicRunners.allSatisfy { $0.details?.vmCount == 0 }
    }

    var repositoryMessages: [String] {
        guard let github else { return [] }
        var messages = [coordinator.githubActionError, github.configurationReadError]
        // Saving can also return the individual registration errors together in the summary.
        let errors = github.runnerStatuses.compactMap(\.errorMessage).joined(separator: "\n")
        if let error = github.errorMessage, error != errors {
            messages.append(!errors.isEmpty && error.hasSuffix("\n" + errors) ? String(error.dropLast(errors.count + 1)) : error)
        }
        if needsPublicVM { messages.append("No public VMs configured") }
        var seen = Set<String>()
        return messages.compactMap { $0 }.filter { seen.insert($0).inserted }
    }

    var publicRepositoryErrors: [Int: String] {
        guard scope == .publicRunners, let publicRunners else { return [:] }
        var errors: [Int: String] = [:]
        for runner in publicRunners where runner.state != .offline && runner.details?.vmCount != 0 {
            for repository in runner.details?.repositories ?? [] {
                if let error = repository.error { errors[repository.id] = error }
            }
        }
        return errors
    }

    init(coordinator: CoordinatorSource, pane: HostPane) {
        self.coordinator = coordinator
        self.pane = pane
    }

    var localCoordinator: HostSettingsModel? {
        guard let settings = coordinator.localSettings, settings.management.coordinator == nil else { return nil }
        return settings
    }

    var github: GitHubReport? { coordinator.github }
    var connection: MacConnection? { coordinator.connection }
    var waitingForSettings: Bool {
        if coordinator.awaitingFirstGroupReport { return true }
        guard github == nil, connection?.status == .checking, coordinator.connectionFailure == nil else { return false }
        return pane != .buildSettings || (jobOptions == nil && jobOptionsError == nil)
    }
    var publicRunners: [PublicRunnerStatus]? { coordinator.publicRunners }

    // MARK: GitHub

    // A connected account can also report registration problems, which belong in Repositories.
    private var disconnectError: String?

    var accountErrors: [String] {
        guard let github else { return [] }
        if github.accountLogin != nil && github.coordinatorName == nil {
            if let error = coordinator.githubActionError ?? coordinator.localSettings?.github.actionError { return [error] }
            guard let disconnectError, disconnectError == github.errorMessage else { return [] }
            return [disconnectError]
        }
        let error = coordinator.githubActionError
        return [error, github.errorMessage == error ? nil : github.errorMessage].compactMap { $0 }
    }

    func signOut(confirmedLogin: String) {
        Task {
            switch coordinator {
            case .local(let settings): await settings.github.signOut(confirmedLogin: confirmedLogin)
            case .remote(let hosts, let host): await hosts.signOut(of: host.id, confirmedLogin: confirmedLogin)
            }
            disconnectError = coordinator.githubActionError ?? github?.errorMessage
        }
    }

    var repositories: [GitHubRepository] {
        guard let scope else { return [] }
        return github?.displayedRepositories(in: scope) ?? []
    }

    var unlisted: [RepositoryRunnerReport] {
        scope == .other ? github?.unlistedRegistrations ?? [] : []
    }

    private var visibleIDs: Set<Int> { Set(repositories.map(\.id)) }
    var savedSelection: Set<Int> { github?.savedRepositoryIDs.intersection(visibleIDs) ?? [] }

    var selection: Set<Int> {
        get { coordinator.selectedRepositoryIDs.intersection(visibleIDs) }
        set {
            let visible = visibleIDs
            coordinator.selectedRepositoryIDs = coordinator.selectedRepositoryIDs.subtracting(visible).union(newValue.intersection(visible))
        }
    }

    var canManageRepositories: Bool {
        guard scope != nil, let github else { return false }
        return github.accountLogin != nil && github.coordinatorName == nil && github.configurationReadError == nil
    }

    var showsRetryRegistration: Bool {
        guard connection == nil, canManageRepositories, let github else { return false }
        if github.registrationNeedsRetry { return true }
        let visible = visibleIDs.union(unlisted.map(\.id))
        return github.runnerStatuses.contains { visible.contains($0.id) && $0.errorMessage != nil }
    }

    var canRetryRegistration: Bool {
        coordinator.canAdminister && showsRetryRegistration && github?.canReloadRepositories == true && !isSaving &&
            !coordinator.isWaitingForGitHub && selection == savedSelection
    }

    var jobOptions: HostJobOptions? { optionsAtEditStart ?? coordinator.jobOptions }
    private var draft: HostSettingsDraft? { coordinator.draft }
    var jobOptionsError: String? { coordinator.jobOptionsError }

    subscript(jobOptions kind: HostJobOptions.Kind) -> [HostJobOptions.Entry] {
        get { draft?.jobOptions.entries[kind] ?? jobOptions?[kind] ?? [] }
        set {
            draft?.jobOptions.entries[kind] = newValue == jobOptions?[kind] ? nil : newValue
            draft?.jobOptionsError = nil
        }
    }

    var swiftBuildVersion: String {
        get {
            switch draft?.jobOptions.swiftBuild {
            case .release(let version): version
            case .runnerDefault: ""
            case nil: jobOptions?.swiftBuild?.version ?? ""
            }
        }
        set {
            let version = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
            // Re-entering the pinned tag repairs the package without first changing the fleet default.
            if version.isEmpty {
                draft?.jobOptions.swiftBuild = jobOptions?.swiftBuild == nil ? nil : .runnerDefault
            } else {
                draft?.jobOptions.swiftBuild = .release(version)
            }
            draft?.jobOptionsError = nil
        }
    }

    var swiftBatchCount: Int? {
        get {
            switch draft?.jobOptions.swiftBatching {
            case .automatic: nil
            case .fixed(let count): count
            case nil: jobOptions?.swiftBatchCount
            }
        }
        set {
            draft?.jobOptions.swiftBatching = newValue == jobOptions?.swiftBatchCount
                ? nil : newValue.map(HostJobOptions.SwiftBatching.fixed) ?? .automatic
            draft?.jobOptionsError = nil
        }
    }

    func updateJobOption(_ entry: HostJobOptions.Entry, in kind: HostJobOptions.Kind) {
        var rows = self[jobOptions: kind]
        if let index = rows.firstIndex(where: { $0.id == entry.id }) {
            guard rows[index] != entry else { return }
            rows[index] = entry
        } else {
            rows.append(entry)
        }
        self[jobOptions: kind] = rows
    }

    var showsSave: Bool {
        switch pane {
        case .buildSettings:
            return jobOptions != nil
        case .repositories:
            return coordinator.canAdminister && canManageRepositories && (scope != .other || !repositories.isEmpty)
        default: return false
        }
    }

    var canSave: Bool {
        guard coordinator.canAdminister, showsSave, hasEdits, connection == nil, !isSaving else { return false }
        if pane == .buildSettings { return true }
        guard let github else { return false }
        return !github.isBusy && !github.isLoadingRepositories && !coordinator.isWaitingForGitHub
    }

    var isSavingJobOptions: Bool { draft?.save.pending.contains(.jobOptions) == true }
    var isSavingRepositories: Bool { draft?.save.pending.contains(.repositories) == true }
    var saveProgress: (completed: Int, total: Int)? { draft?.save.progress }

    var hasEdits: Bool {
        if pane == .buildSettings { return draft?.jobOptions.isEmpty == false }
        return showsSave && selection != savedSelection
    }

    func revert() {
        guard showsSave else { return }
        if pane == .buildSettings {
            draft?.jobOptions = .init()
            draft?.jobOptionsError = nil
        } else {
            selection = savedSelection
        }
    }

    func retryRegistration() {
        guard canRetryRegistration else { return }
        apply(nil)
    }

    func save() {
        guard canSave, let draft else { return }
        if pane == .buildSettings {
            draft.save.start([.jobOptions]) { [coordinator] _ in
                await draft.saveJobOptions { try await coordinator.saveJobOptions($0) }
            }
        } else if let scope, let login = github?.accountLogin {
            let selected = selection
            let saved = savedSelection
            apply(RepositoryEdits(scope: scope, login: login, added: selected.subtracting(saved), removed: saved.subtracting(selected)))
        }
    }

    private func apply(_ edits: RepositoryEdits?) {
        draft?.save.start([.repositories]) { [coordinator] _ in
            await coordinator.applyRepositorySelection(edits)
        }
    }
}
