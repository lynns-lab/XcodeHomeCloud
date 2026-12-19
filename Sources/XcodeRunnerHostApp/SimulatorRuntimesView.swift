import SwiftUI
import XcodeRunnerKit

@MainActor
struct SimulatorRuntimesView: View {
    @Bindable var model: SimulatorRuntimesModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Simulator Runtimes").font(.title2.bold())
            if let inventory = model.inventory {
                LabeledContent(inventory.mac, value: "Xcode \(inventory.xcode)")
                    .help(inventory.developerDirectory)
            } else { Text(model.pane.mac.subject) }

            Picker("Runtimes", selection: $model.showsDownloads) {
                Text("Installed").tag(false)
                Text("Add Runtime").tag(true)
            }
            .pickerStyle(.segmented)

            List {
                RuntimeInstallationRows(operations: model.operations)
                if let inventory = model.inventory {
                    if model.showsDownloads {
                        if let error = inventory.catalogError { ErrorText(error) }
                        else if let downloads = inventory.available {
                            if downloads.isEmpty { Text("No matching downloads.") }
                            ForEach(downloads) { item in
                                LabeledContent {
                                    if inventory.installed.contains(where: { $0.matches(item.release) && $0.isAvailable }) {
                                        Text("Installed")
                                    } else if model.starting.contains(item.release) || model.operations.contains(where: {
                                        !$0.finished && $0.release == item.release && $0.developerDirectory == inventory.developerDirectory
                                    }) {
                                        Text("Installing…")
                                    } else {
                                        Button("Install") { model.install(item.release) }
                                            .disabled(!model.canInstall)
                                    }
                                } label: {
                                    Text(item.release.name)
                                    Text("From \(item.minimumBytes, format: .byteCount(style: .file))")
                                }
                            }
                        } else if model.isLoading { ProgressView("Loading downloads…") }
                    } else {
                        if inventory.installed.isEmpty { Text("No installed runtimes.") }
                        ForEach(inventory.installed) { runtime in
                            LabeledContent {
                                Text(runtime.isAvailable ? "Installed" : runtime.availabilityError ?? "Unavailable")
                            } label: {
                                Text(runtime.displayName)
                                Text(runtime.buildVersion)
                            }
                        }
                    }
                } else if model.isLoading { ProgressView("Reading runtimes…") }
            }
            if let loadError = model.loadError { ErrorText(loadError) }
            if let installError = model.installError { ErrorText(installError) }
            HStack {
                Button("Refresh") { model.refresh() }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(minWidth: 480, idealWidth: 550, minHeight: 360, idealHeight: 480)
        .onAppear { model.refresh() }
        .onDisappear { model.stop() }
    }
}

@MainActor @Observable
final class SimulatorRuntimesModel: Identifiable {
    let pane: MacPaneModel
    var showsDownloads = false {
        didSet { if showsDownloads != oldValue { refresh() } }
    }
    private(set) var inventory: RuntimeInventory?
    private(set) var operations: [RuntimeInstallation] = []
    private(set) var loadError: String?
    private(set) var installError: String?
    private(set) var starting: Set<SimulatorRuntimeVersion> = []
    private let updates = RefreshTask()
    private var needsInventory = true
    var canInstall: Bool { updates.isRunning && !needsInventory && inventory?.available != nil }
    var isLoading: Bool {
        guard updates.isRunning, loadError == nil else { return false }
        guard let inventory else { return true }
        return showsDownloads && inventory.available == nil && inventory.catalogError == nil
    }

    init(pane: MacPaneModel) { self.pane = pane }

    func refresh() {
        needsInventory = true
        updates.start { [weak self] in await self?.watch() }
    }
    func stop() { updates.stop() }

    func install(_ release: SimulatorRuntimeVersion) {
        guard canInstall, let inventory else { return }
        starting.insert(release)
        installError = nil
        Task {
            defer { starting.remove(release) }
            do {
                guard case .installation(let installation) = try await pane.runtimes(.install(release, developerDirectory: inventory.developerDirectory)) else {
                    throw HostLinkError.unexpectedReply
                }
                if !operations.contains(where: { $0.id == installation.id }) { operations.append(installation) }
            } catch { installError = error.localizedDescription }
        }
    }

    private func watch() async {
        while !Task.isCancelled {
            do {
                if needsInventory {
                    try await readInventory()
                } else {
                    guard case .installations(let current) = try await pane.runtimes(.installations) else {
                        throw HostLinkError.unexpectedReply
                    }
                    try Task.checkCancellation()
                    let completed = current.contains { item in
                        item.finished && !operations.contains { $0.id == item.id && $0.finished }
                    }
                    if current != operations { operations = current }
                    if completed {
                        needsInventory = true
                        try await readInventory()
                    }
                }
                needsInventory = false
                loadError = nil
            } catch {
                guard !Task.isCancelled else { return }
                loadError = error.localizedDescription
                needsInventory = true
            }
            do { try await Task.sleep(for: .seconds(needsInventory ? 5 : 2)) } catch { return }
        }
    }

    private func readInventory() async throws {
        guard case .list(var report) = try await pane.runtimes(.list(available: showsDownloads)) else {
            throw HostLinkError.unexpectedReply
        }
        try Task.checkCancellation()
        if showsDownloads, report.available == nil, report.catalogError == nil {
            report.catalogError = "The runner did not return the runtime catalog."
        }
        inventory = report
        operations = report.installations
    }
}

private struct RuntimeInstallationRows: View {
    let operations: [RuntimeInstallation]

    var body: some View {
        ForEach(operations.filter { !$0.finished }) { operation in
            LabeledContent(operation.release.name, value: operation.statusDescription)
                .help(operation.developerDirectory)
        }
        if let last = operations.last(where: \.finished) {
            DisclosureGroup("Recent installations") {
                ForEach(operations.reversed().filter(\.finished)) { operation in
                    LabeledContent(operation.release.name, value: operation.statusDescription)
                        .help(operation.developerDirectory)
                }
            }
            if let error = last.error { ErrorText(error) }
        }
    }
}
