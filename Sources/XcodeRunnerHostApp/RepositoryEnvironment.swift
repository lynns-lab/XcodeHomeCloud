import DistributionKit
import Foundation
import SecretsManagerKit
import Synchronization
import XcodeRunnerHostSupport
import XcodeRunnerHostProtocol

extension HostSettingsModel {
    // Recovery has no HostLink request. It is available only in the coordinator's own window.
    private func requireLocalCoordinator() throws {
        try management.restorePairingsIfNeeded()
        guard management.coordinator == nil, hostState != .stopping else {
            throw HostSettingsError("Open iCloud Keychain on the coordinator.")
        }
    }

    func releaseRecoveryChoices() async throws -> (choices: [ReleaseRecovery], problems: [String], missing: Bool) {
        try requireLocalCoordinator()
        let choices = try await releaseKeys.recoveryChoices()
        try requireLocalCoordinator()
        return choices
    }

    func configureReleaseCloud(_ action: ReleaseCloudAction) async throws -> ReleaseKeyReport {
        guard try !isUpdatingHost() else { throw HostSettingsError("The coordinator is being updated. Retry when it returns.") }
        signingRequests += 1
        defer { signingRequests -= 1 }
        return try await AuditOperation.$current.withValue(.init()) {
            let steps = Mutex<[ReleaseKeychain.RecoveryStep]>([])
            var outcome = "refused"
            defer {
                for step in steps.withLock({ $0 }) {
                    switch step {
                    case .activated(let keys):
                        recordChange("keys.activated", details: ["count": String(keys.count)], restricted: true)
                        for key in keys { recordChange("keys.activatedKey", details: key.auditFields, restricted: true) }
                    case .rolledBackCloud(let restored):
                        recordChange("keys.cloudRollback", restored ? "succeeded" : "failed", restricted: true)
                    }
                }
                recordChange(action.auditName, outcome, restricted: true)
            }
            try requireLocalCoordinator()
            outcome = "failed"
            let result = try await releaseKeys.configureCloud(action, coordinator: management.name, progress: { step in
                steps.withLock { $0.append(step) }
            }) {
                try self.requireLocalCoordinator()
                switch action {
                case .restore, .startNew: return try self.management.resetAdminAccess()
                case .enable, .refresh: return nil
                }
            }
            outcome = "succeeded"
            return result
        }
    }

    func manageReleaseKeys(_ request: ReleaseKeyRequest, from client: UUID? = nil) async throws -> ReleaseKeyReport {
        guard try !isUpdatingHost() else { throw HostSettingsError("The coordinator is being updated. Retry when it returns.") }
        signingRequests += 1
        defer { signingRequests -= 1 }
        @MainActor func checkAccess() throws {
            try management.restorePairingsIfNeeded()
            guard management.coordinator == nil, client.map({ id in
                hostState != .stopping && management.client(id).map(management.isAdmin) == true
            }) ?? true else {
                throw HostSettingsError("Ask an Admin to change this Mac’s access in Environments → Macs and Access.")
            }
        }
        return try await AuditOperation.$current.withValue(.init(requester: client)) {
            let change = request.auditFields()
            let saved = Mutex<[String: String]>([:])
            let addedGrants = Mutex<[[String: String]]>([])
            let restoredGrants = Mutex<[[String: String]]>([])
            let installed = Mutex<String?>(nil)
            var outcome = "refused"
            defer {
                if let fingerprint = installed.withLock({ $0 }) {
                    recordChange("keys.certificateInstalled", details: ["fingerprint": fingerprint], restricted: true)
                }
                if let change {
                    var fields = change.fields
                    fields["keyID"] = change.key?.uuidString
                    fields.merge(saved.withLock { $0 }) { _, value in value }
                    let repository = fields["repositoryID"].flatMap(Int.init) ?? change.repository
                    for grant in addedGrants.withLock({ $0 }) {
                        recordChange("keys.grant", outcome, details: grant, repository: repository, restricted: true)
                    }
                    for grant in restoredGrants.withLock({ $0 }) {
                        recordChange("keys.permissionRestored", outcome, details: grant,
                                     repository: grant["repositoryID"].flatMap(Int.init), restricted: true)
                    }
                    recordChange(change.event, outcome, details: fields, repository: repository, restricted: true)
                }
            }
            try checkAccess()
            outcome = "failed"
            await distribution.migrateKeys()
            var operation = request
            var tested: String?
            var workflowBranch: String?
            var connected: SigningUser?
            var branchIssue: String?
            var environment: RepositoryEnvironment?
            switch request {
            case .connectedAccount:
                connected = try await github.connectedSigningUser()
            case .checkWorkflows(let repository, let files, let branch):
                workflowBranch = try await github.checkWorkflows(repository: repository, files: files, branch: branch)
            case .allowDistribution(let access):
                if case .testFlight(_, let branch, _, _) = access.destination {
                    connected = access.account
                    let current = try await github.workflowBranch(repository: access.repository)
                    guard branch.utf8.elementsEqual(current.utf8) else {
                        throw HostSettingsError("The default branch changed. Review TestFlight permissions again.")
                    }
                    workflowBranch = current
                }
            case .grant(_, _, let grant, _):
                if grant.operation.requiresDefaultBranch {
                    let branch = try await github.workflowBranch(repository: grant.repository)
                    guard branch.utf8.elementsEqual(grant.branch.utf8) else {
                        throw HostSettingsError("The default branch is \(branch). Reload this permission and try again.")
                    }
                } else if grant.operation == .privateRun {
                    environment = RepositoryEnvironment(store: repositoryStore(grant.repository.id))
                }
            case .workflowBranch(let repository, let includeAccount):
                do {
                    if includeAccount { connected = try await github.connectedSigningUser() }
                    workflowBranch = try await github.workflowBranch(repository: repository)
                }
                catch { branchIssue = error.localizedDescription }
            case .access, .addUser, .removeUser:
                throw HostSettingsError("Update XcodeHomeRunner to manage permissions.")
            case .test(let id, let revision, let grant):
                let report = try await releaseKeys.answer(.list) { try checkAccess(); return [] }
                guard let key = report.keys.first(where: { $0.id == id && $0.revision == revision }) else {
                    throw HostSettingsError("Refresh signing identities.")
                }
                if let grant {
                    guard let actor = github.account?.id, grant.operation == .test, grant.user?.id == actor,
                          key.permissions.contains(grant) else {
                        throw HostSettingsError("Allow Test Signing for the connected account.")
                    }
                    let job = try await keyJobs.begin(KeyAccess(key: key, test: grant), on: self,
                                                      client: client ?? management.hostID) {
                        let current = try await self.releaseKeys.answer(.list) { try checkAccess(); return [] }
                        guard self.github.account?.id == actor, current.keys.contains(key) else { throw HostLinkError.rejected }
                    }
                    defer { keyJobs.finish(job, on: self) }
                    tested = try await releaseKeys.testIdentity(key, grant: grant) {
                        try await self.keyJobs.check(job)
                        guard self.github.account?.id == actor else { throw HostLinkError.rejected }
                        try checkAccess()
                    }
                    job.success = true
                } else {
                    tested = try await releaseKeys.testIdentity(key, grant: nil) { try checkAccess() }
                }
                operation = .list
            default: break
            }
            var result = try await releaseKeys.answer(operation, resolve: { login in
                try await self.github.signingUser(login)
            }, environment: environment, installed: { fingerprint in installed.withLock { $0 = fingerprint } }, committed: { previous, current in
                if case .allowDistribution(let access) = request {
                    var fields: [String: String] = [:]
                    for key in current where access.references(key.id) || !previous.contains(key) {
                        let old = previous.first { $0.id == key.id }
                        let role = if case .notarization = key.kind { "api" } else { "identity" }
                        fields[role] = key.id.uuidString
                        fields[role + "Revision"] = key.revision.uuidString
                        if let pairing = key.signing, old?.signing == nil {
                            fields["teamID"] = pairing.teamID
                            fields["paired"] = "true"
                            restoredGrants.withLock { $0 = key.restoredPermissionDetails(previous: previous) }
                        }
                        addedGrants.withLock { $0 += key.addedPermissionDetails(since: old) }
                    }
                    saved.withLock { $0 = fields }
                    return
                }
                let id = change?.key ?? current.first(where: { key in !previous.contains { $0.id == key.id } })?.id
                guard let id else { return }
                let old = previous.first { $0.id == id }
                let new = current.first { $0.id == id }
                var fields = new?.auditFields ?? ["keyID": id.uuidString]
                if let old {
                    for (key, value) in old.auditFields where fields[key] != value { fields["before." + key] = value }
                }
                if let grantID = change?.fields["grant"].flatMap(UUID.init(uuidString:)),
                   let grant = (new?.permissions.first { $0.id == grantID } ?? old?.permissions.first { $0.id == grantID }) {
                    fields.merge(grant.auditFields) { _, value in value }
                }
                saved.withLock { $0 = fields }
            }) {
                do { try checkAccess() }
                catch { outcome = "refused"; throw error }
                if case .allowDistribution(let access) = request,
                   case .testFlight(let target, _, _, _) = access.destination {
                    guard self.github.account?.id == access.account.id, self.distribution.ledger.environments.contains(target) else {
                        throw HostSettingsError("The connected account or TestFlight app changed. Refresh signing settings.")
                    }
                }
                let report = self.github.report
                guard report.configurationReadError == nil else { return [] }
                return report.environmentRepositories(in: .privateRunners) + report.environmentRepositories(in: .publicRunners)
            }
            result.workflowBranch = workflowBranch
            result.branchIssue = branchIssue
            result.connectedAccountID = github.account?.id
            if let connected {
                if connected.id == result.connectedAccountID {
                    result.account = connected
                } else if case .allowDistribution = request {
                    result.workflowBranch = nil
                    result.branchIssue = "Permissions were saved for @\(connected.login). The connected account changed. Refresh to review the current account."
                } else {
                    throw GitHubError.authenticationChanged
                }
            }
            result.testedIdentity = tested
            result.environments = distribution.ledger.environments
            result.macs = management.pairedMacsForAccess.compactMap { pairing in
                guard let data = pairing.key else { return nil }
                return AllowedMac(id: pairing.id, name: pairing.name, key: data)
            }
            result.warning = distribution.setupWarning
            outcome = "succeeded"
            return result
        }
    }

    func repositoryEntries(_ request: RepositoryEnvironmentRequest, from client: UUID? = nil) async throws -> [RepositoryEntry] {
        if request.isChange { try requireConfigurationAdmission(); configurationOperations += 1 }
        defer { if request.isChange { configurationOperations -= 1 } }
        var outcome = "refused"
        defer {
            if let fields = request.action.audit(kind: request.kind, store: "coordinator") {
                var event = auditEvent("secrets.change", category: "secrets", requester: client, outcome: outcome)
                event.repository = String(request.repository.id)
                event.details = fields
                event.restricted = true
                submitAudit(event)
            }
        }
        let environment = RepositoryEnvironment(store: repositoryStore(request.repository.id))
        let entries = try await releaseKeys.repositoryEntries(request) {
            outcome = "refused"
            guard self.management.coordinator == nil, self.github.selectedPrivateRepository(request.repository.id) == request.repository else {
                throw HostSettingsError("Select this private repository on the coordinator first.")
            }
            if let client {
                guard let pairing = self.management.client(client) else { throw HostLinkError.rejected }
                if request.isChange, !self.management.isAdmin(pairing) {
                    throw HostSettingsError("Admin access is required to change repository settings.")
                }
            }
            outcome = "failed"
            return environment
        }
        outcome = "succeeded"
        return entries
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
        let resolved = try await releaseKeys.addingSecrets(to: values, for: repository)
        guard try environmentRepository(for: operation) == repository else { throw HostLinkError.rejected }
        return resolved
    }
}
