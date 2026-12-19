import DistributionKit
import SwiftUI
import XcodeRunnerHostSupport

struct RunnersView: View {
    let model: DashboardWindowModel
    let manager: ManagerSource

    var body: some View {
        Group {
            if let inventory = model.inventory(for: manager.pairingID) {
                RunnerList(inventory: inventory, history: model.runnerHistory,
                           host: manager.activity(sample: inventory.first),
                           model: model, managed: manager.managedMacs, lastChecked: model.browser.staleSince) { model.pane = .settings($0) }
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
            let title = "\(run.state.rawValue.capitalized) · \(run.title) · \(run.project) · from \(run.dashboard)"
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

private struct RunnerList: View {
    let inventory: [RunnerMacStatus]
    let history: RunReport
    let host: RunnerActivity
    let model: DashboardWindowModel
    let managed: any MacList
    var lastChecked: Date?
    let open: (HostPane) -> Void

    var body: some View {
        let active = RunsByRunner(history, inventory: inventory)
        Form {
            if !active.waiting.isEmpty {
                Section("Waiting for a Runner") {
                    ForEach(active.waiting) { runRow($0) }
                }
            }
            if !active.unidentified.isEmpty {
                Section("Runner Not Identified") {
                    ForEach(active.unidentified) { runRow($0) }
                }
            }
            ForEach(inventory) { mac in
                Section { runnerRows(mac, runs: active.byRunner[mac.id] ?? []) }
            }
        }.formStyle(.grouped)
    }

    private func runRow(_ run: RunsByRunner.Row) -> some View {
        LabeledContent {
            if let lastChecked {
                Text("As of \(lastChecked.formatted(date: .omitted, time: .standard))")
            } else {
                Text(run.requestedAt, style: .timer).monospacedDigit()
            }
        } label: {
            Text(run.title).lineLimit(1).help(run.title)
        }
    }

    @ViewBuilder private func runnerRows(_ mac: RunnerMacStatus, runs: [RunsByRunner.Row]) -> some View {
        let activity = mac.id.map { model.runnerActivity($0, sample: mac, managed: managed) } ?? host
        let status = activity.status
        let warning = mac.id == nil && model.connectionFailure != nil ? nil : status.warning
        LabeledContent {
            HStack {
                Text(activity.title).foregroundStyle(.secondary)
                if let warning { RunnerWarning(status: status, warning: warning) }
            }
        } label: {
            Label(mac.name, systemImage: "desktopcomputer").font(.headline)
        }
        ForEach(runs) { runRow($0) }
        if let vm = mac.publicVM {
            if !mac.isDedicatedVM {
                LabeledContent("Public VMs", value: vm.availability)
            }
            LabeledContent(vm.details?.repositories != nil ? "Repositories" : "Repository", value: vm.repositoryTitle)
            if let slots = vm.details?.slots, vm.state != .offline {
                ForEach(slots) { slot in
                    LabeledContent("VM \(slot.number)", value: [slot.state.rawValue, slot.repository].compactMap { $0 }.joined(separator: " · "))
                }
            }
        }
        if let workloads = mac.slots.workloads {
            ForEach(workloads) { work in
                LabeledContent(work.name) {
                    Text(work.summary).monospacedDigit()
                        .foregroundStyle(work.limit == 0 ? .secondary : .primary)
                }
            }
        } else if let limit = mac.slots.limit, let active = mac.slots.active, let waiting = mac.slots.waiting {
            LabeledContent("Jobs") {
                Text("\(active) of \(limit) in use · \(waiting) waiting").monospacedDigit()
            }
        }
        Button("Runner Settings…", systemImage: "slider.horizontal.3") {
            open(mac.id.map(HostPane.managedMac) ?? .mac)
        }
        .accessibilityLabel("Runner Settings for \(mac.name)")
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
