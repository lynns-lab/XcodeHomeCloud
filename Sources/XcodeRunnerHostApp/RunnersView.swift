import ComputeKit
import SwiftUI
import XcodeRunnerKit

struct RunnersView: View {
    let model: ClientWindowModel
    let coordinator: CoordinatorSource

    var body: some View {
        Group {
            if let inventory = model.inventory(for: coordinator.pairingID) {
                RunnerTable(model: model, coordinator: coordinator, inventory: inventory)
            } else if model.waitingForCoordinator {
                ContentUnavailableView("Waiting for \(coordinator.name)", systemImage: "network")
            } else if model.loadingInventory {
                ProgressView("Reading runner capacity…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Runner status unavailable", systemImage: "network.slash")
            }
        }
    }
}

extension RunnerSlots.Workload {
    var capacity: String {
        let slots = limit == 0 ? "Off" : "\(active + (sharedVMJobs ?? 0)) of \(limit)"
        let usage = waiting > 0 ? "\(slots) · \(waiting) waiting" : slots
        let policy = partialPauseSummary.map { "\(usage) · \($0)" } ?? usage
        return switch admission {
        case .paused: "Paused · \(usage)"
        case .unknown(let value): "\(value) · \(usage)"
        case .accepting, nil: policy
        }
    }
}

private struct RunnerTable: View {
    let model: ClientWindowModel
    let coordinator: CoordinatorSource
    let inventory: [RunnerMacStatus]
    @State private var selection: RunnerMacStatus.ID?

    var body: some View {
        Table(inventory, selection: $selection) {
            TableColumn("Runner") { mac in
                let activity = mac.id.map { model.runnerActivity($0, sample: mac, managed: coordinator.managedMacs) }
                    ?? coordinator.activity(sample: mac)
                LabeledContent(mac.name) {
                    if let detail = activity.runnerDetail {
                        Text(detail).foregroundStyle(.secondary).monospacedDigit().help(detail)
                    }
                    if let status = activity.sidebarStatus, let warning = status.warning,
                       mac.id != nil || model.connectionFailure == nil {
                        RunnerWarning(status: status, warning: warning)
                    }
                }
            }
            .width(min: 150, ideal: 195)
            if inventory.contains(where: { $0.slots.workloads?.contains(where: { $0.sharedWorkloads != nil }) == true }) {
                TableColumn("Shared native") { mac in
                    if let work = mac.slots.workloads?.first(where: { $0.sharedWorkloads != nil }) {
                        capacity(work)
                    }
                }
                .width(min: 78)
            }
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
        if let work = mac.slots.workloads?.first(where: { $0.sharedWorkloads == nil && $0.id == kind.rawValue }) {
            capacity(work)
        }
    }

    @ViewBuilder private func capacity(_ work: RunnerSlots.Workload) -> some View {
        if let reason = work.reason {
            Label(work.capacity, systemImage: "exclamationmark.triangle").monospacedDigit().help(reason)
                .accessibilityHint(reason)
        } else {
            Text(work.capacity).monospacedDigit().help(work.capacity)
                .foregroundStyle(work.limit == 0 || work.admission == .paused ? .secondary : .primary)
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
