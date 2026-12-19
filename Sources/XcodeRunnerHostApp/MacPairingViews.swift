import SwiftUI

/// This Mac's roles, in its settings: a host, a runner, or both. A Mac that is no host is managed by a host on another
/// Mac, so turning the role off pairs this Mac with that host, and turning it on again ends the pairing.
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
                Text("Host")
                Text("Signs in to GitHub and registers runners, for this Mac and for the Macs that it manages.")
            }
            // A host that manages Macs stays one until they are removed.
            .disabled(isHost && !canStopHosting)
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
                    Text("This Mac manages \(managedMacCount == 1 ? "1 Mac" : "\(managedMacCount) Macs"). Remove them to turn this off.")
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
                Text("This Mac is paused. Its runner services stop after the jobs that they run, and its runners stay registered and appear offline on GitHub.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if let error = service.pauseError { ErrorText(error) }
        } header: {
            Text("This Mac · Roles")
        } footer: {
            Text("A Mac can be both. One that is no host runs the jobs of a host on another Mac on the local network, which pairs with it here. Each Mac keeps the pairing in its Keychain.")
        }
        .confirmationDialog(
            "Stop management by \(management.manager?.name ?? "the host")?", isPresented: $isConfirmingStop
        ) {
            Button("Stop Management", role: .destructive) { management.stopManagement() }
        } message: {
            Text(management.stopManagementConsequence)
        }
    }

    private func setHost(_ isHost: Bool) {
        if !isHost {
            if canStopHosting { management.allowManagement() }
        } else if management.manager != nil {
            // Ending a host's management needs a confirmation, and ending a wait does not.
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
                    Text(management.dashboards.isEmpty ? "Not shown on another Mac" : "Add another dashboard")
                }
            }
            PairingMessages(management: management, role: .dashboard)
        } header: {
            Text("Dashboards")
        } footer: {
            Text("A Mac that opens XcodeHomeRunner without installing a host can show this Mac and change its settings. It does not register runners or sign in to GitHub.")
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

/// The Mac that asks to pair while this Mac waits, for a managing Mac or a dashboard.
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
            LabeledContent(window.role == .manager ? "Waiting for a host" : "Waiting for a dashboard") {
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
        case .manager: "On the host, choose Add Mac… in Settings and select \(HostPane.macName)."
        case .dashboard: "On the other Mac, open the dashboard, choose Pair Host…, and select \(HostPane.macName)."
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
