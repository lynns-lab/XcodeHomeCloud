import Foundation
import XcodeRunnerHostProtocol

package enum RepositoryKeyKind: String, CaseIterable, Codable, Sendable {
    case secret, variable
}

package struct RepositoryEntry: Identifiable, Codable, Sendable {
    package let name: String
    package let value: String?
    package var id: String { name }

    package init(name: String, value: String? = nil) {
        self.name = name
        self.value = value
    }
}

package struct RepositoryEnvironmentRequest: Codable, Sendable {
    package enum Action: Codable, Sendable {
        case list
        case set(String, String, replacing: Bool)
        case remove(String)
    }

    package let repository: GitHubRepository
    package let kind: RepositoryKeyKind
    package let action: Action
    package var isChange: Bool {
        if case .list = action { return false }
        return true
    }

    package init(repository: GitHubRepository, kind: RepositoryKeyKind, action: Action) {
        self.repository = repository
        self.kind = kind
        self.action = action
    }

    package static func normalized(_ name: String) throws -> String {
        guard name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else {
            throw HostSettingsError("Use letters, numbers and underscores. Start with a letter or underscore.")
        }
        let key = name.uppercased()
        guard !key.hasPrefix("GITHUB_") else { throw HostSettingsError("GitHub reserves the GITHUB_ prefix.") }
        return key
    }
}
