import Foundation
import Subprocess
import XcodeRunnerHostProtocol

/// GitHub mutations use the paired Mac user's gh login. No token or value is sent to the coordinator.
package struct GitHubActionsEnvironment: Sendable {
    let repository: GitHubRepository
    package var environment: String?
    private let executable: String?

    package init(repository: GitHubRepository, environment: String? = nil, executable: String? = nil) {
        self.repository = repository
        self.environment = environment
        self.executable = executable
    }

    private func run(_ arguments: [String], value: String = "") async throws -> Data {
        guard let tool = executable ?? ["/opt/homebrew/bin/gh", "/usr/local/bin/gh"].first(where: FileManager.default.isExecutableFile) else {
            throw HostSettingsError("Install GitHub CLI on this Mac and run gh auth login for github.com.")
        }
        let result = try await Subprocess.run(
            .path(.init(tool)), arguments: .init(arguments),
            environment: .inherit.updating(["GH_HOST": "github.com", "GH_PROMPT_DISABLED": "1", "GH_DEBUG": nil]),
            workingDirectory: "/", input: .array(Array(value.utf8)), output: .bytes(limit: 16 * 1024 * 1024), error: .discarded
        )
        guard result.terminationStatus.isSuccess else {
            throw HostSettingsError("GitHub CLI could not complete the request for \(repository.fullName). Check gh auth status and Actions permissions on this Mac.")
        }
        return Data(result.standardOutput)
    }

    package func environments() async throws -> [String] {
        struct Page: Decodable {
            struct Item: Decodable { let name: String }
            let environments: [Item]
        }
        let data = try await run(["api", "--paginate", "--slurp", "repositories/\(repository.id)/environments?per_page=100"])
        return try JSONDecoder().decode([Page].self, from: data).flatMap { $0.environments.map(\.name) }.sorted()
    }

    private var options: [String] {
        ["--repo", "github.com/" + repository.fullName] + (environment.map { ["--env", $0] } ?? [])
    }

    private func verifyRepository() async throws {
        // gh takes OWNER/REPO. Refuse a reused name or a change in visibility before reading or writing.
        let data = try await run(["api", "repos/" + repository.fullName])
        guard try JSONDecoder().decode(GitHubRepository.self, from: data) == repository else {
            throw HostSettingsError("The repository changed. Refresh the selection before editing GitHub Actions.")
        }
    }

    package func list(_ kind: RepositoryKeyKind) async throws -> [RepositoryEntry] {
        try await verifyRepository()
        let fields = kind == .secret ? "name" : "name,value"
        let data = try await run([kind.rawValue, "list", "--json", fields] + options)
        return try JSONDecoder().decode([RepositoryEntry].self, from: data).sorted { $0.name < $1.name }
    }

    package func change(_ kind: RepositoryKeyKind, _ action: RepositoryEnvironmentRequest.Action) async throws {
        switch action {
        case .list: return
        case .set(let name, let value, let replacing):
            let key = try RepositoryEnvironmentRequest.normalized(name)
            guard !value.isEmpty, !value.utf8.contains(0) else { throw HostSettingsError("Enter a nonempty text value.") }
            guard value.utf8.contains(where: { $0 != 10 && $0 != 13 }) else {
                throw HostSettingsError("GitHub CLI removes trailing line breaks. Enter a value.")
            }
            let entries = try await list(kind)
            guard entries.contains(where: { $0.name.uppercased() == key }) == replacing else {
                throw HostSettingsError("This entry changed. Refresh the list before saving.")
            }
            _ = try await run([kind.rawValue, "set", key] + options, value: value)
        case .remove(let name):
            try await verifyRepository()
            _ = try await run([kind.rawValue, "delete", try RepositoryEnvironmentRequest.normalized(name)] + options)
        }
    }
}
