import AppKit
import DistributionKit
import SecretsManagerKit
import SwiftUI
import XcodeRunnerHostProtocol

private extension RepositoryKeyKind {
    var title: String { self == .secret ? "Secrets" : "Variables" }
    var singular: String { self == .secret ? "Secret" : "Variable" }
}

struct RepositoryEnvironmentView: View {
    let model: OverviewModel
    let repository: GitHubRepository
    @State private var github = false
    @State private var kind = RepositoryKeyKind.secret
    @State private var environment: String?
    @State private var environments: [String] = []
    @State private var scopeError: String?
    @State private var signing = false

    private var actions: Bool { github || !repository.allowsNativeRunner }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(repository.fullName).font(.title2.bold()).textSelection(.enabled)
            if repository.allowsNativeRunner {
                Picker("Storage", selection: $github) {
                    Text("XcodeHomeRunner").tag(false)
                    Text("GitHub Actions").tag(true)
                }.pickerStyle(.segmented)
            }
            if actions {
                Picker("GitHub Actions", selection: $environment) {
                    Text("Repository").tag(String?.none)
                    ForEach(environments, id: \.self) { Text("Environment · " + $0).tag(Optional($0)) }
                }
                if let scopeError { ErrorText(scopeError) }
                Text("Uses GitHub CLI on this Mac. These values are for workflows running on GitHub Actions.")
                    .foregroundStyle(.secondary)
            } else {
                Text("Saved in the Keychain on \(model.mac.object). Select this repository in New Run or pass --repository-environment \(repository.fullName) to the CLI.")
                    .foregroundStyle(.secondary).textSelection(.enabled)
            }
            Picker("Entries", selection: $kind) {
                ForEach(RepositoryKeyKind.allCases, id: \.self) { Text($0.title) }
            }.pickerStyle(.segmented).labelsHidden()
            let destination = actions ? "GitHub Actions · " + (environment.map { "Environment · " + $0 } ?? "Repository") : "XcodeHomeRunner · " + model.mac.object
            RepositoryEntriesView(model: model, repository: repository, kind: kind,
                                  github: actions ? GitHubActionsEnvironment(repository: repository, environment: environment) : nil,
                                  destination: destination)
                .id([destination, kind.rawValue, environment == nil ? "repository" : "environment"])
            if repository.allowsNativeRunner {
                Divider()
                HStack {
                    Button("Signing & TestFlight…", systemImage: "signature") { signing = true }
                    Text("Only for iOS releases").foregroundStyle(.secondary)
                }
            }
        }
        .sheet(isPresented: $signing) { RepositorySigningView(model: model, repository: repository) }
        .task(id: actions) {
            guard actions else { return }
            do {
                let names = try await GitHubActionsEnvironment(repository: repository).environments()
                guard !Task.isCancelled else { return }
                if let environment, !names.contains(environment) { self.environment = nil }
                environments = names
                scopeError = nil
            } catch {
                if !Task.isCancelled { scopeError = "Could not load GitHub environments. Repository scope is still available." }
            }
        }
    }
}

private struct RepositoryEntriesView: View {
    let model: OverviewModel
    let repository: GitHubRepository
    let kind: RepositoryKeyKind
    let github: GitHubActionsEnvironment?
    let destination: String
    @State private var entries: [RepositoryEntry] = []
    @State private var selection: String?
    @State private var editing: RepositoryEntry?
    @State private var removing = false
    @State private var busy = false
    @State private var error: String?

    private var selected: RepositoryEntry? { entries.first { $0.name == selection } }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Table(entries, selection: $selection) {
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
                if busy { ProgressView().controlSize(.small) }
                else if entries.isEmpty && error == nil {
                    ContentUnavailableView("No \(kind.title)", systemImage: kind == .secret ? "key" : "textformat",
                                           description: Text(destination))
                }
            }
            if let error { ErrorText(error) }
            HStack {
                Button("Add \(kind.singular)…", systemImage: "plus") { editing = .init(name: "", value: nil) }
                Button(kind == .secret ? "Replace…" : "Edit…") { editing = selected }.disabled(selected == nil)
                Button("Delete…", role: .destructive) { removing = true }.disabled(selected == nil)
                    .confirmationDialog("Delete \(selection ?? "") from \(destination) for \(repository.fullName)?",
                                        isPresented: $removing, titleVisibility: .visible) {
                        if let selected {
                            Button("Delete", role: .destructive) {
                                Task {
                                    do { try await change(.remove(selected.name)) }
                                    catch { self.error = error.localizedDescription }
                                }
                            }
                        }
                    }
                Spacer()
                Button("Refresh", systemImage: "arrow.clockwise") { Task { await reload() } }.labelStyle(.iconOnly)
            }
            .disabled(busy)
        }
        .task { await reload() }
        .sheet(item: $editing) { entry in
            RepositoryEntryEditor(repository: repository.fullName, destination: destination, kind: kind,
                                  entry: entry, onGitHub: github != nil, save: change)
        }
    }

    private func reload(afterChange: Bool = false) async {
        busy = true
        defer { busy = false }
        do {
            if let github { entries = try await github.list(kind) }
            else { entries = try await model.repositoryEntries(.init(repository: repository, kind: kind, action: .list)) }
            error = nil
        } catch {
            self.error = (afterChange ? "Saved. Refresh failed. " : "") + error.localizedDescription
            entries = []
        }
        selection = nil
    }

    private func change(_ action: RepositoryEnvironmentRequest.Action) async throws {
        busy = true
        defer { busy = false }
        if let github {
            try await github.change(kind, action)
            await reload(afterChange: true)
        } else {
            entries = try await model.repositoryEntries(.init(repository: repository, kind: kind, action: action))
            selection = nil
            error = nil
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

private struct RepositorySigningView: View {
    let model: OverviewModel
    let repository: GitHubRepository
    @State private var remote: DistributionReport?
    @State private var error: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text("Signing & TestFlight").font(.title2.bold())
            if let error { ErrorText(error) }
            else if model.localManager == nil && remote == nil { ProgressView() }
            else {
                SigningView(repository: repository, settings: model.localManager,
                            remote: remote?.environments.first { $0.id == repository.id }) { request in
                    remote = try await model.distributionReport(request)
                }
            }
            Spacer()
            HStack {
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding().frame(width: 500, height: 470)
        .task {
            do { remote = try await model.distributionReport() }
            catch { self.error = error.localizedDescription }
        }
    }
}
