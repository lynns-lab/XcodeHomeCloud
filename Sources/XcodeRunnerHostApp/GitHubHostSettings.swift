import AppKit
import DistributionKit
import Foundation
import Network
import Observation
import RunnerBuildKit
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM

struct GitHubHostConfiguration: Codable, Equatable {
    var repositories: [GitHubRepository] = []
    var viewOnly: Set<Int> = []
    /// Repositories that left the selection while this Mac still had their runners.
    var unlinkedRepositories: [GitHubRepository] = []

    static func load(from url: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }

    func save(to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(self).write(to: url, options: .atomic)
    }
}

extension GitHubHostConfiguration {
    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        repositories = try container.decode([GitHubRepository].self, forKey: .repositories)
        viewOnly = try container.decodeIfPresent(Set<Int>.self, forKey: .viewOnly) ?? []
        // Settings saved before unlinking removed runners have no unlinked repositories.
        unlinkedRepositories = try container.decodeIfPresent([GitHubRepository].self, forKey: .unlinkedRepositories) ?? []
    }
}

@MainActor @Observable
final class GitHubHostSettings {
    let app: GitHubApp
    private let installation: HostInstallation
    private let record: URL
    private let authentication: GitHubAuthentication
    @ObservationIgnored private var packageAccess: GitHubPackageAccess?
    @ObservationIgnored private var packageUpdate: Task<Void, Never>?

    private struct QueueRead {
        let started: ContinuousClock.Instant
        var expires: ContinuousClock.Instant?
        let task: Task<GitHubClient.QueueSnapshot, any Error>
    }
    @ObservationIgnored private let queueNow: @MainActor () -> ContinuousClock.Instant
    private let runReadTimeout: Duration
    @ObservationIgnored var queueTimeline: GitHubJobTimeline?
    @ObservationIgnored private var queueQuotas: [Int: GitHubClient.QueueQuota] = [:]
    @ObservationIgnored private var queueReads: [Int: QueueRead] = [:]
    @ObservationIgnored private var queueSnapshots: [Int: GitHubClient.QueueSnapshot] = [:]
    private var queueAccessDenied: Set<Int> = []

    private final class RunRead {
        var page: GitHubClient.Page<GitHubClient.AttemptState>?
        var task: Task<Void, Never>?
        var readers: [UUID: AsyncStream<String>.Continuation] = [:]
        let started = Date()

        func finish(_ result: GitHubClient.Page<GitHubClient.AttemptState>?) {
            page = result
            task = nil
            for reader in readers.values {
                if let path = result?.contents.path { reader.yield(path) }
                reader.finish()
            }
            readers.removeAll()
        }
    }
    @ObservationIgnored private var runReads: [ActionKey: RunRead] = [:]

    private final class CompletedRuns {
        var page: GitHubClient.Page<[GitHubClient.CompletedRun]>?
        var read: [ActionAttempt: Date] = [:]
    }
    @ObservationIgnored private var completedRuns: [Int: CompletedRuns] = [:]
    @ObservationIgnored private(set) var completionTasks: [Int: Task<Void, Never>] = [:]

    private struct ActionKey: Hashable {
        let repository: Int
        let attempt: ActionAttempt?
    }

    private struct CachedActions {
        let snapshot: GitHubClient.ActionSnapshot
        let checked: ContinuousClock.Instant
        let readAt = Date()
        var dependencies: ActionJobGraph?

        func remaining(at now: ContinuousClock.Instant, repositories: Int, attemptNumber: Int?) -> TimeInterval? {
            let interval: Int
            switch snapshot {
            case .runs:
                // One page per repository, at most 600 scheduled checks per hour across the selection.
                interval = max(30, repositories * 6)
            case .jobs(_, let attempt, _):
                // A rerun can change the latest attempt, even after the previous one finished.
                if attemptNumber != nil, attempt.contents.status == "completed" { return nil }
                interval = attempt.contents.status == "in_progress" ? 10 : 30
            }
            return now.duration(to: checked.advanced(by: .seconds(interval))) / .seconds(1)
        }

        func reply(refreshAfter: TimeInterval?) -> HostLinkReply {
            switch snapshot {
            case .runs(let page):
                return .actionRuns(page.contents, refreshAfter: refreshAfter, readAt: readAt)
            case .jobs(let jobs, let attempt, _):
                let state = attempt.contents
                return .actionJobs(jobs, status: state.status, conclusion: state.conclusion,
                                   refreshAfter: state.status == "completed" ? nil : refreshAfter, readAt: readAt,
                                   dependencies: dependencies)
            }
        }
    }

    private final class ActionRead {
        var cached: CachedActions?
        var task: Task<HostLinkReply, Never>?
    }
    @ObservationIgnored private var actionReads: [ActionKey: ActionRead] = [:]

    private struct WorkflowKey: Hashable {
        let account: Int
        let repository: Int
        let file: GitHubClient.WorkflowFile
    }

    private struct WorkflowRead {
        let task: Task<Result<[WorkflowJobDefinition], GitHubClient.WorkflowFailure>, Never>
        var lastUsed: ContinuousClock.Instant?
        var retryAt: ContinuousClock.Instant?
    }
    @ObservationIgnored private var workflowReads: [WorkflowKey: WorkflowRead] = [:]
    private let client: GitHubClient
    private let provisioner: RunnerProvisioner
    private let pool: HostExecutionPool
    private let openURL: @MainActor (URL) -> Bool
    /// The manager registers GitHub runners on these Macs for the same repositories as on this Mac.
    @ObservationIgnored weak var pairedMacs: PairedMacs?
    /// This Mac's pairing with a manager, which then registers this Mac's runners instead.
    @ObservationIgnored weak var management: HostManagement?
    private var pairedProvisioners: [HostPairing.ID: RunnerProvisioner] = [:]
    private var savedConfiguration: GitHubHostConfiguration? {
        didSet {
            if oldValue?.repositories != savedConfiguration?.repositories {
                let selected = savedRepositoryIDs
                clearActionReads { !selected.contains($0) }
                updateRepositoryChoices()
            }
        }
    }
    private var configurationReadError: String?
    private var configuration: GitHubHostConfiguration { savedConfiguration ?? GitHubHostConfiguration() }
    private var connectionTask: Task<Void, Never>?
    private var synchronizationTask: Task<Void, Never>?
    var selectedRepositoryIDs: Set<Int> = []
    private var accountGeneration = 0
    private(set) var account: GitHubAccount? {
        didSet {
            accountGeneration += 1
            clearActionReads()
            if oldValue?.id != account?.id {
                clearQueueReads()
                listingError = nil
                registrationError = nil
                selectedRepositoryIDs = savedRepositoryIDs
            }
        }
    }
    private var listingGeneration: Int?
    private var appAccess = GitHubAppAccess() {
        didSet { if oldValue.repositories != repositories { updateRepositoryChoices() } }
    }
    var repositories: [GitHubRepository] { appAccess.repositories }
    private(set) var selectableRepositories: [GitHubRepository] = []
    private var installations: [GitHubInstallation] { appAccess.installations }
    private(set) var runnerStatuses: [RepositoryRunnerStatus] = []
    private(set) var deviceAuthorization: GitHubDeviceAuthorization?
    private var packageAccessError: String?
    private var actionError: String?
    private var listingError: String?
    private var registrationError: String?

    // Listing, saving and registering can fail and recover independently.
    var errorMessage: String? {
        let messages = [listingError, actionError, registrationError].compactMap { $0 }
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    // A rejected request can leave an error after it has already cleared the account.
    private func clearSignedOutErrors() {
        listingError = nil
        actionError = nil
        registrationError = nil
    }

    private(set) var isConnecting = false
    private(set) var isSynchronizing = false
    private(set) var isLoadingRepositories = false
    private(set) var hasRestored = false
    private var isReadingCredentials = false
    private(set) var isSavingSelection = false
    let reservations = GitHubJobReservations()
    private var isShuttingDown = false
    var storageIsReady = false

    /// Connection, selection, and registration updates serialize changes to the saved GitHub settings.
    var isBusy: Bool { isReadingCredentials || isConnecting || isSynchronizing || isSavingSelection }
    var canReloadRepositories: Bool { !isBusy && !isLoadingRepositories }
    var canDisconnect: Bool { !isBusy && !isLoadingRepositories }

    init(
        detectEnvironment: @escaping @Sendable (HostInstallation) async throws -> RunnerEnvironment.Detection = { try await RunnerEnvironment.detect($0) },
        installation: HostInstallation, pool: HostExecutionPool, app: GitHubApp = .xcodeHomeRunner,
        client: GitHubClient = .init(), authentication: GitHubAuthentication? = nil, provisioner: RunnerProvisioner? = nil,
        openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        queueNow: @escaping @MainActor () -> ContinuousClock.Instant = { .now },
        runReadTimeout: Duration = HostLink.requestTimeout
    ) {
        self.installation = installation
        self.app = app
        self.pool = pool
        self.client = client
        self.openURL = openURL
        self.queueNow = queueNow
        self.runReadTimeout = runReadTimeout
        self.record = installation.hostRoot.appending(path: "github-host.json")
        self.authentication = authentication
            ?? GitHubAuthentication(hostRoot: installation.hostRoot, clientID: app.clientID, client: client)
        self.provisioner = provisioner ?? RunnerProvisioner(
            installation: installation,
            installerURL: Bundle.main.bundleURL.appending(path: "Contents/Resources/HostSetup/install-github-runner.sh"),
            reservations: reservations, client: client, detectEnvironment: detectEnvironment
        )
        readConfiguration()
    }

    private func readConfiguration() {
        configurationReadError = nil
        do {
            savedConfiguration = try GitHubHostConfiguration.load(from: record)
        } catch CocoaError.fileReadNoSuchFile {
            savedConfiguration = nil
        } catch {
            savedConfiguration = nil
            configurationReadError = "XcodeHomeRunner could not read github-host.json. \(error.localizedDescription) "
                + "Check the file’s permissions and contents on that Mac, then press ⌘R."
        }
        selectedRepositoryIDs = savedRepositoryIDs
    }

    /// An unreadable file may still list repositories whose runners need to be removed.
    private func updateConfiguration(_ update: (inout GitHubHostConfiguration) throws -> Void) throws {
        if let configurationReadError { throw HostSettingsError(configurationReadError) }
        var next = configuration
        try update(&next)
        try next.save(to: record)
        savedConfiguration = next
    }

    private func updateRepositoryChoices() {
        var combined: [Int: GitHubRepository] = [:]
        for repository in configuration.repositories + repositories { combined[repository.id] = repository }
        selectableRepositories = combined.values.sorted { $0.fullName.localizedStandardCompare($1.fullName) == .orderedAscending }
    }

    func workflowRepository(for name: String) -> WorkflowInvocation.RepositoryContext? {
        // Saved selections and runner registrations can outlive a transfer or a rename.
        guard account != nil, listingGeneration == accountGeneration, let repository = repositories.first(where: {
            $0.fullName.caseInsensitiveCompare(name) == .orderedSame
        }) else { return nil }
        return .init(id: repository.id, ownerID: appAccess.repositoryOwnerIDs[repository.id], isPrivate: repository.isPrivate)
    }

    func compilationCacheRepositoryID(for name: String?) async -> Int? {
        guard let name, Checkout.validRepository(name) else { return nil }
        if let repository = (repositories + configuration.repositories).first(where: {
            $0.fullName.caseInsensitiveCompare(name) == .orderedSame
        }) { return repository.id }
        // A dashboard can pair directly with a managed runner. Such a Mac has
        // the manager's runner registrations but does not share its GitHub sign-in.
        guard management?.manager != nil else { return nil }
        return await Self.runnerRepositoryID(for: name, installation: installation)
    }

    @concurrent private nonisolated static func runnerRepositoryID(for name: String, installation: HostInstallation) async -> Int? {
        guard let runners = try? installation.runnerDirectories() else { return nil }
        for runner in runners.directories {
            guard let registration = try? runner.registration(as: RunnerFolder.Registration.self),
                  registration.repositoryFullName?.caseInsensitiveCompare(name) == .orderedSame,
                  let job = try? runner.jobRegistration() else { continue }
            return job.repositoryID
        }
        return nil
    }

    func managementChanged() {
        if management?.manager != nil { clearActionReads() }
        Task { await preparePackageAccess() }
    }

    func enablePackageAccess(on installation: HostInstallation) {
        packageAccess = GitHubPackageAccess(installation: installation, authentication: authentication)
    }

    /// A refresh owns the relay until it has either published its routes or finished cleaning up a failure.
    private func withPackageAccess(_ operation: @escaping @MainActor (GitHubPackageAccess) async -> Void) async {
        while let pending = packageUpdate { await pending.value }
        guard let packageAccess, !isShuttingDown else { return }
        let update = Task {
            defer { packageUpdate = nil }
            await operation(packageAccess)
        }
        packageUpdate = update
        await update.value
    }

    func preparePackageAccess() async {
        guard !Task.isCancelled else { return }
        await withPackageAccess { await self.preparePackageAccess(using: $0) }
    }

    private func stopLocalPackageAccess() async {
        await withPackageAccess { access in
            if self.management?.manager == nil, self.account == nil { await access.stop() }
        }
    }

    private func preparePackageAccess(using packageAccess: GitHubPackageAccess) async {
        let previousError = packageAccessError
        do {
            try management?.restorePairingsIfNeeded()
            if let manager = management?.manager {
                try await packageAccess.start(manager: manager.id)
                packageAccessError = nil
                if actionError == previousError { actionError = nil }
                return
            }
            let signedIn = if hasRestored { account != nil } else { try await authentication.account() != nil }
            guard management?.manager == nil, !isShuttingDown else { return }
            if signedIn {
                try await packageAccess.start()
            } else {
                await packageAccess.stop()
            }
            packageAccessError = nil
            if actionError == previousError { actionError = nil }
        } catch {
            await packageAccess.stop()
            packageAccessError = "Could not configure private packages: \(error.localizedDescription)"
            if actionError == nil || actionError == previousError { actionError = packageAccessError }
        }
    }

    func restore() async {
        guard !hasRestored else { return }
        await restoreAccount()
    }

    private func restoreAccount() async {
        hasRestored = true
        isReadingCredentials = true
        do {
            defer { isReadingCredentials = false }
            account = try await authentication.account()
        } catch {
            actionError = "Could not access GitHub credentials: \(error.localizedDescription)"
            return
        }
        if account != nil { await loadRepositories() }
    }

    /// The page where the person chooses the app's repositories.
    ///
    /// When the app's only installation is for the person's own account, this is that installation's settings. The
    /// page that installs the app serves every other case: it asks for the account, installs the app where it is
    /// missing, and asks an organization's owner where the person may not change the installation.
    private var installationURL: URL {
        guard let account, installations.count == 1, let installation = installations.first,
              installation.account?.id == account.id, let page = installation.settingsPage
        else { return app.installationURL }
        return page
    }

    func installApp(organization: Bool = false) {
        do { try openBrowser(organization ? app.installationURL : installationURL) }
        catch { actionError = error.localizedDescription }
    }

    /// - Parameter opensBrowser: Whether GitHub's page opens on this Mac. A dashboard opens it on its own Mac.
    func signIn(opensBrowser: Bool = true) {
        guard !isBusy else { return }
        isConnecting = true
        if account == nil { clearSignedOutErrors() }
        else { actionError = nil }
        connectionTask = Task {
            defer { finishConnecting() }
            do {
                let authorization = try await authentication.begin()
                deviceAuthorization = authorization
                if opensBrowser { try openBrowser(authorization.verificationURI) }
                account = try await authentication.finish(authorization)
                await loadRepositories()
            } catch is CancellationError {
            } catch {
                actionError = "Could not sign in to GitHub: \(error.localizedDescription)"
            }
        }
    }

    func cancelConnection() {
        connectionTask?.cancel()
    }

    private func finishConnecting() {
        deviceAuthorization = nil
        connectionTask = nil
        isConnecting = false
    }

    /// What this Mac's window shows, and what this Mac sends a dashboard.
    var report: GitHubReport {
        let denied = configuration.repositories.filter { queueAccessDenied.contains($0.id) }.map(\.fullName)
        let queueWarning = denied.isEmpty ? nil :
            "Oldest-first scheduling is unavailable for queued GitHub jobs in \(denied.joined(separator: ", ")). Check that the GitHub App has Actions: read and that the installation has approved it."
        return GitHubReport(
            accountLogin: account?.login, hasRestored: hasRestored, isConnecting: isConnecting,
            signInCode: deviceAuthorization.map { .init(userCode: $0.userCode, verificationURI: $0.verificationURI) },
            isBusy: isBusy, canReloadRepositories: canReloadRepositories, canDisconnect: canDisconnect,
            isLoadingRepositories: isLoadingRepositories, isSavingSelection: isSavingSelection, isSynchronizing: isSynchronizing,
            selectableRepositories: selectableRepositories, hasListedRepositories: !repositories.isEmpty,
            savedRepositoryIDs: savedRepositoryIDs,
            runnerStatuses: runnerStatuses.map(RepositoryRunnerReport.init),
            configurationReadError: configurationReadError, errorMessage: errorMessage, queueAccessWarning: queueWarning,
            installationURL: installationURL, addOrganizationURL: app.installationURL,
            managerName: management?.manager?.name, managesMacs: pairedMacs?.macs.isEmpty == false,
            ownerSettings: Dictionary(installations.compactMap { installation -> (String, URL)? in
                guard let login = installation.account?.login, let url = installation.settingsPage,
                      url.scheme == "https", url.host == "github.com" else { return nil }
                return (login, url)
            }, uniquingKeysWith: { first, _ in first }),
            changedVisibility: changedVisibility
        )
    }

    func signOut(confirmedLogin: String?) async {
        guard canDisconnect else {
            actionError = Self.busy.localizedDescription
            return
        }
        do {
            try await authentication.signOut(confirmedLogin: confirmedLogin)
            account = nil
            await stopLocalPackageAccess()
            appAccess = GitHubAppAccess()
            runnerStatuses = []
            clearSignedOutErrors()
        } catch { actionError = "Could not disconnect GitHub: \(error.localizedDescription)" }
    }

    func reloadRepositories() async {
        guard canReloadRepositories else { return }
        if account == nil {
            readConfiguration()
            clearSignedOutErrors()
            await restoreAccount()
            return
        }
        if configurationReadError != nil { readConfiguration() }
        await loadRepositories()
    }

    func loadRepositories() async {
        guard !isLoadingRepositories else { return }
        isLoadingRepositories = true
        defer { isLoadingRepositories = false }
        await preparePackageAccess()
        do {
            let generation = accountGeneration
            let access = try await authenticated { token in
                try await client.listInstallations(accessToken: token)
            }
            show(access, generation: generation)
        } catch is CancellationError {
        } catch {
            await clearInvalidAccount(after: error)
            listingError = "Could not load repositories: " + error.localizedDescription
        }
    }

    /// Shows what GitHub listed for the app's installations.
    private func show(_ access: GitHubAppAccess, generation: Int) {
        let previous = report
        listingError = nil
        actionError = packageAccessError
        listingGeneration = generation
        appAccess = access
        let listed = Set(access.repositories.map(\.id))
        clearActionReads { !listed.contains($0) }
        selectedRepositoryIDs = report.updating(selectedRepositoryIDs, from: previous)
    }

    var savedRepositoryIDs: Set<Int> { Set(configuration.repositories.map(\.id)) }

    // Selections predating the visibility field could only authorize native execution.
    private func approvedScope(_ saved: GitHubRepository) -> RepositoryScope {
        if configuration.viewOnly.contains(saved.id) { return .other }
        if saved.visibility == nil, saved.isPrivate != false { return .privateRunners }
        return RepositoryScope(saved)
    }

    private var changedVisibility: Set<Int> {
        let allowed = Dictionary(configuration.repositories.map { ($0.id, approvedScope($0)) }, uniquingKeysWith: { first, _ in first })
        return Set(repositories.compactMap { repo in
            guard let scope = allowed[repo.id], scope != RepositoryScope(repo) else { return nil }
            return repo.id
        })
    }

    var selectedPublicRepositories: [GitHubRepository] {
        guard account != nil else { return [] }
        let selected = savedRepositoryIDs.subtracting(changedVisibility)
        return repositories.filter { selected.contains($0.id) && RepositoryScope($0) == .publicRunners }
    }

    var repositorySettings: HostGitHubRepositorySettings {
        HostGitHubRepositorySettings(
            selectedRepositoryIDs: savedRepositoryIDs.sorted(),
            choices: selectableRepositories
        )
    }

    func saveSelection(_ selectedIDs: Set<Int>) throws {
        let previous = report
        try updateConfiguration { next in
            var available: [Int: GitHubRepository] = [:]
            for repository in configuration.repositories + repositories { available[repository.id] = repository }
            // Saving another pane must not approve a change from isolated to native execution.
            for saved in configuration.repositories {
                if let current = available[saved.id], approvedScope(saved) != RepositoryScope(current) {
                    available[saved.id] = saved
                }
            }
            next.repositories = try selectedIDs.sorted().map { id in
                guard let repository = available[id] else {
                    throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "Refresh the repository list before saving your selection."])
                }
                return repository
            }
            next.viewOnly.formIntersection(selectedIDs)
            for repo in next.repositories where !savedRepositoryIDs.contains(repo.id) && RepositoryScope(repo) == .other {
                next.viewOnly.insert(repo.id)
            }
            // The next synchronization removes this Mac's runners of the repositories that leave the selection.
            var unlinked: [Int: GitHubRepository] = [:]
            for repository in configuration.unlinkedRepositories + configuration.repositories where !selectedIDs.contains(repository.id) {
                unlinked[repository.id] = repository
            }
            next.unlinkedRepositories = unlinked.values.sorted { $0.id < $1.id }
        }
        actionError = packageAccessError
        for id in Array(queueReads.keys) where !selectedIDs.contains(id) {
            queueReads.removeValue(forKey: id)?.task.cancel()
        }
        queueSnapshots = queueSnapshots.filter { selectedIDs.contains($0.key) }
        clearRunReads { key, _ in !selectedIDs.contains(key.repository) }
        queueAccessDenied.formIntersection(selectedIDs)
        selectedRepositoryIDs = report.updating(selectedRepositoryIDs, from: previous)
    }

    /// Saves through the same owner for GUI and local automation, then reconciles registrations.
    func updateRepositorySelection(_ selectedIDs: Set<Int>) async throws -> String? {
        try beginSelectionUpdate(selectedIDs)
        return await finishSelectionUpdate()
    }

    /// Reserves registration management. A retry uses the manager's saved selection, including edits from another dashboard.
    private func beginSelectionUpdate(_ selectedIDs: Set<Int>?) throws {
        guard !isShuttingDown else { throw HostSettingsError("XcodeHomeRunner is stopping.") }
        guard !isBusy, !isLoadingRepositories else { throw Self.busy }
        if let selectedIDs { try saveSelection(selectedIDs) }
        isSavingSelection = true
    }

    private func finishSelectionUpdate() async -> String? {
        defer { isSavingSelection = false }
        return await applySavedRepositorySelection()
    }

    private static let busy = HostSettingsError("GitHub runner management is busy. Retry after the current operation finishes.")

    /// Answers a dashboard's request to read or change this Mac's GitHub settings, the way this Mac's window does.
    ///
    /// A successful registration request acknowledges the saved selection before the manager reconciles its runners.
    func answer(_ request: GitHubRequest) async -> HostLinkReply {
        do {
            switch request {
            case .read: break
            case .signIn:
                guard !isBusy else { throw Self.busy }
                // The reply does not wait for GitHub to issue the code, so the dashboard can cancel meanwhile.
                signIn(opensBrowser: false)
            case .cancelSignIn:
                cancelConnection()
                await connectionTask?.value
            case .signOut:
                guard canDisconnect else { throw Self.busy }
                await signOut(confirmedLogin: nil)
            case .disconnectAccount(let confirmedLogin):
                guard canDisconnect else { throw Self.busy }
                await signOut(confirmedLogin: confirmedLogin)
            case .reloadRepositories:
                guard canReloadRepositories else { throw Self.busy }
                await reloadRepositories()
            case .editRepositories(let edits):
                try beginSelectionUpdate(edits.applying(to: report))
            case .selectRepositoriesWithPrivateRunners(let selectedIDs):
                do { try beginSelectionUpdate(selectedIDs) }
                catch { throw HostSettingsError("Could not save the repository selection: \(error.localizedDescription)") }
            case .retryPrivateRunnerRegistration:
                try beginSelectionUpdate(nil)
            }
            return .github(report)
        } catch {
            return .refused(error.localizedDescription)
        }
    }

    /// Registers and removes runners after the selection has been saved.
    func synchronizeSavedSelection() async {
        guard isSavingSelection else { return }
        let message = await finishSelectionUpdate()
        if registrationError == nil { actionError = message }
    }

    private func applySavedRepositorySelection() async -> String? {
        if configuration.repositories.isEmpty && configuration.unlinkedRepositories.isEmpty {
            runnerStatuses = []
            registrationError = nil
            actionError = nil
            return nil
        }
        if let manager = management?.manager {
            return "Repository selection was saved. \(manager.name) registers this Mac's runners."
        }
        guard storageIsReady else {
            registrationError = GitHubReport.pendingRegistration
            return registrationError
        }
        await synchronize()
        if isShuttingDown {
            return "Repository selection was saved. Runner registration changes will resume when XcodeHomeRunner restarts."
        }
        let problems = runnerStatuses.compactMap(\.errorMessage)
        let messages = [actionError, registrationError].compactMap { $0 } + problems
        return messages.isEmpty ? nil : messages.joined(separator: "\n")
    }

    func applyRepositorySelection(_ edits: RepositoryEdits?) {
        do {
            try beginSelectionUpdate(edits?.applying(to: report))
            Task { await synchronizeSavedSelection() }
        } catch { actionError = "Could not save the repository selection: \(error.localizedDescription)" }
    }

    /// Registers the selected repositories' runners on this Mac and the Macs it manages, and removes the runners of
    /// repositories that left the selection.
    func synchronize() async {
        guard !isShuttingDown, synchronizationTask == nil, storageIsReady, !isReadingCredentials, !isConnecting else { return }
        guard management?.manager == nil else {
            runnerStatuses = []
            return
        }
        guard !configuration.repositories.isEmpty || !configuration.unlinkedRepositories.isEmpty else { runnerStatuses = []; return }
        guard account != nil else {
            actionError = "Sign in to manage runners and accept new GitHub jobs. Accepted jobs finish."
            return
        }
        isSynchronizing = true
        defer {
            synchronizationTask = nil
            isSynchronizing = false
        }
        let task = Task { await performSynchronization() }
        synchronizationTask = task
        await task.value
    }

    private func performSynchronization() async {
        do {
            let selected = configuration.repositories
            let unlinked = configuration.unlinkedRepositories
            let capacity = try await pool.status()?.configuration.maximumConcurrentJobs
            let pairedMacs = self.pairedMacs
            let paired = pairedMacs?.macs ?? []
            pairedProvisioners = pairedProvisioners.filter { id, _ in paired.contains { $0.id == id } }
            let generation = accountGeneration
            let statuses = try await authenticated { token in
                let access = try await client.listInstallations(accessToken: token)
                try Task.checkCancellation()
                show(access, generation: generation)
                let available = access.repositories
                let current = Dictionary(uniqueKeysWithValues: available.map { ($0.id, $0) })
                let inaccessible = selected.filter { current[$0.id] == nil }.map { repository in
                    RepositoryRunnerStatus(
                        repository: repository, desiredCount: capacity ?? 0,
                        registeredCount: 0, onlineCount: 0, busyCount: 0, excessCount: 0, problems: [.repositoryInaccessible]
                    )
                } + unlinked.filter { current[$0.id] == nil }.map { repository in
                    // GitHub keeps the registrations until the app can remove them, so the runners stay as well.
                    RepositoryRunnerStatus(
                        repository: repository, desiredCount: 0, registeredCount: 0, onlineCount: 0, busyCount: 0,
                        excessCount: 0, problems: [.repositoryInaccessible], isUnlinked: true
                    )
                }
                // Public repositories remain available for Actions history, never for native provisioning.
                let visible = selected.compactMap { current[$0.id] }
                let requiresApproval = changedVisibility
                let accessible = visible.filter { $0.allowsNativeRunner && !requiresApproval.contains($0.id) }
                let unknown = visible.filter { !$0.allowsNativeRunner && !$0.requiresNativeRemoval }.map { repository in
                    RepositoryRunnerStatus(
                        repository: repository, desiredCount: 0, registeredCount: 0, onlineCount: 0, busyCount: 0,
                        excessCount: 0, problems: [.failed("Could not verify repository visibility.")]
                    )
                }
                // Retire native registrations after a visibility change without deselecting Actions history.
                let accessibleUnlinked = unlinked.compactMap { current[$0.id] } + visible.filter(\.requiresNativeRemoval)
                var macs: [(name: String?, statuses: [RepositoryRunnerStatus])] = []
                var macName: String?
                do {
                    macs.append((nil, try await reconcile(
                        provisioner, capacity: capacity,
                        missingLimit: "Set Maximum concurrent jobs for this Mac under Runners and choose Save to register runners.",
                        repositories: accessible, unlinked: accessibleUnlinked, token: token
                    )))
                    if let pairedMacs {
                        for mac in paired {
                            macName = mac.name
                            macs.append((mac.name, try await pairedStatuses(
                                of: mac, in: pairedMacs, repositories: accessible, unlinked: accessibleUnlinked, token: token
                            )))
                        }
                    }
                } catch let failure as RunnerProvisioningAuthenticationFailure {
                    // Keep the latest counts visible while the token is refreshed or the user signs in again.
                    runnerStatuses = (RepositoryRunnerStatus.combining(macs + [(macName, failure.statuses)]) + unknown + inaccessible)
                        .filter { !$0.hasFinishedRemoval }
                    throw failure.underlyingError
                }
                return RepositoryRunnerStatus.combining(macs) + unknown + inaccessible
            }
            runnerStatuses = statuses.filter { !$0.hasFinishedRemoval }
            let finished = Set(statuses.filter(\.hasFinishedRemoval).map(\.id))
            if configuration.unlinkedRepositories.contains(where: { finished.contains($0.id) }) {
                try updateConfiguration { $0.unlinkedRepositories.removeAll { finished.contains($0.id) } }
            }
            registrationError = nil
        } catch is CancellationError {
        } catch {
            await clearInvalidAccount(after: error)
            registrationError = GitHubReport.synchronizationFailure + error.localizedDescription
        }
    }

    /// Reconciles one Mac's runners. A Mac without a job limit only removes the runners of unlinked repositories.
    private func reconcile(
        _ provisioner: RunnerProvisioner, capacity: Int?, missingLimit: String,
        repositories: [GitHubRepository], unlinked: [GitHubRepository], token: String
    ) async throws -> [RepositoryRunnerStatus] {
        let retained = savedRepositoryIDs.intersection(unlinked.map(\.id))
        guard let capacity else {
            let removals = unlinked.isEmpty
                ? [] : try await provisioner.reconcile(repositories: [], unlinked: unlinked, retained: retained, capacity: 0, token: token)
            return Self.unreconciled(repositories, unlinked: [], problem: .failed(missingLimit)) + removals
        }
        return try await provisioner.reconcile(repositories: repositories, unlinked: unlinked, retained: retained, capacity: capacity, token: token)
    }

    /// Reconciles GitHub registrations on a managed runner using its job limit.
    private func pairedStatuses(
        of mac: PairedMac, in pairedMacs: PairedMacs,
        repositories: [GitHubRepository], unlinked: [GitHubRepository], token: String
    ) async throws -> [RepositoryRunnerStatus] {
        if let settings = pairedMacs.settings(of: mac.id), settings.publicVM != nil {
            // A selected repository can still have a native registration from before it became public.
            guard !unlinked.isEmpty else { return [] }
            do {
                guard let target = settings.publicVM?.target else { throw HostSettingsError("Update the public runner to check native registrations.") }
                let receipt = try await settings.requestPublicChange(.checkNativeRunners(Set(unlinked.map(\.id))), target: target)
                guard let ids = receipt.nativeRepositoryIDs else { throw HostSettingsError("Could not verify native runner removal.") }
                return Self.unreconciled([], unlinked: unlinked.filter { ids.contains($0.id) },
                                         problem: .failed("Remove the remaining native registration on this Mac."))
            } catch {
                return Self.unreconciled([], unlinked: unlinked, problem: .failed(error.localizedDescription))
            }
        }
        // A Mac that does not answer keeps its runners until both sides are read again at the next synchronization.
        let report: HostSettingsReport
        do { report = try await pairedMacs.readSettings(of: mac.id) }
        catch { return Self.unreconciled(repositories, unlinked: unlinked, problem: .failed(error.localizedDescription)) }
        guard report.hasLoadedPoolStatus, report.poolError == nil else {
            let message = report.poolError ?? "The Mac has not read its job limit yet."
            return Self.unreconciled(repositories, unlinked: unlinked, problem: .failed(message))
        }
        let provisioner = pairedProvisioners[mac.id] ?? RunnerProvisioner(mac: PairedRunnerMac(id: mac.id, macs: pairedMacs), client: client)
        pairedProvisioners[mac.id] = provisioner
        return try await reconcile(
            provisioner, capacity: report.poolStatus?.configuration.maximumConcurrentJobs,
            missingLimit: "Set Maximum concurrent jobs in its pane under Runners and choose Save to register runners.",
            repositories: repositories, unlinked: unlinked, token: token
        )
    }

    /// Statuses for a Mac whose runners were not reconciled. Nothing on it counts as removed.
    private static func unreconciled(
        _ repositories: [GitHubRepository], unlinked: [GitHubRepository], problem: RunnerProvisioningProblem
    ) -> [RepositoryRunnerStatus] {
        repositories.map {
            RepositoryRunnerStatus(
                repository: $0, desiredCount: 0, registeredCount: 0, onlineCount: 0, busyCount: 0, excessCount: 0,
                problems: [problem]
            )
        } + unlinked.map {
            RepositoryRunnerStatus(
                repository: $0, desiredCount: 0, registeredCount: 0, onlineCount: 0, busyCount: 0, excessCount: 0,
                problems: [problem], isUnlinked: true
            )
        }
    }

    /// Answers the manager's request to read or change this Mac's runner folders, unless this Mac is
    /// reconciling them or cannot run new runners yet.
    func answer(_ request: RunnerRequest) async -> HostLinkReply {
        switch request {
        case .hostName, .inventory, .markLabelsApplied: break
        case .prepareArchive, .installPrivateRunner, .configureJobRunner, .markUnregistering, .retainRegistration, .markRemoved:
            guard storageIsReady, !isShuttingDown else {
                return .refused("Runner changes wait until storage is ready and XcodeHomeRunner is running.")
            }
        }
        do {
            return try await provisioner.perform { mac in
                switch request {
                case .hostName: return .hostName(try await mac.hostName())
                case .inventory: return .runners(try await mac.runners())
                case .prepareArchive(let download): return .archive(try await mac.prepareArchive(download))
                case .installPrivateRunner(let installation): try await mac.install(installation)
                case let .markUnregistering(runner, repositoryID):
                    return try await mac.markUnregistering(runner, from: repositoryID) ? .completed : .finishingGitHubJob
                case let .configureJobRunner(runner, repositoryID, labels, developerDirectory):
                    try await mac.configureJobRunner(runner, repositoryID: repositoryID, labels: labels, developerDirectory: developerDirectory)
                case .retainRegistration(let runner): try await mac.retainRegistration(runner)
                case .markRemoved(let runner): try await mac.markRemoved(runner)
                case .markLabelsApplied(let labels): try await mac.markLabelsApplied(labels)
                }
                return .completed
            }
        } catch {
            return .refused(error.localizedDescription)
        }
    }

    func compilerScope(repository id: Int, isPublic requiredVisibility: Bool?) -> CompilerScope? {
        guard account != nil, !isShuttingDown, management?.manager == nil,
              listingGeneration == accountGeneration, let owner = appAccess.repositoryOwnerIDs[id] else { return nil }
        guard let saved = configuration.repositories.first(where: { $0.id == id }),
              let current = repositories.first(where: { $0.id == id }),
              approvedScope(saved) == RepositoryScope(current) else { return nil }
        let isPublic = RepositoryScope(current) == .publicRunners
        guard requiredVisibility == nil || isPublic == requiredVisibility,
              isPublic || current.allowsNativeRunner else { return nil }
        return CompilerScope(repository: id, owner: owner, isPublic: isPublic)
    }

    func compilerAccess(_ job: CompilerJobID, in scope: CompilerScope, completed: Bool) async throws -> GitHubClient.CompilerAccess {
        guard let account, compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope else { return .denied }
        let quota = quota(for: account.id)
        let allowed = try await authenticated { token in
            try await client.compilerAccess(job, in: scope, token: token, quota: quota, completed: completed)
        }
        return compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope ? allowed : .denied
    }

    func selectedPrivateRepository(_ id: Int) -> GitHubRepository? {
        guard management?.manager == nil, !isShuttingDown, account != nil,
              let approved = configuration.repositories.first(where: { $0.id == id }),
              approvedScope(approved) == .privateRunners, !changedVisibility.contains(id) else { return nil }
        return selectableRepositories.first { $0.id == id && $0.allowsNativeRunner }
    }

    func verifyPrivateRepository(_ repository: GitHubRepository) async throws {
        guard selectedPrivateRepository(repository.id) == repository else {
            throw HostSettingsError("Select a verified private repository on the manager.")
        }
        let generation = accountGeneration
        try await authenticated { token in
            try await client.verifyPrivateRepository(id: repository.id, name: repository.fullName, accessToken: token)
        }
        guard generation == accountGeneration, selectedPrivateRepository(repository.id) == repository else {
            throw GitHubError.authenticationChanged
        }
    }

    func canDistribute(_ env: SigningEnvironment) -> Bool {
        selectedPrivateRepository(env.id)?.fullName == env.repository
    }

    func downloadRelease(_ plan: ArchivePlan, to file: URL) async throws {
        guard canDistribute(plan.environment) else { throw HostSettingsError("Select a verified private repository on the manager.") }
        let generation = accountGeneration
        try await authenticated { token in
            var request = URLRequest(url: URL(string: "https://api.github.com/repositories/\(plan.environment.id)/tarball/\(plan.commit)")!)
            request.setValue("Bearer " + token, forHTTPHeaderField: "Authorization")
            request.cachePolicy = .reloadIgnoringLocalCacheData
            let (download, response) = try await URLSession(configuration: .ephemeral).download(for: request)
            defer { try? FileManager.default.removeItem(at: download) }
            guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
                throw HostSettingsError("GitHub could not provide the release source. Check Contents read access.")
            }
            guard generation == accountGeneration, canDistribute(plan.environment) else { throw GitHubError.authenticationChanged }
            try await Self.moveRelease(download, to: file)
        }
    }

    @concurrent private static func moveRelease(_ download: URL, to file: URL) async throws {
        try FileManager.default.moveItem(at: download, to: file)
    }

    func releaseCommit(_ env: SigningEnvironment) async throws -> String {
        guard canDistribute(env) else { throw HostSettingsError("Select a verified private repository on the manager.") }
        let generation = accountGeneration
        let sha = try await authenticated { token in
            try await client.releaseCommit(env, accessToken: token)
        }
        guard generation == accountGeneration, canDistribute(env) else { throw GitHubError.authenticationChanged }
        return sha
    }

    func actions(in repository: Int, attempt: ActionAttempt?) async -> HostLinkReply {
        guard management?.manager == nil, !isShuttingDown, let accountID = account?.id else {
            return .refused("On the manager, open General and choose Connect GitHub…")
        }
        guard configuration.repositories.contains(where: { $0.id == repository }) else {
            return .refused("The repository is no longer selected on the manager.")
        }
        let key = ActionKey(repository: repository, attempt: attempt)
        let read = actionReads[key] ?? ActionRead()
        actionReads[key] = read
        let generation = accountGeneration
        let task = read.task ?? Task {
            await self.readActions(key, read: read, quota: self.quota(for: accountID), generation: generation)
        }
        read.task = task
        let reply = await task.value
        if read.task == task, actionReads[key] === read {
            read.task = nil
            if read.cached == nil { actionReads[key] = nil }
            else if key.attempt != nil { trimActionJobs(keeping: key) }
        }
        // readActions checks the state before handling errors, since an error can itself clear the read.
        if case .refused = reply { return reply }
        guard management?.manager == nil, actionReads[key] === read else {
            return .refused(GitHubError.authenticationChanged.localizedDescription)
        }
        return reply
    }

    private func readActions(_ key: ActionKey, read: ActionRead, quota: GitHubClient.QueueQuota, generation: Int) async -> HostLinkReply {
        func current() -> Bool {
            management?.manager == nil && !isShuttingDown && accountGeneration == generation && actionReads[key] === read
        }
        func remaining(_ cached: CachedActions) -> TimeInterval? {
            cached.remaining(at: queueNow(), repositories: configuration.repositories.count, attemptNumber: key.attempt?.number)
        }
        var result: CachedActions
        var accessToken: String?
        do {
            if let cached = read.cached, remaining(cached).map({ $0 > 0 }) ?? true {
                result = cached
            } else {
                // Check before authentication as well as before each page. A paused read needs no token refresh.
                try await quota.check()
                guard current() else { throw GitHubError.authenticationChanged }
                let (snapshot, token) = try await authenticated { token in
                    guard current() else { throw GitHubError.authenticationChanged }
                    let snapshot = try await client.actions(in: key.repository, attempt: key.attempt, accessToken: token,
                                                            quota: quota, previous: read.cached?.snapshot,
                                                            previousRun: runReads[key]?.page)
                    return (snapshot, token)
                }
                guard current() else { throw GitHubError.authenticationChanged }
                result = CachedActions(snapshot: snapshot, checked: queueNow())
                if case .jobs(let jobs, let attempt, _) = snapshot {
                    record(GitHubClient.JobTiming.successes(in: jobs, workflow: attempt.contents.path), in: key.repository)
                }
                accessToken = token
            }
        } catch where !current() {
            return .refused(GitHubError.authenticationChanged.localizedDescription)
        } catch let pause as GitHubClient.QueueQuota.Pause {
            guard let cached = read.cached else {
                return .refused("GitHub Actions updates are paused to stay within the rate limit. Try again after \(pause.until.ISO8601Format()).")
            }
            result = cached
        } catch GitHubError.response(let status, let reason) where status == 403 || status == 404 {
            // A 404 for one attempt can also mean the token lost access to the entire repository.
            clearActionReads { $0 == key.repository }
            return .refused("GitHub returned \(status). \(reason) Check that the app can read Actions for this repository.")
        } catch {
            await clearInvalidAccount(after: error)
            return .refused(error.localizedDescription)
        }
        // A completed attempt stays cached indefinitely. Its workflow read can recover independently.
        if case .jobs(let jobs, let attempt, _) = result.snapshot, result.dependencies?.jobs.isEmpty ?? true {
            guard current() else { return .refused(GitHubError.authenticationChanged.localizedDescription) }
            result.dependencies = await dependencies(for: jobs, attempt: attempt.contents, in: key.repository,
                                                       accessToken: accessToken, quota: quota)
            guard current() else { return .refused(GitHubError.authenticationChanged.localizedDescription) }
        }
        read.cached = result
        guard let delay = remaining(result) else { return result.reply(refreshAfter: nil) }
        let resumeAfter = await quota.resumeAfter
        return result.reply(refreshAfter: max(0, delay, resumeAfter.timeIntervalSinceNow))
    }

    private func dependencies(for jobs: [ActionJob], attempt: GitHubClient.AttemptState, in repositoryID: Int,
                              accessToken: String?, quota: GitHubClient.QueueQuota) async -> ActionJobGraph {
        guard let account, let file = GitHubClient.WorkflowFile(attempt: attempt) else {
            return .unavailable("The manager couldn’t identify a workflow file in this repository at the run’s commit.")
        }
        let key = WorkflowKey(account: account.id, repository: repositoryID, file: file)
        let started = queueNow()
        let read: WorkflowRead
        if let cached = workflowReads[key], cached.retryAt.map({ $0 > started }) ?? true {
            read = cached
        } else {
            let generation = accountGeneration
            read = WorkflowRead(task: Task {
                do {
                    try await quota.check()
                    let definitions = try await self.authenticated(using: accessToken) { token in
                        guard self.accountGeneration == generation else { throw GitHubError.authenticationChanged }
                        return try await self.client.workflowJobs(in: repositoryID, file: file, accessToken: token, quota: quota)
                    }
                    return .success(definitions)
                } catch let failure as GitHubClient.WorkflowFailure {
                    return .failure(failure)
                } catch is GitHubClient.QueueQuota.Pause {
                    return .failure(.paused)
                } catch {
                    return .failure(.unavailable)
                }
            })
            workflowReads[key] = read
        }
        let result = await read.task.value
        if workflowReads[key]?.task == read.task, workflowReads[key]?.lastUsed == nil {
            switch result {
            case .failure(.accessDenied), .failure(.missing):
                workflowReads[key]?.retryAt = queueNow().advanced(by: .seconds(15 * 60))
            case .failure(.unavailable), .failure(.decoding):
                workflowReads[key]?.retryAt = nextQueueRefresh(startedAt: started)
            case .failure(.paused):
                // QueueQuota already prevents the next Actions read until the pause ends.
                workflowReads[key]?.retryAt = queueNow()
            case .success, .failure(.unsupported), .failure(.tooLarge):
                break
            }
            let completed = workflowReads.compactMapValues(\.lastUsed)
            if completed.count >= 32, let oldest = completed.min(by: { $0.value < $1.value }) {
                workflowReads[oldest.key] = nil
            }
        }
        if workflowReads[key]?.task == read.task { workflowReads[key]?.lastUsed = queueNow() }
        switch result {
        case .success(let definitions): return await Self.match(definitions, to: jobs)
        case .failure(let failure): return .unavailable(failure.rawValue)
        }
    }

    @concurrent private static func match(_ definitions: [WorkflowJobDefinition], to jobs: [ActionJob]) async -> ActionJobGraph {
        ActionJobGraph.resolve(definitions: definitions, jobs: jobs)
    }

    private func clearActionReads(where matches: (Int) -> Bool = { _ in true }) {
        for repository in Array(completedRuns.keys) where matches(repository) {
            completionTasks.removeValue(forKey: repository)?.cancel()
            completedRuns[repository] = nil
        }
        for key in Array(actionReads.keys) where matches(key.repository) {
            actionReads.removeValue(forKey: key)?.task?.cancel()
        }
        for key in Array(workflowReads.keys) where matches(key.repository) {
            workflowReads.removeValue(forKey: key)?.task.cancel()
        }
    }

    private func trimActionJobs(keeping current: ActionKey) {
        // Keep one run list per selected repository and at most 30 recently checked attempts across all dashboards.
        let jobs = actionReads.filter { $0.key.attempt != nil && $0.key != current && $0.value.task == nil }
            .compactMapValues { $0.cached?.checked }
        if jobs.count >= 30, let oldest = jobs.min(by: { $0.value < $1.value }) {
            actionReads[oldest.key] = nil
        }
    }

    private func authenticated<Value>(
        using accessToken: String? = nil, _ operation: @MainActor (String) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let token = if let accessToken { accessToken } else { try await authentication.accessToken() }
        do { return try await operation(token) }
        catch let error as GitHubError {
            guard case .response(status: 401, message: _) = error else { throw error }
            try Task.checkCancellation()
            let refreshed = try await authentication.accessToken(rejecting: token)
            return try await operation(refreshed)
        }
    }

    private func clearInvalidAccount(after error: any Error) async {
        if let error = error as? GitHubError {
            switch error {
            case .notSignedIn, .response(status: 401, message: _), .authorization:
                account = nil
                await stopLocalPackageAccess()
            default: break
            }
        }
    }

    private func clearRunReads(where remove: (ActionKey, RunRead) -> Bool) {
        for (key, read) in runReads where remove(key, read) {
            read.task?.cancel()
            read.finish(nil)
            runReads[key] = nil
        }
    }

    private func clearQueueReads() {
        clearRunReads { _, _ in true }
        for read in queueReads.values { read.task.cancel() }
        queueReads.removeAll()
        queueSnapshots.removeAll()
        queueAccessDenied.removeAll()
    }

    func shutDown() async {
        isShuttingDown = true
        clearActionReads()
        clearQueueReads()
        await packageUpdate?.value
        await packageAccess?.stop()
        packageAccess = nil
        cancelConnection()
        synchronizationTask?.cancel()
        await connectionTask?.value
        await synchronizationTask?.value
    }

    private func openBrowser(_ url: URL) throws {
        guard openURL(url) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: "Could not open your browser."])
        }
    }
}

extension GitHubHostSettings {
    func jobWait(for offer: GitHubJobOffer) async throws -> TimeInterval {
        if let manager = management?.manager {
            guard case .jobWait(let seconds) = try await manager.sendToManager(.jobWait(offer)) else {
                throw HostLinkError.unexpectedReply
            }
            return seconds
        }
        guard let id = management?.hostID else { return 0 }
        return await jobWait(for: offer, on: id)
    }

    func jobWait(for offer: GitHubJobOffer, on mac: UUID) async -> TimeInterval {
        func answer(_ wait: TimeInterval, reason: String, estimated: TimeInterval? = nil, fastest: TimeInterval? = nil) -> TimeInterval {
            queueTimeline?.record(.init(
                event: .jobWaitAnswered, workload: "all", repositoryID: offer.repositoryID,
                workflowRunID: offer.runID, jobDisplayName: offer.name, requestedLabels: offer.labels, queueTime: offer.queuedAt,
                requestingMac: mac == management?.hostID ? "manager" : mac.uuidString,
                waitSeconds: wait, estimatedSeconds: estimated, fastestSeconds: fastest, reason: reason
            ))
            return wait
        }

        guard management?.manager == nil, !isShuttingDown, let host = management?.settings, let accountID = account?.id,
              !changedVisibility.contains(offer.repositoryID),
              configuration.repositories.contains(where: { $0.id == offer.repositoryID && approvedScope($0) == .privateRunners }) else {
            return answer(0, reason: "ineligible")
        }
        guard let path = await workflow(for: offer, accountID: accountID), !path.isEmpty else {
            return answer(0, reason: "workflowUnavailable")
        }
        let job = JobDurations.Job.github(route: .runner, repository: offer.repositoryID,
                                          workflow: GitHubClient.JobTiming.workflowPath(path), name: offer.name)
        let times = host.operations.history.durations.estimates(for: job).seconds
        guard let seconds = times[mac] else { return answer(0, reason: "estimateUnavailable") }
        let peers = host.managedMacs
        var fastest = seconds
        for (id, time) in times where time < fastest {
            let report: HostSettingsReport
            if id == host.management.hostID {
                report = host.nativeRunnerSettings
            } else {
                guard peers.nativeStatus(of: id) == .online, let peer = peers.mac(id), peers.endpoint(for: peer) != nil,
                      let settings = peers.settings(of: id)?.report else { continue }
                report = settings
            }
            if report.canTake(offer) { fastest = time }
        }
        let wait = max(0, seconds - fastest - max(0, Date().timeIntervalSince(offer.queuedAt)))
        if fastest == seconds { return answer(wait, reason: "noFasterRunner", estimated: seconds) }
        return answer(wait, reason: wait > 0 ? "waitForFasterRunner" : "waitElapsed", estimated: seconds, fastest: fastest)
    }

    private func workflow(for offer: GitHubJobOffer, accountID: Int) async -> String? {
        let repository = offer.repositoryID
        if let path = queueSnapshots[repository]?.workflows[offer.runID] { return path }
        let attempt = ActionAttempt(run: offer.runID, number: nil)
        let key = ActionKey(repository: repository, attempt: attempt)
        let read = runReads[key] ?? RunRead()
        if let page = read.page { return page.contents.path }
        let previous: GitHubClient.Page<GitHubClient.AttemptState>?
        if case .jobs(_, let state, _) = actionReads[key]?.cached?.snapshot {
            if let path = state.contents.path { return path }
            previous = state
        } else { previous = nil }
        runReads[key] = read
        // A listener can stop waiting even while the shared read is behind another quota request.
        let id = UUID()
        let (paths, reader) = AsyncStream<String>.makeStream()
        read.readers[id] = reader
        defer { read.readers[id] = nil }
        if read.task == nil {
            let quota = quota(for: accountID)
            read.task = Task {
                do {
                    try await quota.check()
                    let page = try await authenticated { token in
                        guard account?.id == accountID else { throw GitHubError.authenticationChanged }
                        return try await client.run(attempt, in: repository, accessToken: token, quota: quota, previous: previous)
                    }
                    read.finish(page)
                } catch {
                    read.finish(nil)
                }
            }
        }
        let path = try? await HostLink.within(runReadTimeout) {
            var iterator = paths.makeAsyncIterator()
            return await iterator.next()
        }
        guard runReads[key] === read else { return nil }
        return path
    }

    /// Only the manager uses its account token. Its runner receives a short-lived registration token.
    func runnerAdmission(repositoryID: Int, access: GitHubRunnerAccess) async throws -> HostLinkReply {
        if let manager = management?.manager {
            return try await Self.requestAdmission(from: manager, repositoryID: repositoryID, access: access)
        }
        return try await authorizeRunner(repositoryID: repositoryID, access: access)
    }

    static func requestAdmission(from manager: HostPairing, repositoryID: Int, access: GitHubRunnerAccess) async throws -> HostLinkReply {
        let reply = try await manager.sendToManager(.runnerAdmission(repositoryID: repositoryID, access: access),
            timeout: access == .connect || access == .connectPublicVM || access == .queuedJobs ? PairedMacs.changeTimeout : HostLink.requestTimeout)
        if case .refused(let reason) = reply { throw HostSettingsError(reason) }
        if case .queueReadPaused(let retryAfter) = reply {
            // The manager and runner can have different wall clocks.
            throw GitHubError.queueReadPaused(until: Date().addingTimeInterval(retryAfter))
        }
        return reply
    }

    /// A deselected repository cannot grant a new listener. The manager can still remove this pairing's set.
    func retirePublicRunner(repositoryID: Int, pairing: UUID, slot: Int) async throws {
        guard PublicRunnerStatus.supportedVMCounts.contains(slot), management?.manager == nil,
              let repository = repositories.first(where: { $0.id == repositoryID }) else {
            throw HostSettingsError("The public repository is no longer available for runner cleanup.")
        }
        let name = PublicRunnerStatus.listenerName(pairing: pairing, slot: slot)
        try await authenticated { token in
            try await client.removeJobScaleSet(name, in: repository, accessToken: token)
        }
    }

    func authorizeRunner(repositoryID: Int, access: GitHubRunnerAccess) async throws -> HostLinkReply {
        guard management?.manager == nil, !isShuttingDown, let accountID = account?.id else { throw GitHubError.notSignedIn }
        guard let saved = configuration.repositories.first(where: { $0.id == repositoryID }) else {
            throw HostSettingsError("The repository is no longer selected on the manager.")
        }
        let scope = approvedScope(saved)
        let publicVM = access == .connectPublicVM || access == .acceptPublicVMJob
        guard !changedVisibility.contains(repositoryID),
              access == .checkConnection || scope == (publicVM ? .publicRunners : .privateRunners) else {
            throw HostSettingsError("Select this repository again to authorize its current execution environment.")
        }
        if access == .checkConnection { return .completed }
        if access == .queuedJobs { return try await queueSnapshot(repositoryID: repositoryID, accountID: accountID) }
        let (reply, token): (HostLinkReply, String) = try await authenticated { token in
            if access == .acceptPublicVMJob {
                let entry = try await client.admittedRepository(repositoryID, publicVM: true, accessToken: token)
                let file = installation.hostRoot.appending(path: "PublicVM/Network/\(repositoryID).json")
                let policy = try VMNetworkPolicy.load(at: file)
                if let policy, entry.ownerID != policy.ownerID {
                    throw HostSettingsError("Check the owner ID in the manager’s network policy for repository \(repositoryID).")
                }
                return (.publicVMNetwork(policy), token)
            }
            let grant = try await client.authorizeJob(
                in: repositoryID, issueToken: access == .connect || access == .connectPublicVM,
                publicVM: publicVM, accessToken: token
            )
            return (grant.map(HostLinkReply.runnerGrant) ?? .completed, token)
        }
        guard account?.id == accountID, !changedVisibility.contains(repositoryID),
              configuration.repositories.contains(where: { $0.id == repositoryID && approvedScope($0) == scope }) else {
            throw GitHubError.authenticationChanged
        }
        if access == .acceptJob || access == .acceptPublicVMJob {
            readCompletedRuns(in: repositoryID, token: token, quota: quota(for: accountID))
        }
        return reply
    }

    private func readCompletedRuns(in repository: Int, token: String, quota: GitHubClient.QueueQuota) {
        guard !isShuttingDown, management?.manager == nil, management?.settings != nil, completionTasks[repository] == nil else { return }
        let history = completedRuns[repository] ?? CompletedRuns()
        completedRuns[repository] = history
        // Use the token that just authorized the job. A background failure must not refresh or invalidate it.
        completionTasks[repository] = Task {
            defer {
                if self.completedRuns[repository] === history { self.completionTasks[repository] = nil }
            }
            guard let listing = try? await client.completedRuns(in: repository, accessToken: token, quota: quota,
                                                               previous: history.page), !Task.isCancelled else { return }
            history.page = listing
            let cutoff = JobDurations.cutoff(at: .now)
            let recent = listing.contents.filter { $0.updatedAt >= cutoff }.sorted { $0.updatedAt > $1.updatedAt }
            // A run leaves the completed list while a new attempt is active.
            history.read = history.read.filter { $0.value >= cutoff }
            var timings: [GitHubClient.JobTiming] = []
            runs: for run in recent {
                for number in stride(from: run.runAttempt, through: 1, by: -1) {
                    let attempt = ActionAttempt(run: run.id, number: number)
                    guard history.read[attempt] == nil else { continue }
                    do {
                        timings += try await client.completedJobs(in: repository, run: run, number: number, accessToken: token,
                                                                 quota: quota, queue: queueSnapshots[repository])
                        history.read[attempt] = run.updatedAt
                    } catch is GitHubClient.QueueQuota.Pause {
                        break runs
                    } catch GitHubError.response(401, _) {
                        break runs
                    } catch {
                        if Task.isCancelled { return }
                        // Leave just this attempt unread for the next admission.
                    }
                }
            }
            if !Task.isCancelled { record(timings, in: repository) }
        }
    }

    private func record(_ timings: [GitHubClient.JobTiming], in repository: Int) {
        guard !timings.isEmpty, let host = management?.settings else { return }
        var registrations: [String: [(UUID, JobDurations.GitHubRoute)]] = [:]
        func register(_ mac: UUID, runners: [RunnerSettingsRow]) {
            for slot in PublicRunnerStatus.supportedVMCounts {
                let name = PublicRunnerStatus.listenerName(pairing: mac, slot: slot)
                registrations[name, default: []].append((mac, .publicVM))
            }
            for runner in runners where runner.jobRepositoryID == repository {
                if let name = runner.jobName { registrations[name, default: []].append((mac, .runner)) }
            }
        }
        register(host.management.hostID, runners: host.runners)
        for mac in host.managedMacs.macs {
            register(mac.id, runners: host.managedMacs.settings(of: mac.id)?.report?.runners ?? [])
        }
        var samples: [JobDurations.Sample] = []
        var ambiguous: [JobDurations.Sample] = []
        for timing in timings {
            guard let matches = registrations[timing.runner], matches.count == 1, let (mac, route) = matches.first else { continue }
            let job = JobDurations.Job.github(route: route, repository: repository, workflow: timing.workflow, name: timing.name)
            let sample = JobDurations.Sample(job: job, mac: mac, startedAt: timing.startedAt, exitedAt: timing.completedAt)
            if timing.ambiguous { ambiguous.append(sample) }
            else { samples.append(sample) }
        }
        host.operations.history.durations.record(samples, removing: ambiguous)
    }

    private func quota(for accountID: Int) -> GitHubClient.QueueQuota {
        let quota = queueQuotas[accountID] ?? GitHubClient.QueueQuota()
        queueQuotas[accountID] = quota
        return quota
    }

    private func queueSnapshot(repositoryID: Int, accountID: Int) async throws -> HostLinkReply {
        // Both Macs and all workloads share one read and retry deadline per repository.
        let read: QueueRead
        let now = queueNow()
        if let cached = queueReads[repositoryID], cached.expires.map({ $0 > now }) ?? true {
            read = cached
        } else {
            let quota = quota(for: accountID)
            let previous = queueSnapshots[repositoryID] ?? .init()
            let task = Task {
                try await self.authenticated { token in
                    guard self.account?.id == accountID else { throw GitHubError.authenticationChanged }
                    return try await self.client.queuedJobs(repositoryID: repositoryID, accessToken: token, quota: quota,
                                                            previous: previous, timeline: self.queueTimeline)
                }
            }
            read = QueueRead(started: now, task: task)
            queueReads[repositoryID] = read
        }
        do {
            let snapshot = try await read.task.value
            guard account?.id == accountID, let current = queueReads[repositoryID], current.task == read.task else {
                throw GitHubError.authenticationChanged
            }
            let expires = current.expires ?? nextQueueRefresh(startedAt: read.started)
            if current.expires == nil {
                queueSnapshots[repositoryID] = snapshot
                let cutoff = JobDurations.cutoff(at: .now)
                clearRunReads { key, read in key.repository == repositoryID && read.started < cutoff }
                record(snapshot.timings, in: repositoryID)
                queueAccessDenied.remove(repositoryID)
                queueReads[repositoryID]?.expires = expires
            }
            let remaining = max(.zero, queueNow().duration(to: expires))
            let (seconds, attoseconds) = remaining.components
            return .queuedJobs(snapshot.jobs, refreshAfter: Double(seconds) + Double(attoseconds) / 1e18)
        } catch {
            if let current = queueReads[repositoryID], current.task == read.task, current.expires == nil {
                switch error {
                case GitHubError.queueReadPaused:
                    // The account quota owns this deadline. A repository cache must not extend it.
                    queueReads[repositoryID] = nil
                case GitHubError.queueAccessDenied:
                    clearActionReads { $0 == repositoryID }
                    queueSnapshots[repositoryID] = nil
                    queueAccessDenied.insert(repositoryID)
                    queueReads[repositoryID]?.expires = queueNow().advanced(by: .seconds(15 * 60))
                default:
                    queueReads[repositoryID]?.expires = nextQueueRefresh(startedAt: read.started)
                }
            }
            throw error
        }
    }

    private func nextQueueRefresh(startedAt: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let interval = max(90, configuration.repositories.count * 10)
        return max(startedAt.advanced(by: .seconds(interval)), queueNow().advanced(by: .seconds(10)))
    }

    /// The paired runner receives only the Git response. GitHub authorizes the manager on each request.
    func servePackage(
        _ fetch: PackageFetch, reply: @escaping @Sendable (HostLinkReply) async throws -> Void,
        next: @escaping @Sendable () async throws -> HostLinkRequest
    ) async throws {
        if let packageAccess, !(await packageAccess.isRunning) { await preparePackageAccess() }
        guard management?.manager == nil, Checkout.validRepository(fetch.repository) else {
            throw HostSettingsError("The manager cannot process this package request.")
        }
        struct Relay: Decodable { let port: UInt16; let authorization: String }
        let file = installation.packageGitConfiguration.deletingPathExtension().appendingPathExtension("json")
        let relay: Relay
        do { relay = try JSONDecoder().decode(Relay.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile {
            // A relay that could not start is this manager's failure. A manager without a sign-in denies the fetch.
            if let packageAccessError { throw HostSettingsError(packageAccessError) }
            try await reply(.completed)
            _ = try await fetch.receiveBody(next: next)
            return try await fetch.sendDenial("Sign in to GitHub on the manager to fetch private packages.", reply: reply)
        }
        let base = URL(string: "http://127.0.0.1:\(relay.port)")!
        let repository = base.appending(path: fetch.repository + ".git")
        let discovery = fetch.operation == .refs
        let url = discovery ? repository.appending(path: "info/refs").appending(queryItems: [
            URLQueryItem(name: "service", value: "git-upload-pack")
        ]) : repository.appending(path: "git-upload-pack")
        var request = URLRequest(url: url, timeoutInterval: PackageFetch.idleTimeout)
        request.setValue(relay.authorization, forHTTPHeaderField: "Authorization")
        if fetch.protocolV2 { request.setValue("version=2", forHTTPHeaderField: "Git-Protocol") }
        if !discovery {
            request.httpMethod = "POST"
            request.setValue("application/x-git-upload-pack-request", forHTTPHeaderField: "Content-Type")
            if fetch.gzip { request.setValue("gzip", forHTTPHeaderField: "Content-Encoding") }
        }
        try await reply(.completed)
        request.httpBody = try await fetch.receiveBody(next: next)
        try await fetch.sendResponse(to: request, reply: reply)
    }
}
