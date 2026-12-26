import Darwin
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// Connects commands on this Mac to the running service's settings.
@MainActor
final class HostSettingsServer: NSObject, NSXPCListenerDelegate {
    private let listener: NSXPCListener
    nonisolated private let handler: HostSettingsRequestHandler

    init(settings: HostSettingsModel, listener: NSXPCListener = NSXPCListener(machServiceName: HostSettingsBridge.serviceName)) {
        self.listener = listener
        self.handler = HostSettingsRequestHandler(settings: settings)
        super.init()
        listener.delegate = self
    }

    func start() { listener.activate() }
    func stop() { listener.invalidate() }

    nonisolated func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard connection.effectiveUserIdentifier == geteuid() else { return false }
        connection.exportedInterface = NSXPCInterface(with: HostSettingsBridgeProtocol.self)
        connection.exportedObject = handler
        connection.activate()
        return true
    }
}

@MainActor
final class HostSettingsRequestHandler: NSObject, HostSettingsBridgeProtocol {
    private let settings: HostSettingsModel
    private var github: GitHubHostSettings { settings.github }

    init(settings: HostSettingsModel) { self.settings = settings }

    nonisolated func link(_ request: Data, withReply reply: @escaping HostServiceReply) {
        respond(to: request, with: reply) { await self.answer($0) }
    }

    nonisolated func pairing(_ request: Data, withReply reply: @escaping HostServiceReply) {
        respond(to: request, with: reply) { (request: HostPairingRequest) in (try await self.settings.answer(pairing: request), nil) }
    }

    nonisolated func settings(_ request: Data, withReply reply: @escaping HostServiceReply) {
        respond(to: request, with: reply) { try await self.handle($0) }
    }

    nonisolated private func respond<Request: Decodable & Sendable, Response: Encodable>(
        to data: Data, with reply: @escaping HostServiceReply,
        answer: @escaping @MainActor (Request) async throws -> (Response, FollowUp?)
    ) {
        // The connection is available only during the synchronous XPC call.
        nonisolated(unsafe) let connection = NSXPCConnection.current()
        Task { @MainActor in
            let request: Request
            do { request = try JSONDecoder().decode(Request.self, from: data) }
            catch { return reply(nil, error.localizedDescription) }
            let source: String
            if case .mcp = request as? HostSettingsBridgeRequest { source = "mcp" }
            else if case .app = request as? HostPairingRequest { source = "app" }
            else { source = "cli" }
            await AuditOperation.$current.withValue(.init(source: source)) {
                var followUp: FollowUp?
                do {
                    let (response, afterReply) = try await answer(request)
                    followUp = afterReply
                    reply(try JSONEncoder().encode(response), nil)
                } catch {
                    reply(nil, error.localizedDescription)
                }
                guard let followUp else { return }
                // Restarting the service can close the connection with the reply still queued.
                if let connection {
                    await withCheckedContinuation { sent in connection.scheduleSendBarrierBlock { @Sendable in sent.resume() } }
                }
                await followUp()
            }
        }
    }

    /// Changes a setting for `xcode-runner host settings`, which reads the saved value afterwards.
    private func change(_ request: HostSettingsRequest) async throws -> (HostSettingsBridgeResponse, FollowUp?) {
        let answer = await answer(.settings(request))
        if case .refused(let reason) = answer.reply { throw HostSettingsError(reason) }
        if case .configureRunner = request, case .settings(let report) = answer.reply,
           let error = report.configurationCleanupError {
            return (.cleanupFailed(error), answer.followUp)
        }
        switch request {
        case .setPaused, .setWorkloadPaused:
            if case .settings(let report) = answer.reply, let warning = report.pausePublicationWarning {
                return (.cleanupFailed(warning), answer.followUp)
            }
        default: break
        }
        return (.saved, answer.followUp)
    }

    /// What this Mac does after an answer was sent.
    private typealias FollowUp = @MainActor () async -> Void

    /// Answers a command's request as this Mac answers a paired Mac's, with what follows the answer.
    private func answer(_ request: HostLinkRequest) async -> (reply: HostLinkReply, followUp: FollowUp?) {
        let settings = settings
        switch request {
        case .access(let request): return (settings.management.accessReply(request), nil)
        case .simulatorRuntimes(let request, let mac):
            return (await settings.answerRuntimes(request, mac: mac), nil)
        case .settings(let request):
            let reply = await settings.answer(request)
            let followUp: FollowUp = { await settings.finish(request, answeredWith: reply, registersRunners: true) }
            return (reply, followUp)
        case .github(let request):
            let reply = await github.answer(request)
            // The selection is saved, and its runners are registered and removed after the answer.
            guard request.updatesRunnerRegistrations, case .github = reply else { return (reply, nil) }
            let followUp: FollowUp = { await settings.github.synchronizeSavedSelection() }
            return (reply, followUp)
        case .audit(let request):
            return (await settings.answerAudit(request), nil)
        case .runs:
            return (.runs(await settings.operations.history.report()), nil)
        case .macs(let request):
            let answer = await settings.managedMacsRelay.answer(request, from: nil, on: settings)
            // The limit is saved, and runners are registered for it after the answer.
            guard answer.registrationsChanged else { return (answer.reply, nil) }
            let followUp: FollowUp = { await settings.github.synchronize() }
            return (answer.reply, followUp)
        default:
            return (.refused("\(HostPane.macName) takes no such command."), nil)
        }
    }

    private func handle(_ request: HostSettingsBridgeRequest) async throws -> (HostSettingsBridgeResponse, FollowUp?) {
        switch request {
        case .mcp(let edit): return try await handle(edit)
        case .pauseForUpdate(let id): return (.updatePause(try settings.pauseForUpdate(id)), nil)
        case .finishUpdate(let id):
            if let warning = try settings.finishUpdate(id) { return (.cleanupFailed(warning.message), nil) }
            return (.saved, nil)
        case .getUpdateHealth: return (.updateHealth(try settings.updateHealth()), nil)
        case .confirmUpdateHandoff(let id): return (.updateStatus(try await settings.updateStatus(confirming: id)), nil)
        case .getUpdateStatus: return (.updateStatus(try await settings.updateStatus()), nil)
        case .updateRunnerLabels(let labels):
            return try await change(.saveRunnerLabels(labels))
        case .setPaused(let isPaused):
            return try await change(.setPaused(isPaused))
        case .setWorkloadPaused(let isPaused, let workload, let root):
            guard root == settings.installation.hostRoot else { throw HostSettingsError("The XcodeHomeRunner service is running from a different installation.") }
            return try await change(.setWorkloadPaused(isPaused, workload: workload))
        case .getVMCapacity(let root):
            guard root == settings.installation.hostRoot else { throw HostSettingsError("The XcodeHomeRunner service is running from a different installation.") }
            return (.vmCapacity(settings.maximumVMCount), nil)
        case .updateRunnerLimits(let changes, let root), .updateSharedRunnerLimits(let changes, let root):
            guard root == settings.installation.hostRoot else { throw HostSettingsError("The XcodeHomeRunner service is running from a different installation.") }
            return try await change(.configureRunner(changes))
        case .getRepositories(let root):
            if let root, root != settings.installation.hostRoot {
                throw HostSettingsError("The XcodeHomeRunner service is running from a different installation.")
            }
            return (.repositories(github.repositorySettings, supportsWorkloadPauses: root != nil), nil)
        case .selectRepositoriesWithPrivateRunners(let repositoryIDs):
            do {
                let synchronizationError = try await github.updateRepositorySelection(Set(repositoryIDs))
                return (.repositories(github.repositorySettings, synchronizationError: synchronizationError), nil)
            } catch {
                return (.rejectedSelection(github.repositorySettings, reason: error.localizedDescription), nil)
            }
        }
    }
}
