import DistributionKit
import Foundation
import SecretsManagerKit
import XcodeRunnerHostProtocol

extension HostSettingsModel {
    // Recovery has no HostLink request. It is available only in the manager's own window.
    private func requireLocalManager() throws {
        try management.restorePairingsIfNeeded()
        guard management.manager == nil, hostState != .stopping else {
            throw HostSettingsError("Open iCloud Keychain on the manager.")
        }
    }

    func releaseRecoveryChoices() async throws -> (choices: [ReleaseRecovery], problems: [String], missing: Bool) {
        try requireLocalManager()
        let choices = try await releaseKeys.recoveryChoices()
        try requireLocalManager()
        return choices
    }

    func configureReleaseCloud(_ action: ReleaseCloudAction) async throws -> ReleaseKeyReport {
        try requireLocalManager()
        return try await releaseKeys.configureCloud(action, manager: management.name) {
            try self.requireLocalManager()
            switch action {
            case .restore, .startNew: return try self.management.requireKeyReapproval()
            case .enable, .refresh: return nil
            }
        }
    }

    func manageReleaseKeys(_ request: ReleaseKeyRequest, from dashboard: UUID? = nil) async throws -> ReleaseKeyReport {
        func checkAccess() throws {
            try management.restorePairingsIfNeeded()
            guard management.manager == nil, dashboard.map({ id in
                hostState != .stopping && management.dashboard(id).map(management.mayManageKeys) == true
            }) ?? true else {
                throw HostSettingsError("Ask an administrator to allow this dashboard under Manager Keychain on the manager.")
            }
        }
        try checkAccess()
        return try await releaseKeys.answer(request, resolve: { login in
            try await self.github.signingUser(login)
        }) {
            try checkAccess()
            let report = self.github.report
            guard report.configurationReadError == nil else { return [] }
            return report.environmentRepositories(in: .privateRunners) + report.environmentRepositories(in: .publicRunners)
        }
    }

    func repositoryEntries(_ request: RepositoryEnvironmentRequest) throws -> [RepositoryEntry] {
        guard management.manager == nil, github.selectedPrivateRepository(request.repository.id) == request.repository else {
            throw HostSettingsError("Select this private repository on the manager first.")
        }
        return try RepositoryEnvironment(store: repositoryStore(request.repository.id)).entries(of: request.kind, applying: request.action)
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
        workflow.repositoryContext = operation.githubRepository?.caseInsensitiveCompare(workflow.repository) == .orderedSame
            ? github.workflowRepository(for: workflow.repository) : nil
        workflow.planningVariables = [:]
        if let repository = selected {
            do { workflow.planningVariables = try RepositoryEnvironment(store: repositoryStore(repository.id)).planningVariables() }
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
        let values = try RepositoryEnvironment(store: repositoryStore(repository.id)).executionValues()
        if let workflow = operation.workflow, workflow.planningVariables != values.variables {
            throw HostSettingsError("Repository variables changed during workflow planning. Start the run again.")
        }
        return values
    }
}
