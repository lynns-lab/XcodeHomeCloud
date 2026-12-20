import SwiftUI

/// Turning off Manager starts a pairing window. Turning it back on cancels the wait
/// or asks for confirmation before ending an existing pairing.
@MainActor
struct MacRolesSection: View {
    let service: HostSettingsModel
    private var management: HostManagement { service.management }
    private var canStopHosting: Bool { service.canAllowManagement && management.pairingWindow == nil }
    @State private var isConfirmingStop = false

    var body: some View {
        let isHost = management.manager == nil && management.pairingWindow?.role != .manager
        let isRunner = !service.isPaused
        let managedMacCount = service.managedMacs.macs.count
        Section {
            Toggle(isOn: Binding(get: { isHost }, set: setHost)) {
                Text("Manager")
                Text("Signs in to GitHub, registers runners, and assigns runs to them.")
            }
            // Remove all managed runners before turning off Manager.
            .disabled(management.isStoppingManagement || (isHost && !canStopHosting))
            .accessibilityIdentifier("host-role")
            if let manager = management.manager {
                LabeledContent("Managed by") {
                    Text(manager.name)
                    if let mismatch = management.versionMismatches[manager.id] {
                        StatusDetails(title: "Update required", messages: [
                            "\(mismatch.explanation(of: manager.name, for: .thisMac)) Until then, \(manager.name) cannot manage this Mac."
                        ])
                    }
                }
            } else if let window = management.pairingWindow, window.role == .manager {
                PairingWindowRows(management: management, window: window)
            } else {
                if managedMacCount > 0 {
                    Text("Remove \(managedMacCount == 1 ? "the managed runner" : "all \(managedMacCount) managed runners") before turning off Manager.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            PairingMessages(management: management, role: .manager)
            if let message = service.managedMacs.pairingMessage { ErrorText(message) }
            Toggle(isOn: Binding(get: { isRunner }, set: { service.setPaused(!$0) })) {
                Text("Runner")
                Text("Runs jobs on this Mac.")
            }
            .accessibilityIdentifier("runner-role")
            if !isRunner {
                Text("This Mac is paused. Runner services stop when their jobs finish. Runners stay registered and appear offline on GitHub.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error = service.pauseError { ErrorText(error) }
        } header: {
            Text("This Mac · Roles")
        } footer: {
            Text("This Mac can be both a manager and a runner. Turning off Manager lets you pair this Mac with a manager on the same local network. Each Mac saves the pairing in its Keychain.")
        }
        .confirmationDialog(
            "Stop management by \(management.manager?.name ?? "the manager")?", isPresented: $isConfirmingStop
        ) {
            Button("Stop Management", role: .destructive) { Task { await management.stopManagement() } }
        } message: {
            Text(management.stopManagementConsequence)
        }
    }

    private func setHost(_ isHost: Bool) {
        if !isHost {
            if canStopHosting { management.allowManagement() }
        } else if management.manager != nil {
            // Only an existing pairing needs confirmation.
            isConfirmingStop = true
        } else {
            management.cancelPairing()
        }
    }
}

/// The dashboards that show this Mac, in its settings.
@MainActor
struct HostDashboardsSection: View {
    let management: HostManagement
    @State private var removing: HostPairing?

    var body: some View {
        Section {
            ForEach(management.dashboards) { dashboard in
                LabeledContent(dashboard.name) {
                    if let mismatch = management.versionMismatches[dashboard.id] {
                        StatusDetails(title: "Update required", messages: [
                            "\(mismatch.explanation(of: dashboard.name, for: .thisMac)) Until then, \(dashboard.name) cannot show this Mac."
                        ])
                    }
                    Button("Remove…", role: .destructive) { removing = dashboard }
                        .accessibilityIdentifier("remove-dashboard")
                }
            }
            if let window = management.pairingWindow, window.role == .dashboard {
                PairingWindowRows(management: management, window: window)
            } else {
                LabeledContent {
                    Button("Allow Dashboard…") { management.allowDashboard() }
                        .disabled(management.pairingWindow != nil)
                        .accessibilityIdentifier("allow-dashboard")
                } label: {
                    Text(management.dashboardLabel)
                }
            }
            PairingMessages(management: management, role: .dashboard)
        } header: {
            Text("Dashboards")
        } footer: {
            Text("A paired dashboard can show this Mac and change its settings without signing in to GitHub or registering runners.")
        }
        .confirmationDialog(
            "Remove \(removing?.name ?? "the dashboard")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { dashboard in
            Button("Remove", role: .destructive) { management.removeDashboard(dashboard.id) }
        } message: { dashboard in
            Text(management.removalConsequence(of: dashboard))
        }
    }
}

private struct PairingMessages: View {
    let management: HostManagement
    let role: PairingRole

    var body: some View {
        if let message = management.pairingMessage(for: role) {
            Text(message).font(.callout).foregroundStyle(.secondary)
        }
        if let error = management.errorMessage(for: role) { ErrorText(error) }
    }
}

/// The Mac that asks to pair while this Mac waits, for a manager or a dashboard.
@MainActor
struct PairingWindowRows: View {
    let management: HostManagement
    let window: HostManagement.PairingWindow

    var body: some View {
        if let request = window.request, let code = request.code {
            LabeledContent(question(from: request.requesterName)) { PairingCode(code) }
            if request.isAllowed {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting for you to choose Pair on \(request.requesterName)…").foregroundStyle(.secondary)
                }
            } else {
                Text("Allow only if \(request.requesterName) shows the same code. A different code means that another device asked.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Don't Allow") { management.refusePairing() }
                        .accessibilityIdentifier("refuse-pairing")
                    Button("Allow") { management.allowPairing() }
                        .accessibilityIdentifier("allow-pairing")
                }
            }
        } else if let request = window.request {
            HStack {
                ProgressView().controlSize(.small)
                Text("Connecting to \(request.requesterName)…").foregroundStyle(.secondary)
            }
        } else {
            LabeledContent(window.role == .manager ? "Waiting for a manager" : "Waiting for a dashboard") {
                Text(window.expiresAt, style: .timer).monospacedDigit()
            }
            Text(instruction).font(.callout).foregroundStyle(.secondary)
            HStack {
                Spacer()
                Button("Cancel") { management.cancelPairing() }
            }
        }
    }

    private func question(from requesterName: String) -> String {
        switch window.role {
        case .manager: "\(requesterName) asks to manage this Mac"
        case .dashboard: "\(requesterName) asks to show this Mac"
        }
    }

    private var instruction: String {
        switch window.role {
        case .manager: "On the manager, choose Add Runner… in All Runners and select \(HostPane.macName)."
        case .dashboard: "On the dashboard, choose Pair Manager… and select \(HostPane.macName)."
        }
    }
}

extension VersionMismatch {
    /// Which Mac runs the older version of the app, and so has to be updated.
    ///
    /// - Parameters:
    ///   - macName: The Mac that this mismatch describes.
    ///   - other: The Mac that connects to it or lists it.
    func explanation(of macName: String, for other: MacReference) -> String {
        switch self {
        case .older: "\(macName) runs an older version of XcodeHomeRunner. Update it to the version on \(other.object)."
        case .newer: "\(macName) runs a newer version of XcodeHomeRunner. Update \(other.object) to that version."
        }
    }
}
