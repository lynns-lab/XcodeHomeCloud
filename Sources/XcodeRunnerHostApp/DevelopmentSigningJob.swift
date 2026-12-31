import DistributionKit
import Foundation
import XcodeRunnerHostProtocol

enum DevelopmentSigningJob: Codable, Sendable {
    case actions(repository: Int, runner: Int)
    case paired(UUID)

    struct Checkout {
        let client: UUID
        let mac: UUID?
        let repository: GitHubRepository
    }

    @MainActor func load(on host: HostSettingsModel, coordinator: HostPairing?) async throws -> DevelopmentSigning? {
        if let coordinator {
            switch try await coordinator.sendToCoordinator(.developmentSigning(self)) {
            case .developmentSigning(let signing): return signing
            case .refused(let message): throw HostSettingsError(message)
            default: throw HostLinkError.unexpectedReply
            }
        }
        return try await host.developmentSigning(for: self, on: nil)
    }
}

extension HostSettingsModel {
    func registerDevelopmentTests(_ operation: RemoteOperation, from client: UUID, on mac: UUID?) -> UUID? {
        guard management.coordinator == nil, management.client(client) != nil,
              let name = operation.githubRepository,
              let repository = try? github.report.privateEnvironmentRepository(named: name),
              github.selectedPrivateRepository(repository.id) == repository else { return nil }
        switch operation.command {
        case .xcode(let build):
            guard build.buildsMacAppTests else { return nil }
        case .workflow(let workflow):
            guard workflow.repository.caseInsensitiveCompare(name) == .orderedSame else { return nil }
        }
        let id = UUID()
        developmentTests[id] = .init(client: client, mac: mac, repository: repository)
        return id
    }

    /// A job can ask to sign only over its runner's management pairing. Resolve
    /// repository identity here rather than trusting a checkout or workflow input.
    func developmentSigning(for job: DevelopmentSigningJob, on mac: UUID?) async throws -> DevelopmentSigning? {
        func repository() throws -> GitHubRepository {
            guard management.coordinator == nil, hostState != .stopping else { throw HostLinkError.rejected }
            switch job {
            case .actions(let id, let runner):
                guard github.native[.macOS]?.assignment(repository: id, runner: runner, mac: mac ?? management.hostID) != nil,
                      let repository = github.selectedPrivateRepository(id) else { throw HostLinkError.rejected }
                return repository
            case .paired(let id):
                guard let entry = developmentTests[id], entry.mac == mac,
                      management.client(entry.client) != nil, github.selectedPrivateRepository(entry.repository.id) == entry.repository
                else { throw HostLinkError.rejected }
                return entry.repository
            }
        }
        let repo = try repository()
        guard let signing = try await releaseKeys.developmentSigning(for: repo) else { return nil }
        let requester: UUID? = if case .paired(let id) = job { developmentTests[id]?.client } else { nil }
        var event = auditEvent("signing.development", category: "signing", requester: requester,
                               source: requester == nil ? "github" : "client", mac: mac, outcome: "refused")
        event.repository = String(repo.id)
        event.restricted = true
        defer { submitAudit(event) }
        try await github.verifyPrivateRepository(repo)
        guard try await releaseKeys.developmentSigning(for: repo) == signing,
              try repository() == repo else { throw HostLinkError.rejected }
        event.outcome = "authorized"
        return signing
    }
}
