import AppKit
import ComputeKit
import SwiftUI

struct ErrorText: View {
    let message: String

    init(_ message: String) { self.message = message }

    var body: some View {
        Text(message).foregroundStyle(.red).font(.callout).textSelection(.enabled)
    }
}

struct XcodeStorageWarning: View {
    let message: String
    let mac: MacReference

    var body: some View {
        ErrorText(message)
        Text(XcodeStorageAccess.instructions(on: mac)).font(.callout).foregroundStyle(.secondary).textSelection(.enabled)
        if mac.name == nil {
            Button("Open Privacy & Security…") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }
}

/// A Mac's service status.
@MainActor
struct HostStatusRows: View {
    let settings: HostSettingsReport

    var body: some View {
        let reason = settings.runnerUnavailableReason
        let status = settings.overviewStatus
        LabeledContent("Service") {
            Label {
                Text(settings.stateTitle)
            } icon: {
                Image(systemName: status.symbol).foregroundStyle(Color(nsColor: status.color))
            }
        }
        if let warning = status.warning { ErrorText(warning) }
        if let reason, reason != settings.storageError { ErrorText(reason) }
    }
}

@MainActor
extension HostSettingsReport {
    // A paused Mac runs as its person chose, so it does not look like a service that needs attention.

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

    var vmSetupWarning: String? {
        guard vmSetup != nil, (poolStatus?.configuration.vmCount ?? 0) > 0 else { return nil }
        return "Set Concurrent VMs to Off and save before setting up a new image."
    }

    fileprivate var jobWarnings: [String] {
        var warnings = [runnerServiceWarning, vmError, vmSetupWarning].compactMap { $0 }
        if let xcodeError { warnings.append(xcodeError) }
        else if savedXcodeIsMissing { warnings.append("The saved Xcode is no longer installed.") }
        if let xcodeStorageWarning { warnings.append(xcodeStorageWarning) }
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

    private var serviceWarning: String? {
        guard let report, report.hostState == .waitingForStorage || report.hostState == .needsAttention else { return nil }
        return report.storageError ?? report.stateTitle
    }

    var runnerDetail: String? {
        guard let slots, sample?.isDedicatedVM != true else { return nil }
        var parts: [String] = []
        // A saved pause can mask a service that is still starting.
        if let report, report.hostState != .running, slots.state == "unavailable" || slots.state == "paused" {
            if serviceWarning == nil { parts.append(report.stateTitle) }
        } else if slots.state == "paused" {
            parts.append("Paused")
        }
        if slots.workloads == nil, let active = slots.active, let limit = slots.limit, let waiting = slots.waiting {
            parts.append("\(active) of \(limit) in use")
            if waiting > 0 { parts.append("\(waiting) waiting") }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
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
            guard let freeBytes, freeBytes < RunnerStorageSample.lowSpaceBytes else { return }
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

    var sidebarStatus: RunnerStatus? {
        guard connection != .checking else { return nil }
        var messages = warnings
        let needsAttention = !messages.isEmpty
        if let serviceWarning, !messages.contains(serviceWarning) { messages.append(serviceWarning) }
        guard !messages.isEmpty else { return nil }
        let warning = messages.joined(separator: " ")
        if disconnected { return .init(symbol: connection.systemImage, color: connection.tint, warning: warning) }
        if !needsAttention, let report {
            return .init(symbol: report.stateSymbol, color: report.stateTint, warning: warning)
        }
        return .needsAttention(warning)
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

/// The connection row keeps its place when a paired Mac stops responding.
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
    }
}

extension MacConnection {
    var explanation: String? {
        switch status {
        case .notFound:
            "\(macName) appears here while XcodeHomeRunner runs on it and \(sameNetwork). \(endedElsewhere)"
        case .rejected:
            if viaManagement {
                "\(macName) no longer accepts this Mac. \(endedElsewhere)"
            } else {
                "\(macName) no longer accepts \(pairedWith.object). Remove it, then pair again."
            }
        case .incompatible(let mismatch):
            "\(mismatch.explanation(of: macName, for: pairedWith)) The pairing is kept, and the Macs connect again after the update."
        case .unreachable(let message): message
        case .checking, .online: nil
        }
    }

    /// Where the Mac has to be for the Mac that is paired with it to find it.
    private var sameNetwork: String {
        pairedWith.name.map { "it is on the same local network as \($0)" } ?? "both Macs are on the same local network"
    }

    /// What to do here when the pairing was ended on the other Mac.
    private var endedElsewhere: String {
        switch role {
        case .manager: "If you chose Stop Management on \(macName), remove it here."
        case .dashboard where viaManagement:
            "If you removed this runner on \(macName), choose Stop Management in General on this Mac."
        case .dashboard: "If you removed this Mac under Dashboards on \(macName), remove it here."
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
