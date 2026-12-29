import ABIBridge
import AppKit
import SwiftUI

/// The sheet that pairs with a Mac.
@MainActor
final class AddMacViewController: NSHostingController<AddMacView> {
    private var observation: WindowObservation?
    private var prompt: PairingPrompt?

    init(model: AddMacModel) {
        super.init(rootView: AddMacView(model: model))
    }

    required init?(coder: NSCoder) { nil }

    override func viewDidAppear() {
        super.viewDidAppear()
        observation = WindowObservation { [weak self] in self?.updatePrompt() }
    }

    override func viewWillDisappear() {
        observation = nil
        dismissPrompt()
        super.viewWillDisappear()
    }

    private func updatePrompt() {
        let model = rootView.model
        let request = model.codeRequest
        guard prompt?.request != request else { return }
        dismissPrompt()
        guard let request else { return }
        do {
            let entry = try PairingPrompt(request: request)
            prompt = entry
            try entry.present(on: self) { [weak self, weak entry] code in
                guard let self, let entry, self.prompt === entry, model.codeRequest == request else { return }
                guard let code else {
                    self.prompt = nil
                    model.cancel()
                    return
                }
                if !model.verify(code) {
                    do { try entry.retry() }
                    catch { self.promptFailed(error) }
                }
            }
        } catch {
            promptFailed(error)
        }
    }

    private func promptFailed(_ error: any Error) {
        rootView.model.failPairing("Could not enter the pairing code: \(error.localizedDescription)")
        dismissPrompt()
    }

    private func dismissPrompt() {
        let entry = prompt
        // RapportUI also calls its invalidation handler when we close a successful prompt.
        prompt = nil
        do { try entry?.invalidate() }
        catch { rootView.model.failPairing("Could not close the pairing prompt: \(error.localizedDescription)") }
    }
}

/// RapportUI owns the sheet and its PIN editor. HostLink still authenticates the connection.
@MainActor
private final class PairingPrompt {
    private typealias PINHandler = @convention(block) (NSString) -> Void
    private typealias InvalidationHandler = @convention(block) () -> Void

    let request: PairedMacs.CodeConfirmation
    private let controller: NSObject
    private let prompt: NativeBoundObjCMethod<Void, UInt32, Int32>
    private let close: NativeBoundObjCMethod<Void>

    init(request: PairedMacs.CodeConfirmation) throws {
        self.request = request
        guard let bundle = Bundle(path: "/System/Library/PrivateFrameworks/RapportUI.framework") else {
            throw CocoaError(.executableNotLoadable)
        }
        try bundle.loadAndReturnError()
        guard let type = bundle.classNamed("RPPairingUIController") as? NSObject.Type else {
            throw CocoaError(.executableNotLoadable)
        }
        controller = type.init()
        let ui = ABIRuntime.shared.object(controller)
        prompt = try ui.resolveAndWait(.objc(.method("promptWithFlags:throttleSeconds:", as: ((UInt32, Int32) -> Void).self)))
        close = try ui.resolveAndWait(.objc(.method("invalidate", as: (() -> Void).self)))
    }

    func present(on presenter: NSViewController, respond: @escaping @MainActor (String?) -> Void) throws {
        let ui = ABIRuntime.shared.object(controller)
        let queue = try ui.resolveAndWait(.objc(.method("setDispatchQueue:", as: ((AnyObject) -> Void).self)))
        let parent = try ui.resolveAndWait(.objc(.method("setPresentingViewController:", as: ((NSViewController) -> Void).self)))
        let submit = try ui.resolveAndWait(.objc(.method("setTryPINHandler:", as: ((PINHandler?) -> Void).self)))
        let cancel = try ui.resolveAndWait(.objc(.method("setInvalidationHandler:", as: ((InvalidationHandler?) -> Void).self)))
        let activate = try ui.resolveAndWait(.objc(.method("activate", as: (() -> Void).self)))
        try unsafe queue.unsafeInvoke(DispatchQueue.main)
        try unsafe parent.unsafeInvoke(presenter)
        let entered: PINHandler = { code in respond(code as String) }
        let cancelled: InvalidationHandler = { respond(nil) }
        try unsafe submit.unsafeInvoke(entered)
        try unsafe cancel.unsafeInvoke(cancelled)
        try unsafe activate.unsafeInvoke()
        try unsafe prompt.unsafeInvoke(0, 0)
    }

    func retry() throws {
        // RapportUI's incorrect-PIN flag clears the digits and refocuses the editor.
        try unsafe prompt.unsafeInvoke(1 << 16, 0)
    }

    func invalidate() throws {
        try unsafe close.unsafeInvoke()
    }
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
                    if model.role == .client {
                        Picker("Access for this Mac", selection: $model.access) {
                            ForEach(MacAccess.allCases, id: \.self) { Text($0.title).tag($0) }
                        }
                        Text(model.access == .admin
                             ? "Manage keys, runners and access for other Macs."
                             : "Submit builds and tests and view run history.")
                            .foregroundStyle(.secondary)
                    }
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
                if model.retryMessage != nil {
                    Button("Try Again") { model.retryConfirmation() }
                        .keyboardShortcut(.defaultAction)
                } else if !model.isConfirming, model.isPairingThisMac, model.codeConfirmation?.isConfirmed == false {
                    Button("Pair") { model.pairThisMac() }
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
            case .coordinator:
                Text("On the runner, open Settings in XcodeHomeRunner and turn off Coordinator. The runner will appear here.")
            case .client:
                Text("On the coordinator, open Macs & Access in XcodeHomeRunner and choose Allow Pairing…")
            }
        }
    }

    private func codeSection(_ confirmation: PairedMacs.CodeConfirmation) -> some View {
        Section {
            if confirmation.isConfirmed {
                // Older receiving Macs and the CLI ask to check this code before allowing the pairing.
                LabeledContent("Code") { PairingCode(confirmation.code) }
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Waiting for you to choose Allow on \(confirmation.macName)…").foregroundStyle(.secondary)
                }
            } else if let message = model.retryMessage {
                ErrorText(message)
            } else if model.isConfirming {
                ProgressView("Confirming pairing…").controlSize(.small)
            } else if model.isPairingThisMac {
                Text("Choose Pair to let the coordinator run jobs on this Mac. This Mac will check the code automatically.")
            } else {
                Text("Enter the six-digit code shown on \(confirmation.macName).")
            }
        } header: {
            Text("Pair with \(confirmation.macName)")
        }
    }
}

/// Offers to set up the paired Mac as a runner for the selected coordinator.
@MainActor
struct ThisMacSetupRow: View {
    let setup: ThisMacSetup
    var window: ClientWindowModel? = nil
    var asCoordinator = false
    var standalone = false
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
                    Button(asCoordinator ? "Set Up as a Coordinator…" : "Set Up as a Runner…") { isConfirming = true }
                        .accessibilityIdentifier("set-up-this-mac")
                }
            case .coordinator:
                Label("Coordinator installed", systemImage: "checkmark.circle.fill")
                if asCoordinator {
                    Text("Open XcodeHomeRunner from the menu bar on this Mac to connect GitHub and allow pairing.")
                } else {
                    Button("Wait for a Coordinator") { setup.start() }
                }
            case .installing:
                HStack {
                    ProgressView().controlSize(.small)
                    Text("Setting up XcodeHomeRunner…").foregroundStyle(.secondary)
                }
            case .waiting:
                if asCoordinator {
                    Button("Stop Waiting and Use as Coordinator") { setup.start(asCoordinator: true) }
                } else if standalone || (window != nil && window?.coordinator == nil) {
                    Text("On the coordinator, open Runners and choose Add Runner. Confirm the connection in this Mac’s menu bar app.")
                } else if let window {
                    LabeledContent("Waiting for a coordinator") {
                        Button("Add Runner…", action: window.addRunner)
                            .disabled(window.coordinator?.canAddManagedMac != true || window.coordinator?.connection != nil)
                    }
                } else {
                    Text("Select this Mac above and choose Continue to pair it with the coordinator.").foregroundStyle(.secondary)
                }
            case .ended:
                LabeledContent("No longer waiting for a coordinator") {
                    Button(asCoordinator ? "Use as Coordinator" : "Wait Again") {
                        setup.start(asCoordinator: asCoordinator)
                    }
                }
            case .managed:
                Text("This Mac is paired with a coordinator.").foregroundStyle(.secondary)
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
        .confirmationDialog(asCoordinator ? "Set up \(HostPane.macName) as a coordinator?" : "Set up \(HostPane.macName) as a runner?",
                            isPresented: $isConfirming) {
            Button("Set Up") { setup.start(asCoordinator: asCoordinator) }
        } message: {
            let service = "Setup installs XcodeHomeRunner in ~/Applications, starts it at login and keeps this Mac awake while you’re logged in."
                + (asCoordinator ? " This Mac will manage the group." : " After pairing, the coordinator can run jobs on this Mac.")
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
        macs: PairedMacs(store: PreviewSecretStore(), name: HostPane.macName, role: .coordinator, browses: false)
    ))
}
#Preview("Add Runner Code", traits: .sizeThatFitsLayout) {
    let macs = PairedMacs(store: PreviewSecretStore(), name: HostPane.macName, role: .coordinator, browses: false)
    let model = AddMacModel(macs: macs)
    HostPreview.requestPairing(from: macs, in: model, with: HostManagement(store: PreviewSecretStore(), name: "MacBook Air", advertises: false))
    return AddMacViewController(model: model)
}
#Preview("Client Add Runner", traits: .sizeThatFitsLayout) {
    AddMacViewController(model: AddMacModel(
        macs: PairedMacs(store: PreviewSecretStore(), name: HostPane.macName, role: .client, browses: false)
    ))
}
#endif
