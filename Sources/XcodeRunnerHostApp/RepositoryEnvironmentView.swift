import AppKit
import DistributionKit
import SecretsManagerKit
import SwiftUI
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

extension RepositoryKeyKind {
    var title: String { self == .secret ? "Secrets" : "Variables" }
    var singular: String { self == .secret ? "Secret" : "Variable" }
}

@MainActor @Observable
final class RepositoryEnvironmentModel {
    let repository: GitHubRepository
    let login: String
    enum Section { case entries, signing, testFlight }
    var section = Section.entries
    var signing: SigningModel?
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

    func update(using model: OverviewModel, refresh: Bool = false) {
        let scope = actions ? environment : nil
        if refresh || !active || actions != (entries?.github != nil) {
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
        } else if active && !refresh { return }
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

    var body: some View {
        VStack(spacing: 0) {
            Picker("Settings", selection: $environment.section) {
                Text("Secrets & Variables").tag(RepositoryEnvironmentModel.Section.entries)
                Text("Code Signing").tag(RepositoryEnvironmentModel.Section.signing)
                if repository.allowsNativeRunner {
                    Text("TestFlight").tag(RepositoryEnvironmentModel.Section.testFlight)
                }
            }.labelsHidden().pickerStyle(.segmented).padding()
            Divider()
            switch environment.section {
            case .entries:
                if let entries = environment.entries {
                    RepositoryEntriesView(model: model, data: entries)
                        .disabled(!environment.actions && !model.coordinator.canAdminister)
                        .id(ObjectIdentifier(entries))
                        .safeAreaBar(edge: .top, alignment: .leading) {
                            RepositoryReleaseKeys(model: model, repository: repository)
                        }
                        .safeAreaBar(edge: .bottom, alignment: .leading) {
                            if !environment.actions {
                                Text("Saved in the Keychain on \(model.coordinator.mac.object).")
                                    .foregroundStyle(.secondary).padding()
                            }
                        }
                }
            case .signing:
                Form {
                    Section("Automatic Signing") {
                        Label("GitHub OIDC Required", systemImage: "lock.fill")
                        Text("Choose a team’s API key to set its Developer ID identity and review permissions for release.yml.")
                        ForEach(model.keychain.keys) { api in
                            if case .notarization = api.kind {
                                let identity = model.keychain.keys.first { $0.id == api.signing?.identity }
                                let allowed = api.permissions.contains { permission in
                                    permission.operation == .notarize && permission.repository == repository &&
                                    permission.team == api.signing?.teamID && identity?.permissions.contains {
                                        $0.operation == .sign && $0.repository == repository && $0.team == permission.team &&
                                        $0.user?.id == permission.user?.id
                                    } == true
                                }
                                Button { model.selectedEnvironment = .releaseKey(api.id) } label: {
                                    LabeledContent(api.name, value: allowed ? "Configured" : "Needs Setup")
                                }
                                if let identity {
                                    Button(identity.name) { model.selectedEnvironment = .releaseKey(identity.id) }
                                }
                            }
                        }
                        Button("Add Key…") { model.keychain.editor = ReleaseKeyEditorDraft() }
                            .disabled(!model.keychain.canEdit)
                    }
                    if let issue = model.keychain.issue { ErrorText(issue) }
                }.formStyle(.grouped)
            case .testFlight:
                if let signing = environment.signing {
                    RepositorySigningView(model: model, repository: repository, signing: signing)
                } else { ProgressView() }
            }
        }.onChange(of: environment.section, initial: true) {
            if environment.section == .testFlight { environment.signing = SigningModel(model) }
        }
    }
}

@MainActor @Observable
final class RepositoryEntriesModel {
    let repository: GitHubRepository
    let kind: RepositoryKeyKind
    let github: GitHubActionsEnvironment?
    var scope: String? { github?.environment }
    var selection: String?
    var editing: RepositoryEntry?
    private(set) var entries: [RepositoryEntry] = []
    private var saving = false
    var busy: Bool { isLoading || saving }
    var isLoading: Bool { read.isRunning && !loaded && entries.isEmpty && error == nil }
    private(set) var loaded = false
    var canEditEntries: Bool { loaded && !busy }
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
            else { list = try await model.coordinator.repositoryEntries(.init(repository: repository, kind: kind, action: .list)) }
            try Task.checkCancellation()
            entries = list
            loaded = true
            if afterChange || !list.contains(where: { $0.name == selection }) { selection = nil }
            error = nil
        } catch {
            guard afterChange || !Task.isCancelled else { return }
            loaded = false
            if afterChange {
                entries = []
                selection = nil
                self.error = "Saved. Refresh failed. " + error.localizedDescription
            } else {
                self.error = error.localizedDescription
            }
        }
    }

    func change(_ action: RepositoryEnvironmentRequest.Action, using model: OverviewModel) async throws {
        saving = true
        defer { saving = false }
        await read.stopAndWait()
        if let github {
            let coordinator = model.coordinator
            let operation = UUID()
            var auditWarning: String?
            func report(_ name: String, _ outcome: String) async {
                guard let details = action.audit(kind: kind, store: "githubActions", environment: github.environment) else { return }
                do {
                    try await coordinator.reportActionsEdit(.init(operation: operation, name: name, outcome: outcome,
                                                               source: .app, details: details, repository: String(repository.id)))
                } catch { auditWarning = "Could not record the GitHub Actions change." }
            }
            do { try await github.change(kind, action) }
            catch {
                await report("secrets.change", error is CancellationError ? "unknown" : "failed")
                if let auditWarning { throw HostSettingsError(error.localizedDescription + " " + auditWarning) }
                throw error
            }
            await report("secrets.change", "succeeded")
            await reload(using: model, afterChange: true)
            if error != nil { await report("secrets.refresh", "failed") }
            if let auditWarning { error = (error ?? "Saved.") + " " + auditWarning }
        } else {
            entries = try await model.coordinator.repositoryEntries(.init(repository: repository, kind: kind, action: action))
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
        if data.github == nil { return "XcodeHomeRunner · " + model.coordinator.mac.object }
        return "GitHub Actions · " + (data.scope.map { "Environment · " + $0 } ?? "Repository")
    }

    var body: some View {
        Table(data.entries, selection: $data.selection) {
            TableColumn("Name") { entry in Text(entry.name).font(.body.monospaced()).lineLimit(1) }
                .width(min: 80, ideal: 114)
            if kind == .variable {
                TableColumn("Value") { entry in Text(entry.value ?? "").lineLimit(1).textSelection(.enabled) }
                    .width(min: 48, ideal: 95)
            }
            TableColumn("") { entry in
                EnvironmentRowActions(
                    editLabel: kind == .secret ? "Replace…" : "Edit…",
                    confirmation: "Delete \(entry.name) from \(destination) for \(repository.fullName)?"
                ) {
                    data.editing = entry
                } remove: {
                    Task {
                        do { try await data.change(.remove(entry.name), using: model) }
                        catch { data.error = error.localizedDescription }
                    }
                }
                .disabled(!data.canEditEntries)
            }
            .width(48)
        }
        .overlay {
            if data.loaded && data.entries.isEmpty && data.error == nil {
                ContentUnavailableView("No \(kind.title)", systemImage: kind == .secret ? "key" : "textformat")
            }
        }
        .sheet(item: $data.editing) { entry in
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
        Form {
            Section {
                LabeledContent("Repository", value: repository)
                LabeledContent("Storage", value: destination)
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
            } header: {
                if entry.name.isEmpty { Text("Add \(kind.singular)") }
                else { Text(kind == .secret ? "Replace Secret" : "Edit Variable") }
            } footer: {
                if onGitHub && (value.utf8.last == 10 || value.utf8.last == 13) {
                    Label("GitHub CLI removes trailing line breaks when saving.", systemImage: "exclamationmark.triangle")
                        .foregroundStyle(.orange)
                }
                if let error { ErrorText(error) }
            }
        }
        .formStyle(.grouped)
        .frame(width: 460, height: 300)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Save") {
                    busy = true
                    Task {
                        defer { busy = false }
                        do {
                            try await save(.set(name, value, replacing: !entry.name.isEmpty))
                            dismiss()
                        } catch { self.error = error.localizedDescription }
                    }
                }.disabled(name.isEmpty || value.isEmpty)
            }
        }
        .disabled(busy).interactiveDismissDisabled(busy)
        .onAppear { name = entry.name; value = entry.value ?? "" }
    }
}

@MainActor @Observable
final class SigningModel: Identifiable {
    var remote: DistributionReport?
    var error: String?
    private let read = RefreshTask()

    init(_ model: OverviewModel) {
        read.start { [weak self] in
            do {
                guard model.localCoordinator == nil else { return }
                let report = try await model.coordinator.distribution(.list)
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
    var body: some View {
        VStack(alignment: .leading) {
            if let error = signing.error { ErrorText(error) }
            else if model.localCoordinator != nil || signing.remote != nil {
                SigningView(repository: repository, settings: model.localCoordinator,
                            remote: signing.remote?.environments.first { $0.id == repository.id }, coordinator: model.coordinator) { request in
                    signing.remote = try await model.coordinator.distribution(request)
                }
            }
        }
        .onDisappear { Task { await model.keychain.refresh(model.coordinator) } }
    }
}
