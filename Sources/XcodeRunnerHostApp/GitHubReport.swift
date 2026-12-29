import Foundation
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

extension RepositoryScope {
    var title: String {
        switch self {
        case .privateRunners: "Private Repositories"
        case .publicRunners: "Public Repositories"
        case .other: "Other Repositories"
        }
    }
}

/// Apply only the switches changed in this pane, against the coordinator's latest installation.
struct RepositoryEdits: Codable, Sendable {
    let scope: RepositoryScope
    let login: String
    let added: Set<Int>
    let removed: Set<Int>

    func applying(to report: GitHubReport) throws -> Set<Int> {
        if let error = report.configurationReadError { throw HostSettingsError(error) }
        guard report.accountLogin == login, report.coordinatorName == nil else {
            throw HostSettingsError("The GitHub account changed. Review the repositories before saving.")
        }
        let eligible = Set(report.repositories(in: scope).map(\.id))
        guard added.union(removed).isSubset(of: eligible), added.isDisjoint(with: removed) else {
            throw HostSettingsError("The available repositories changed. Refresh the list and review the selection.")
        }
        return report.savedRepositoryIDs.union(added).subtracting(removed)
    }
}

/// One repository's runners on a coordinator and the Macs it manages.
struct RepositoryRunnerReport: Codable, Equatable, Identifiable, Sendable {
    let id: Int
    let fullName: String
    let desiredCount: Int
    let registeredCount: Int
    let onlineCount: Int
    let busyCount: Int
    let excessCount: Int
    let errorMessage: String?
    /// Whether the repository left the selection, so `registeredCount` counts the runners still to remove.
    let isUnlinked: Bool

    init(_ status: RepositoryRunnerStatus) {
        id = status.id
        fullName = status.repository.fullName
        desiredCount = status.desiredCount
        registeredCount = status.registeredCount
        onlineCount = status.onlineCount
        busyCount = status.busyCount
        excessCount = status.excessCount
        errorMessage = status.errorMessage
        isUnlinked = status.isUnlinked
    }
}

/// A coordinator's GitHub sign-in, repository selection, and runner counts, as its own window shows them and as it sends
/// them to a paired Mac. It holds neither a token nor the device code that completes a sign-in.
struct GitHubReport: Codable, Equatable, Sendable {
    /// What the person enters on GitHub's page while the coordinator waits for the sign-in.
    struct SignInCode: Codable, Equatable, Sendable {
        let userCode: String
        let verificationURI: URL
    }

    let accountLogin: String?
    let hasRestored: Bool
    let isConnecting: Bool
    let signInCode: SignInCode?
    let isBusy: Bool
    let canReloadRepositories: Bool
    let canDisconnect: Bool
    let isLoadingRepositories: Bool
    let isSavingSelection: Bool
    let isSynchronizing: Bool
    /// The repositories that can be selected: the saved ones and the ones that GitHub lists.
    let selectableRepositories: [GitHubRepository]
    /// Whether GitHub listed a repository that the app is installed on.
    let hasListedRepositories: Bool
    let savedRepositoryIDs: Set<Int>
    let runnerStatuses: [RepositoryRunnerReport]
    let configurationReadError: String?
    let errorMessage: String?
    /// The page where the person chooses the GitHub App's repositories: the settings of the app's installation for
    /// the person's account, or the page that installs the app.
    let installationURL: URL
    /// The app's installation picker.
    let addOrganizationURL: URL
    /// The coordinator responsible for registering runners on this Mac.
    let coordinatorName: String?
    let managesMacs: Bool

    let ownerSettings: [String: URL]
    let changedVisibility: Set<Int>
    var cacheBranches: [Int: String]?
    // Only populated for an explicit administrator request.
    var idleJobs: IdleJobReport?

    func repositories(in scope: RepositoryScope) -> [GitHubRepository] {
        selectableRepositories.filter { RepositoryScope($0) == scope }
    }

    func displayedRepositories(in scope: RepositoryScope) -> [GitHubRepository] {
        let choices = repositories(in: scope)
        guard accountLogin == nil else { return choices }
        let registrations = Set(runnerStatuses.map(\.id))
        return choices.filter { registrations.contains($0.id) }
    }

    var unlistedRegistrations: [RepositoryRunnerReport] {
        guard !runnerStatuses.isEmpty else { return [] }
        let listed = Set(selectableRepositories.map(\.id))
        return runnerStatuses.filter { !listed.contains($0.id) }
    }

    var hasOtherRepositories: Bool {
        guard coordinatorName == nil, configurationReadError == nil else { return false }
        return !displayedRepositories(in: .other).isEmpty || !unlistedRegistrations.isEmpty
    }

    func selectionSummary(in scope: RepositoryScope) -> String {
        let selected = savedRepositoryIDs.intersection(displayedRepositories(in: scope).map(\.id))
        let pending = selected.intersection(changedVisibility).count
        let count = "\(selected.count) selected"
        return pending == 0 ? count : "\(count) · \(pending) awaiting approval"
    }

    func environmentRepositories(in scope: RepositoryScope) -> [GitHubRepository] {
        guard coordinatorName == nil, accountLogin != nil else { return [] }
        return repositories(in: scope).filter { savedRepositoryIDs.contains($0.id) && !changedVisibility.contains($0.id) }
    }

    func privateEnvironmentRepository(named name: String) throws -> GitHubRepository {
        let matches = environmentRepositories(in: .privateRunners).filter { $0.fullName.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count == 1, let repository = matches.first else {
            throw HostSettingsError("Select this private repository on the coordinator first.")
        }
        return repository
    }

    // Drop confirmed edits and never carry an unsaved choice across an account or visibility change.
    func updating(_ draft: Set<Int>, from previous: GitHubReport?) -> Set<Int> {
        guard let previous, accountLogin == previous.accountLogin,
              configurationReadError == nil, previous.configurationReadError == nil else { return savedRepositoryIDs }
        let changed = previous.savedRepositoryIDs.symmetricDifference(draft)
        guard !changed.isEmpty else { return savedRepositoryIDs }
        let before = Dictionary(previous.selectableRepositories.map { ($0.id, RepositoryScope($0)) }, uniquingKeysWith: { first, _ in first })
        let retained = Set(selectableRepositories.filter { changed.contains($0.id) && before[$0.id] == RepositoryScope($0) }.map(\.id))
        return savedRepositoryIDs.subtracting(retained).union(draft.intersection(retained))
    }

    // The report carries a single message for the whole GitHub account, including list and sign-in failures.
    static let pendingRegistration = "Repository selection was saved. Runner registration changes are pending until storage is ready."
    static let synchronizationFailure = "Could not synchronize runners: "

    static func isRegistrationError(_ message: some StringProtocol) -> Bool {
        message == pendingRegistration || message.hasPrefix(synchronizationFailure)
    }

    var registrationNeedsRetry: Bool {
        errorMessage?.split(separator: "\n").contains(where: Self.isRegistrationError) == true
    }

    var hasRegistrationError: Bool { registrationNeedsRetry || runnerStatuses.contains { $0.errorMessage != nil } }
}
