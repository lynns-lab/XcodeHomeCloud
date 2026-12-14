import SwiftUI
import XcodeRunnerHostSupport

struct RunnersView: View {
    let model: DashboardWindowModel
    let host: PairedMac
    private var pairing: PairedMacs { model.pairing }
    @State private var notice: String?
    @State private var history = RunReport(runs: [])

    var body: some View {
        VStack(spacing: 0) {
            if let notice {
                Label(notice, systemImage: "exclamationmark.triangle")
                    .frame(maxWidth: .infinity, alignment: .leading).padding()
            }
            if let inventory = model.inventory(for: host.id) {
                RunnerList(inventory: inventory, history: history, host: pairing.runnerActivity(of: host.id, sample: inventory.first),
                           managed: pairing.macsManaged(by: host.id)) { model.pane = .settings($0) }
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
                async let refreshRuns: Void = readRuns()
                do {
                    let answer = try await pairing.dashboardReply(.macs(.listRunners), from: host)
                    try Task.checkCancellation()
                    guard case .macs(let report) = answer else { throw HostLinkError.unexpectedReply }
                    model.showRunners(report, on: host.id)
                    notice = report.message
                } catch {
                    guard !Task.isCancelled else { return }
                    model.runnerInventory = nil
                    notice = error.localizedDescription
                }
                await refreshRuns
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
    }

    private func readRuns() async {
        do {
            guard case .runs(let report) = try await pairing.dashboardReply(.runs, from: host) else {
                throw HostLinkError.unexpectedReply
            }
            try Task.checkCancellation()
            history = report
        } catch {
            guard !Task.isCancelled else { return }
            history = RunReport(runs: [], warning: "Could not load runs. \(error.localizedDescription)")
        }
    }
}

struct HostRunnersView: View {
    let model: HostWindowModel
    @State private var history = RunReport(runs: [])

    var body: some View {
        let host = model.settings
        let managed = host.managedMacs
        let own = RunnerMacStatus(name: host.management.name, slots: host.runnerSlots, publicVM: host.publicVM)
        let peers = managed.listedMacs.map { managed.runnerStatus(of: $0).withNativeCapacity(from: model.runnerSamples) }
        let activity = RunnerActivity(sample: own, report: HostSettingsReport(host))
        RunnerList(inventory: [own] + peers, history: history, host: activity, managed: managed) { model.pane = $0 }
            .onDisappear { model.runnerSamples = [] }
            .task {
                while !Task.isCancelled {
                    async let refresh = host.readRunnerSlots()
                    async let refreshPeers = managed.readRunnerSlots()
                    let report = await host.operations.history.report()
                    guard !Task.isCancelled else { return }
                    history = report
                    let samples = await refreshPeers
                    guard !Task.isCancelled else { return }
                    model.runnerSamples = samples
                    _ = await refresh
                    do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
                }
            }
    }
}

struct RunsByRunner {
    private(set) var waiting: [HostRun] = []
    private(set) var unidentified: [HostRun] = []
    private(set) var byRunner: [String: [HostRun]] = [:]

    init(_ runs: [HostRun], inventory: [RunnerMacStatus]) {
        let macs = Dictionary(grouping: inventory, by: \.name)
        for run in runs where run.finishedAt == nil {
            if let name = run.runner, macs[name]?.count == 1 {
                byRunner[name, default: []].append(run)
            } else if run.runner == nil && run.state == .queued {
                waiting.append(run)
            } else {
                unidentified.append(run)
            }
        }
    }
}

private struct RunnerList: View {
    let inventory: [RunnerMacStatus]
    let history: RunReport
    let host: RunnerActivity
    let managed: any MacList
    let open: (HostPane) -> Void

    var body: some View {
        let active = RunsByRunner(history.runs, inventory: inventory)
        Form {
            if let warning = history.warning {
                Label(warning, systemImage: "exclamationmark.triangle")
            }
            if !active.waiting.isEmpty {
                Section("Waiting for a Runner") {
                    ForEach(active.waiting) { runRow($0) }
                }
            }
            if !active.unidentified.isEmpty {
                Section("Runner Not Identified") {
                    ForEach(active.unidentified) { runRow($0, runner: $0.runner) }
                }
            }
            ForEach(inventory) { mac in
                Section { runnerRows(mac, runs: active.byRunner[mac.name] ?? []) }
            }
        }.formStyle(.grouped)
    }

    private func runRow(_ run: HostRun, runner: String? = nil) -> some View {
        let description = [run.state.rawValue.capitalized, run.title, run.project, "from \(run.dashboard)", runner.map { "on \($0)" }]
            .compactMap { $0 }.joined(separator: " · ")
        return LabeledContent {
            Text(run.requestedAt, style: .timer).monospacedDigit()
        } label: {
            Text(description).lineLimit(1).help(description)
        }
    }

    @ViewBuilder private func runnerRows(_ mac: RunnerMacStatus, runs: [HostRun]) -> some View {
        let activity = mac.id.map { managed.runnerActivity(of: $0, sample: mac) } ?? host
        LabeledContent {
            Text(activity.title).foregroundStyle(.secondary)
        } label: {
            Label(mac.name, systemImage: "desktopcomputer").font(.headline)
        }
        if activity.connection != .online, let reason = mac.slots.reason, reason != activity.title {
            ErrorText(reason)
        }
        if let warning = activity.report?.runnerServiceWarning {
            Label(warning, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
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
