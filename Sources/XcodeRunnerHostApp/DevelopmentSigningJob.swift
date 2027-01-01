import DistributionKit
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerKit

enum DevelopmentSigningJob: Codable, Sendable {
    case actions(repository: Int, runner: Int, dispatch: UUID, workerObserved: Bool)
    case paired(UUID)

    struct Offer: Codable, Equatable, Sendable {
        let id: UUID
        let identity: DevelopmentSigningIdentity
    }

    struct Checkout {
        let client: UUID
        let mac: UUID?
        let submission: UUID?
        let repository: GitHubRepository
        let grant: DevelopmentSigningGrant
    }

    @MainActor func load(on host: HostSettingsModel, coordinator: HostPairing?) async throws -> DevelopmentSigning {
        if let coordinator {
            let request = HostLinkRequest.developmentSigning(self)
            switch try await coordinator.sendToCoordinator(request, timeout: request.replyTimeout) {
            case .developmentSigning(let signing): return signing
            case .refused(let message): throw HostSettingsError(message)
            default: throw HostLinkError.unexpectedReply
            }
        }
        return try await host.developmentSigning(for: self, on: nil)
    }
}

extension HostSettingsModel {
    func developmentGrant(for repository: Int, named name: String) async -> DevelopmentSigningGrant? {
        do { return try await releaseKeys.developmentGrant(for: repository, named: name) }
        catch {
            // An unreadable registry is not authorization. Unrelated jobs can still run.
            var event = auditEvent("signing.development", category: "signing", outcome: "failed")
            event.repository = String(repository)
            event.reason = "keychainUnavailable"
            event.restricted = true
            submitAudit(event)
            FileHandle.standardError.write(Data("Could not read development signing permissions: \(error.localizedDescription)\n".utf8))
            return nil
        }
    }

    func registerDevelopmentTests(_ operation: RemoteOperation, from client: UUID, on mac: UUID?) async -> DevelopmentSigningJob.Offer? {
        guard management.coordinator == nil, management.client(client) != nil,
              let name = operation.githubRepository,
              let repository = github.testRepository(named: name) else { return nil }
        switch operation.command {
        case .xcode(let build):
            guard build.buildsMacAppTests else { return nil }
        case .workflow(let workflow):
            guard workflow.repository.caseInsensitiveCompare(name) == .orderedSame else { return nil }
        }
        guard let grant = await developmentGrant(for: repository.id, named: name) else { return nil }
        let id = UUID()
        developmentTests[id] = .init(client: client, mac: mac, submission: operation.submission?.id, repository: repository, grant: grant)
        return .init(id: id, identity: grant.identity)
    }

    /// A job can ask to sign only over its runner's management pairing. Resolve
    /// repository identity here rather than trusting a checkout or workflow input.
    func developmentSigning(for job: DevelopmentSigningJob, on mac: UUID?) async throws -> DevelopmentSigning {
        func assignment() throws -> (repository: Int, dispatch: UUID?, grant: DevelopmentSigningGrant) {
            guard management.coordinator == nil, hostState != .stopping else { throw HostLinkError.rejected }
            switch job {
            case .actions(let id, let runner, let dispatch, let observed):
                guard let run = github.native[.macOS]?.assignment(repository: id, runner: runner, mac: mac ?? management.hostID,
                                                                  observedWorker: observed ? dispatch : nil),
                      run.id == dispatch, let grant = run.developmentGrant else { throw HostLinkError.rejected }
                return (id, run.id, grant)
            case .paired(let id):
                guard let entry = developmentTests[id], entry.mac == mac,
                      management.client(entry.client) != nil else { throw HostLinkError.rejected }
                return (entry.repository.id, nil, entry.grant)
            }
        }
        let requester: UUID? = if case .paired(let id) = job { developmentTests[id]?.client } else { nil }
        var event = auditEvent("signing.development", category: "signing", requester: requester,
                               source: requester == nil ? "runner" : "client", mac: mac, outcome: "refused")
        event.restricted = true
        event.reason = "assignmentMissing"
        switch job {
        case .paired(let id):
            event.details["submissionID"] = developmentTests[id]?.submission?.uuidString
            event.details["requestID"] = id.uuidString
        case .actions(_, let runner, let dispatch, _):
            event.details["dispatchID"] = dispatch.uuidString
            event.details["runnerID"] = String(runner)
        }
        defer { submitAudit(event) }
        let current = try assignment()
        event.repository = String(current.repository)
        event.reason = nil
        func revoked() -> HostSettingsError {
            event.reason = "permissionRevoked"
            return HostSettingsError("The development signing permission is no longer available. Check Release Keys on the coordinator.")
        }
        guard let repo = try await releaseKeys.developmentRepository(current.repository, grant: current.grant) else { throw revoked() }
        if case .paired(let id) = job,
           developmentTests[id]?.repository.fullName.caseInsensitiveCompare(repo.fullName) != .orderedSame {
            throw HostLinkError.rejected
        }
        if github.isRestoringRepositories {
            github.retryRepositoryRestoreIfNeeded()
            await github.restore()
        }
        let device: Data?
        if current.grant.enrollment != nil {
            event.reason = "runnerDevice"
            if let mac { device = try await managedMacs.provisioningDevice(on: mac) }
            else { device = try await DevelopmentSigning.provisioningDevice() }
        } else { device = nil }
        event.reason = "repositoryVerification"
        try await github.verifyPrivateRepository(repo)
        event.reason = "developmentSigning"
        let signing = try await releaseKeys.developmentSigning(for: repo, grant: current.grant, device: device) { [github] in
            event.reason = "repositoryVerification"
            try await github.verifyPrivateRepository(repo)
            event.reason = "developmentSigning"
        }
        guard let signing else { throw revoked() }
        event.reason = "assignmentChanged"
        guard github.selectedPrivateRepository(repo.id) == repo, try assignment() == current else { throw HostLinkError.rejected }
        event.reason = nil
        event.outcome = "authorized"
        return signing
    }
}
