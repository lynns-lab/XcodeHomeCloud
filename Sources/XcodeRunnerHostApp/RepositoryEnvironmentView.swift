import AppKit
import DistributionKit
import SecretsManagerKit
import SwiftUI
import XcodeRunnerHostProtocol

private extension RepositoryKeyKind {
    var title: String { self == .secret ? "Secrets" : "Variables" }
    var singular: String { self == .secret ? "Secret" : "Variable" }
}

@MainActor @Observable
final class RepositoryEnvironmentModel {
    let repository: GitHubRepository
    let login: String
    var github = false
    var kind = RepositoryKeyKind.secret
    var environment: String?
    private(set) var environments: [String] = []
    private(set) var scopeError: String?
    private let scopes = RefreshTask()
    private(set) var entries: RepositoryEntriesModel?
    @ObservationIgnored private var active = false

    init(repository: GitHubRepository, login: String) {
        self.repository = repository
        self.login = login
    }

    var actions: Bool { github || !repository.allowsNativeRunner }

    func update(using model: OverviewModel) {
        let scope = actions ? environment : nil
        if !active || actions != (entries?.github != nil) {
            scopes.stop()
            if actions {
                scopes.start { [weak self, repository] in
                    do {
                        let names = try await GitHubActionsEnvironment(repository: repository).environments()
                        guard !Task.isCancelled, let self else { return }
                        if let environment, !names.contains(environment) { self.environment = nil }
                        environments = names
                        scopeError = nil
                    } catch {
                        if !Task.isCancelled { self?.scopeError = "Could not load GitHub environments. Repository scope is still available." }
                    }
                }
            }
        }
        if entries?.kind != kind || actions != (entries?.github != nil) || entries?.scope != scope {
            entries?.stop()
            let github = actions ? GitHubActionsEnvironment(repository: repository, environment: scope) : nil
            entries = RepositoryEntriesModel(repository: repository, kind: kind, github: github)
        } else if active { return }
        active = true
        entries?.refresh(using: model)
    }

    func stop() {
        active = false
        scopes.stop()
        entries?.stop()
    }
}

struct RepositoryEnvironmentView: View {
    let model: OverviewModel
    @Bindable var environment: RepositoryEnvironmentModel
    private var repository: GitHubRepository { environment.repository }
    @State private var signing: SigningModel?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(repository.fullName).font(.title2.bold()).textSelection(.enabled)
            if repository.allowsNativeRunner {
                Picker("Storage", selection: $environment.github) {
                    Text("XcodeHomeRunner").tag(false)
                    Text("GitHub Actions").tag(true)
                }.pickerStyle(.segmented)
            }
            if environment.actions {
                Picker("GitHub Actions", selection: $environment.environment) {
                    Text("Repository").tag(String?.none)
                    ForEach(environment.environments, id: \.self) {
                        Text("Environment · " + $0).tag(Optional($0)).disabled(environment.scopeError != nil)
                    }
                }
                if let scopeError = environment.scopeError { ErrorText(scopeError) }
                Text("Uses GitHub CLI on this Mac. These values are for workflows running on GitHub Actions.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Saved in the Keychain on \(model.mac.object). Select this repository in New Run or pass --repository-environment \(repository.fullName) to the CLI.")
                    .foregroundStyle(.secondary).textSelection(.enabled)
            }
            Picker("Entries", selection: $environment.kind) {
                ForEach(RepositoryKeyKind.allCases, id: \.self) { Text($0.title) }
            }.pickerStyle(.segmented).labelsHidden()
            if let entries = environment.entries {
                RepositoryEntriesView(model: model, data: entries).id(ObjectIdentifier(entries))
            }
            if repository.allowsNativeRunner {
                Divider()
                HStack {
                    Button("Signing & TestFlight…", systemImage: "signature") { signing = SigningModel() }
                    Text("Only for iOS releases").foregroundStyle(.secondary)
                }
            }
        }
        .sheet(item: $signing) { RepositorySigningView(model: model, repository: repository, signing: $0) }
    }
}

@MainActor @Observable
final class RepositoryEntriesModel {
    let repository: GitHubRepository
    let kind: RepositoryKeyKind
    let github: GitHubActionsEnvironment?
    var scope: String? { github?.environment }
    var selection: String?
    private(set) var entries: [RepositoryEntry] = []
    private var saving = false
    var busy: Bool { read.isRunning || saving }
    var isLoading: Bool { read.isRunning && !loaded && entries.isEmpty && error == nil }
    private(set) var loaded = false
    var canEditEntries: Bool { loaded && !busy && error == nil }
    var error: String?
    private let read = RefreshTask()

    init(repository: GitHubRepository, kind: RepositoryKeyKind, github: GitHubActionsEnvironment?) {
        self.repository = repository
        self.kind = kind
        self.github = github
    }

    func stop() {
        read.stop()
        loaded = false
    }

    func refresh(using model: OverviewModel) {
        guard !saving else { return }
        read.start { [weak self] in await self?.reload(using: model) }
    }

    private func reload(using model: OverviewModel, afterChange: Bool = false) async {
        do {
            let list: [RepositoryEntry]
            if let github { list = try await github.list(kind) }
            else { list = try await model.repositoryEntries(.init(repository: repository, kind: kind, action: .list)) }
            try Task.checkCancellation()
            entries = list
            loaded = true
            if afterChange || !list.contains(where: { $0.name == selection }) { selection = nil }
            error = nil
        } catch {
            if afterChange {
                entries = []
                selection = nil
                self.error = "Saved. Refresh failed. " + error.localizedDescription
            } else if !Task.isCancelled {
                self.error = error.localizedDescription
            }
        }
    }

    func change(_ action: RepositoryEnvironmentRequest.Action, using model: OverviewModel) async throws {
        switch action {
        case .set(_, _, replacing: true), .remove:
            guard canEditEntries else { throw HostSettingsError("Refresh the list before changing an entry.") }
        case .list, .set: break
        }
        saving = true
        defer { saving = false }
        await read.stopAndWait()
        if let github {
            try await github.change(kind, action)
            await reload(using: model, afterChange: true)
        } else {
            entries = try await model.repositoryEntries(.init(repository: repository, kind: kind, action: action))
            loaded = true
            selection = nil
            error = nil
        }
    }
}

private struct RepositoryEntriesView: View {
    let model: OverviewModel
    @Bindable var data: RepositoryEntriesModel
    private var repository: GitHubRepository { data.repository }
    private var kind: RepositoryKeyKind { data.kind }
    private var destination: String {
        if data.github == nil { return "XcodeHomeRunner · " + model.mac.object }
        return "GitHub Actions · " + (data.scope.map { "Environment · " + $0 } ?? "Repository")
    }
    @State private var editing: RepositoryEntry?
    @State private var removing = false

    private var selected: RepositoryEntry? {
        guard data.canEditEntries else { return nil }
        return data.entries.first { $0.name == data.selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Table(data.entries, selection: $data.selection) {
                TableColumn("Name") { entry in
                    Label(entry.name, systemImage: kind == .secret ? "key" : "textformat")
                        .font(.body.monospaced())
                }
                TableColumn("Value") { entry in
                    if kind == .secret { Text("Hidden").foregroundStyle(.secondary) }
                    else { Text(entry.value ?? "").lineLimit(1).textSelection(.enabled) }
                }
            }
            .overlay {
                if data.isLoading { ProgressView().controlSize(.small) }
                else if data.loaded && data.entries.isEmpty && data.error == nil {
                    ContentUnavailableView("No \(kind.title)", systemImage: kind == .secret ? "key" : "textformat",
                                           description: Text(destination))
                }
            }
            if let error = data.error { ErrorText(error) }
            HStack {
                Button("Add \(kind.singular)…", systemImage: "plus") { editing = .init(name: "", value: nil) }
                Button(kind == .secret ? "Replace…" : "Edit…") { editing = selected }.disabled(selected == nil)
                Button("Delete…", role: .destructive) { removing = true }.disabled(selected == nil)
                    .confirmationDialog("Delete \(data.selection ?? "") from \(destination) for \(repository.fullName)?",
                                        isPresented: $removing, titleVisibility: .visible) {
                        if let selected {
                            Button("Delete", role: .destructive) {
                                Task {
                                    do { try await data.change(.remove(selected.name), using: model) }
                                    catch { data.error = error.localizedDescription }
                                }
                            }
                        }
                    }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { data.refresh(using: model) }.labelStyle(.iconOnly)
            }
            .disabled(data.busy)
        }
        .sheet(item: $editing) { entry in
            RepositoryEntryEditor(repository: repository.fullName, destination: destination, kind: kind,
                                  entry: entry, onGitHub: data.github != nil) { try await data.change($0, using: model) }
        }
    }
}

private struct RepositoryEntryEditor: View {
    let repository: String
    let destination: String
    let kind: RepositoryKeyKind
    let entry: RepositoryEntry
    let onGitHub: Bool
    let save: (RepositoryEnvironmentRequest.Action) async throws -> Void
    @State private var name = ""
    @State private var value = ""
    @State private var busy = false
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(entry.name.isEmpty ? "Add \(kind.singular)" : "Update \(kind.singular)").font(.title2.bold())
            Text(repository).font(.headline)
            LabeledContent("Storage", value: destination)
            Form {
                TextField("Name", text: $name, prompt: Text("API_KEY")).disabled(!entry.name.isEmpty)
                if kind == .secret {
                    SecureField("Value", text: $value, prompt: Text("New secret"))
                    Button("Import Text File…") {
                        let panel = NSOpenPanel()
                        guard panel.runModal() == .OK, let file = panel.url else { return }
                        do { value = try String(contentsOf: file, encoding: .utf8) }
                        catch { self.error = error.localizedDescription }
                    }
                } else {
                    TextField("Value", text: $value, axis: .vertical).lineLimit(1...6)
                }
            }
            if kind == .secret {
                Text("The saved value cannot be shown. Saving replaces it only in the selected storage.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if onGitHub && (value.utf8.last == 10 || value.utf8.last == 13) {
                Label("GitHub CLI removes trailing line breaks when saving.", systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            }
            if let error { ErrorText(error) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await save(.set(name, value, replacing: !entry.name.isEmpty))
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }.keyboardShortcut(.defaultAction).disabled(name.isEmpty || value.isEmpty)
            }
        }
        .disabled(busy).interactiveDismissDisabled(busy)
        .padding(24).frame(width: 460)
        .onAppear { name = entry.name; value = entry.value ?? "" }
    }
}

@MainActor @Observable
private final class SigningModel: Identifiable {
    var remote: DistributionReport?
    var error: String?
    let read = RefreshTask()

    func start(_ model: OverviewModel) {
        read.start { [weak self] in
            do {
                let report = try await model.distributionReport()
                try Task.checkCancellation()
                self?.remote = report
                self?.error = nil
            } catch { if !Task.isCancelled { self?.error = error.localizedDescription } }
        }
    }
}

private struct RepositorySigningView: View {
    let model: OverviewModel
    let repository: GitHubRepository
    let signing: SigningModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text("Signing & TestFlight").font(.title2.bold())
            if let error = signing.error { ErrorText(error) }
            else if model.localManager != nil || signing.remote != nil {
                SigningView(repository: repository, settings: model.localManager,
                            remote: signing.remote?.environments.first { $0.id == repository.id }) { request in
                    signing.remote = try await model.distributionReport(request)
                }
            } else if signing.read.isRunning {
                ProgressView()
            }
            Spacer()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding().frame(width: 500, height: 470)
        .onAppear { signing.start(model) }
        .onDisappear { signing.read.stop() }
    }
}
