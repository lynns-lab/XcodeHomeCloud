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
                        Section("This Mac") { ThisMacSetupRow(setup: setup) }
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
        .frame(width: 440, height: model.isChoosingMac && model.thisMac?.xcodeStorageWarning != nil ? 480 : 400)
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
                Text("On the manager, open General → Dashboards in XcodeHomeRunner and choose Allow Dashboard…")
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
struct ThisMacSetupRow: View {
    let setup: ThisMacSetup
    var window: DashboardWindowModel? = nil
    @State private var isConfirming = false

    var body: some View {
        Group {
            switch setup.phase {
            case .offered, .failed:
                if setup.canChooseDisk {
                    @Bindable var setup = setup
                    Picker("Runner storage", selection: $setup.selectedDisk) {
                        Text("Internal Storage").tag(nil as RunnerDisk?)
                        ForEach(setup.disks, id: \.self) { disk in
                            Text(disk.mount.lastPathComponent).tag(Optional(disk))
                        }
                        if let selected = setup.selectedDisk, !setup.disks.contains(selected) {
                            Text("\(selected.mount.lastPathComponent) (Disconnected)").tag(Optional(selected))
                        }
                    }
                    Text("Job files, Xcode build caches and new VM images share this location. External disks must use APFS.")
                        .font(.callout).foregroundStyle(.secondary)
                } else if let saved = setup.savedDirectory {
                    LabeledContent("Runner storage", value: saved.path)
                }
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
            if let warning = setup.xcodeStorageWarning {
                XcodeStorageWarning(message: warning, mac: .thisMac)
            }
        }
        .task { await setup.refreshDisks() }
        .task {
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didMountNotification).map({ _ in () }) {
                await setup.refreshDisks()
            }
        }
        .task {
            for await _ in NSWorkspace.shared.notificationCenter.notifications(named: NSWorkspace.didUnmountNotification).map({ _ in () }) {
                await setup.refreshDisks()
            }
        }
        .onAppear { setup.sectionAppeared() }
        .onDisappear { setup.sectionDisappeared() }
        .confirmationDialog("Set up \(HostPane.macName) as a runner?", isPresented: $isConfirming) {
            Button("Set Up") { setup.start() }
        } message: {
            let service = "Setup installs XcodeHomeRunner in ~/Applications, starts it at login and keeps this Mac awake while you’re logged in. After pairing, the manager can run jobs on this Mac."
            if setup.canChooseDisk, let disk = setup.selectedDisk {
                Text("\(service)\n\nSetup uses \(disk.directory.path). If needed, it enables ownership for the entire volume and prevents other accounts from replacing folders at its root. macOS may ask for administrator access.")
            } else {
                Text(service)
            }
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
