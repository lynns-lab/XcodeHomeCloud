import AppKit
import ComputeKit
import SwiftUI
import XcodeRunnerKit

struct ErrorText: View {
    let message: String

    init(_ message: String) { self.message = message }

    var body: some View {
        Text(message).foregroundStyle(.red).font(.callout).textSelection(.enabled)
    }
}

/// A Mac's host status and Xcode job counts.
@MainActor
struct HostStatusRows: View {
    let settings: HostSettingsReport

    var body: some View {
        let reason = settings.runnerUnavailableReason
        let status = settings.overviewStatus
        LabeledContent("Host") {
            Label {
                Text(settings.stateTitle)
            } icon: {
                Image(systemName: status.symbol).foregroundStyle(Color(nsColor: status.color))
            }
        }
        if let warning = status.warning { ErrorText(warning) }
        if let reason { ErrorText(reason) }
        if let simulator = settings.poolStatus, !settings.workloadStatuses.isEmpty {
            count("Simulator jobs", simulator)
            if let macOS = settings.workloadStatuses[RunnerWorkload.macOS.rawValue] { count("macOS builds and tests", macOS) }
            if let checks = settings.workloadStatuses[RunnerWorkload.checks.rawValue] { count("Short checks", checks) }
        } else {
            LabeledContent("Xcode jobs") { Text(settings.jobSummary).monospacedDigit() }
        }
        if reason == nil {
            Text(settings.admissionMessage).font(.callout).foregroundStyle(.secondary)
        }
        if let error = settings.storageError, error != reason { ErrorText(error) }
        if let error = settings.poolError, error != reason { ErrorText(error) }
    }

    private func count(_ label: LocalizedStringKey, _ status: HostExecutionPool.Status) -> some View {
        LabeledContent(label) {
            Text(RunnerSlots.Workload.summary(limit: status.configuration.maximumConcurrentJobs,
                                              active: status.activeJobCount, waiting: status.waitingJobCount))
                .monospacedDigit()
        }
    }
}

@MainActor
extension HostSettingsReport {
    // A paused Mac runs as its person chose, so it does not look like a host that needs attention.

    /// The host's state, as the panes and the sidebar name it.
    var stateTitle: String { showsPaused ? "Paused" : hostState.rawValue }
    var stateSymbol: String { showsPaused ? "pause.circle.fill" : hostState.systemImage }
    var stateTint: NSColor { showsPaused ? .secondaryLabelColor : hostState.tint }

    var overviewStatus: SidebarRow.Status {
        if let warning = runnerSlots.capacityWarning { return .needsAttention(warning) }
        return .init(symbol: stateSymbol, color: stateTint)
    }

    var runnerUnavailableReason: String? {
        guard runnerSlots.state == "unknown" || runnerSlots.state == "unavailable",
              runnerSlots.reason != stateTitle else { return nil }
        return runnerSlots.activity
    }

    var runnerServiceWarning: String? {
        if runnerScanError != nil { return "Could not check GitHub runners." }
        let count = runners.count(where: \.needsAttention)
        guard count > 0 else { return nil }
        return count == 1 ? "1 GitHub runner needs attention." : "\(count) GitHub runners need attention."
    }
}

private extension RunnerSlots {
    var capacityWarning: String? {
        state == "unknown" ? "Could not check runner capacity." : nil
    }
}

private extension PublicRunnerStatus {
    var needsAttention: Bool {
        guard state != .offline else { return false }
        return state == .failed || details?.slots?.contains { $0.state == .failed } == true
    }
}

private extension SidebarRow.Status {
    static func needsAttention(_ warning: String?) -> Self {
        .init(symbol: HostState.needsAttention.systemImage, color: HostState.needsAttention.tint, warning: warning)
    }
}

extension RunnerSettingsRow {
    var needsAttention: Bool {
        configurationError != nil || [.failed, .stopped, .individualService].contains(state)
    }
}

/// The title uses the live sample, then the online settings report, then the connection.
/// A saved pause can mask a startup problem, so the reported host state takes precedence over "Paused".
/// The icon prioritizes connection problems, then capacity, runner and VM warnings, host state,
/// pause and normal operation. The warning explains what the title leaves out.
@MainActor
struct RunnerActivity {
    let sample: RunnerMacStatus?
    let report: HostSettingsReport?
    var connection: PairedMacs.Status = .online

    private var slots: RunnerSlots? { sample?.slots ?? report?.runnerSlots }
    private var vm: PublicRunnerStatus? { sample?.publicVM ?? report?.publicVM }

    private var nativeTitle: String {
        guard let slots else { return connection.title }
        if slots.state == "paused", let report, report.hostState != .running { return report.stateTitle }
        return slots.activity
    }

    var title: String {
        let dedicated = sample?.isDedicatedVM == true
        guard let vm else { return nativeTitle }
        let paused = slots?.state == "paused"
        let draining = paused || vm.details?.isPaused == true || vm.details?.vmCount == 0
        let finishing = draining ? report?.activeVMJobs ?? 0 : 0
        let showsCapacity = finishing == 0 && !paused && vm.state != .offline && (vm.details?.vmCount ?? 0) > 0
        let nativeDisabled = showsCapacity && slots?.state == "busy" && slots?.limit == 0
            && slots?.active == 0 && slots?.waiting == 0
        let showsVMState = dedicated || nativeDisabled

        var parts: [String] = []
        if !dedicated { parts.append(nativeDisabled ? "Native jobs disabled" : nativeTitle) }
        if showsVMState { parts.append(vm.state.rawValue) }
        let showFailure = vm.needsAttention && !(showsVMState && vm.state == .failed)
        if showFailure { parts.append("VM needs attention") }
        if finishing > 0 {
            parts.append(finishing == 1 ? "1 VM job finishing" : "\(finishing) VM jobs finishing")
        } else if showsCapacity {
            let ready = vm.readyCount
            if !showFailure || ready > 0 { parts.append(ready == 1 ? "1 VM ready" : "\(ready) VMs ready") }
        }
        return parts.joined(separator: " · ")
    }

    var status: SidebarRow.Status {
        func warning(_ message: String) -> String? { message == nativeTitle ? nil : message }

        if connection != .online {
            let reason = if case .unreachable(let message) = connection { message } else { connection.title }
            return .init(symbol: connection.systemImage, color: connection.tint, warning: warning(reason))
        }
        let vmWarning = vm?.needsAttention == true ? "A public VM needs attention." : nil
        let warnings = [slots?.capacityWarning, report?.runnerServiceWarning, vmWarning].compactMap { $0 }
        if !warnings.isEmpty || (report?.hostState == .running && slots?.state == "unavailable") {
            return .needsAttention(warnings.isEmpty ? nil : warnings.joined(separator: " "))
        }
        if let report, report.hostState != .running {
            return .init(symbol: report.stateSymbol, color: report.stateTint, warning: warning(report.stateTitle))
        }
        if slots?.state == "paused" || (sample?.isDedicatedVM == true && vm?.state == .paused) {
            return .init(symbol: "pause.circle.fill", color: .secondaryLabelColor)
        }
        return .init(symbol: connection.systemImage, color: connection.tint)
    }
}

private extension HostState {
    var systemImage: String {
        switch self {
        case .running: "checkmark.circle.fill"
        case .starting, .preparingStorage: "circle.dotted"
        case .waitingForStorage, .stillPreparingStorage: "clock"
        case .needsAttention: "exclamationmark.triangle.fill"
        case .stopping: "stop.circle"
        // A state of a newer version.
        default: "circle"
        }
    }

    var tint: NSColor {
        switch self {
        case .running: .systemGreen
        case .waitingForStorage: .systemOrange
        case .needsAttention: .systemRed
        default: .secondaryLabelColor
        }
    }
}

/// Whether a paired Mac answers and, while it does not, when its settings were last read.
@MainActor
struct MacConnectionRows: View {
    let connection: MacConnection

    var body: some View {
        LabeledContent("Connection") {
            Label {
                Text(connection.status.title)
            } icon: {
                Image(systemName: connection.status.systemImage).foregroundStyle(Color(nsColor: connection.status.tint))
            }
        }
        switch connection.status {
        case .notFound:
            Text("\(connection.macName) appears here while XcodeHomeRunner runs on it and \(sameNetwork). \(endedElsewhere)")
                .font(.callout).foregroundStyle(.secondary)
        case .rejected:
            Text("\(connection.macName) no longer accepts \(connection.pairedWith.object). Remove it, then pair again.")
                .font(.callout).foregroundStyle(.secondary)
        case .incompatible(let mismatch):
            Text("\(mismatch.explanation(of: connection.macName, for: connection.pairedWith)) The pairing is kept, and the Macs connect again after the update.")
                .font(.callout).foregroundStyle(.secondary)
        case .unreachable(let message): ErrorText(message)
        case .checking, .online: EmptyView()
        }
        if let readAt = connection.settingsReadAt {
            LabeledContent("Settings last read") { Text(readAt, format: .dateTime) }
        }
        if let message = connection.message { ErrorText(message) }
    }

    /// Where the Mac has to be for the Mac that is paired with it to find it.
    private var sameNetwork: String {
        connection.pairedWith.name.map { "it is on the same local network as \($0)" } ?? "both Macs are on the same local network"
    }

    /// What to do here when the pairing was ended on the other Mac.
    private var endedElsewhere: String {
        switch connection.role {
        case .manager: "If you chose Stop Management on \(connection.macName), remove it here."
        case .dashboard: "If you removed this Mac under Dashboards on \(connection.macName), remove it here."
        }
    }
}

extension PairedMacs.Status {
    var title: String {
        switch self {
        case .notFound: "Not found on the local network"
        case .checking: "Checking…"
        case .online: "Connected"
        case .rejected: "Pairing no longer applies"
        case .incompatible: "Runs another version"
        case .unreachable: "Not responding"
        }
    }

    var systemImage: String {
        switch self {
        case .notFound: "questionmark.circle"
        case .checking: "circle.dotted"
        case .online: "checkmark.circle.fill"
        case .rejected, .incompatible, .unreachable: "exclamationmark.triangle.fill"
        }
    }

    var tint: NSColor {
        switch self {
        case .online: .systemGreen
        case .incompatible, .unreachable: .systemOrange
        case .rejected: .systemRed
        case .notFound, .checking: .secondaryLabelColor
        }
    }
}

/// A pairing code, grouped for reading aloud and comparing.
struct PairingCode: View {
    let code: String

    init(_ code: String) { self.code = code }

    var body: some View {
        Text("\(code.prefix(3)) \(code.suffix(3))")
            .font(.title2.monospacedDigit())
            .foregroundStyle(.primary)
            .textSelection(.enabled)
            .accessibilityIdentifier("pairing-code")
    }
}
