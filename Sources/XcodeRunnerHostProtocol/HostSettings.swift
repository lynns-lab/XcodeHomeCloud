import Foundation
import XcodeRunnerKit

package struct HostSettingsError: Error, LocalizedError, Sendable {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

package struct GitHubRepository: Codable, Equatable, Identifiable, Sendable {
    package let id: Int
    package let fullName: String
    // Saved selections and reports from earlier services omit GitHub's visibility flag.
    package var isPrivate: Bool?
    // GitHub also sets its private flag on internal repositories.
    package var visibility: String?
    package var allowsNativeRunner: Bool { isPrivate == true && visibility == "private" }
    package var requiresNativeRemoval: Bool { isPrivate == false || visibility == "public" || visibility == "internal" }

    package init(id: Int, fullName: String, isPrivate: Bool? = nil, visibility: String? = nil) {
        self.id = id
        self.fullName = fullName
        self.isPrivate = isPrivate
        self.visibility = visibility
    }

    enum CodingKeys: String, CodingKey {
        case id
        case fullName = "full_name"
        case isPrivate = "private"
        case visibility
    }
}

package struct HostGitHubRepositorySettings: Codable, Sendable, Equatable {
    package let selectedRepositoryIDs: [Int]
    package let choices: [GitHubRepository]
    package init(selectedRepositoryIDs: [Int], choices: [GitHubRepository]) {
        self.selectedRepositoryIDs = selectedRepositoryIDs
        self.choices = choices
    }
}

package enum HostSettingsBridgeRequest: Codable, Sendable {
    indirect case mcp(HostSettingsBridgeRequest)
    case getVMCapacity(root: URL)
    case updateRunnerLimits(HostExecutionPool.ConfigurationUpdate, root: URL)
    case updateSharedRunnerLimits(HostExecutionPool.ConfigurationUpdate, root: URL)
    case getRepositories
    case selectRepositoriesWithPrivateRunners([Int])
    case updateRunnerLabels([String])
    case setPaused(Bool)
    case setWorkloadPaused(Bool, workload: RunnerWorkload)
}

package enum HostSettingsBridgeResponse: Codable, Sendable {
    case repositories(HostGitHubRepositorySettings, synchronizationError: String? = nil, supportsWorkloadPauses: Bool? = nil)
    case rejectedSelection(HostGitHubRepositorySettings, reason: String)
    case saved
    case cleanupFailed(String)
    case vmCapacity(Int)
}
