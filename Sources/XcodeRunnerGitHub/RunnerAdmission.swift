import Foundation
import XcodeRunnerHostProtocol

package enum RepositoryScope: String, Codable, Sendable {
    case privateRunners, publicRunners, other

    package init(_ repository: GitHubRepository) {
        if repository.allowsNativeRunner { self = .privateRunners }
        else if repository.isPrivate == false && repository.visibility == "public" { self = .publicRunners }
        else { self = .other }
    }
}

package struct ProvisioningError: LocalizedError {
    package let message: String
    package init(_ message: String) { self.message = message }
    package var errorDescription: String? { message }
}

package enum RunnerAdmission {
    package static func authorize(_ repository: GitHubRepository, publicVM: Bool, fetch: (String) async throws -> Data) async throws {
        if publicVM {
            guard repository.isPrivate == false, repository.visibility == "public" else {
                throw ProvisioningError("A public VM requires a verified public repository.")
            }
            struct Policy: Decodable { let approval_policy: String }
            let policy: Policy = try JSONDecoder().decode(Policy.self, from: await fetch("fork-pr-contributor-approval"))
            guard policy.approval_policy == "all_external_contributors" else {
                throw ProvisioningError("Require approval for all external contributors on GitHub before serving public jobs.")
            }
        } else {
            try await requireNativeRunner(for: repository, fetch: fetch)
        }
    }

    package static func requireNativeRunner(for repository: GitHubRepository, fetch: (String) async throws -> Data) async throws {
        guard repository.allowsNativeRunner else {
            throw ProvisioningError("Native runners require a verified private repository. Use an isolated VM for public repositories.")
        }
        struct Policy: Decodable {
            let run_workflows_from_fork_pull_requests: Bool
            let require_approval_for_fork_pr_workflows: Bool?
        }
        let policy: Policy = try JSONDecoder().decode(Policy.self, from: await fetch("fork-pr-workflows-private-repos"))
        guard !policy.run_workflows_from_fork_pull_requests || policy.require_approval_for_fork_pr_workflows == true else {
            throw ProvisioningError("In GitHub Settings > Actions > General, disable workflows from fork pull requests or require approval for them.")
        }
    }
}
