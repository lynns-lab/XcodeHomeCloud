import AppKit
import SwiftUI
import XcodeRunnerHostSupport
import XcodeRunnerKit

struct VMSetupRow: View {
    let model: MacPaneModel
    let status: VMSetupStatus
    @State private var inventory: GuestRuntimes?

    var body: some View {
        LabeledContent("VM image") {
            switch status.phase {
            case .running(let step):
                if model.isOnline { ProgressView().controlSize(.small) }
                Text(step).foregroundStyle(.secondary)
            case .idle, .attached, .failed:
                Button("Set Up…") { inventory = GuestRuntimes() }
                    .accessibilityIdentifier("set-up-public-vms")
                    .sheet(item: $inventory) { VMSetupSheet(inventory: $0, model: model) }
            }
        }
        if case .failed(let error) = status.phase {
            ErrorText(error)
            if let directory = status.directory {
                LabeledContent("Image folder") { Text(directory).textSelection(.enabled) }
            }
        }
        if case .attached(let notice?) = status.phase { Text(notice).foregroundStyle(.secondary) }
    }
}

@MainActor @Observable
private final class GuestRuntimes: Identifiable {
    private(set) var runtimes: [InstalledSimulatorRuntime]?
    private(set) var runtimeError: String?
    let read = RefreshTask()

    func load(_ application: String, on model: MacPaneModel) {
        runtimes = nil
        runtimeError = nil
        guard !application.isEmpty else { read.stop(); return }
        read.start { [weak self] in await self?.loadRuntimes(for: application, on: model) }
    }

    private func loadRuntimes(for application: String, on model: MacPaneModel) async {
        do {
            let reply = try await model.runtimes(.list(available: false, xcode: application))
            try Task.checkCancellation()
            guard case .list(let inventory) = reply else {
                runtimeError = "The runner did not return its installed runtimes."
                return
            }
            // The guest verifies each selection with BuildProbe, which targets iOS 17.
            runtimes = inventory.installed.filter {
                $0.isAvailable && $0.platform == "iOS" && $0.version.compare("17", options: .numeric) != .orderedAscending
            }
        } catch {
            if !Task.isCancelled { runtimeError = error.localizedDescription }
        }
    }
}

private struct VMSetupSheet: View {
    let inventory: GuestRuntimes
    let model: MacPaneModel
    @Environment(\.dismiss) private var dismiss
    @State private var existing = false
    @State private var image = ""
    @State private var restore = ""
    @State private var xcode = ""
    @State private var selectedBuilds: Set<String> = []
    @State private var accepted = false
    @State private var acceptedMacOS = false
    @State private var starting = false
    @State private var failure: String?

    private var xcodes: [InstalledXcode] { model.report?.installedXcodes ?? [] }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading) {
                Text("Set Up Actions VMs on \(model.mac.subject)").font(.title2.bold())
                Picker("Image", selection: $existing) {
                    Text("Create New").tag(false)
                    Text("Use Existing").tag(true)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .onChange(of: existing) { image = ""; failure = nil }
            }
            .padding([.horizontal, .top])
            Form {
                Section {
                    if !existing {
                        if xcodes.isEmpty {
                            Text("Install Xcode on \(model.mac.object) to create an image.")
                        } else {
                            Picker("Guest Xcode", selection: $xcode) {
                                ForEach(xcodes) { item in
                                    Text(item.name).tag(item.applicationPath).help(item.applicationPath)
                                }
                            }
                            .onChange(of: xcode) {
                                accepted = false
                                selectedBuilds.removeAll()
                            }
                        }
                        pathField("Restore image", path: $restore, prompt: "Download from Apple", folder: false)
                            .onChange(of: restore) { acceptedMacOS = false }
                    }
                    pathField(existing ? "Image folder" : "New image folder", path: $image,
                              prompt: existing ? "Required" : "Use runner storage", folder: true)
                } footer: {
                    Text("Paths are on \(model.mac.object). Use a private APFS folder with ownership enabled.")
                }
                if !existing && !xcode.isEmpty {
                    Section("iOS Simulator Runtimes") {
                        if let runtimes = inventory.runtimes {
                            if runtimes.isEmpty { Text("No available iOS 17 or later runtimes for this Xcode.") }
                            ForEach(runtimes) { runtime in
                                Toggle(isOn: Binding(
                                    get: { selectedBuilds.contains(runtime.buildVersion) },
                                    set: { include in
                                        if include { selectedBuilds.insert(runtime.buildVersion) }
                                        else { selectedBuilds.remove(runtime.buildVersion) }
                                    }
                                )) {
                                    Text(runtime.displayName)
                                    Text(runtime.buildVersion)
                                }
                            }
                        } else if let runtimeError = inventory.runtimeError {
                            ErrorText(runtimeError)
                            Button("Retry") { inventory.load(xcode, on: model) }
                        } else if inventory.read.isRunning {
                            ProgressView("Reading installed runtimes…")
                        }
                    }
                }
                Section {
                    if existing {
                        Text("Only use a trusted template prepared with XcodeHomeRunner. Each VM job starts from a copy of this image.")
                    } else {
                        if !restore.isEmpty {
                            Toggle("For macOS 26, I’m authorized to accept the macOS license in this guest.", isOn: $acceptedMacOS)
                                .toggleStyle(.checkbox)
                        }
                        Toggle("I’m authorized to accept the Xcode license in this guest.", isOn: $accepted)
                            .toggleStyle(.checkbox)
                    }
                } footer: {
                    if model.report?.vmReplacement != nil {
                        Text("Setup runs on \(model.mac.object) and verifies two isolated guests using one VM slot. Other VM jobs can continue until the image switches. Native jobs keep running, and the VM count and pause settings stay as configured.")
                    } else {
                        Text("Setup runs on \(model.mac.object) and verifies two isolated guests. VM jobs stay off until you choose a VM count and save.")
                    }
                }
            }
            .formStyle(.grouped)
            VStack(alignment: .leading) {
                if let failure { ErrorText(failure) }
                HStack {
                    Spacer()
                    Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(existing ? "Verify and Register" : "Create and Verify") { start() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(existing ? image.isEmpty : !accepted || !xcodes.contains { $0.applicationPath == xcode })
                }
            }
            .padding()
        }
        .presentationSizing(.form)
        .onChange(of: xcode, initial: true) { inventory.load(xcode, on: model) }
        .onDisappear { inventory.read.stop() }
        .disabled(starting)
        .interactiveDismissDisabled(starting)
        .onAppear {
            let selected = model.report?.savedDeveloperDirectory
            xcode = (xcodes.first { $0.developerDirectory == selected } ?? xcodes.first)?.applicationPath ?? ""
        }
    }

    private func pathField(_ label: LocalizedStringKey, path: Binding<String>, prompt: LocalizedStringKey, folder: Bool) -> some View {
        HStack {
            TextField(label, text: path, prompt: Text(prompt))
            if model.canChooseFiles {
                Button("Choose…") {
                    let panel = NSOpenPanel()
                    panel.canChooseDirectories = folder
                    panel.canChooseFiles = !folder
                    panel.allowsMultipleSelection = false
                    if folder && !existing { panel.prompt = "Choose Parent Folder" }
                    panel.begin { response in
                        guard response == .OK, let url = panel.url else { return }
                        path.wrappedValue = folder && !existing ? url.appending(path: "PublicVM.noindex").path : url.path
                    }
                }
            }
        }
    }

    private func start() {
        let request: VMSetupRequest = existing ? .existing(directory: image) : .create(
            directory: image.isEmpty ? nil : image, xcode: xcode,
            restoreImage: restore.isEmpty ? nil : restore, acceptGuestXcodeLicense: accepted,
            acceptGuestMacOSLicense: acceptedMacOS, iOSRuntimeBuilds: selectedBuilds.sorted()
        )
        starting = true
        Task {
            defer { starting = false }
            do { try await model.prepareVM(request); dismiss() }
            catch { failure = error.localizedDescription }
        }
    }
}
