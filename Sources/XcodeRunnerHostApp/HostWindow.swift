import AppKit
import Network
import SwiftUI
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol

/// A settings pane in either window.
enum HostPane: Hashable {
    case github
    case access
    case releaseKeys
    case buildSettings
    case swiftBuild
    case runners
    case idleJobs
    case repositories(RepositoryScope)
    /// The displayed coordinator’s runner services and execution settings, listed under Runners.
    case mac
    /// A managed runner, listed under Runners.
    case managedMac(HostPairing.ID)

    @MainActor func title(in coordinator: CoordinatorSource) -> String {
        switch self {
        case .github: "GitHub"
        case .access: "Macs & Access"
        case .releaseKeys: "Release Keys"
        case .buildSettings: "Build Settings"
        case .swiftBuild: "Swift Build"
        case .runners: "Runners"
        case .idleJobs: "Idle Jobs"
        case .repositories(let scope): scope.title
        case .mac: coordinator.name
        case .managedMac(let id): coordinator.managedMacs.listedMacs.first { $0.id == id }?.name ?? "Runner"
        }
    }

    var isAdministrationPane: Bool {
        switch self {
        case .github, .access, .releaseKeys, .buildSettings, .swiftBuild, .idleJobs: true
        default: false
        }
    }

    var icon: SidebarRow.Icon {
        switch self {
        case .github: .template("github-mark")
        case .access: .symbol("person.2")
        case .releaseKeys: .symbol("key")
        case .buildSettings: .symbol("hammer")
        case .swiftBuild: .symbol("swift")
        case .idleJobs: .symbol("calendar.badge.clock")
        case .runners: .symbol("server.rack")
        case .repositories: .symbol("folder")
        case .mac, .managedMac: .symbol("desktopcomputer")
        }
    }

    /// The computer name set in Sharing settings.
    static let macName = Host.current().localizedName ?? "This Mac"
}

extension CoordinatorSource {
    var name: String { remoteHost?.name ?? HostPane.macName }
    // A managed Mac accepts builds from directly paired clients. Its own submissions use the group.
    var acceptsSubmissions: Bool { localSettings?.management.coordinator == nil }

    var managedBy: String? {
        switch self {
        case .local(let settings): settings.management.coordinator?.name
        case .remote: github?.coordinatorName
        }
    }

    var administrationPanes: [HostPane] {
        if accessReport?.access == .developer { return managedBy == nil ? [.access] : [] }
        if managedBy == nil {
            var panes: [HostPane] = [.buildSettings, .swiftBuild, .releaseKeys, .access, .github]
            if canAdminister, github?.accountLogin != nil { panes.append(.idleJobs) }
            return panes
        }
        // A managed Mac keeps its local client list and can disconnect an earlier GitHub account.
        return localSettings == nil ? [.github] : [.access, .github]
    }

    var waitingForGroup: String? {
        guard let management = localSettings?.management, let coordinator = management.coordinator,
              management.grantedHost == nil else { return nil }
        if let mismatch = management.versionMismatches[coordinator.id] {
            return mismatch.explanation(of: coordinator.name, for: .thisMac)
        }
        return "The group will appear after \(coordinator.name) connects to this Mac."
    }

    func receivedFromCoordinator(_ run: HostRun) -> Bool { localSettings?.management.coordinator?.id == run.id.client }
    var pairingID: HostPairing.ID? { remoteHost?.id }

    var remoteHost: PairedMac? {
        if case .remote(_, let host) = self { host } else { nil }
    }

    /// A change of endpoint restarts the remote readers. Local reads have no network dependency.
    enum Location: Equatable {
        case local
        case remote(NWEndpoint)
    }

    var location: Location? {
        switch self {
        case .local: .local
        case .remote(let hosts, let host): hosts.endpoint(for: host).map(Location.remote)
        }
    }

    /// The runner knows its group before discovery, even when the coordinator is offline at launch.
    var awaitingFirstGroupReport: Bool {
        guard case .remote(let hosts, let host) = self, hosts.grantedHost?.hostID == host.hostID else { return false }
        return hosts.settings(of: host.id)?.report == nil
    }

    var connectionFailure: String? {
        guard case .remote(let hosts, let host) = self else { return nil }
        let status = hosts.status(of: host.id)
        switch status {
        case .online: return nil
        case .checking: return hosts.paneMessage
        case .unreachable(let reason): return reason
        default: return connection?.explanation ?? status.title
        }
    }

    func macPane(local: MacPaneModel?, removed: @escaping @MainActor () -> Void) -> MacPaneModel {
        switch self {
        case .local(let settings): local ?? MacPaneModel(settings: settings)
        case .remote(let hosts, let host): MacPaneModel(macs: hosts, id: host.id, removed: removed)
        }
    }

    func runnerPane(_ id: UUID, select: @escaping @MainActor (ClientPage) -> Void) -> MacPaneModel {
        switch self {
        case .local(let settings):
            MacPaneModel(macs: settings.managedMacs, id: id, registrationsChanged: { await settings.github.synchronize() },
                         removed: { select(.settings(.mac)) })
        case .remote(let hosts, let host):
            MacPaneModel(macs: managedMacs, id: id, relay: (hosts, host.id), removed: { select(.runs) })
        }
    }

    func readCapacity(showSamples: ([RunnerMacStatus]) -> Void, showReport: (ManagedMacsReport, UUID) -> Void) async throws {
        switch self {
        case .local(let settings):
            async let own = settings.readRunnerSlots()
            let samples = await settings.managedMacs.readRunnerSlots()
            if !Task.isCancelled { showSamples(samples) }
            _ = await own
        case .remote(let hosts, let host):
            let report = try await hosts.requestManagedMacs(.listRunners, from: host.id)
            try Task.checkCancellation()
            showReport(report, host.id)
        }
    }

    var isCurrent: Bool {
        switch self {
        case .local: true
        case .remote(let hosts, let host): hosts.clientDestination(host.id) == host
        }
    }

    var submitterID: UUID {
        switch self {
        case .local(let settings): settings.management.hostID
        case .remote(_, let host): host.id
        }
    }

    var currentGitHub: GitHubReport? {
        switch self {
        case .local(let settings): settings.github.report
        case .remote(let hosts, let host): hosts.answer(of: host.id)?.github
        }
    }

    func history() async throws -> RunReport {
        switch self {
        case .local(let settings):
            var report = await settings.runReport()
            let running = settings.runsFromCoordinator.values.sorted { $0.requestedAt > $1.requestedAt }
            report.runs.insert(contentsOf: running, at: 0)
            return report
        case .remote(let hosts, let host):
            guard case .runs(let report) = try await hosts.clientReply(.runs, from: host) else {
                throw HostLinkError.unexpectedReply
            }
            return report
        }
    }

    func actions(in repository: Int, attempt: ActionAttempt?) async throws -> HostLinkReply {
        switch self {
        case .local(let settings):
            let answer = await settings.github.actions(in: repository, attempt: attempt)
            if case .refused(let reason) = answer { throw HostSettingsError(reason) }
            return answer
        case .remote(let hosts, let host):
            return try await hosts.clientReply(.actions(repository: repository, attempt: attempt), from: host)
        }
    }

    func actionSummary(in repository: Int, attempt: ActionAttempt, refresh: Bool = false) async throws -> ActionSummary {
        let answer: HostLinkReply
        switch self {
        case .local(let settings):
            answer = await settings.github.actionSummary(in: repository, attempt: attempt, refresh: refresh)
        case .remote(let hosts, let host):
            answer = try await hosts.clientReply(.actionSummary(repository: repository, attempt: attempt, refresh: refresh), from: host)
        }
        guard case .actionSummary(let summary) = answer else { throw HostLinkError.unexpectedReply }
        return summary
    }

    func results(for id: HostRun.ID) -> RunResults {
        switch self {
        case .local(let settings): RunResults(id: id, installation: settings.installation)
        case .remote: RunResults(id: id)
        }
    }

    func submit(_ plan: RunPlan, jobs: ClientJobs) throws -> ClientJob {
        switch self {
        case .local(let settings): try jobs.submit(plan, on: settings)
        case .remote(_, let host): jobs.submit(plan, to: host)
        }
    }

    func inventory(samples: [RunnerMacStatus]?, session: UUID?, failed: Bool) -> [RunnerMacStatus]? {
        switch self {
        case .local(let settings):
            let own = RunnerMacStatus(name: settings.management.name, slots: settings.runnerSlots, publicVM: settings.publicVM)
            let managed = settings.managedMacs
            return [own] + managed.listedMacs.map {
                managed.runnerStatus(of: $0).withNativeCapacity(from: samples ?? [], managedBy: managed)
            }
        case .remote(let hosts, let host):
            let managed = hosts.macsManaged(by: host.id)
            if failed { return managed.runnerMacs }
            guard let samples else { return nil }
            guard session == managed.session else { return managed.runnerMacs }
            return managed.runnerMacs?.map { $0.withNativeCapacity(from: samples, managedBy: managed) }
        }
    }

    func activity(sample: RunnerMacStatus?) -> RunnerActivity {
        switch self {
        case .local(let settings): RunnerActivity(sample: sample, report: HostSettingsReport(settings))
        case .remote(let hosts, let host): hosts.runnerActivity(of: host.id, sample: sample)
        }
    }

    var runnerPairing: (any MacList)? {
        guard connection == nil, let github, github.coordinatorName == nil, canAddManagedMac else { return nil }
        return managedMacs
    }
}

#if DEBUG
#Preview("New Mac") { HostPreview.hostWindow(pane: .github, isSignedIn: false) }
#Preview("Runners") {
    HostPreview.hostWindow(pane: .runners, isSignedIn: true, pairing: .managing)
}
#Preview("Mac") { HostPreview.hostWindow(pane: .mac, isSignedIn: true) }
#Preview("Mac With Removed Xcode") {
    HostPreview.hostWindow(pane: .mac, isSignedIn: true, savedXcodeIsRemoved: true)
}
#Preview("Paused Mac") {
    HostPreview.hostWindow(pane: .mac, isSignedIn: true, isPaused: true)
}
#Preview("Repositories") {
    HostPreview.hostWindow(pane: .repositories(.privateRunners), isSignedIn: true)
}
#Preview("Waiting to Pair") {
    HostPreview.hostWindow(pane: .access, isSignedIn: true, pairing: .waitingToPair)
}
#Preview("Pairing Request") {
    HostPreview.hostWindow(pane: .access, isSignedIn: true, pairing: .asked(by: "Mac mini"))
}
#Preview("Managed by Another Mac") {
    HostPreview.hostWindow(pane: .access, isSignedIn: true, pairing: .managed(by: "Mac mini"))
}
#Preview("Shown on Paired Macs") {
    HostPreview.hostWindow(pane: .access, isSignedIn: true, pairing: .shown(on: ["MacBook Pro", "Mac Studio"]))
}
#Preview("Client Pairing Request") {
    HostPreview.hostWindow(pane: .access, isSignedIn: true, pairing: .askedToShow(by: "MacBook Pro"))
}
#Preview("Managed Runner") {
    HostPreview.hostWindow(
        pane: .managedMac(HostPreview.managedMacs[0].id), isSignedIn: true, pairing: .managingConnected(stopsAnswering: false)
    )
}
#Preview("Managed Runner Not Responding") {
    HostPreview.hostWindow(
        pane: .managedMac(HostPreview.managedMacs[0].id), isSignedIn: true, pairing: .managingConnected(stopsAnswering: true)
    )
}
#Preview("Managed Runner Not Found") {
    HostPreview.hostWindow(pane: .managedMac(HostPreview.managedMacs[0].id), isSignedIn: true, pairing: .managing)
}
#endif
