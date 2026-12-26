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
    case getRepositories(root: URL?)
    case selectRepositoriesWithPrivateRunners([Int])
    case updateRunnerLabels([String])
    case setPaused(Bool)
    case setWorkloadPaused(Bool, workload: RunnerWorkload, root: URL)
    case getUpdateStatus
    case getUpdateHealth
    case confirmUpdateHandoff(UUID)
    case pauseForUpdate(UUID)
    case finishUpdate(UUID)
}

package enum HostSettingsBridgeResponse: Codable, Sendable {
    case repositories(HostGitHubRepositorySettings, synchronizationError: String? = nil, supportsWorkloadPauses: Bool? = nil)
    case rejectedSelection(HostGitHubRepositorySettings, reason: String)
    case saved
    case cleanupFailed(String)
    case vmCapacity(Int)
    case updateStatus(HostUpdateStatus)
    case updateHealth(HostUpdateHealth)
    case updatePause(HostUpdatePause)
}

/// The local updater compares this with the candidate app before stopping the service.
package struct HostUpdateIdentity: Codable, Sendable, Equatable {
    package let protocolVersion: Int
    package let executableIdentity: String
    package let workflowEngine: String
    package let sourceCommit: String?
    package let builtAt: String?
    package let hasUncommittedChanges: Bool?

    package init(protocolVersion: Int, executableIdentity: String, workflowEngine: String, sourceCommit: String?, builtAt: String?, hasUncommittedChanges: Bool?) {
        self.protocolVersion = protocolVersion
        self.executableIdentity = executableIdentity
        self.workflowEngine = workflowEngine
        self.sourceCommit = sourceCommit
        self.builtAt = builtAt
        self.hasUncommittedChanges = hasUncommittedChanges
    }
}

/// Startup verification is independent of whether jobs or recovery receipts still need draining.
package struct HostUpdateHealth: Codable, Sendable {
    package let identity: HostUpdateIdentity
    package let serviceInstance: UUID
    package let hostState: String
    package let updatePauseID: UUID?

    package init(identity: HostUpdateIdentity, serviceInstance: UUID, hostState: String, updatePauseID: UUID?) {
        self.identity = identity
        self.serviceInstance = serviceInstance
        self.hostState = hostState
        self.updatePauseID = updatePauseID
    }
}

package enum HostUpdatePause: String, Codable, Sendable {
    case waiting
    case acquired
}

package enum HostUpdateReadiness: String, Codable, Sendable {
    case waitingForExecution
    case draining
    case ready
}

/// A fresh local sample. Queued submissions do not prevent an update.
package struct HostUpdateStatus: Codable, Sendable {
    package let identity: HostUpdateIdentity
    package let paused: Bool
    package let pending: [String: Int]
    package let hostState: String
    package let updatePauseID: UUID?
    package let readiness: HostUpdateReadiness
    package var ready: Bool { readiness == .ready }

    package init(identity: HostUpdateIdentity, paused: Bool, pending: [String: Int], hostState: String, updatePauseID: UUID?, readiness: HostUpdateReadiness) {
        self.identity = identity
        self.paused = paused
        self.pending = pending
        self.hostState = hostState
        self.updatePauseID = updatePauseID
        self.readiness = readiness
    }

    private enum CodingKeys: String, CodingKey { case identity, paused, pending, ready, hostState, updatePauseID, readiness }
    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        identity = try container.decode(HostUpdateIdentity.self, forKey: .identity)
        paused = try container.decode(Bool.self, forKey: .paused)
        pending = try container.decode([String: Int].self, forKey: .pending)
        hostState = try container.decode(String.self, forKey: .hostState)
        updatePauseID = try container.decodeIfPresent(UUID.self, forKey: .updatePauseID)
        readiness = try container.decode(HostUpdateReadiness.self, forKey: .readiness)
    }
    package func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(identity, forKey: .identity)
        try container.encode(paused, forKey: .paused)
        try container.encode(pending, forKey: .pending)
        try container.encode(hostState, forKey: .hostState)
        try container.encodeIfPresent(updatePauseID, forKey: .updatePauseID)
        try container.encode(readiness, forKey: .readiness)
        try container.encode(ready, forKey: .ready)
    }
}
