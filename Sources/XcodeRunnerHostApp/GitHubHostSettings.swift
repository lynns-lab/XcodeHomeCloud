import AppKit
import DistributionKit
import Foundation
import Network
import Observation
import ParameterStoreKit
import RunnerBuildKit
import Subprocess
import Synchronization
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM

struct GitHubHostConfiguration: Codable, Equatable {
    var repositories: [GitHubRepository] = []
    var viewOnly: Set<Int> = []
    var cacheBranches: [Int: String]?
    var idleJobs: IdleJobState?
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

@MainActor @Observable
final class GitHubHostSettings {
    let app: GitHubApp
    let dispatch = GitHubJobDispatch()
    let native = Dictionary(uniqueKeysWithValues: RunnerWorkload.allCases.map { ($0, GitHubJobDispatch(workload: $0)) })
    var jobQueues: [GitHubJobDispatch] { [dispatch] + Array(native.values) }
    @ObservationIgnored var probe: RunnerHostApplication.Probe?
    private let installation: HostInstallation
    private let record: URL
    private let authentication: GitHubAuthentication
    @ObservationIgnored private var packageAccess: GitHubPackageAccess?
    @ObservationIgnored private var packageUpdate: Task<Void, Never>?

    @ObservationIgnored private let queueNow: @MainActor () -> ContinuousClock.Instant
    @ObservationIgnored private var queueQuotas: [Int: GitHubClient.QueueQuota] = [:]
    private struct CompilerRun: Hashable {
        let generation: Int
        let scope: CompilerScope
        let branch: [UInt8]
        let run: Int64
    }
    private struct CompilerCheck {
        let task: Task<GitHubClient.CompilerAccess, any Error>
        var waiters = 0
    }
    @ObservationIgnored private var compilerChecks: [CompilerRun: CompilerCheck] = [:]

    private final class CompilerSelection: Sendable {
        let active = Mutex(true)
    }
    @ObservationIgnored private var compilerSelections: [Int: CompilerSelection] = [:]

    private struct CompilerPullRead {
        var page: GitHubClient.CompilerPoll?
        var retry: (delay: Duration, after: ContinuousClock.Instant)?
    }
    @ObservationIgnored private var compilerPulls: [Int: [CompilerReview: CompilerPullRead]] = [:]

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

    private typealias GraphRead = (graph: ActionJobGraph, retry: Bool)

    nonisolated static let runningJobRefreshSeconds = 10

    private struct CachedActions {
        let snapshot: GitHubClient.ActionSnapshot
        let checked: ContinuousClock.Instant
        let readAt = Date()
        var dependencies: GraphRead?

        func remaining(at now: ContinuousClock.Instant, repositories: Int, attemptNumber: Int?) -> TimeInterval? {
            let interval: Int
            switch snapshot {
            case .runs:
                // One page per repository, at most 600 scheduled checks per hour across the selection.
                interval = max(30, repositories * 6)
            case .jobs(_, let attempt, _):
                // A rerun can change the latest attempt, even after the previous one finished.
                if attemptNumber != nil, attempt.contents.status == "completed" { return nil }
                interval = attempt.contents.status == "in_progress" ? GitHubHostSettings.runningJobRefreshSeconds : 30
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
                                   dependencies: dependencies?.graph)
            }
        }
    }

    @MainActor private final class ActionRead {
        var cached: CachedActions?
        var task: Task<HostLinkReply, Never>?
        var summary: (attempt: Int?, task: Task<ActionSummary, Never>, viewers: Int)?
        var measurement: (attempt: Int?, stored: [Int64: CompilationCacheUsage], summary: ActionSummary)?
        var waitingForExit: (attempt: Int?, since: ContinuousClock.Instant)?
        var jobLogs: [Int64: CompilationCacheUsage?] = [:]
        var artifacts: (count: Int, checked: ContinuousClock.Instant)?
    }
    @ObservationIgnored private var logDownload: Task<CompilationCacheUsage?, Error>?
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

    func installSwiftBuild(from source: HostJobOptions.SwiftBuildSource, tag: String?) async throws -> SwiftBuildRelease {
        try await client.installSwiftBuild(from: source, tag: tag, in: installation.hostRoot)
    }
    private let provisioner: RunnerProvisioner
    private let pool: HostExecutionPool
    private let openURL: @MainActor (URL) -> Bool
    /// The coordinator registers GitHub runners on these Macs for the same repositories as on this Mac.
    @ObservationIgnored weak var pairedMacs: PairedMacs?
    /// This Mac's pairing with a coordinator, which then registers this Mac's runners instead.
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
    private enum AccountChange {
        case signingIn(Task<Void, Never>)
        case signingOut
    }

    private var accountChange: AccountChange?
    private var connectionTask: Task<Void, Never>? {
        if case .signingIn(let task) = accountChange { task } else { nil }
    }
    private var synchronizationTask: Task<Void, Never>?
    var selectedRepositoryIDs: Set<Int> = []
    private var accountGeneration = 0
    private(set) var account: GitHubAccount? {
        didSet {
            accountGeneration += 1
            clearActionReads()
            if oldValue?.id != account?.id {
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
    private(set) var actionError: String?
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

    var isConnecting: Bool { connectionTask != nil }
    private(set) var isSynchronizing = false
    private(set) var isLoadingRepositories = false
    private enum Restoration {
        enum Attempt {
            case launch, pairedRetry, storageReady

            var onFailure: Restoration {
                switch self {
                case .launch: .retryOnDemand
                case .pairedRetry: .awaitingStorage
                case .storageReady: .finished
                }
            }
        }

        case idle
        case restoring(Task<Void, Never>)
        case retryOnDemand
        case awaitingStorage
        case finished
    }

    private var restoration = Restoration.idle
    var hasRestored: Bool {
        if case .idle = restoration { return false }
        return !isRestoring
    }

    private var isRestoring: Bool {
        if case .restoring = restoration { true } else { false }
    }

    /// The next coordinator must resolve repository names once shutdown starts.
    var isRestoringRepositories: Bool {
        if isShuttingDown || management?.settings?.hostState == .stopping { return true }
        switch restoration {
        case .restoring, .retryOnDemand: return true
        // A workflow can run with empty IDs if the shared retry failed.
        case .idle, .awaitingStorage, .finished: return false
        }
    }
    private(set) var isSavingSelection = false
    let reservations = GitHubJobReservations()
    private var isShuttingDown = false
    var storageIsReady = false
    private var configurationOperations = 0
    @ObservationIgnored private var idleStatus = "Waiting for the coordinator."
    @ObservationIgnored private var checkingIdleJobs = false
    private(set) var activePackageTransfers = 0
    var configurationWorkForUpdate: Int {
        (isBusy || isLoadingRepositories ? 1 : 0) + configurationOperations
    }

    private func requireConfigurationAdmission() throws {
        try management?.settings?.requireConfigurationAdmission()
    }

    /// Connection, selection, and registration updates serialize changes to the saved GitHub settings.
    var isBusy: Bool { isRestoring || accountChange != nil || isSynchronizing || isSavingSelection }
    var canReloadRepositories: Bool { !isBusy && !isLoadingRepositories }
    var canDisconnect: Bool { !isBusy && !isLoadingRepositories }

    init(
        detectEnvironment: @escaping @Sendable (HostInstallation) async throws -> RunnerEnvironment.Detection = { try await RunnerEnvironment.detect($0) },
        installation: HostInstallation, pool: HostExecutionPool, app: GitHubApp = .xcodeHomeRunner,
        client: GitHubClient = .init(), authentication: GitHubAuthentication? = nil, provisioner: RunnerProvisioner? = nil,
        openURL: @escaping @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) },
        queueNow: @escaping @MainActor () -> ContinuousClock.Instant = { .now }
    ) {
        self.installation = installation
        self.app = app
        self.pool = pool
        self.client = client
        self.openURL = openURL
        self.queueNow = queueNow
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
        try requireConfigurationAdmission()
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
        // A client can pair directly with a managed runner. Such a Mac has
        // the coordinator's runner registrations but does not share its GitHub sign-in.
        guard management?.coordinator != nil else { return nil }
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
        if management?.coordinator != nil { clearActionReads() }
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
            if self.management?.coordinator == nil, self.account == nil { await access.stop() }
        }
    }

    private func preparePackageAccess(using packageAccess: GitHubPackageAccess) async {
        let previousError = packageAccessError
        do {
            try management?.restorePairingsIfNeeded()
            if let coordinator = management?.coordinator {
                try await packageAccess.start(coordinator: coordinator.id)
                packageAccessError = nil
                if actionError == previousError { actionError = nil }
                return
            }
            let signedIn = if hasRestored || account != nil { account != nil } else { try await authentication.account() != nil }
            guard management?.coordinator == nil, !isShuttingDown else { return }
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

    /// The repository list provides workflow context even when this Mac's job storage is offline.
    func startRestoring(onDemand: Bool = false) {
        guard !isShuttingDown, accountChange == nil else { return }
        let attempt: Restoration.Attempt
        switch restoration {
        case .idle:
            attempt = storageIsReady ? .storageReady : .launch
        case .retryOnDemand, .awaitingStorage:
            if storageIsReady { attempt = .storageReady }
            else if case .retryOnDemand = restoration, onDemand { attempt = .pairedRetry }
            else { return }
            if account == nil { clearSignedOutErrors() }
        case .restoring, .finished: return
        }
        restoration = .restoring(Task { await restoreAccount(attempt) })
    }

    /// The first paired read or submission after a failed launch starts one shared retry.
    func retryRepositoryRestoreIfNeeded() {
        switch restoration {
        case .retryOnDemand, .awaitingStorage: startRestoring(onDemand: true)
        default: break
        }
    }

    func restore() async {
        // Launch may still be reading Keychain or listing repositories when the job volume mounts.
        if case .restoring(let task) = restoration { await task.value }
        startRestoring()
        if case .restoring(let task) = restoration { await task.value }
    }

    private func restoreAccount(_ attempt: Restoration.Attempt) async {
        if account == nil {
            do {
                account = try await authentication.account()
            } catch {
                actionError = "Could not access GitHub credentials: \(error.localizedDescription)"
                restoration = attempt.onFailure
                return
            }
        }
        await restoreRepositories(attempt)
    }

    private func restoreRepositories(_ attempt: Restoration.Attempt) async {
        if account != nil { await loadRepositories() }
        // Synchronization skips accounts without registered runners. Workflows still need the IDs.
        let missingListing = account != nil && listingGeneration != accountGeneration
        restoration = missingListing ? attempt.onFailure : .finished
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
        do {
            try openBrowser(organization ? app.installationURL : installationURL)
            if actionError == Self.browserFailure { actionError = nil }
        } catch {
            actionError = error.localizedDescription
        }
    }

    /// - Parameter opensBrowser: Whether GitHub's page opens on this Mac. A client opens it on its own Mac.
    func signIn(opensBrowser: Bool = true) {
        do { try requireConfigurationAdmission() }
        catch { actionError = error.localizedDescription; return }
        guard !isBusy else { return }
        let operation = AuditOperation.current ?? .init()
        management?.settings?.recordChange("github.signIn", "requested", operation: operation.id)
        if account == nil { clearSignedOutErrors() }
        else { actionError = nil }
        accountChange = .signingIn(Task {
            defer { finishAccountChange() }
            do {
                let authorization = try await authentication.begin()
                deviceAuthorization = authorization
                if opensBrowser { try openBrowser(authorization.verificationURI) }
                account = try await authentication.finish(authorization)
                management?.settings?.recordChange("github.signIn", details: ["login": account?.login ?? ""],
                                                    operation: operation.id)
                await restoreRepositories(storageIsReady ? .storageReady : .launch)
            } catch is CancellationError {
                management?.settings?.recordChange("github.signIn", "cancelled", operation: operation.id)
            } catch {
                management?.settings?.recordChange("github.signIn", "failed", operation: operation.id)
                actionError = "Could not sign in to GitHub: \(error.localizedDescription)"
            }
        })
    }

    func cancelConnection() {
        connectionTask?.cancel()
    }

    private func finishAccountChange() {
        deviceAuthorization = nil
        accountChange = nil
        if storageIsReady { retryRepositoryRestoreIfNeeded() }
    }

    /// What this Mac's window shows, and what this Mac sends a paired Mac.
    var report: GitHubReport {
        return GitHubReport(
            accountLogin: account?.login, hasRestored: hasRestored, isConnecting: isConnecting,
            signInCode: deviceAuthorization.map { .init(userCode: $0.userCode, verificationURI: $0.verificationURI) },
            isBusy: isBusy, canReloadRepositories: canReloadRepositories, canDisconnect: canDisconnect,
            isLoadingRepositories: isLoadingRepositories, isSavingSelection: isSavingSelection, isSynchronizing: isSynchronizing,
            selectableRepositories: selectableRepositories, hasListedRepositories: !repositories.isEmpty,
            savedRepositoryIDs: savedRepositoryIDs,
            runnerStatuses: runnerStatuses.map(RepositoryRunnerReport.init),
            configurationReadError: configurationReadError, errorMessage: errorMessage,
            installationURL: installationURL, addOrganizationURL: app.installationURL,
            coordinatorName: management?.coordinator?.name, managesMacs: pairedMacs?.macs.isEmpty == false,
            ownerSettings: Dictionary(installations.compactMap { installation -> (String, URL)? in
                guard let login = installation.account?.login, let url = installation.settingsPage,
                      url.scheme == "https", url.host == "github.com" else { return nil }
                return (login, url)
            }, uniquingKeysWith: { first, _ in first }),
            changedVisibility: changedVisibility, cacheBranches: configuration.cacheBranches
        )
    }

    func signOut(confirmedLogin: String?) async {
        do { try requireConfigurationAdmission() }
        catch { actionError = error.localizedDescription; return }
        configurationOperations += 1
        defer { configurationOperations -= 1 }
        guard canDisconnect else {
            actionError = Self.busy.localizedDescription
            return
        }
        accountChange = .signingOut
        defer { finishAccountChange() }
        do {
            try await authentication.signOut(confirmedLogin: confirmedLogin)
            restoration = .finished
            management?.settings?.recordChange("github.disconnected", details: ["login": account?.login ?? ""])
            account = nil
            await stopLocalPackageAccess()
            appAccess = GitHubAppAccess()
            runnerStatuses = []
            clearSignedOutErrors()
        } catch {
            management?.settings?.recordChange("github.disconnected", "failed")
            actionError = "Could not disconnect GitHub: \(error.localizedDescription)"
        }
    }

    func reloadRepositories() async {
        do { try requireConfigurationAdmission() }
        catch { actionError = error.localizedDescription; return }
        guard canReloadRepositories else { return }
        if account == nil {
            readConfiguration()
            clearSignedOutErrors()
            restoration = .idle
            await restore()
            return
        }
        if configurationReadError != nil { readConfiguration() }
        switch restoration {
        case .retryOnDemand, .awaitingStorage:
            restoration = .idle
            await restore()
        default: await loadRepositories()
        }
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

    private var selectedVMRepositories: [GitHubRepository] {
        guard account != nil else { return [] }
        let selected = savedRepositoryIDs.subtracting(changedVisibility)
        return repositories.filter { selected.contains($0.id) && RepositoryScope($0) != .other }
    }

    var repositorySettings: HostGitHubRepositorySettings {
        HostGitHubRepositorySettings(
            selectedRepositoryIDs: savedRepositoryIDs.sorted(),
            choices: selectableRepositories
        )
    }

    func saveSelection(_ selectedIDs: Set<Int>) throws {
        let previous = report
        let old = savedRepositoryIDs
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
            next.cacheBranches = next.cacheBranches?.filter { selectedIDs.contains($0.key) }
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
        let changed = old.symmetricDifference(savedRepositoryIDs)
        if changed.isEmpty { management?.settings?.recordChange("github.repositories") }
        for id in changed.sorted() {
            management?.settings?.recordChange("github.repositories", details: [
                "before.selected": String(old.contains(id)), "after.selected": String(savedRepositoryIDs.contains(id))
            ], repository: id)
        }
        actionError = packageAccessError
        selectedRepositoryIDs = report.updating(selectedRepositoryIDs, from: previous)
    }

    /// Saves through the same owner for GUI and local automation, then reconciles registrations.
    func updateRepositorySelection(_ selectedIDs: Set<Int>) async throws -> String? {
        do { try beginSelectionUpdate(selectedIDs) }
        catch {
            management?.settings?.recordChange("github.repositories", "refused")
            throw error
        }
        let message = await finishSelectionUpdate()
        recordSelectionResult(message)
        return message
    }

    /// Reserves registration management. A retry uses the coordinator's saved selection, including edits from another Mac.
    private func beginSelectionUpdate(_ selectedIDs: Set<Int>?) throws {
        try requireConfigurationAdmission()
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

    /// Answers a paired Mac's request to read or change this Mac's GitHub settings, the way this Mac's window does.
    ///
    /// A successful registration request acknowledges the saved selection before the coordinator reconciles its runners.
    func answer(_ request: GitHubRequest) async -> HostLinkReply {
        do {
            switch request {
            case .read: retryRepositoryRestoreIfNeeded()
            case .signIn:
                guard !isBusy else { throw Self.busy }
                // The reply does not wait for GitHub to issue the code, so the paired Mac can cancel meanwhile.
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
            case .setCacheBranch(let repository, let login, let branch):
                try await setCacheBranch(branch, repository: repository, login: login)
            case .idleJobs(let edit):
                var response = report
                response.idleJobs = try idleJobs(edit)
                return .github(response)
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
            management?.settings?.recordChange(request.updatesRunnerRegistrations ? "github.repositories" : "github.request", "refused")
            return .refused(error.localizedDescription)
        }
    }

    /// Registers and removes runners after the selection has been saved.
    func synchronizeSavedSelection() async {
        guard isSavingSelection else { return }
        let message = await finishSelectionUpdate()
        recordSelectionResult(message)
        if registrationError == nil { actionError = message }
    }

    private func recordSelectionResult(_ message: String?) {
        let awaitingRemoval = runnerStatuses.contains { $0.isUnlinked && !$0.hasFinishedRemoval }
        let outcome = message == nil ? (awaitingRemoval ? "pending" : "succeeded")
            : (!storageIsReady || isShuttingDown ? "pending" : "failed")
        management?.settings?.recordChange("github.selectionApplied", outcome,
                                          reason: outcome == "pending" ? "registrationDeferred" : nil)
    }

    private func applySavedRepositorySelection() async -> String? {
        if configuration.repositories.isEmpty && configuration.unlinkedRepositories.isEmpty {
            runnerStatuses = []
            registrationError = nil
            actionError = nil
            return nil
        }
        if let coordinator = management?.coordinator {
            return "Repository selection was saved. \(coordinator.name) registers this Mac's runners."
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
        AuditOperation.$current.withValue(.init()) {
            do {
                try beginSelectionUpdate(edits?.applying(to: report))
                Task { await synchronizeSavedSelection() }
            } catch {
                management?.settings?.recordChange("github.repositories", "refused")
                actionError = "Could not save the repository selection: \(error.localizedDescription)"
            }
        }
    }

    /// Registers the selected repositories' runners on this Mac and the Macs it manages, and removes the runners of
    /// repositories that left the selection.
    func synchronize() async {
        let audit = management?.settings
        var result = "pending"
        defer {
            if AuditOperation.current != nil { audit?.recordChange("github.synchronize", result) }
        }
        do {
            if try installation.isUpdatingHost() { try await installation.waitForUpdateHandoffRelease() }
            try Task.checkCancellation()
        } catch is CancellationError { return }
        catch { registrationError = error.localizedDescription; return }
        guard !isShuttingDown, synchronizationTask == nil, storageIsReady, !isRestoring, accountChange == nil else { return }
        guard management?.coordinator == nil else {
            runnerStatuses = []
            return
        }
        guard !configuration.repositories.isEmpty || !configuration.unlinkedRepositories.isEmpty else { runnerStatuses = []; result = "succeeded"; return }
        guard account != nil else {
            result = "failed"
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
        if task.isCancelled { result = "cancelled" }
        else if registrationError != nil || runnerStatuses.contains(where: { !$0.problems.isEmpty }) { result = "failed" }
        else if !runnerStatuses.contains(where: { $0.isUnlinked }) { result = "succeeded" }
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
            for row in statuses where !row.hasFinishedRemoval {
                let previous = runnerStatuses.first { $0.id == row.id }
                if AuditOperation.current == nil, previous?.registeredCount == row.registeredCount,
                   previous?.isUnlinked == row.isUnlinked, previous?.problems.isEmpty == row.problems.isEmpty { continue }
                let outcome = row.problems.isEmpty ? (row.isUnlinked ? "pending" : "succeeded") : "failed"
                management?.settings?.recordChange("github.registration", outcome, details: [
                    "before.count": previous.map { String($0.registeredCount) } ?? "unknown",
                    "after.count": String(row.registeredCount)
                ], repository: row.id)
            }
            let finished = Set(statuses.filter(\.hasFinishedRemoval).map(\.id))
            runnerStatuses = statuses.filter { !$0.hasFinishedRemoval }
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
        _ provisioner: RunnerProvisioner, mac: UUID? = nil, capacity: Int?, missingLimit: String,
        repositories: [GitHubRepository], unlinked: [GitHubRepository], token: String
    ) async throws -> [RepositoryRunnerStatus] {
        let removed: @MainActor @Sendable (Int, Int) -> Void = { [weak self] repository, runner in
            self?.management?.settings?.recordChange("github.registrationRemoved", mac: mac,
                                                     details: ["runnerID": String(runner)], repository: repository)
        }
        let retained = savedRepositoryIDs.intersection(unlinked.map(\.id))
        guard let capacity else {
            let removals = unlinked.isEmpty
                ? [] : try await provisioner.reconcile(repositories: [], unlinked: unlinked, retained: retained, capacity: 0, token: token, removed: removed)
            return Self.unreconciled(repositories, unlinked: [], problem: .failed(missingLimit)) + removals
        }
        return try await provisioner.reconcile(repositories: repositories, unlinked: unlinked, retained: retained, capacity: capacity, token: token, removed: removed)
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
                guard let target = settings.publicVM?.target else { throw HostSettingsError("Update the VM runner to check native registrations.") }
                let receipt = try await settings.requestPublicChange(.checkNativeRunners(Set(unlinked.map(\.id))), target: target)
                guard let ids = receipt.nativeRepositoryIDs else { throw HostSettingsError("Could not verify native runner removal.") }
                return Self.unreconciled([], unlinked: unlinked.filter { ids.contains($0.id) },
                                         problem: .failed("Remove the remaining native registration on this Mac."))
            } catch {
                return Self.unreconciled([], unlinked: unlinked, problem: .failed(error.localizedDescription))
            }
        }
        // New registrations need the current Xcode labels. Removing a registration
        // needs only the inventory, even when a package cannot be installed.
        var capacity: Int?
        var missingLimit = "Set Maximum concurrent jobs in its pane under Runners and choose Save to register runners."
        if !repositories.isEmpty {
            do {
                let report = try await pairedMacs.synchronizedSettings(beforeRegistering: mac.id)
                if report.hasLoadedPoolStatus, report.poolError == nil {
                    capacity = report.poolStatus?.configuration.maximumConcurrentJobs
                } else {
                    missingLimit = report.poolError ?? "The Mac has not read its job limit yet."
                }
            } catch { missingLimit = error.localizedDescription }
        }
        let provisioner = pairedProvisioners[mac.id] ?? RunnerProvisioner(mac: PairedRunnerMac(id: mac.id, macs: pairedMacs), client: client)
        pairedProvisioners[mac.id] = provisioner
        return try await reconcile(
            provisioner, mac: mac.id, capacity: capacity, missingLimit: missingLimit,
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

    /// Answers the coordinator's request to read or change this Mac's runner folders, unless this Mac is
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
            let changes: Bool
            switch request {
            case .hostName, .inventory: changes = false
            default: changes = true
            }
            if changes { try requireConfigurationAdmission(); configurationOperations += 1 }
            defer { if changes { configurationOperations -= 1 } }
            return try await provisioner.perform { mac in
                switch request {
                case .hostName: return .hostName(try await mac.hostName())
                case .inventory: return .runners(try await mac.runners())
                case .prepareArchive(let download): return .archive(try await mac.prepareArchive(download))
                case .installPrivateRunner(let installation): try await mac.install(installation)
                case let .markUnregistering(runner, repositoryID):
                    return .canRemoveRunner(try await mac.markUnregistering(runner, from: repositoryID))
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
        guard account != nil, !isShuttingDown, management?.coordinator == nil,
              listingGeneration == accountGeneration, let owner = appAccess.repositoryOwnerIDs[id] else { return nil }
        guard let saved = configuration.repositories.first(where: { $0.id == id }),
              let current = repositories.first(where: { $0.id == id }),
              approvedScope(saved) == RepositoryScope(current) else { return nil }
        let isPublic = RepositoryScope(current) == .publicRunners
        guard requiredVisibility == nil || isPublic == requiredVisibility,
              isPublic || current.allowsNativeRunner else { return nil }
        return CompilerScope(repository: id, owner: owner, isPublic: isPublic)
    }

    func cacheBranch(for repository: Int) -> String? { configuration.cacheBranches?[repository] }

    func matchesCacheBranch(_ branch: String?, for repository: Int) -> Bool {
        (cacheBranch(for: repository) ?? "").utf8.elementsEqual((branch ?? "").utf8)
    }

    // SQLite can wait for storage after the coordinator approves a merge.
    // Invalidate that approval synchronously when the selection changes.
    func compilerAuthorization(for repository: Int) -> @Sendable () -> Bool {
        let selection = compilerSelections[repository] ?? CompilerSelection()
        compilerSelections[repository] = selection
        return { selection.active.withLock { $0 } }
    }

    private func invalidateCompilerSelection(_ repository: Int) {
        compilerSelections.removeValue(forKey: repository)?.active.withLock { $0 = false }
        compilerPulls[repository] = nil
    }

    func setCacheBranch(_ value: String?, repository: Int, login: String) async throws {
        try requireConfigurationAdmission()
        configurationOperations += 1
        defer { configurationOperations -= 1 }
        let branch = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !branch.isEmpty {
            let check = try await Subprocess.run(.path("/usr/bin/git"), arguments: ["check-ref-format", "--branch", branch],
                                                 workingDirectory: "/", output: .discarded, error: .discarded)
            guard check.terminationStatus.isSuccess else {
                throw HostSettingsError("Enter a branch name, or leave it empty to use the repository default.")
            }
        }
        guard account?.login == login, compilerScope(repository: repository, isPublic: nil) != nil else {
            throw HostSettingsError("Select the repository on this coordinator before changing its cache branch.")
        }
        try updateConfiguration { settings in
            var branches = settings.cacheBranches ?? [:]
            branches[repository] = branch.isEmpty ? nil : branch
            settings.cacheBranches = branches.isEmpty ? nil : branches
        }
        invalidateCompilerSelection(repository)
        management?.settings?.recordChange("github.cacheBranch", repository: repository)
    }

    func deferCompilerCheck(for review: CompilerReview, in repository: Int) {
        let delay = Duration.seconds(15 * 60)
        compilerPulls[repository, default: [:]][review] = CompilerPullRead(retry: (delay, queueNow().advanced(by: delay)))
    }

    func retainCompilerChecks(for reviews: [CompilerReview], in repository: Int) {
        guard let checks = compilerPulls[repository] else { return }
        let pending = Set(reviews)
        compilerPulls[repository] = pending.isEmpty ? nil : checks.filter { pending.contains($0.key) }
    }

    func compilerAccess(for review: CompilerReview, in scope: CompilerScope) async throws -> GitHubClient.CompilerAccess {
        guard let account, compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope else { return .denied }
        let generation = accountGeneration
        let branch = cacheBranch(for: scope.repository)
        let quota = quota(for: account.id)
        let previous = compilerPulls[scope.repository]?[review]
        if let retry = previous?.retry, queueNow() < retry.after { return .pending }
        let result: GitHubClient.CompilerAccess
        let page: GitHubClient.CompilerPoll?
        do {
            (result, page) = try await authenticated { token in
                try await client.compilerAccess(for: review, in: scope, token: token, quota: quota, branch: branch, previous: previous?.page)
            }
        } catch GitHubError.response(let status, _) where [403, 404, 410].contains(status) {
            // QueueQuota handles rate limits before GitHub returns a permission
            // error here. A deleted run or inaccessible pull cannot authorize reuse.
            (result, page) = (.read, nil)
        } catch {
            try Task.checkCancellation()
            if generation == accountGeneration, !(error is GitHubClient.QueueQuota.Pause) {
                let delay = min((previous?.retry?.delay ?? .seconds(30)) * 2, .seconds(15 * 60))
                compilerPulls[scope.repository, default: [:]][review] = CompilerPullRead(
                    page: previous?.page, retry: (delay, queueNow().advanced(by: delay))
                )
            }
            throw error
        }
        try Task.checkCancellation()
        guard generation == accountGeneration, matchesCacheBranch(branch, for: scope.repository),
              compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope else { return .denied }
        compilerPulls[scope.repository, default: [:]][review] = page.map { poll in
            var read = CompilerPullRead(page: poll)
            if poll.attempt.contents.status != "completed" || poll.pull.contents.state == "closed" {
                let delay = min((previous?.retry?.delay ?? .seconds(15)) * 2, .seconds(5 * 60))
                read.retry = (delay, queueNow().advanced(by: delay))
            }
            return read
        }
        return result
    }

    func compilerAccess(_ job: CompilerJobID, in scope: CompilerScope, completed: Bool) async throws -> GitHubClient.CompilerAccess {
        guard let account, compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope else { return .denied }
        try Task.checkCancellation()
        let branch = cacheBranch(for: scope.repository)
        let key = CompilerRun(generation: accountGeneration, scope: scope, branch: Array((branch ?? "").utf8), run: job.run)
        let quota = quota(for: account.id)
        func verify() async throws -> GitHubClient.CompilerAccess {
            try await authenticated { token in
                try await client.compilerAccess(job, in: scope, token: token, quota: quota, completed: completed, branch: branch)
            }
        }

        // Initial access depends on the run. Publication also depends on the
        // particular runner and its conclusion, even on a rerun of the same SHA.
        let allowed: GitHubClient.CompilerAccess
        if completed {
            allowed = try await verify()
        } else {
            let check = compilerChecks[key]?.task ?? Task {
                defer { if !Task.isCancelled { compilerChecks[key] = nil } }
                return try await verify()
            }
            compilerChecks[key, default: CompilerCheck(task: check)].waiters += 1
            allowed = try await withTaskCancellationHandler {
                try await check.value
            } onCancel: {
                Task { @MainActor in
                    guard self.compilerChecks[key]?.task == check else { return }
                    self.compilerChecks[key]?.waiters -= 1
                    if self.compilerChecks[key]?.waiters == 0 {
                        self.compilerChecks[key] = nil
                        check.cancel()
                    }
                }
            }
        }
        try Task.checkCancellation()
        guard accountGeneration == key.generation, matchesCacheBranch(branch, for: scope.repository),
              compilerScope(repository: scope.repository, isPublic: scope.isPublic) == scope else { return .denied }
        return allowed
    }

    // The saved selection pins the repository during startup. A grant and
    // a live GitHub check are still required before sending a signing key.
    func testRepository(named name: String) -> GitHubRepository? {
        if isRestoringRepositories {
            return configuration.repositories.first {
                approvedScope($0) == .privateRunners && $0.fullName.caseInsensitiveCompare(name) == .orderedSame
            }
        }
        guard let repository = try? report.privateEnvironmentRepository(named: name),
              selectedPrivateRepository(repository.id) == repository else { return nil }
        return repository
    }

    func selectedPrivateRepository(_ id: Int) -> GitHubRepository? {
        guard management?.coordinator == nil, !isShuttingDown, account != nil,
              let approved = configuration.repositories.first(where: { $0.id == id }),
              approvedScope(approved) == .privateRunners, !changedVisibility.contains(id) else { return nil }
        return selectableRepositories.first { $0.id == id && $0.allowsNativeRunner }
    }

    func verifyPrivateRepository(_ repository: GitHubRepository) async throws {
        guard selectedPrivateRepository(repository.id) == repository else {
            throw HostSettingsError("Select a verified private repository on the coordinator.")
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
        guard canDistribute(plan.environment) else { throw HostSettingsError("Select a verified private repository on the coordinator.") }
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
        guard canDistribute(env) else { throw HostSettingsError("Select a verified private repository on the coordinator.") }
        let generation = accountGeneration
        let sha = try await authenticated { token in
            try await client.releaseCommit(env, accessToken: token)
        }
        guard generation == accountGeneration, canDistribute(env) else { throw GitHubError.authenticationChanged }
        return sha
    }

    func actions(in repository: Int, attempt: ActionAttempt?) async -> HostLinkReply {
        guard management?.coordinator == nil, !isShuttingDown, let accountID = account?.id else {
            return .refused("On the coordinator, open GitHub and choose Connect GitHub…")
        }
        guard configuration.repositories.contains(where: { $0.id == repository }) else {
            return .refused("The repository is no longer selected on the coordinator.")
        }
        let key = ActionKey(repository: repository, attempt: attempt)
        let read = actionReads[key] ?? ActionRead()
        // Reopening the run or choosing Retry Summary starts a fresh check.
        // Automatic checks for a late report only call actionSummary.
        if read.measurement?.summary.refresh == .showingLogs { read.measurement = nil }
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
        guard management?.coordinator == nil, actionReads[key] === read else {
            return .refused(GitHubError.authenticationChanged.localizedDescription)
        }
        return reply
    }

    // Only the selected, completed attempt needs its logs. Keep the result with
    // the jobs, so opening the same run on another Mac shares the download.
    func actionSummary(in repository: Int, attempt: ActionAttempt, refresh: Bool = false) async -> HostLinkReply {
        let key = ActionKey(repository: repository, attempt: attempt)
        // Other clients can evict the jobs while this one waits for the listener.
        if refresh, actionReads[key]?.cached == nil {
            let reply = await actions(in: repository, attempt: attempt)
            if case .refused = reply { return reply }
        }
        guard management?.coordinator == nil, !isShuttingDown, let accountID = account?.id,
              configuration.repositories.contains(where: { $0.id == repository }),
              let read = actionReads[key], case .jobs(let jobs, let state, _) = read.cached?.snapshot,
              state.contents.status == "completed" else {
            return .refused("Open a completed run in a selected repository.")
        }
        let number = attempt.number ?? state.contents.runAttempt
        let task: Task<ActionSummary, Never>
        if let pending = read.summary, pending.attempt == number {
            task = pending.task
            read.summary?.viewers += 1
        } else {
            read.summary?.task.cancel()
            let quota = quota(for: accountID)
            let measurement = read.measurement
            let artifacts = read.artifacts
            task = Task {
                var result = ActionSummary()
                if let measurement, measurement.attempt == number, measurement.summary.refresh == .showingLogs {
                    result.artifacts = measurement.summary.artifacts
                } else if let artifacts, artifacts.checked.duration(to: queueNow()) < .seconds(30) {
                    result.artifacts = artifacts.count
                } else {
                    do {
                        result.artifacts = try await authenticated { token in
                            try await client.artifactCount(in: repository, run: attempt.run, accessToken: token, quota: quota)
                        }
                        if let count = result.artifacts, !Task.isCancelled { read.artifacts = (count, queueNow()) }
                    } catch {
                        if await summaryAccessLost(error, key: key, read: read, readingLogs: false) { return result }
                    }
                }
                let listeners = jobQueues
                let pending = jobs.filter { job in
                    guard let runner = job.runnerId else { return false }
                    return listeners.contains { $0.awaitingExit(repository: repository, runner: runner) }
                }
                let stored = await ActionCacheHistory(root: installation.hostRoot).measurements(repository: repository, jobs: jobs)
                guard !Task.isCancelled else { return result }
                if pending.contains(where: { stored[$0.id] == nil }) {
                    // A persisted registration can outlive a disconnected runner. Allow
                    // two reporting intervals before using the available logs.
                    if read.waitingForExit?.attempt != number || read.waitingForExit == nil {
                        read.waitingForExit = (number, queueNow())
                    }
                    if let start = read.waitingForExit?.since, start.duration(to: queueNow()) < PairedMacs.settingsInterval * 2 {
                        result.refresh = .waitingForRunner
                        result.jobCaches = stored
                        return result
                    }
                    result.refresh = .showingLogs
                }
                if let measurement, measurement.attempt == number, measurement.stored == stored {
                    result.cache = measurement.summary.cache
                    result.jobCaches = measurement.summary.jobCaches
                    result.logsUnavailable = measurement.summary.logsUnavailable
                    if result.refresh == nil && result.logsUnavailable { read.measurement = nil }
                    return result
                }
                // An attempt archive contains all jobs. Once a runner has reported,
                // only fetch individual logs for the jobs still missing a measurement.
                var values = stored
                let missing = jobs.filter { $0.conclusion != "skipped" && values[$0.id] == nil }
                let useArchive = stored.isEmpty && read.jobLogs.isEmpty && number != nil
                let downloads: [Int64?] = useArchive ? [nil] : missing.map(\.id)
                if number == nil && jobs.isEmpty { result.logsUnavailable = true }
                for job in downloads {
                    if let job, let logged = read.jobLogs[job] {
                        values[job] = logged
                        continue
                    }
                    do {
                        let usage = try await downloadCacheUsage(repository: repository, run: attempt.run,
                                                                 attempt: number, job: job, quota: quota)
                        try Task.checkCancellation()
                        if let job {
                            read.jobLogs[job] = .some(usage)
                            values[job] = usage
                        } else { result.cache = usage }
                    } catch {
                        result.logsUnavailable = true
                        if await summaryAccessLost(error, key: key, read: read, readingLogs: true) { break }
                    }
                }
                if !values.isEmpty {
                    result.jobCaches = values
                    result.cache = CompilationCacheUsage.total(Array(values.values))
                }
                if !result.logsUnavailable || result.refresh == .showingLogs, !Task.isCancelled {
                    read.measurement = (number, stored, result)
                }
                return result
            }
            read.summary = (number, task, 1)
        }
        let summary = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            Task { @MainActor in
                guard read.summary?.task == task else { return }
                read.summary?.viewers -= 1
                if read.summary?.viewers == 0 {
                    read.summary = nil
                    task.cancel()
                    self.trimActionJobs(keeping: key)
                }
            }
        }
        guard actionReads[key] === read, !task.isCancelled, management?.coordinator == nil else {
            return .refused(GitHubError.authenticationChanged.localizedDescription)
        }
        if read.summary?.task == task {
            read.summary = nil
            trimActionJobs(keeping: key)
        }
        return .actionSummary(summary)
    }

    // Only request the short-lived URL after the previous download has finished.
    private func downloadCacheUsage(repository: Int, run: Int64, attempt: Int?, job: Int64?,
                                    quota: GitHubClient.QueueQuota) async throws -> CompilationCacheUsage? {
        try Task.checkCancellation()
        let download = Task { [previous = logDownload] in
            _ = await previous?.result
            try Task.checkCancellation()
            return try await authenticated { token in
                try await client.cacheUsage(in: repository, run: run, attempt: attempt, job: job, accessToken: token, quota: quota)
            }
        }
        logDownload = download
        defer { if logDownload == download { logDownload = nil } }
        return try await withTaskCancellationHandler {
            try await download.value
        } onCancel: { download.cancel() }
    }

    private func summaryAccessLost(_ error: Error, key: ActionKey, read: ActionRead, readingLogs: Bool) async -> Bool {
        guard actionReads[key] === read, !Task.isCancelled else { return true }
        // A missing log archive can simply have expired. A missing artifact listing
        // for the run, like a denied jobs request, invalidates the repository read.
        if case GitHubError.response(let status, _) = error, status == 403 || (status == 404 && !readingLogs) {
            clearActionReads { $0 == key.repository }
            return true
        }
        await clearInvalidAccount(after: error)
        return actionReads[key] !== read
    }

    private func readActions(_ key: ActionKey, read: ActionRead, quota: GitHubClient.QueueQuota, generation: Int) async -> HostLinkReply {
        func current() -> Bool {
            management?.coordinator == nil && !isShuttingDown && accountGeneration == generation && actionReads[key] === read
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
                                                            quota: quota, previous: read.cached?.snapshot)
                    return (snapshot, token)
                }
                guard current() else { throw GitHubError.authenticationChanged }
                result = CachedActions(snapshot: snapshot, checked: queueNow())
                if case .jobs(let jobs, let attempt, _) = snapshot {
                    if let run = key.attempt?.run {
                        management?.settings?.audit.identify(jobs, repository: key.repository, run: run,
                                                             attempt: key.attempt?.number ?? attempt.contents.runAttempt)
                    }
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
        if case .jobs(let jobs, let attempt, _) = result.snapshot, result.dependencies?.retry ?? true {
            guard current() else { return .refused(GitHubError.authenticationChanged.localizedDescription) }
            let update = await dependencies(for: jobs, attempt: attempt.contents, in: key.repository,
                                            accessToken: accessToken, quota: quota)
            if !update.graph.jobs.isEmpty || (result.dependencies?.graph.jobs.isEmpty ?? true) {
                result.dependencies = update
            }
            guard current() else { return .refused(GitHubError.authenticationChanged.localizedDescription) }
        }
        // A rerun may have neither a run_attempt nor a new start time. Its jobs
        // still have new IDs, so an earlier total or in-flight download cannot apply.
        if case .jobs(let previous, _, _) = read.cached?.snapshot, case .jobs(let jobs, _, _) = result.snapshot {
            let ids = Set(jobs.map(\.id))
            if ids != Set(previous.map(\.id)) {
                read.summary?.task.cancel()
                read.summary = nil
                read.measurement = nil
                read.waitingForExit = nil
                read.jobLogs = read.jobLogs.filter { ids.contains($0.key) }
                read.artifacts = nil
            }
        }
        read.cached = result
        guard let delay = remaining(result) else { return result.reply(refreshAfter: nil) }
        let resumeAfter = await quota.resumeAfter
        return result.reply(refreshAfter: max(0, delay, resumeAfter.timeIntervalSinceNow))
    }

    private func dependencies(for jobs: [ActionJob], attempt: GitHubClient.AttemptState, in repositoryID: Int,
                              accessToken: String?, quota: GitHubClient.QueueQuota) async -> GraphRead {
        guard let account, let file = GitHubClient.WorkflowFile(attempt: attempt) else {
            return (.unavailable("The coordinator couldn’t identify a workflow file in this repository at the run’s commit."), false)
        }
        let generation = accountGeneration
        var retry = false
        let graph = await Self.match(jobs, file: file) { target in
            guard !Task.isCancelled, self.accountGeneration == generation else { return .failure(.unavailable) }
            let key = WorkflowKey(account: account.id, repository: repositoryID, file: target)
            let result = await self.workflow(key, accessToken: target == file ? accessToken : nil, quota: quota)
            if self.workflowReads[key]?.retryAt != nil { retry = true }
            return result
        }
        return (graph, retry)
    }

    private func workflow(_ key: WorkflowKey, accessToken: String?, quota: GitHubClient.QueueQuota) async
        -> Result<[WorkflowJobDefinition], GitHubClient.WorkflowFailure> {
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
                        return try await self.client.workflowJobs(in: key.repository, file: key.file, accessToken: token, quota: quota)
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
        }
        if workflowReads[key]?.task == read.task { workflowReads[key]?.lastUsed = queueNow() }
        return result
    }

    @concurrent private static func match(
        _ jobs: [ActionJob], file: GitHubClient.WorkflowFile,
        read: @MainActor @Sendable (GitHubClient.WorkflowFile) async -> Result<[WorkflowJobDefinition], GitHubClient.WorkflowFailure>
    ) async -> ActionJobGraph {
        var definitions: [WorkflowJobDefinition]
        switch await read(file) {
        case .success(let root): definitions = root
        case .failure(let failure): return .unavailable(failure.rawValue)
        }

        // Each expansion consumes a unique caller prefix from a reported job.
        var expanded = Set<String>()
        var index = 0
        while index < definitions.count {
            let call = definitions[index]
            guard let path = call.localWorkflow, case .none = call.matrix, !call.displayName.contains("${{"),
                  let child = GitHubClient.WorkflowFile(path: path, sha: file.sha),
                  !expanded.contains(call.displayName) else {
                index += 1
                continue
            }
            let candidates = ActionJobGraph.childJobs(for: call, in: definitions, jobs: jobs)
            guard !candidates.isEmpty, expanded.insert(call.displayName).inserted,
                  case .success(let children) = await read(child),
                  ActionJobGraph.matches(children, jobs: candidates) else {
                index += 1
                continue
            }
            WorkflowJobDefinitions.expand(&definitions, at: index, with: children)
            // Concrete children can rule out a match that was ambiguous with a shorter caller prefix.
            index = 0
        }
        var graph = ActionJobGraph.resolve(definitions: definitions, jobs: jobs)
        graph.fileName = String(file.path.dropFirst(".github/workflows/".count))
        return graph
    }

    private func clearActionReads(where matches: (Int) -> Bool = { _ in true }) {
        for id in Set(compilerSelections.keys).union(compilerPulls.keys) where matches(id) {
            invalidateCompilerSelection(id)
        }
        for repository in Array(completedRuns.keys) where matches(repository) {
            completionTasks.removeValue(forKey: repository)?.cancel()
            completedRuns[repository] = nil
        }
        for key in Array(actionReads.keys) where matches(key.repository) {
            let read = actionReads.removeValue(forKey: key)
            read?.task?.cancel()
            read?.summary?.task.cancel()
        }
        for key in Array(workflowReads.keys) where matches(key.repository) {
            workflowReads.removeValue(forKey: key)?.task.cancel()
        }
    }

    private func trimActionJobs(keeping current: ActionKey) {
        // Keep one run list per selected repository and at most 30 recently checked attempts across all clients.
        let jobs = actionReads.filter { $0.key.attempt != nil && $0.value.cached != nil }
        if jobs.count > 30 {
            let idle = jobs.filter { $0.key != current && $0.value.task == nil && $0.value.summary == nil }
                .compactMapValues { $0.cached?.checked }
            for entry in idle.sorted(by: { $0.value < $1.value }).prefix(jobs.count - 30) {
                actionReads[entry.key] = nil
            }
        }

        // A single live graph can span more files than the idle cache holds.
        guard workflowReads.count > 32 else { return }
        let liveCommits = Set(actionReads.values.compactMap { read -> String? in
            guard let cached = read.cached, case .jobs(_, let attempt, _) = cached.snapshot,
                  attempt.contents.status != "completed" || cached.dependencies?.retry == true else { return nil }
            return attempt.contents.headSha
        })
        let idle = workflowReads.filter { !liveCommits.contains($0.key.file.sha) }.compactMapValues(\.lastUsed)
        for entry in idle.sorted(by: { $0.value < $1.value }).prefix(max(0, idle.count - 32)) {
            workflowReads[entry.key] = nil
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

    func shutDown() async {
        isShuttingDown = true
        if case .restoring(let task) = restoration {
            task.cancel()
            await task.value
        }
        clearActionReads()
        await packageUpdate?.value
        await packageAccess?.stop()
        packageAccess = nil
        cancelConnection()
        synchronizationTask?.cancel()
        await connectionTask?.value
        await synchronizationTask?.value
    }

    private static let browserFailure = "Could not open your browser."

    private func openBrowser(_ url: URL) throws {
        guard openURL(url) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: Self.browserFailure])
        }
    }
}

extension GitHubHostSettings {
    private func removeScaleSet(_ name: String, repositoryID: Int, jobs: GitHubJobDispatch) async throws {
        guard management?.coordinator == nil,
              let repository = repositories.first(where: { $0.id == repositoryID }) else {
            throw HostSettingsError("The repository is no longer available for runner cleanup.")
        }
        try await authenticated { token in
            // A restart can leave a pending runner deletion on a repository that no longer has a listener.
            try await jobs.retryRemovals(for: repositoryID) { runner in
                do { try await client.removeRunner(runner, from: repository, accessToken: token) }
                catch GitHubError.response(status: 404, message: _) {}
            }
            try await client.removeJobScaleSet(name, in: repository, accessToken: token)
        }
    }

    private func account(for repositoryID: Int, scope: RepositoryScope?) throws -> Int {
        guard management?.coordinator == nil, !isShuttingDown, let accountID = account?.id else { throw GitHubError.notSignedIn }
        guard let saved = configuration.repositories.first(where: { $0.id == repositoryID }) else {
            throw HostSettingsError("The repository is no longer selected on the coordinator.")
        }
        guard !changedVisibility.contains(repositoryID), scope == nil || approvedScope(saved) == scope else {
            throw HostSettingsError("Select this repository again to authorize its current execution environment.")
        }
        return accountID
    }

    private func authorize<Value>(
        _ repositoryID: Int, scope: RepositoryScope, accepting: Bool,
        operation: @MainActor (String) async throws -> Value
    ) async throws -> Value {
        let accountID = try account(for: repositoryID, scope: scope)
        let (value, token) = try await authenticated { token in (try await operation(token), token) }
        guard (try? account(for: repositoryID, scope: scope)) == accountID else { throw GitHubError.authenticationChanged }
        if accepting { readCompletedRuns(in: repositoryID, token: token, quota: quota(for: accountID)) }
        return value
    }

    func signingRepository(_ id: Int, publicVM: Bool) throws -> GitHubRepository {
        guard compilerScope(repository: id, isPublic: publicVM ? nil : false) != nil,
              let repo = repositories.first(where: { $0.id == id }) else {
            throw HostSettingsError("Choose an active repository on the coordinator.")
        }
        return repo
    }

    func workflowBranch(repository: GitHubRepository) async throws -> String {
        let scope: RepositoryScope = repository.allowsNativeRunner ? .privateRunners : .publicRunners
        return try await authorize(repository.id, scope: scope, accepting: false) { token in
            try await client.workflowBranch(repository: repository.id, accessToken: token)
        }
    }

    func checkWorkflows(repository: GitHubRepository, files: [String], branch: String?) async throws -> String {
        guard try signingRepository(repository.id, publicVM: !repository.allowsNativeRunner) == repository else {
            throw GitHubError.authenticationChanged
        }
        let scope: RepositoryScope = repository.allowsNativeRunner ? .privateRunners : .publicRunners
        return try await authorize(repository.id, scope: scope, accepting: false) { token in
            try await client.checkWorkflows(repository: repository, files: files, branch: branch, accessToken: token)
        }
    }

    func dispatch(_ grant: KeyGrant, requestID: UUID) async throws -> GitHubClient.AuthorizationRun {
        let repo = grant.repository
        guard grant.user?.id == account?.id, let owner = appAccess.repositoryOwnerIDs[repo.id],
              try signingRepository(repo.id, publicVM: !repo.allowsNativeRunner) == repo else {
            throw GitHubError.authenticationChanged
        }
        return try await authorize(repo.id, scope: repo.allowsNativeRunner ? .privateRunners : .publicRunners, accepting: false) { token in
            try await client.dispatch(grant, owner: owner, requestID: requestID, accessToken: token)
        }
    }

    func cancelAuthorization(_ run: GitHubClient.AuthorizationRun, grant: KeyGrant) async throws {
        let repo = grant.repository
        guard grant.user?.id == account?.id else { throw GitHubError.authenticationChanged }
        try await authorize(repo.id, scope: repo.allowsNativeRunner ? .privateRunners : .publicRunners, accepting: false) { token in
            try await client.cancelAuthorization(run, repository: repo.id, accessToken: token)
        }
    }

    func authorizationState(_ run: GitHubClient.AuthorizationRun, repository: GitHubRepository) async throws -> String {
        try await authorize(repository.id, scope: repository.allowsNativeRunner ? .privateRunners : .publicRunners, accepting: false) { token in
            try await client.authorizationState(run, repository: repository.id, accessToken: token)
        }
    }

    func checkSigningRun(_ claims: ReleaseClaims, repository: GitHubRepository, runner: Int,
                         policy: AutomaticSigning, grant: KeyGrant? = nil, expected: GitHubClient.AuthorizationRun? = nil,
                         verified: @MainActor @Sendable (SigningRun) -> Void) async throws {
        let publicVM = !repository.allowsNativeRunner
        guard let owner = appAccess.repositoryOwnerIDs[repository.id] else { throw GitHubError.authenticationChanged }
        try await authorize(repository.id, scope: publicVM ? .publicRunners : .privateRunners, accepting: false) { token in
            try await client.checkSigningRun(claims, repository: repository, owner: owner, runner: runner,
                                             policy: policy, accessToken: token, grant: grant, expected: expected, verified: verified)
        }
        guard try signingRepository(repository.id, publicVM: publicVM) == repository,
              appAccess.repositoryOwnerIDs[repository.id] == owner else { throw GitHubError.authenticationChanged }
    }

    func connectedSigningUser() async throws -> SigningUser {
        let current = try await authenticated { token in try await client.currentAccount(accessToken: token) }
        guard account?.id == current.id else { throw GitHubError.authenticationChanged }
        return SigningUser(id: current.id, login: current.login, type: "User")
    }

    func signingUser(_ login: String) async throws -> SigningUser {
        try await authenticated { token in try await client.signingUser(login, accessToken: token) }
    }

    func acceptNativeJob(_ id: Int) async throws {
        if let probe { _ = try await probe.authorize(id, false); return }
        try await authorize(id, scope: .privateRunners, accepting: true) { token in
            _ = try await client.admittedRepository(id, scope: .privateRunners, accessToken: token)
        }
    }

    private func grant(_ id: Int, scope: RepositoryScope) async throws -> GitHubRunnerScaleSet.Grant {
        if scope == .privateRunners, let probe {
            guard let grant = try await probe.authorize(id, true) else { throw GitHubError.invalidResponse }
            return grant
        }
        return try await authorize(id, scope: scope, accepting: false) { token in
            try await client.authorizeJob(in: id, scope: scope, accessToken: token)
        }
    }

    func admitVMJob(_ id: Int, scope: RepositoryScope, ownerID: Int?) async throws -> GitHubJobDispatch.VMAdmission {
        try await authorize(id, scope: scope, accepting: true) { token in
            let entry = try await client.admittedRepository(id, scope: scope, accessToken: token)
            let policy = try VMNetworkPolicy.load(at: installation.hostRoot.appending(path: "PublicVM/Network/\(id).json"),
                                                  isPrivate: scope == .privateRunners)
            if let policy {
                guard entry.ownerID == policy.ownerID else {
                    throw HostSettingsError("Check the owner ID in the coordinator’s network policy for repository \(id).")
                }
                guard ownerID == policy.ownerID else { throw HostSettingsError("The repository owner changed before VM dispatch.") }
            }
            return GitHubJobDispatch.VMAdmission(ownerID: entry.ownerID, policy: policy)
        }
    }

    func publicPlan(for mac: UUID) -> PublicRunnerPlan {
        var plan = dispatch.plan(selectedVMRepositories, for: mac)
        plan.isRestoringRepositories = !hasRestored ? true : nil
        return plan
    }

    func restoreJobQueuesForUpdate() throws {
        for jobs in jobQueues {
            do { try jobs.restoreIfNeeded(in: installation.hostRoot) }
            catch {
                throw HostSettingsError("Could not restore GitHub assignments for \(jobs.workload?.rawValue ?? "VMs"): \(error.localizedDescription) Resolve the saved runner registry before updating.")
            }
        }
        if let coordinator = management?.coordinator, jobQueues.contains(where: { !$0.assignedMacs.isEmpty }) {
            throw HostSettingsError("This Mac is now managed by \(coordinator.name), but still owns GitHub registrations from its former coordinator role. Reconcile those registrations on this Mac before updating.")
        }
    }

    func finishNative(_ slot: GitHubJobDispatch.Slot, workload: RunnerWorkload, id: UUID, error: String?, usage: CompilationCacheUsage? = nil) async throws {
        let jobs = native[workload]!
        try jobs.restoreIfNeeded(in: installation.hostRoot)
        try await jobs.finish(slot, id: id, error: error, usage: usage)
    }

    func nativePlan(_ report: NativeReport, from mac: UUID) async throws -> NativePlan {
        var result = NativePlan()
        for (kind, jobs) in native {
            try jobs.restoreIfNeeded(in: installation.hostRoot)
            try jobs.updateLabels(report.labels[kind] ?? [:], for: mac)
            await jobs.reconnect(mac, service: report.service)
            let plan = jobs.plan([], for: mac)
            result.registeredSlots?[kind] = plan.registeredSlots
            result.listening[kind] = plan.listening
            result.errors[kind] = plan.errors
            result.withdrawn.formUnion(plan.withdrawn)
        }
        return result
    }

    private enum ScaleSetOperation: Equatable {
        case listen(RepositoryScope, [String])
        case remove
    }

    private func hasPrivateVMRunner(for repository: Int) -> Bool {
        if let local = management?.settings?.vmControls, local.vmCount > 0,
           local.pinnedRepositoryID == nil || local.pinnedRepositoryID == repository { return true }
        guard let pairedMacs else { return false }
        return pairedMacs.listedMacs.contains { mac in
            guard let vm = pairedMacs.runnerStatus(of: mac).publicVM, vm.state != .offline,
                  vm.details?.supportsPrivateVM == true, vm.details?.vmCount != 0 else { return false }
            return vm.repositoryID == PublicRunnerStatus.poolTarget || vm.repositoryID == repository
        }
    }

    private func operations(for jobs: GitHubJobDispatch) -> [Int: ScaleSetOperation] {
        guard let management, management.coordinator == nil else { return [:] }
        var operations: [Int: ScaleSetOperation] = [:]
        let members = Set((pairedMacs?.macs.map(\.id) ?? []) + [management.hostID])
        if probe != nil, jobs.workload != nil {
            for id in jobs.labels[management.hostID]?.keys ?? [:].keys {
                if let labels = jobs.commonLabels(for: id, on: members) { operations[id] = .listen(.privateRunners, labels) }
            }
            return operations
        }
        guard account != nil, configurationReadError == nil else { return [:] }
        if jobs.workload == nil {
            for repository in selectedVMRepositories {
                if repository.allowsNativeRunner, !jobs.needsPrivateVMListener(for: repository.id),
                   !hasPrivateVMRunner(for: repository.id) { continue }
                // Generic labels must keep routing existing private workflows to native Macs.
                let labels = repository.allowsNativeRunner ? [PublicRunnerStatus.label] : ["self-hosted", "macOS", "ARM64", PublicRunnerStatus.label]
                operations[repository.id] = .listen(RepositoryScope(repository), labels)
            }
        } else {
            for repository in repositories where selectedPrivateRepository(repository.id) != nil {
                if let labels = jobs.commonLabels(for: repository.id, on: members) {
                    operations[repository.id] = .listen(.privateRunners, labels)
                }
            }
        }
        let registered = jobs.idleScaleSets
        let linked = savedRepositoryIDs
        let name = PublicRunnerStatus.scaleSetName(coordinator: management.hostID, workload: jobs.workload)
        for repository in repositories where operations[repository.id] == nil && registered[repository.id] == name {
            if jobs.workload != nil || !linked.contains(repository.id) { operations[repository.id] = .remove }
        }
        return operations
    }

    func listenForJobs(timeline: GitHubJobTimeline) async {
        await withTaskGroup(of: Void.self) { group in
            for jobs in jobQueues {
                jobs.durations = management?.settings?.operations.history.durations
                if jobs.workload != nil {
                    jobs.runnerOrder = { [weak self] in
                        guard let host = self?.management?.settings else { return [] }
                        return host.operations.githubRunnerOrder(peers: host.managedMacs.macs, coordinator: host.management.hostID)
                    }
                }
                group.addTask { await self.listen(for: jobs, timeline: timeline) }
            }
        }
    }

    func listen(for dispatch: GitHubJobDispatch, timeline: GitHubJobTimeline) async {
        var tasks: [Int: (operation: ScaleSetOperation, task: Task<Void, Never>)] = [:]
        while !Task.isCancelled {
            do {
                try dispatch.restoreIfNeeded(in: installation.hostRoot)
                if dispatch.workload != nil, let management, management.coordinator == nil, management.errorMessage == nil,
                   let pairedMacs, pairedMacs.pairingMessage == nil {
                    dispatch.discardUnpairedMacs(keeping: Set(pairedMacs.macs.map(\.id) + [management.hostID]))
                }
                break
            } catch {
                for repository in repositories { dispatch.errors[repository.id] = error.localizedDescription }
                do { try await Task.sleep(for: .seconds(60)) } catch { return }
            }
        }
        for await operations in Observations({ self.operations(for: dispatch) }) {
            for (id, (operation, task)) in tasks where operations[id] != operation {
                task.cancel()
                await task.value
                tasks[id] = nil
                dispatch.errors[id] = nil
            }
            // The repository can be selected again while its previous session is closing.
            for (id, operation) in self.operations(for: dispatch) where tasks[id] == nil {
                tasks[id] = (operation, Task { await manageScaleSet(in: id, operation: operation, dispatch: dispatch, timeline: timeline) })
            }
        }
        for (_, task) in tasks.values { task.cancel() }
        for (_, task) in tasks.values { await task.value }
    }

    private func manageScaleSet(in id: Int, operation: ScaleSetOperation, dispatch: GitHubJobDispatch, timeline: GitHubJobTimeline) async {
        guard let management else { return }
        while !Task.isCancelled {
            var trace: GitHubJobTimeline.Context?
            do {
                if probe == nil { try management.prepareLocalSubmission() }
                let workload = dispatch.workload
                let name = PublicRunnerStatus.scaleSetName(coordinator: management.hostID, workload: workload)
                guard case .listen(let scope, let labels) = operation else {
                    try await removeScaleSet(name, repositoryID: id, jobs: dispatch)
                    try dispatch.updateScaleSetRegistration(for: id, name: nil)
                    return
                }
                let context = GitHubJobTimeline.Context(timeline: timeline, repositoryID: id, workload: workload ?? .macOS, listener: .init(name: name))
                trace = context
                let grant = try await grant(id, scope: scope)
                let set = try await GitHubRunnerScaleSet.connect(
                    grant: grant, name: name, labels: labels,
                    owner: name, sessionFile: installation.hostRoot.appending(path: "\(name)-\(id).json"),
                    renewGrant: { try await self.grant(id, scope: scope) },
                    transport: probe?.transport ?? client.transport
                )
                do {
                    try dispatch.updateScaleSetRegistration(for: id, name: name)
                    try await set.listen(for: dispatch, trace: context, privateVM: workload == nil && scope == .privateRunners) {
                        if workload == nil { return try await self.admitVMJob(id, scope: scope, ownerID: grant.ownerID) }
                        try await self.acceptNativeJob(id)
                        return nil
                    }
                } catch {
                    let failure = error
                    do { try await Task { try await set.close() }.value }
                    catch { throw HostSettingsError("\(failure.localizedDescription) Cleanup failed: \(error.localizedDescription)") }
                    throw failure
                }
                try await set.close()
                // An assigned job can keep GitHub from replacing a set with incompatible labels.
                try await HostLink.clock.sleep(for: PairedMacs.settingsInterval)
            } catch {
                if Task.isCancelled && (error is CancellationError || (error as? URLError)?.code == .cancelled) { return }
                dispatch.errors[id] = error.localizedDescription
                trace?.record(.listenerUnavailable)
                let source = dispatch.workload?.rawValue ?? "VM"
                FileHandle.standardError.write(Data("\(source) repository \(id): \(error.localizedDescription)\n".utf8))
                do {
                    if let probe { try await probe.waitForRetry(id) }
                    else { try await Task.sleep(for: .seconds(60)) }
                } catch { return }
            }
        }
    }

    private func readCompletedRuns(in repository: Int, token: String, quota: GitHubClient.QueueQuota) {
        guard !isShuttingDown, management?.coordinator == nil, management?.settings != nil, completionTasks[repository] == nil else { return }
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
                        let jobs = try await client.completedJobs(in: repository, run: run, number: number, accessToken: token,
                                                                  quota: quota)
                        if !Task.isCancelled {
                            management?.settings?.audit.identify(jobs, repository: repository, run: run.id, attempt: number)
                        }
                        timings += GitHubClient.JobTiming.successes(in: jobs, workflow: run.path)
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

    private func nextQueueRefresh(startedAt: ContinuousClock.Instant) -> ContinuousClock.Instant {
        let interval = max(90, configuration.repositories.count * 10)
        return max(startedAt.advanced(by: .seconds(interval)), queueNow().advanced(by: .seconds(10)))
    }

    /// The paired runner receives only the Git response. GitHub authorizes the coordinator on each request.
    func servePackage(
        _ fetch: PackageFetch, reply: @escaping @Sendable (HostLinkReply) async throws -> Void,
        next: @escaping @Sendable () async throws -> HostLinkRequest
    ) async throws {
        // Close before acknowledgment so the runner can reconnect without replaying a Git body.
        if try management?.settings?.isUpdatingHost() == true { throw CancellationError() }
        activePackageTransfers += 1
        defer { activePackageTransfers -= 1 }
        if let packageAccess, !(await packageAccess.isRunning) { await preparePackageAccess() }
        guard management?.coordinator == nil, Checkout.validRepository(fetch.repository) else {
            throw HostSettingsError("The coordinator cannot process this package request.")
        }
        struct Relay: Decodable { let port: UInt16; let authorization: String }
        let file = installation.packageGitConfiguration.deletingPathExtension().appendingPathExtension("json")
        let relay: Relay
        do { relay = try JSONDecoder().decode(Relay.self, from: Data(contentsOf: file)) }
        catch CocoaError.fileReadNoSuchFile {
            // A relay that could not start is this coordinator's failure. A coordinator without a sign-in denies the fetch.
            if let packageAccessError { throw HostSettingsError(packageAccessError) }
            try await reply(.completed)
            _ = try await fetch.receiveBody(next: next)
            return try await fetch.sendDenial("Sign in to GitHub on the coordinator to fetch private packages.", reply: reply)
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

extension GitHubHostSettings {
    func idleJobs(_ edit: IdleJobEdit? = nil) throws -> IdleJobReport {
        guard management?.coordinator == nil else { throw HostSettingsError("Configure idle jobs on the coordinator.") }
        var state = configuration.idleJobs ?? IdleJobState()
        if let edit {
            guard let account, edit.login == account.login else { throw GitHubError.authenticationChanged }
            if let original = edit.original, original != state.schedule {
                throw HostSettingsError("Another administrator changed idle jobs. Refresh Idle Jobs before saving.")
            }
            let wasEnabled = state.schedule.enabled
            let schedule = edit.schedule ?? state.schedule
            if edit.schedule != nil { try schedule.validate() }
            if edit.schedule != nil && schedule.enabled && (schedule != state.schedule || state.accountID != account.id) {
                for job in schedule.workflows {
                    if try idleRepository(job.repository).allowsNativeRunner, job.runsOn?.isEmpty != false {
                        throw HostSettingsError("Enter the private workflow’s runs-on labels, including its runner queue.")
                    }
                    guard compilerScope(repository: job.repository, isPublic: nil) != nil else {
                        throw HostSettingsError("Select repository \(job.repository) on this coordinator first.")
                    }
                }
            }
            if let id = edit.acknowledge {
                guard edit.schedule == nil, !checkingIdleJobs, state.active?.id == id else {
                    throw HostSettingsError("Refresh idle jobs and check the current dispatch.")
                }
                state.active = nil
            }
            if state.schedule.workflows != schedule.workflows {
                state.last = nil
                state.active?.index = nil
                state.result = nil
            }
            if edit.schedule != nil {
                state.schedule = schedule
                state.accountID = account.id
            }
            try updateConfiguration { $0.idleJobs = state }
            if edit.acknowledge != nil || (schedule.enabled && !wasEnabled) {
                management?.settings?.audit.idleActivity.backgroundRun = state.active?.runID
                management?.settings?.audit.idleActivity.busy(at: .now)
            }
            management?.settings?.recordChange("github.idleJobs")
            idleStatus = "Waiting for the next pool check."
        }
        let status = state.active == nil && !state.schedule.enabled ? "Disabled" : idleStatus
        return IdleJobReport(state: state, status: status,
                             requiresAuthorization: state.schedule.enabled && state.accountID != account?.id)
    }

    private func idleRepository(_ id: Int) throws -> GitHubRepository {
        guard let repo = repositories.first(where: { $0.id == id }),
              try signingRepository(id, publicVM: !repo.allowsNativeRunner) == repo else {
            throw HostSettingsError("Reload the selected GitHub repository \(id).")
        }
        return repo
    }

    var idleQueuesReady: Bool {
        jobQueues.allSatisfy { queue in
            operations(for: queue).allSatisfy { repository, operation in
                if case .listen = operation { return queue.listening(in: repository) }
                return true
            }
        }
    }

    private func canRunIdleWorkflow(_ job: IdleWorkflow) -> Bool {
        guard let repo = try? idleRepository(job.repository) else { return false }
        let labels = job.runsOn ?? []
        if repo.allowsNativeRunner && labels.isEmpty { return false }
        if !repo.allowsNativeRunner || labels.contains(where: { $0.lowercased() == PublicRunnerStatus.label }) {
            return dispatch.canOfferIdleWork(in: repo.id, labels: labels)
        }
        return native[RunnerWorkload(labels: labels)]?.canOfferIdleWork(in: repo.id, labels: labels) == true
    }

    func checkIdleJobs(now: () -> Date = { .now }) async {
        guard let host = management?.settings, management?.coordinator == nil, !checkingIdleJobs, !isShuttingDown,
              let state = configuration.idleJobs, state.schedule.enabled || state.active != nil else { return }
        checkingIdleJobs = true
        defer { checkingIdleJobs = false }
        let activity = host.audit.idleActivity
        let runID = state.active?.runID ?? activity.backgroundRun
        activity.backgroundRun = runID
        let busy = await host.poolHasWork(excluding: runID)
        if busy { activity.busy(at: now()) }
        guard configuration.idleJobs == state, !Task.isCancelled, !isShuttingDown else { return }
        do {
            if let active = state.active {
                guard let run = active.runID else {
                    idleStatus = "Delivery unconfirmed. Check GitHub Actions before clearing this dispatch."
                    return
                }
                guard let account else { throw GitHubError.notSignedIn }
                let quota = quota(for: account.id)
                let repo = try idleRepository(active.workflow.repository)
                let response = try await authorize(repo.id, scope: RepositoryScope(repo), accepting: false) { token in
                    try await client.workflowState(run, repository: repo.id, accessToken: token, quota: quota)
                }
                guard response.status == "completed" else {
                    idleStatus = "Run \(run) is \(response.status)."
                    return
                }
                try updateConfiguration {
                    let current = $0.idleJobs?.active
                    $0.idleJobs?.last = current
                    $0.idleJobs?.result = response.conclusion
                    $0.idleJobs?.active = nil
                }
                if response.conclusion != "success" { activity.busy(at: now()) }
                idleStatus = "Run \(run) completed (\(response.conclusion ?? "unknown"))."
                return
            }
            let schedule = state.schedule
            guard state.accountID == account?.id else { throw GitHubError.authenticationChanged }
            guard schedule.contains(now()) else {
                idleStatus = "Outside the scheduled hours (Japan time)."
                return
            }
            guard host.hostState == .running, !host.isPaused, !isBusy, try !host.isUpdatingHost() else {
                idleStatus = "Waiting for the coordinator to accept jobs."
                return
            }
            for queue in jobQueues { try await queue.refreshIdleDemand() }
            if busy || host.hasPoolDemand {
                idleStatus = "Waiting for all runners and queues to clear."
                return
            }
            activity.backgroundRun = nil
            let ready = activity.lastWork.addingTimeInterval(Double(schedule.quietMinutes) * 60)
            guard now() >= ready else {
                idleStatus = "Waiting for \(schedule.quietMinutes) quiet minutes across all runners."
                return
            }
            guard let index = schedule.next(after: state.last?.index, available: canRunIdleWorkflow) else {
                idleStatus = "Waiting for an eligible runner and an active repository."
                return
            }
            guard let account else { throw GitHubError.notSignedIn }
            let quota = quota(for: account.id)
            try await quota.check()
            let job = schedule.workflows[index]
            let repo = try idleRepository(job.repository)
            var attempt = IdleJobState.Dispatch(index: index, workflow: job)
            configurationOperations += 1
            defer { configurationOperations -= 1 }
            try await authorize(repo.id, scope: RepositoryScope(repo), accepting: false) { token in
                try Task.checkCancellation()
                // Sign-in renewal and remote slot reads can both suspend while new work arrives.
                if await host.poolHasWork(excluding: nil) {
                    activity.busy(at: now())
                    return
                }
                try await quota.check()
                try Task.checkCancellation()
                guard configuration.idleJobs == state, state.accountID == self.account?.id, management?.coordinator == nil,
                      host.hostState == .running, !host.isPaused, !isShuttingDown, try !host.isUpdatingHost(),
                      schedule.contains(now()), !host.hasPoolDemand, canRunIdleWorkflow(job),
                      activity.lastWork.addingTimeInterval(Double(schedule.quietMinutes) * 60) <= now() else { return }
                // Commit intent first. A lost POST response must never turn into a second dispatch.
                try updateConfiguration { $0.idleJobs?.active = attempt }
                idleStatus = "Submitting \(job.file)…"
                do {
                    attempt.runID = try await client.dispatchWorkflow(repository: repo.id, file: job.file, ref: job.ref,
                                                                     inputs: job.inputs, accessToken: token, quota: quota)
                } catch let pause as GitHubClient.QueueQuota.Pause {
                    try updateConfiguration { $0.idleJobs?.active = nil }
                    throw pause
                } catch GitHubError.response(let status, let message) where [400, 401, 403, 404, 422, 429].contains(status) {
                    // The authentication layer can renew a rejected token once.
                    try updateConfiguration {
                        $0.idleJobs?.active = nil
                        if status != 401 {
                            if $0.idleJobs?.schedule.workflows == state.schedule.workflows {
                                $0.idleJobs?.last = attempt
                            }
                            $0.idleJobs?.result = "HTTP \(status): \(message)"
                        }
                    }
                    throw GitHubError.response(status: status, message: message)
                }
                activity.backgroundRun = attempt.runID
                try updateConfiguration { $0.idleJobs?.active?.runID = attempt.runID }
                host.recordChange("github.idleDispatch", operation: attempt.id, repository: repo.id)
                idleStatus = "Submitted \(job.file)."
            }
        } catch let pause as GitHubClient.QueueQuota.Pause {
            idleStatus = "GitHub API paused until \(pause.until.formatted())."
        } catch {
            activity.busy(at: now())
            idleStatus = error.localizedDescription
        }
    }
}
