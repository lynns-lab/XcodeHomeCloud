import DistributionKit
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
                do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
            }
        }
        .task(id: model.refresh) {
            while !Task.isCancelled {
                await readRuns()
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
                    let samples = await managed.readRunnerSlots()
                    guard !Task.isCancelled else { return }
                    model.runnerSamples = samples
                    _ = await refresh
                    do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
                }
            }
            .task {
                while !Task.isCancelled {
                    var report = await host.operations.history.report()
                    guard !Task.isCancelled else { return }
                    report.distributions = host.distribution.history(settings: host)
                    if let warning = host.distribution.issue {
                        report.warning = [report.warning, warning].compactMap { $0 }.joined(separator: " ")
                    }
                    history = report
                    do { try await Task.sleep(for: PairedMacs.settingsInterval) } catch { return }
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
        func add(_ row: Row, on runner: String?, runnerID: HostPairing.ID? = nil, queued: Bool = false) {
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
        // Building includes the wait for capacity. The host records the runner only after the archive finishes.
        for run in history.distributions ?? [] where run.stage == .building {
            let action = run.plan.delivery == .archive ? "Archive" : "TestFlight archive"
            let title = "\(action) · \(run.plan.version) · \(run.plan.environment.repository)"
            add(Row(id: .distribution(run.id), title: title, requestedAt: run.created), on: run.runner)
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
        let active = RunsByRunner(history, inventory: inventory)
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
            Text(run.requestedAt, style: .timer).monospacedDigit()
        } label: {
            Text(run.title).lineLimit(1).help(run.title)
        }
    }

    @ViewBuilder private func runnerRows(_ mac: RunnerMacStatus, runs: [RunsByRunner.Row]) -> some View {
        let activity = mac.id.map { managed.runnerActivity(of: $0, sample: mac) } ?? host
        let status = activity.status
        LabeledContent {
            Text(activity.title).foregroundStyle(.secondary)
        } label: {
            Label(mac.name, systemImage: "desktopcomputer").font(.headline)
        }
        if let warning = status.warning {
            Label(warning, systemImage: status.symbol).foregroundStyle(Color(nsColor: status.color))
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
