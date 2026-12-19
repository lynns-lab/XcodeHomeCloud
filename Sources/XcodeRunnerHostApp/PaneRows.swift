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
        if let message = settings.admissionMessage {
            Text(message).font(.callout).foregroundStyle(.secondary)
        }
        if let error = settings.storageError, error != reason { ErrorText(error) }
        if let error = settings.poolError, error != reason { ErrorText(error) }
    }

    private func count(_ label: LocalizedStringKey, _ status: HostExecutionPool.Status) -> some View {
        LabeledContent(label) {
            Text(RunnerSlots.Workload.summary(limit: status.configuration.maximumConcurrentJobs,
                                              active: status.activeJobCount, waiting: status.waitingJobCount,
                                              sharedVMJobs: status.sharedVMJobs))
                .monospacedDigit()
        }
    }
}

@MainActor
extension HostSettingsReport {
    // A paused Mac runs as its person chose, so it does not look like a host that needs attention.

    /// The service state shown in the Mac's pane.
    var stateTitle: String { showsPaused ? "Paused" : hostState.rawValue }
    var stateSymbol: String { showsPaused ? "pause.circle.fill" : hostState.systemImage }
    var stateTint: NSColor { showsPaused ? .secondaryLabelColor : hostState.tint }

    var overviewStatus: RunnerStatus {
        if poolError != nil || runnerSlots.poolNeedsSetup || (hostState == .running && runnerSlots.state == "unavailable") {
            return .needsAttention(nil)
        }
        if let warning = runnerSlots.capacityWarning(in: self) { return .needsAttention(warning) }
        return .init(symbol: stateSymbol, color: stateTint)
    }

    var runnerUnavailableReason: String? {
        guard runnerSlots.state == "unknown" || runnerSlots.state == "unavailable",
              !runnerSlots.poolNeedsSetup, !runnerSlots.isChecking(in: self),
              runnerSlots.reason != stateTitle else { return nil }
        if runnerSlots.repeatsPoolError(poolError) { return nil }
        return runnerSlots.activity
    }

    var runnerServiceWarning: String? {
        if runnerScanError != nil { return "Could not check GitHub runners." }
        let count = runners.count(where: \.needsAttention)
        guard count > 0 else { return nil }
        return count == 1 ? "1 GitHub runner needs attention." : "\(count) GitHub runners need attention."
    }

    fileprivate var jobWarnings: [String] {
        var warnings = [runnerServiceWarning, vmError].compactMap { $0 }
        if vmSetup != nil, (poolStatus?.configuration.vmCount ?? 0) > 0 {
            warnings.append("Set Public VMs to Off and save before setting up a new image.")
        }
        if let xcodeError { warnings.append(xcodeError) }
        else if savedXcodeIsMissing { warnings.append("The saved Xcode is no longer installed.") }
        if let buildServiceError { warnings.append(buildServiceError) }
        else if savedBuildServiceIsMissing { warnings.append("The saved build service is missing.") }
        if jobOptionsReadError != nil { warnings.append("Could not read job defaults.") }
        return warnings
    }
}

private extension RunnerSlots {
    // The wire format uses "unknown" for a pending read, an unconfigured pool and a failed read.
    func isChecking(in report: HostSettingsReport?) -> Bool {
        state == "unknown" && report?.hasLoadedPoolStatus == false && reason == "No runner slot report."
    }

    var poolNeedsSetup: Bool { state == "unknown" && reason == "No pool status." }

    func repeatsPoolError(_ error: String?) -> Bool {
        // The settings report adds context to the same underlying error returned by the slot probe.
        guard state == "unknown", let reason, let error else { return false }
        return error == reason || error.hasSuffix(": \(reason)")
    }

    func capacityWarning(in report: HostSettingsReport?) -> String? {
        guard state == "unknown", !isChecking(in: report) else { return nil }
        return poolNeedsSetup ? HostSettingsReport.poolSetupMessage : "Could not check runner capacity."
    }
}

private extension PublicRunnerStatus {
    var waitsForMemory: Bool {
        state == .waitingForMemory || details?.slots?.contains { $0.state == .waitingForMemory } == true
    }

    var needsAttention: Bool {
        guard state != .offline else { return false }
        return state == .failed || details?.slots?.contains { $0.state == .failed } == true
    }

    var warnings: [String] {
        guard state != .offline else { return [] }
        var warnings = needsAttention ? ["A public VM needs attention."] : []
        for repository in details?.repositories ?? [] {
            if let error = repository.error { warnings.append("\(repository.fullName): \(error)") }
        }
        return warnings
    }
}

struct RunnerStatus: Equatable {
    let symbol: String
    let color: NSColor
    var warning: String?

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
/// Status flags connection problems and failures that can prevent jobs from starting or finishing.
/// Warnings exclude pending checks, errors limited to editing settings and deferred cleanup.
@MainActor
struct RunnerActivity {
    let sample: RunnerMacStatus?
    let report: HostSettingsReport?
    var connection: PairedMacs.Status = .online
    var relayIsOnline = true

    private var slots: RunnerSlots? { sample?.slots ?? report?.runnerSlots }
    private var vm: PublicRunnerStatus? { sample?.publicVM ?? report?.publicVM }

    private var draining: Bool {
        slots?.state == "paused" || vm?.details?.isPaused == true || vm?.details?.vmCount == 0
    }

    private var finishing: Int { draining ? report?.activeVMJobs ?? 0 : 0 }

    private var nativeTitle: String {
        guard let slots else { return connection.title }
        if slots.state == "paused", let report, report.hostState != .running { return report.stateTitle }
        if slots.isChecking(in: report) { return PairedMacs.Status.checking.title }
        if slots.poolNeedsSetup { return "Execution pool not configured" }
        if let error = report?.poolError, slots.repeatsPoolError(error) { return error }
        return slots.activity(includingSharedVMs: finishing == 0)
    }

    var title: String {
        let dedicated = sample?.isDedicatedVM == true
        guard let vm else { return nativeTitle }
        if vm.state == .offline { return dedicated ? vm.state.rawValue : nativeTitle }
        let showsCapacity = finishing == 0 && slots?.state != "paused" && (vm.details?.vmCount ?? 0) > 0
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
        } else if showsCapacity, vm.details?.slots?.isEmpty == false {
            let ready = vm.readyCount
            if !showFailure || ready > 0 { parts.append(ready == 1 ? "1 VM ready" : "\(ready) VMs ready") }
        }
        return parts.joined(separator: " · ")
    }

    private var resourceWarnings: [String] {
        guard connection == .online, relayIsOnline else { return [] }
        let onlineVM = vm.flatMap { $0.state == .offline ? nil : $0 }
        let metrics = report == nil ? onlineVM?.details?.hostSample : report?.resourceSample
        var warnings: [String] = []
        if metrics?.memory?.pressure == 4 {
            warnings.append("Memory pressure is critical. Close unused apps on the runner.")
        }

        func checkStorage(_ name: String, freeBytes: Int64?) {
            // Leave room for a compiler cache the size of the public VM's 16G cache disk.
            guard let freeBytes, freeBytes < 16_000_000_000 else { return }
            let free = freeBytes.formatted(.byteCount(style: .decimal, spellsOutZero: false))
            warnings.append("\(name) is low on space (\(free) free). Remove unused files.")
        }
        checkStorage("Job storage", freeBytes: report?.jobStorageFreeBytes)
        if let details = onlineVM?.details, details.volumeUUID == nil || details.volumeUUID != report?.jobStorageVolumeUUID {
            checkStorage("Public VM storage", freeBytes: details.volumeFreeBytes)
        }
        if onlineVM?.waitsForMemory == true {
            warnings.append("A public VM is waiting for memory. It will retry automatically.")
        }
        return warnings
    }

    private var disconnected: Bool { connection != .online && connection != .checking }

    private var warnings: [String] {
        var warnings: [String] = []
        func add(_ message: String?) {
            if let message, !warnings.contains(message) { warnings.append(message) }
        }
        if disconnected {
            if case .unreachable(let reason) = connection { add(reason) }
            else { add(connection.title) }
        } else {
            add(report?.poolError ?? slots?.capacityWarning(in: report))
        }
        for message in report?.jobWarnings ?? [] { add(message) }
        for message in vm?.warnings ?? [] { add(message) }
        for message in resourceWarnings { add(message) }
        if let slots, slots.state == "unavailable", sample?.isDedicatedVM != true,
           report?.hostState == .running || (report == nil && connection == .online) {
            add(slots.activity)
        }
        return warnings
    }

    /// The sidebar shows only the Mac's name, so it needs reasons that All Runners includes in the activity title.
    var sidebarStatus: RunnerStatus? {
        guard connection != .checking else { return nil }
        var messages = warnings
        let needsAttention = !messages.isEmpty
        if let report, report.hostState == .waitingForStorage || report.hostState == .needsAttention {
            let reason = report.storageError ?? report.stateTitle
            if !messages.contains(reason) { messages.append(reason) }
        }
        guard !messages.isEmpty else { return nil }
        return status(needsAttention: needsAttention, warning: messages.joined(separator: " "))
    }

    var status: RunnerStatus {
        var messages = warnings
        let needsAttention = !messages.isEmpty
        let title = nativeTitle
        if let report, report.hostState != .running,
           report.hostState != .waitingForStorage || title != report.stateTitle {
            let reason = report.storageError ?? report.stateTitle
            if !messages.contains(reason) { messages.append(reason) }
        }
        messages.removeAll { $0 == title }
        let warning = messages.isEmpty ? nil : messages.joined(separator: " ")
        return status(needsAttention: needsAttention, warning: warning)
    }

    private func status(needsAttention: Bool, warning: String?) -> RunnerStatus {
        if disconnected { return .init(symbol: connection.systemImage, color: connection.tint, warning: warning) }
        if needsAttention { return .needsAttention(warning) }
        if let report, report.hostState != .running {
            return .init(symbol: report.stateSymbol, color: report.stateTint, warning: warning)
        }
        if slots?.state == "paused" || (sample?.isDedicatedVM == true && vm?.state == .paused) {
            return .init(symbol: "pause.circle.fill", color: .secondaryLabelColor)
        }
        let state: PairedMacs.Status = slots?.isChecking(in: report) == true ? .checking : connection
        return .init(symbol: state.systemImage, color: state.tint)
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
            if connection.viaManagement {
                Text("\(connection.macName) no longer accepts this Mac. \(endedElsewhere)")
                    .font(.callout).foregroundStyle(.secondary)
            } else {
                Text("\(connection.macName) no longer accepts \(connection.pairedWith.object). Remove it, then pair again.")
                    .font(.callout).foregroundStyle(.secondary)
            }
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
        case .dashboard where connection.viaManagement:
            "If you removed this runner on \(connection.macName), choose Stop Management in Settings on this Mac."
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
