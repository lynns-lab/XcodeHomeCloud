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

/// Apply only the switches changed in this pane, against the host's latest installation.
struct RepositoryEdits: Codable, Sendable {
    let scope: RepositoryScope
    let login: String
    let added: Set<Int>
    let removed: Set<Int>

    func applying(to report: GitHubReport) throws -> Set<Int> {
        if let error = report.configurationReadError { throw HostSettingsError(error) }
        guard report.accountLogin == login, report.managerName == nil else {
            throw HostSettingsError("The GitHub account changed. Review the repositories before saving.")
        }
        let eligible = Set(report.repositories(in: scope).map(\.id))
        guard added.union(removed).isSubset(of: eligible), added.isDisjoint(with: removed) else {
            throw HostSettingsError("The available repositories changed. Reload and review the selection.")
        }
        return report.savedRepositoryIDs.union(added).subtracting(removed)
    }
}

/// One repository's runners on a host and the Macs it manages, as Settings shows them.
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

/// A host's GitHub sign-in, repository selection, and runner counts, as its own window shows them and as it sends
/// them to a dashboard. It holds neither a token nor the device code that completes a sign-in.
struct GitHubReport: Codable, Equatable, Sendable {
    /// What the person enters on GitHub's page while the host waits for the sign-in.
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
    let queueAccessWarning: String?
    /// The page where the person chooses the GitHub App's repositories: the settings of the app's installation for
    /// the person's account, or the page that installs the app.
    let installationURL: URL
    /// The host app's installation picker.
    let addOrganizationURL: URL
    /// The Mac that manages the host and registers its runners in its place.
    let managerName: String?
    let managesMacs: Bool

    let ownerSettings: [String: URL]
    let changedVisibility: Set<Int>

    func repositories(in scope: RepositoryScope) -> [GitHubRepository] {
        selectableRepositories.filter { RepositoryScope($0) == scope }
    }

    func environmentRepositories(in scope: RepositoryScope) -> [GitHubRepository] {
        guard managerName == nil, accountLogin != nil else { return [] }
        return repositories(in: scope).filter { savedRepositoryIDs.contains($0.id) && !changedVisibility.contains($0.id) }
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

    var hasRegistrationError: Bool { errorMessage != nil || runnerStatuses.contains { $0.errorMessage != nil } }
}
