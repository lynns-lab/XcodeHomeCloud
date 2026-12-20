import AppKit
import SwiftUI

/// The sheet that pairs with a Mac.
@MainActor
final class AddMacViewController: NSHostingController<AddMacView> {
    init(model: AddMacModel) {
        super.init(rootView: AddMacView(model: model))
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
struct AddMacView: View {
    @Bindable var model: AddMacModel

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if let confirmation = model.codeConfirmation {
                    codeSection(confirmation)
                } else if let mac = model.connectingMac {
                    Section {
                        HStack {
                            ProgressView().controlSize(.small)
                            Text("Connecting to \(mac.name)…").foregroundStyle(.secondary)
                        }
                    }
                } else {
                    macList
                    if let setup = model.thisMac {
                        ThisMacSection(setup: setup)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                if let error = model.errorMessage {
                    StatusDetails(title: "Pairing failed", messages: [error])
                }
                Spacer()
                Button("Cancel", role: .cancel) { model.cancel() }
                    .keyboardShortcut(.cancelAction)
                if let confirmation = model.codeConfirmation, !confirmation.isConfirmed {
                    Button("Pair") { model.confirmCode() }
                        .keyboardShortcut(.defaultAction)
                        .accessibilityIdentifier("confirm-pairing-code")
                } else if model.isChoosingMac {
                    Button("Continue") { model.pair() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(model.selection == nil)
                        .accessibilityIdentifier("pair-mac")
                }
            }
            .padding()
        }
        .frame(width: 440, height: 400)
        .onAppear { model.start() }
        .onDisappear { model.stop() }
    }

    private var macList: some View {
        Section {
            if model.pairableMacs.isEmpty {
                if let message = model.discoveryMessage {
                    StatusDetails(title: "Couldn’t list Macs", messages: [message])
                } else if model.isLookingForMacs {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Looking for Macs…").foregroundStyle(.secondary)
                    }
                }
            } else {
                Picker("Mac", selection: $model.selection) {
                    ForEach(model.pairableMacs) { mac in Text(mac.name).tag(Optional(mac.id)) }
                }
                .pickerStyle(.radioGroup)
                .labelsHidden()
            }
            ForEach(model.versionMismatches, id: \.self) { explanation in
                Text(explanation).font(.callout).foregroundStyle(.secondary)
            }
        } header: {
            Text("Macs Waiting to Pair")
        } footer: {
            switch model.role {
            case .manager:
                Text("On the runner, open General in XcodeHomeRunner and turn off Manager under This Mac. The runner will appear here.")
            case .dashboard:
                Text("On the manager, open General → Dashboards in XcodeHomeRunner and choose Allow Dashboard…. The manager will appear here.")
            }
        }
    }

    private func codeSection(_ confirmation: PairedMacs.CodeConfirmation) -> some View {
        Section {
            LabeledContent("Code") { PairingCode(confirmation.code) }
            if confirmation.isConfirmed {
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting for you to choose Allow on \(confirmation.macName)…").foregroundStyle(.secondary)
                }
            }
        } header: {
            Text("Pair with \(confirmation.macName)")
        } footer: {
            Text("Choose Pair only if \(confirmation.macName) shows the same code, then choose Allow on \(confirmation.macName). A different code means that another device answered.")
        }
    }
}

/// Offers to set up the dashboard as a runner for the selected manager.
@MainActor
struct ThisMacSection: View {
    let setup: ThisMacSetup
    var window: DashboardWindowModel? = nil
    @State private var isConfirming = false

    var body: some View {
        Section {
            switch setup.phase {
            case .offered, .failed:
                LabeledContent(HostPane.macName) {
                    if case .failed(let message) = setup.phase {
                        StatusDetails(title: "Setup failed", messages: [message])
                    }
                    Button("Set Up as a Runner…") { isConfirming = true }
                        .accessibilityIdentifier("set-up-this-mac")
                }
            case .installing:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Setting up this Mac as a runner…").foregroundStyle(.secondary)
                }
            case .waiting:
                if let window {
                    LabeledContent("Waiting for a manager") {
                        Button("Add Runner…", action: window.addRunner)
                            .disabled(window.manager?.canAddManagedMac != true || window.manager?.connection != nil)
                    }
                } else {
                    Text("Select this Mac above and choose Continue to pair it with the manager.").foregroundStyle(.secondary)
                }
            case .ended:
                LabeledContent("No longer waiting for a manager") {
                    Button("Wait Again") { setup.start() }
                }
            case .managed:
                Text("This Mac is paired with a manager.").foregroundStyle(.secondary)
            }
        } header: {
            Text("Runner Setup")
        } footer: {
            Text("Setting up this Mac as a runner installs the XcodeHomeRunner service for your account. It runs jobs here, keeps this Mac awake while you’re logged in, and stores job data in your Library folder.")
        }
        .onAppear { setup.sectionAppeared() }
        .onDisappear { setup.sectionDisappeared() }
        .confirmationDialog("Set up \(HostPane.macName) as a runner?", isPresented: $isConfirming) {
            Button("Set Up") { setup.start() }
        } message: {
            Text("XcodeHomeRunner is copied to the Applications folder in your home folder and starts when you log in. After pairing, the manager registers runners on this Mac.")
        }
    }
}

#if DEBUG
#Preview("Add Runner", traits: .sizeThatFitsLayout) {
    AddMacViewController(model: AddMacModel(
        macs: PairedMacs(store: PreviewSecretStore(), name: HostPane.macName, role: .manager, browses: false)
    ))
}
#Preview("Add Runner Code", traits: .sizeThatFitsLayout) {
    let macs = PairedMacs(store: PreviewSecretStore(), name: HostPane.macName, role: .manager, browses: false)
    HostPreview.requestPairing(from: macs, with: HostManagement(store: PreviewSecretStore(), name: "MacBook Air", advertises: false))
    return AddMacViewController(model: AddMacModel(macs: macs))
}
#Preview("Dashboard Add Runner", traits: .sizeThatFitsLayout) {
    AddMacViewController(model: AddMacModel(
        macs: PairedMacs(store: PreviewSecretStore(), name: HostPane.macName, role: .dashboard, browses: false)
    ))
}
#endif
