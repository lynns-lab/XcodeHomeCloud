import SwiftUI
import XcodeRunnerHostSupport

struct RunnersView: View {
    let model: DashboardWindowModel
    let host: PairedMac
    private var pairing: PairedMacs { model.pairing }
    @State private var notice: String?

    var body: some View {
        VStack(spacing: 0) {
            if let notice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            if let inventory = model.inventory(for: host.id) {
                RunnerList(inventory: inventory) { model.pane = .settings($0) }
            } else if notice == nil {
                ProgressView("Reading runner capacity…").frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ContentUnavailableView("Runner status unavailable", systemImage: "network.slash")
            }
        }
        .task { await pairing.watchSettings(of: host.id) }
        .onDisappear {
            if model.runnerInventory?.host == host.id { model.runnerInventory = nil }
        }
        .onChange(of: pairing.endpoint(for: host)) { model.refresh += 1 }
        .task(id: model.refresh) {
            while !Task.isCancelled {
                do {
                    let answer = try await pairing.dashboardReply(.macs(.listRunners), from: host)
                    try Task.checkCancellation()
                    guard case .macs(let report) = answer else { throw HostLinkError.unexpectedReply }
                    try model.showRunners(report, on: host.id)
                    notice = report.message
                } catch {
                    guard !Task.isCancelled else { return }
                    model.runnerInventory = nil
                    notice = error.localizedDescription
                }
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
    }
}

struct HostRunnersView: View {
    let model: HostWindowModel
    @State private var samples: [RunnerMacStatus] = []

    var body: some View {
        let host = model.settings
        let managed = host.managedMacs
        let own = RunnerMacStatus(name: HostPane.macName, slots: host.runnerSlots, publicVM: host.publicVM)
        let peers = managed.listedMacs.map { managed.runnerStatus(of: $0).withNativeCapacity(from: samples) }
        RunnerList(inventory: [own] + peers) { model.pane = $0 }
            .task {
                while !Task.isCancelled {
                    async let refresh = host.readRunnerSlots()
                    samples = await managed.readRunnerSlots()
                    _ = await refresh
                    do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
                }
            }
    }
}

private struct RunnerList: View {
    let inventory: [RunnerMacStatus]
    let open: (HostPane) -> Void

    var body: some View {
        Form {
            ForEach(inventory) { mac in
                Section { runnerRows(mac) }
            }
        }.formStyle(.grouped)
    }

    @ViewBuilder private func runnerRows(_ mac: RunnerMacStatus) -> some View {
        LabeledContent {
            Text(mac.slots.summary).foregroundStyle(.secondary)
        } label: {
            Label(mac.name, systemImage: "desktopcomputer").font(.headline)
        }
        if let vm = mac.publicVM {
            if !mac.isDedicatedVM {
                LabeledContent("Public VMs", value: vm.state.rawValue)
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
    }
}
