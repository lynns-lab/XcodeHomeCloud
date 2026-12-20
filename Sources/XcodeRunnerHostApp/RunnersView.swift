import ComputeKit
import DistributionKit
import SwiftUI
import XcodeRunnerHostSupport
import XcodeRunnerKit

struct RunnersView: View {
    let model: DashboardWindowModel
    let manager: ManagerSource

    var body: some View {
        Group {
            if let inventory = model.inventory(for: manager.pairingID) {
                RunnerTable(model: model, manager: manager, inventory: inventory)
            } else if model.waitingForManager {
                ContentUnavailableView("Waiting for \(manager.name)", systemImage: "network")
            } else if model.loadingInventory {
                ProgressView("Reading runner capacity…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Runner status unavailable", systemImage: "network.slash")
            }
        }
    }
}

struct RunsByRunner {
    struct Row: Identifiable {
        let id: RunBrowser.ID
        var title: String
        let requestedAt: Date
    }

    private(set) var waiting: [Row] = []
    private(set) var unidentified: [Row] = []
    private(set) var byRunner: [RunnerMacStatus.ID: [Row]] = [:]

    init(_ history: RunReport, inventory: [RunnerMacStatus]) {
        let byID = Dictionary(grouping: inventory, by: \.id)
        let byName = Dictionary(grouping: inventory, by: \.name)
        func add(_ row: Row, on runner: String?, runnerID: HostPairing.ID? = nil, queued: Bool) {
            let matches = if let runnerID { byID[runnerID] } else { runner.flatMap { byName[$0] } }
            if let matches, matches.count == 1 {
                byRunner[matches[0].id, default: []].append(row)
            } else if runnerID == nil && runner == nil && queued {
                waiting.append(row)
            } else {
                var row = row
                if let runner { row.title += " · on \(runner)" }
                unidentified.append(row)
            }
        }
        for run in history.runs where run.finishedAt == nil {
            let title = run.target == nil ? "\(run.title) · \(run.project)" : run.title
            add(Row(id: .mac(run.id), title: title, requestedAt: run.requestedAt),
                on: run.runner, runnerID: run.runnerID, queued: run.state == .queued)
        }
        for run in history.distributions ?? [] where run.stage == .building {
            let action = run.plan.delivery == .archive ? "Archive" : "TestFlight archive"
            let title = "\(action) · \(run.plan.version) · \(run.plan.environment.repository)"
            add(Row(id: .distribution(run.id), title: title, requestedAt: run.created),
                on: run.runner, queued: run.isWaiting)
        }
    }
}

extension RunnerSlots.Workload {
    var capacity: String {
        let slots = limit == 0 ? "Off" : "\(active + (sharedVMJobs ?? 0)) of \(limit)"
        return waiting > 0 ? "\(slots) · \(waiting) waiting" : slots
    }
}

private struct RunnerTable: View {
    let model: DashboardWindowModel
    let manager: ManagerSource
    let inventory: [RunnerMacStatus]
    @State private var selection: Row.ID?

    private enum Row: Identifiable {
        case runner(RunnerMacStatus)
        case run(RunsByRunner.Row)
        case waiting
        case unidentified

        enum ID: Hashable {
            case runner(HostPane)
            case run(RunBrowser.ID)
            case waiting
            case unidentified
        }

        var id: ID {
            switch self {
            case .runner(let mac): .runner(mac.id.map(HostPane.managedMac) ?? .mac)
            case .run(let run): .run(run.id)
            case .waiting: .waiting
            case .unidentified: .unidentified
            }
        }
    }

    // Inserting rows both in the middle and at the end makes AppKit reenter its row-height
    // calculation. Grow the table at the end, but keep selection tied to the runner or run.
    private struct Line: Identifiable {
        let id: Int
        let row: Row
    }

    private var lines: [Line] {
        let active = RunsByRunner(model.runnerHistory, inventory: inventory)
        var lines: [Line] = []
        func append(_ row: Row, runs: [RunsByRunner.Row]) {
            lines.append(Line(id: lines.count, row: row))
            for run in runs { lines.append(Line(id: lines.count, row: .run(run))) }
        }
        for mac in inventory { append(.runner(mac), runs: active.byRunner[mac.id] ?? []) }
        if !active.waiting.isEmpty { append(.waiting, runs: active.waiting) }
        if !active.unidentified.isEmpty { append(.unidentified, runs: active.unidentified) }
        return lines
    }

    var body: some View {
        let lines = lines
        let selectedLine = Binding<Int?>(
            get: { lines.first { $0.row.id == selection }?.id },
            set: { index in selection = lines.first { $0.id == index }?.row.id }
        )
        Table(lines, selection: selectedLine) {
            TableColumn("Runner") { line in
                switch line.row {
                case .runner(let mac):
                    let activity = mac.id.map { model.runnerActivity($0, sample: mac, managed: manager.managedMacs) }
                        ?? manager.activity(sample: mac)
                    if let status = activity.sidebarStatus, let warning = status.warning,
                       mac.id != nil || model.connectionFailure == nil {
                        LabeledContent(mac.name) {
                            RunnerWarning(status: status, warning: warning).id(mac.id)
                        }
                    } else {
                        Text(mac.name)
                    }
                case .run(let run):
                    Text("\(run.requestedAt, style: .timer) · \(run.title)")
                        .monospacedDigit().lineLimit(1).help(run.title)
                        .foregroundStyle(.secondary).padding(.leading)
                case .waiting: Text("Waiting for a Runner")
                case .unidentified: Text("Runner Not Identified")
                }
            }
            .width(min: 150, ideal: 195)
            TableColumn("Simulator") { capacity($0.row, .simulator) }.width(min: 63)
            TableColumn("macOS") { capacity($0.row, .macOS) }.width(min: 48)
            TableColumn("Short checks") { capacity($0.row, .checks) }.width(min: 78)
            TableColumn("Public VMs") { line in
                if case .runner(let mac) = line.row, let value = mac.publicVM?.availability {
                    Text(value).monospacedDigit()
                }
            }
            .width(min: 78)
        }
        .contextMenu(forSelectionType: Line.ID.self) { _ in } primaryAction: { ids in
            if case .runner(let pane) = lines.first(where: { $0.id == ids.first })?.row.id {
                model.pane = .settings(pane)
            }
        }
    }

    @ViewBuilder private func capacity(_ row: Row, _ kind: RunnerWorkload) -> some View {
        if case .runner(let mac) = row, let work = mac.slots.workloads?.first(where: { $0.id == kind.rawValue }) {
            Text(work.capacity).monospacedDigit().help(work.capacity)
                .foregroundStyle(work.limit == 0 ? .secondary : .primary)
        }
    }
}

private struct RunnerWarning: View {
    let status: RunnerStatus
    let warning: String
    @State private var showing = false

    var body: some View {
        Button { showing.toggle() } label: {
            Image(systemName: status.symbol).foregroundStyle(Color(nsColor: status.color))
        }
        .buttonStyle(.plain)
        .help(warning)
        .accessibilityLabel(warning)
        .popover(isPresented: $showing) {
            Text(warning).textSelection(.enabled).frame(width: 300).padding()
        }
    }
}
