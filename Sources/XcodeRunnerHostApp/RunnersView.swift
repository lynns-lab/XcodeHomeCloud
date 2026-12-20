import ComputeKit
import SwiftUI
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

extension RunnerSlots {
    var runnerDetail: String? {
        var parts: [String] = []
        if state == "paused" { parts.append("Paused") }
        if workloads == nil, let active, let limit, let waiting {
            parts.append("\(active) of \(limit) in use")
            if waiting > 0 { parts.append("\(waiting) waiting") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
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
    @State private var selection: RunnerMacStatus.ID?

    var body: some View {
        Table(inventory, selection: $selection) {
            TableColumn("Runner") { mac in
                let activity = mac.id.map { model.runnerActivity($0, sample: mac, managed: manager.managedMacs) }
                    ?? manager.activity(sample: mac)
                LabeledContent(mac.name) {
                    if let detail = mac.slots.runnerDetail {
                        Text(detail).foregroundStyle(.secondary).monospacedDigit().help(detail)
                    }
                    if let status = activity.sidebarStatus, let warning = status.warning,
                       mac.id != nil || model.connectionFailure == nil {
                        RunnerWarning(status: status, warning: warning)
                    }
                }
            }
            .width(min: 150, ideal: 195)
            TableColumn("Simulator") { capacity($0, .simulator) }.width(min: 63)
            TableColumn("macOS") { capacity($0, .macOS) }.width(min: 48)
            TableColumn("Short checks") { capacity($0, .checks) }.width(min: 78)
            TableColumn("Public VMs") { mac in
                if let vm = mac.publicVM, let value = vm.availability {
                    Text(value).monospacedDigit()
                        .foregroundStyle(vm.details?.isPaused == true ? .secondary : .primary)
                }
            }
            .width(min: 78)
        }
        .contextMenu(forSelectionType: RunnerMacStatus.ID.self) { _ in } primaryAction: { ids in
            if let id = ids.first { model.pane = .settings(id.map(HostPane.managedMac) ?? .mac) }
        }
    }

    @ViewBuilder private func capacity(_ mac: RunnerMacStatus, _ kind: RunnerWorkload) -> some View {
        if let work = mac.slots.workloads?.first(where: { $0.id == kind.rawValue }) {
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
