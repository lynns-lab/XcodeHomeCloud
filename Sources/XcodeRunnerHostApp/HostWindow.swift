import AppKit
import Observation
import ObservationBridge
import SwiftUI
import XcodeRunnerGitHub

/// A pane in the host window's sidebar.
enum HostPane: Hashable {
    /// The Mac's role, status, GitHub sign-in, repositories, and pairings.
    case overview
    case environments
    case runners
    case repositories(RepositoryScope)
    /// This Mac's runner services and execution settings, listed under Runners.
    case mac
    /// A Mac that this host manages, listed under Runners.
    case managedMac(HostPairing.ID)

    @MainActor func title(in settings: HostSettingsModel) -> String {
        switch self {
        case .overview: "Settings"
        case .environments: "Environments"
        case .runners: "All Runners"
        case .repositories(let scope): scope.title
        case .mac: Self.macName
        case .managedMac(let id): settings.managedMacs.mac(id)?.name ?? "Mac"
        }
    }

    var icon: SidebarRow.Icon {
        switch self {
        case .overview: .symbol("gear")
        case .environments: .symbol("key")
        case .runners: .symbol("server.rack")
        case .repositories: .symbol("folder")
        case .mac, .managedMac: .symbol("desktopcomputer")
        }
    }

    /// The computer name set in Sharing settings.
    static let macName = Host.current().localizedName ?? "This Mac"
}

/// This host and its runners, including the Mac running the host.
@MainActor @Observable
final class HostWindowModel: PaneWindowModel {
    let settings: HostSettingsModel
    var pairing: PairedMacs { settings.managedMacs }
    var pane: HostPane
    private(set) var runnerSamples: [RunnerMacStatus] = []
    private(set) var history = RunReport(runs: [])
    private let capacity = RefreshTask()
    private let runnerSettings = RefreshTask()
    private let runs = RefreshTask()
    @ObservationIgnored private var selection: PortableObservationTracking.Token?
    @ObservationIgnored var addMac: () -> Void = {}
    @ObservationIgnored private(set) lazy var panes = WindowPanes(
        mac: MacPaneModel(settings: settings),
        overview: OverviewModel(settings: settings) { [weak self] in self?.addMac() },
        makeOverview: { [weak self, settings] scope in
            let model = OverviewModel(settings: settings, scope: scope, addMac: {})
            model.showRunners = { [weak self] in self?.pane = .runners }
            return model
        },
        makeRunner: { [weak self, settings] id in
            MacPaneModel(macs: settings.managedMacs, id: id,
                         registrationsChanged: { await settings.github.synchronize() },
                         removed: { [weak self] in self?.pane = .mac })
        }
    )

    init(settings: HostSettingsModel, pane: HostPane = .overview) {
        self.settings = settings
        self.pane = pane
    }

    isolated deinit { if selection != nil { stop() } }

    func start() {
        guard selection == nil else { return }
        selection = withPortableContinuousObservation { [weak self] _ in
            guard let self else { return }
            panes.select(shownPane, managed: pairing.listedMacs)
        }
        capacity.poll { [weak self, settings] in
            async let own = settings.readRunnerSlots()
            let samples = await settings.managedMacs.readRunnerSlots()
            if !Task.isCancelled { self?.runnerSamples = samples }
            _ = await own
        }
        runnerSettings.poll { [weak self, pairing] in
            await self?.panes.refreshRunners(in: pairing, selected: self?.pane)
        }
        runs.poll { [weak self, settings] in
            var report = await settings.operations.history.report()
            guard !Task.isCancelled else { return }
            report.distributions = settings.distribution.history(settings: settings)
            if let warning = settings.distribution.issue {
                report.warning = [report.warning, warning].compactMap { $0 }.joined(separator: " ")
            }
            self?.history = report
        }
    }

    func stop() {
        selection = nil
        panes.stop()
        capacity.stop()
        runnerSettings.stop()
        runs.stop()
    }

    var sidebarGroups: [SidebarGroup] {
        func row(_ pane: HostPane) -> SidebarRow {
            SidebarRow(pane: pane, title: pane.title(in: settings), icon: pane.icon)
        }
        let managed = settings.managedMacs
        let activity = RunnerActivity(sample: nil, report: HostSettingsReport(settings))
        let general = SidebarGroup(title: nil, rows: [row(.environments), row(.overview)])
        return [general] + SidebarGroup.runners(
            name: HostPane.macName, activity: activity, managed: managed, pane: { $0 }
        ) { mac in
            let sample = managed.runnerStatus(of: mac).withNativeCapacity(from: runnerSamples)
            return managed.runnerActivity(of: mac.id, sample: sample)
        }
    }

    var shownPane: HostPane {
        if case .managedMac(let id) = pane, pairing.mac(id) == nil { return .overview }
        return pane
    }

    var selectedPane: AnyHashable? { shownPane }

    func containsPane(_ pane: AnyHashable) -> Bool {
        if case .managedMac(let id) = pane.base as? HostPane { return pairing.mac(id) != nil }
        return true
    }

    func select(_ row: AnyHashable) {
        if let pane = row.base as? HostPane { self.pane = pane }
    }
    var title: String { shownPane.title(in: settings) }
}

/// The host window's content: this Mac's panes and the Macs that it manages in a sidebar beside the selected pane.
@MainActor
final class HostSplitViewController: PaneSplitViewController {
    private let model: HostWindowModel
    private var settings: HostSettingsModel { model.settings }

    init(model: HostWindowModel) {
        self.model = model
        super.init(model: model, autosaveName: "XcodeHomeRunnerSettings")
        model.addMac = { [weak self] in self?.addMac() }
    }

    required init?(coder: NSCoder) { nil }

    override func makePaneViewController() -> NSViewController {
        switch model.shownPane {
        case .runners:
            let controller = NSHostingController(rootView: HostRunnersView(model: model))
            controller.sizingOptions = []
            return controller
        case .environments: return EnvironmentsController(model: model.panes.environments)
        case .overview: return OverviewViewController(model: model.panes.overview)
        case .repositories(let scope): return OverviewViewController(model: model.panes.repositories(scope))
        case .mac: return MacViewController(model: model.panes.mac)
        case .managedMac(let id): return MacViewController(model: model.panes.runner(id))
        }
    }

    /// Pairs this Mac with a Mac on the local network for it to manage, and shows that Mac.
    private func addMac() {
        guard !isAddingMac, settings.canAddMacs else { return }
        presentAddMacSheet(for: settings.managedMacs) { [model] mac in model.pane = .managedMac(mac.id) }
    }
}

@MainActor
func makeHostWindowController(settings: HostSettingsModel) -> NSWindowController {
    makePaneWindowController(
        content: HostSplitViewController(model: HostWindowModel(settings: settings)),
        autosaveName: "XcodeHomeRunnerSettings"
    )
}

#if DEBUG
#Preview("New Mac") { HostPreview.hostWindow(pane: .overview, isSignedIn: false) }
#Preview("Settings") {
    HostPreview.hostWindow(pane: .overview, isSignedIn: true, pairing: .managing)
}
#Preview("Mac") { HostPreview.hostWindow(pane: .mac, isSignedIn: true) }
#Preview("Mac With Removed Xcode") {
    HostPreview.hostWindow(pane: .mac, isSignedIn: true, savedXcodeIsRemoved: true)
}
#Preview("Paused Mac") {
    HostPreview.hostWindow(pane: .mac, isSignedIn: true, isPaused: true)
}
#Preview("Paused Settings") {
    HostPreview.hostWindow(pane: .overview, isSignedIn: true, isPaused: true)
}
#Preview("Waiting to Pair") {
    HostPreview.hostWindow(pane: .overview, isSignedIn: true, pairing: .waitingToPair)
}
#Preview("Pairing Request") {
    HostPreview.hostWindow(pane: .overview, isSignedIn: true, pairing: .asked(by: "Mac mini"))
}
#Preview("Managed by Another Mac") {
    HostPreview.hostWindow(pane: .overview, isSignedIn: true, pairing: .managed(by: "Mac mini"))
}
#Preview("Shown on Dashboards") {
    HostPreview.hostWindow(pane: .overview, isSignedIn: true, pairing: .shown(on: ["MacBook Pro", "Mac Studio"]))
}
#Preview("Dashboard Pairing Request") {
    HostPreview.hostWindow(pane: .overview, isSignedIn: true, pairing: .askedToShow(by: "MacBook Pro"))
}
#Preview("Managed Mac") {
    HostPreview.hostWindow(
        pane: .managedMac(HostPreview.managedMacs[0].id), isSignedIn: true, pairing: .managingConnected(stopsAnswering: false)
    )
}
#Preview("Managed Mac Not Responding") {
    HostPreview.hostWindow(
        pane: .managedMac(HostPreview.managedMacs[0].id), isSignedIn: true, pairing: .managingConnected(stopsAnswering: true)
    )
}
#Preview("Managed Mac Not Found") {
    HostPreview.hostWindow(pane: .managedMac(HostPreview.managedMacs[0].id), isSignedIn: true, pairing: .managing)
}
#endif
