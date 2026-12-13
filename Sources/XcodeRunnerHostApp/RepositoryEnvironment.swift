import Foundation
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

enum RepositoryKeyKind: String, CaseIterable, Codable, Sendable {
    case secret, variable

    var title: String { self == .secret ? "Secrets" : "Variables" }
    var singular: String { self == .secret ? "Secret" : "Variable" }
}

struct RepositoryEntry: Identifiable, Codable, Sendable {
    let name: String
    let value: String?
    var id: String { name }
}

struct RepositoryEnvironmentRequest: Codable, Sendable {
    enum Action: Codable, Sendable {
        case list
        case set(String, String, replacing: Bool)
        case remove(String)
    }

    let repository: GitHubRepository
    let kind: RepositoryKeyKind
    let action: Action

    static func normalized(_ name: String) throws -> String {
        guard name.wholeMatch(of: /[A-Za-z_][A-Za-z0-9_]*/) != nil else {
            throw HostSettingsError("Use letters, numbers and underscores. Start with a letter or underscore.")
        }
        let key = name.uppercased()
        guard !key.hasPrefix("GITHUB_") else { throw HostSettingsError("GitHub reserves the GITHUB_ prefix.") }
        return key
    }
}

/// The only copy at rest is on the managing Mac. The dashboard receives names and nonsecret values.
@MainActor
struct RepositoryEnvironment {
    let store: any SecretStore

    func read() throws -> RepositoryValues {
        guard let data = try store.read() else { return RepositoryValues() }
        return try JSONDecoder().decode(RepositoryValues.self, from: data)
    }

    func answer(_ request: RepositoryEnvironmentRequest) throws -> [RepositoryEntry] {
        var values = try read()
        let isSecret = request.kind == .secret
        let field = isSecret ? \RepositoryValues.secrets : \RepositoryValues.variables
        switch request.action {
        case .list: break
        case .set(let name, let value, let replacing):
            let key = try RepositoryEnvironmentRequest.normalized(name)
            guard !["PATH", "HOME", "TMPDIR", "LANG", "DEVELOPER_DIR", "BASH_ENV", "ENV", "SHELL", "GIT_EXEC_PATH",
                    "SWBBUILDSERVICE_PATH", "XCODE_XCCONFIG_FILE"].contains(key),
                  !["DYLD_", "XCODE_RUNNER_", "TEST_RUNNER_"].contains(where: key.hasPrefix) else {
                throw HostSettingsError("The runner manages this name. Choose a different name.")
            }
            guard !value.isEmpty, !value.utf8.contains(0) else {
                throw HostSettingsError("Enter a nonempty text value without NUL characters.")
            }
            guard (values[keyPath: field][key] != nil) == replacing else {
                throw HostSettingsError("This entry changed. Refresh the list before saving.")
            }
            guard (isSecret ? values.variables : values.secrets)[key] == nil else {
                throw HostSettingsError("Builds use one environment. Choose a name that is unique across secrets and variables.")
            }
            values[keyPath: field][key] = value
            try store.write(JSONEncoder().encode(values))
        case .remove(let name):
            values[keyPath: field].removeValue(forKey: name)
            if values.variables.isEmpty && values.secrets.isEmpty { try store.remove() }
            else { try store.write(JSONEncoder().encode(values)) }
        }
        return values[keyPath: field].keys.sorted().map {
            RepositoryEntry(name: $0, value: isSecret ? nil : values.variables[$0])
        }
    }
}

extension HostSettingsModel {
    func repositoryEntries(_ request: RepositoryEnvironmentRequest) throws -> [RepositoryEntry] {
        guard management.manager == nil, github.selectedPrivateRepository(request.repository.id) == request.repository else {
            throw HostSettingsError("Select this private repository on the managing Mac first.")
        }
        return try RepositoryEnvironment(store: repositoryStore(request.repository.id)).answer(request)
    }

    private func environmentRepository(for operation: RemoteOperation) throws -> GitHubRepository {
        guard let selection = operation.repositoryEnvironment, selection.name.lowercased() == operation.githubRepository?.lowercased(),
              let repository = github.report.environmentRepositories(in: .privateRunners).first(where: { $0.fullName.lowercased() == selection.name.lowercased() }) else {
            throw HostSettingsError("Choose the private repository that matches this checkout’s GitHub remote.")
        }
        guard selection.id == nil || selection.id == repository.id, github.selectedPrivateRepository(repository.id) == repository,
              operation.workflow.map({ $0.repository.lowercased() == selection.name.lowercased() }) ?? true else {
            throw HostSettingsError("The repository selection changed. Review this private repository before starting a new run.")
        }
        return repository
    }

    func preparingEnvironment(_ operation: RemoteOperation) throws -> RemoteOperation {
        let selected = try operation.repositoryEnvironment.map { _ in try environmentRepository(for: operation) }
        var prepared = operation
        prepared.repositoryEnvironment = selected.map(RepositoryEnvironmentSelection.init)
        guard var workflow = operation.workflow else { return prepared }
        workflow.planningVariables = [:]
        if let repository = selected {
            do { workflow.planningVariables = try RepositoryEnvironment(store: repositoryStore(repository.id)).read().variables }
            catch { throw HostSettingsError(error.localizedDescription) }
        }
        prepared.command = .workflow(workflow)
        return prepared
    }

    func repositoryValues(for operation: RemoteOperation) async throws -> RepositoryValues {
        let repository = try environmentRepository(for: operation)
        guard operation.repositoryEnvironment?.id == repository.id else {
            throw HostSettingsError("The repository changed during dispatch.")
        }
        try await github.verifyPrivateRepository(repository)
        let values = try RepositoryEnvironment(store: repositoryStore(repository.id)).read()
        if let workflow = operation.workflow, workflow.planningVariables != values.variables {
            throw HostSettingsError("Repository variables changed during workflow planning. Start the run again.")
        }
        return values
    }
}

/// GitHub mutations use the dashboard user's gh login. No token or value is sent to the runner host.
struct GitHubActionsEnvironment: Sendable {
    let repository: GitHubRepository
    var environment: String?
    var executable: String? = nil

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

    func environments() async throws -> [String] {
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

    func list(_ kind: RepositoryKeyKind) async throws -> [RepositoryEntry] {
        try await verifyRepository()
        let fields = kind == .secret ? "name" : "name,value"
        let data = try await run([kind.rawValue, "list", "--json", fields] + options)
        return try JSONDecoder().decode([RepositoryEntry].self, from: data).sorted { $0.name < $1.name }
    }

    func change(_ kind: RepositoryKeyKind, _ action: RepositoryEnvironmentRequest.Action) async throws {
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
