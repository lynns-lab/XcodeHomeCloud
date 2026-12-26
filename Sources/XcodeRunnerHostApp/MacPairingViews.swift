import SwiftUI

/// A problem can appear or clear without inserting a row above the controls.
struct GeneralSectionHeader: View {
    let title: LocalizedStringKey
    let messages: [String]

    var body: some View {
        LabeledContent {
            if let first = messages.first { StatusDetails(title: first, messages: messages) }
        } label: {
            Text(title).bold()
        }
    }
}

/// Turning off Coordinator starts a pairing window. Turning it back on cancels the wait
/// or asks for confirmation before ending an existing pairing.
@MainActor
struct MacRoleRows: View {
    let service: HostSettingsModel
    private var management: HostManagement { service.management }
    private var canStopHosting: Bool { service.canAllowManagement && management.pairingWindow == nil }
    @State private var isConfirmingStop = false

    var body: some View {
        let isHost = management.coordinator == nil && management.pairingWindow?.role != .coordinator
        let isRunner = !service.savedPaused
        let managedMacCount = service.managedMacs.macs.count
        Toggle("Coordinator", isOn: Binding(get: { isHost }, set: setHost))
            .disabled(management.isStoppingManagement || (isHost && !canStopHosting))
            .accessibilityIdentifier("host-role")
            .confirmationDialog(
                "Stop management by \(management.coordinator?.name ?? "the coordinator")?", isPresented: $isConfirmingStop
            ) {
                Button("Stop Management", role: .destructive) { Task { await management.stopManagement() } }
            } message: {
                Text(management.stopManagementConsequence)
            }
        if let window = management.pairingWindow, window.role == .coordinator {
            PairingWindowRows(management: management, window: window)
        } else if managedMacCount > 0 {
            Text("Remove \(managedMacCount == 1 ? "the managed runner" : "all \(managedMacCount) managed runners") before turning off Coordinator.")
                .font(.callout).foregroundStyle(.secondary)
        }
        Toggle("Runner", isOn: Binding(get: { isRunner }, set: { service.setPaused(!$0) }))
            .accessibilityIdentifier("runner-role")
    }

    private func setHost(_ isHost: Bool) {
        if !isHost {
            if canStopHosting { management.allowManagement() }
        } else if management.coordinator != nil {
            // Only an existing pairing needs confirmation.
            isConfirmingStop = true
        } else {
            management.cancelPairing()
        }
    }
}

/// The paired Macs that show this Mac, in its settings.
@MainActor
struct HostClientsSection: View {
    let management: HostManagement
    @State private var removing: HostPairing?

    var body: some View {
        Section {
            ForEach(management.clients) { client in
                LabeledContent(client.name) {
                    if management.coordinator == nil {
                        Text(management.isAdmin(client) ? "Admin" : "Developer")
                    }
                    if let mismatch = management.versionMismatches[client.id] {
                        StatusDetails(title: "Update required", messages: [
                            "\(mismatch.explanation(of: client.name, for: .thisMac)) Until then, \(client.name) cannot show this Mac."
                        ])
                    }
                    Button("Remove…", role: .destructive) { removing = client }
                        .accessibilityIdentifier("remove-client")
                }
            }
            if let window = management.pairingWindow, window.role == .client {
                PairingWindowRows(management: management, window: window)
            } else {
                Button("Allow Pairing…") { management.allowClient() }
                    .disabled(management.pairingWindow != nil)
                    .accessibilityIdentifier("allow-client")
            }
        } header: {
            GeneralSectionHeader(title: "Paired Macs", messages: [
                management.pairingMessage(for: .client), management.errorMessage(for: .client)
            ].compactMap { $0 })
        }
        .confirmationDialog(
            "Remove \(removing?.name ?? "the paired Mac")?",
            isPresented: Binding(get: { removing != nil }, set: { if !$0 { removing = nil } }), presenting: removing
        ) { client in
            Button("Remove", role: .destructive) { management.removeClient(client.id) }
        } message: { client in
            Text(management.removalConsequence(of: client))
        }
    }
}

/// The Mac that asks to pair while this Mac waits, for a coordinator or a paired Mac.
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
                    Text("Waiting for the other Mac to confirm…").foregroundStyle(.secondary)
                }
            } else {
                if request.access == .admin {
                    Text("An Admin can edit keys, change runner settings and grant Admin access to other Macs.")
                }
                Text("On the Mac where you started pairing, enter this code. If it already shows a code, choose Pair only if the codes match. Then choose Allow here.")
                    .font(.callout).foregroundStyle(.secondary)
                HStack {
                    Spacer()
                    Button("Don't Allow") { management.refusePairing() }
                        .accessibilityIdentifier("refuse-pairing")
                    Button(request.access == .admin ? "Allow Admin Access" : "Allow") { management.allowPairing() }
                        .accessibilityIdentifier("allow-pairing")
                }
            }
        } else if let request = window.request {
            HStack {
                ProgressView().controlSize(.small)
                Text("Connecting to \(request.requesterName)…").foregroundStyle(.secondary)
            }
        } else {
            LabeledContent(window.role == .coordinator ? "Waiting for a coordinator" : "Waiting for another Mac") {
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
        case .coordinator: "\(requesterName) asks to manage this Mac"
        case .client: "\(requesterName) requests \(window.request?.access.title ?? "") access"
        }
    }

    private var instruction: String {
        switch window.role {
        case .coordinator: "On the coordinator, choose Add Runner… in All Runners and select \(HostPane.macName)."
        case .client: "On the paired Mac, choose Pair Coordinator… and select \(HostPane.macName)."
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
