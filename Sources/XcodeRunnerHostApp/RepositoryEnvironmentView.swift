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
    enum Section { case overview, distribution, entries, testFlight, cache }
    var section = Section.overview
    var preferredKey: UUID?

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

    func takePreferredKey() -> UUID? {
        defer { preferredKey = nil }
        return preferredKey
    }

    func update(using model: OverviewModel, refresh: Bool = false) {
        guard section == .entries else {
            if active { stop() }
            return
        }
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
    let window: ClientWindowModel
    private var repository: GitHubRepository { environment.repository }

    private var sections: some View {
        Picker("Settings", selection: $environment.section) {
            Text("Overview").tag(RepositoryEnvironmentModel.Section.overview)
            Text("Secrets & Variables").tag(RepositoryEnvironmentModel.Section.entries)
            Text("Distribution").tag(RepositoryEnvironmentModel.Section.distribution)
            Text("Cache").tag(RepositoryEnvironmentModel.Section.cache)
        }
        .labelsHidden()
    }

    var body: some View {
        VStack(spacing: 0) {
            if environment.section == .testFlight {
                HStack {
                    Button("App Distribution", systemImage: "chevron.backward") { environment.section = .distribution }
                    Spacer()
                }.padding()
            } else {
                ViewThatFits(in: .horizontal) {
                    sections.pickerStyle(.segmented).fixedSize()
                    sections.pickerStyle(.menu)
                }
                .padding()
            }
            Divider()
            switch environment.section {
            case .overview:
                Form {
                    Section("GitHub Actions") {
                        LabeledContent("Workflow runs") {
                            Button("View Runs") {
                                window.showRepositoryRuns(.init(login: environment.login, repository: repository))
                            }
                        }
                        LabeledContent(repository.allowsNativeRunner ? "Native runners and VMs" : "VMs only") {
                            Button("View Runners") { window.pane = .settings(.runners) }
                        }
                        LabeledContent("VM label", value: PublicRunnerStatus.label)
                    }
                    Section("Repository Settings") {
                        Button("Secrets & Variables", systemImage: "lock") { environment.section = .entries }
                        Button("App Distribution", systemImage: "shippingbox") { environment.section = .distribution }
                        Button("Compilation Cache", systemImage: "arrow.triangle.branch") { environment.section = .cache }
                    }
                }
                .formStyle(.grouped)
            case .cache:
                RepositoryCacheView(model: model, environment: environment)
                    .id(repository.id)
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
            case .distribution:
                RepositoryDistributionView(model: model, environment: environment)
            case .testFlight:
                if let signing = environment.signing {
                    RepositorySigningView(model: model, repository: repository, signing: signing, environment: environment)
                } else { ProgressView() }
            }
        }.onChange(of: environment.section, initial: true) {
            if environment.section == .testFlight { environment.signing = SigningModel(model) }
        }
    }
}

private struct RepositoryCacheView: View {
    let model: OverviewModel
    let environment: RepositoryEnvironmentModel
    @State private var draft: String?
    @State private var saving = false
    @State private var error: String?

    private var saved: String { model.github?.cacheBranches?[environment.repository.id] ?? "" }

    var body: some View {
        Form {
            Section {
                TextField("Merge into", text: Binding(get: { draft ?? saved }, set: { draft = $0 }),
                          prompt: Text("Repository default branch"))
                if let error { Text(error).foregroundStyle(.red) }
                HStack {
                    Button("Use Repository Default") { draft = "" }
                        .disabled((draft ?? saved).isEmpty)
                    Spacer()
                    Button("Save") {
                        guard let draft else { return }
                        saving = true
                        error = nil
                        Task {
                            defer { saving = false }
                            do {
                                try await model.coordinator.setCacheBranch(draft, repository: environment.repository.id, login: environment.login)
                                self.draft = nil
                            } catch { self.error = error.localizedDescription }
                        }
                    }
                    .disabled((draft ?? saved).utf8.elementsEqual(saved.utf8))
                }
            } header: {
                Text("Shared compilation cache")
            } footer: {
                Text("The coordinator shares results from successful pull requests after they merge into this branch. Leave it empty to follow the repository’s default branch.")
                if !environment.repository.allowsNativeRunner {
                    Text("For a public repository, choose a protected branch.")
                }
            }
        }
        .formStyle(.grouped)
        .disabled(!model.coordinator.canAdminister || model.github == nil || saving)
    }
}

private struct RepositoryDistributionView: View {
    let model: OverviewModel
    let environment: RepositoryEnvironmentModel
    @State private var setup = false

    private var repository: GitHubRepository { environment.repository }
    private var keys: [ReleaseKey] { model.keychain.keys }
    private var preferred: ReleaseKey? { keys.first { $0.id == environment.preferredKey } }
    private var offersTestFlight: Bool {
        if case .developerID = preferred?.kind { return false }
        return repository.allowsNativeRunner
    }

    var body: some View {
        Form {
            if let preferred {
                LabeledContent(preferred.name) {
                    Button("Clear Selection") { environment.preferredKey = nil }
                }
            }
            Section("How do you want to distribute this app?") {
                if case .distribution = preferred?.kind {
                    Text("Apple Distribution is used for TestFlight.")
                } else {
                    LabeledContent {
                        Button("Set Up…") { setup = true }
                            .disabled(!model.coordinator.canAdminister || !model.keychain.canEdit)
                    } label: {
                        Label("Distribute a Mac App Directly", systemImage: "globe")
                        Text("Sign and notarize the app for downloads outside the Mac App Store.")
                    }
                }
                if offersTestFlight {
                    LabeledContent {
                        Button(model.keychain.environments.contains { $0.id == repository.id } ? "View Settings…" : "Set Up…") {
                            environment.section = .testFlight
                        }
                    } label: {
                        Label("Distribute with TestFlight", systemImage: "paperplane")
                        Text("Sign an iOS build and upload it to App Store Connect for testing.")
                    }
                }
            }
            if !model.coordinator.canAdminister {
                Text("This Mac has Developer access. An Admin can configure distribution.")
            } else if let issue = model.keychain.issue {
                ErrorText(issue)
                Button("Retry") { Task { await model.keychain.refresh(model.coordinator) } }
            } else if !model.keychain.loaded {
                ProgressView("Loading signing keys…")
            } else {
                ForEach(keys) { api in
                    if let signing = api.signing,
                       let identity = keys.first(where: { $0.id == signing.identity }) {
                        ReleasePermissionsSection(repository: repository, api: api, identity: identity, team: signing.teamID)
                    }
                }
                Section("GitHub Actions") {
                    WorkflowCheck(coordinator: model.coordinator, repository: repository,
                                  files: [KeyGrant(.sign, repository: repository).workflow], branch: nil)
                }
            }
        }
        .formStyle(.grouped)
        .sheet(isPresented: $setup, onDismiss: { environment.preferredKey = nil }) {
            ReleaseSetup(model: model, repository: repository, keys: keys, preferred: preferred)
        }
        .onChange(of: model.coordinator.canAdminister) { if !model.coordinator.canAdminister { setup = false } }
    }
}

private struct ReleasePermissionsSection: View {
    let repository: GitHubRepository
    let api: ReleaseKey
    let identity: ReleaseKey
    let team: String

    var body: some View {
        let sign = identity.permissions.filter { $0.operation == .sign && $0.repository == repository && $0.team == team }
        let notarize = api.permissions.filter { $0.operation == .notarize && $0.repository == repository && $0.team == team }
        if !sign.isEmpty || !notarize.isEmpty {
            Section("Direct Distribution · \(team)") {
                LabeledContent("Signing", value: identity.name)
                LabeledContent("Notarization", value: api.name)
                ForEach(sign) { grant in
                    if let user = grant.user {
                        let both = notarize.contains { $0.sameJob(as: grant) }
                        LabeledContent("@\(user.login)", value: both ? "Signing and notarization allowed" : "Needs notarization permission")
                    }
                }
                ForEach(notarize) { grant in
                    if let user = grant.user, !sign.contains(where: { $0.sameJob(as: grant) }) {
                        LabeledContent("@\(user.login)", value: "Needs signing permission")
                    }
                }
            }
        }
    }
}

private struct ReleaseSelection: Identifiable {
    let id: UUID
    let name: String
    let selection: DistributionAccess.Selection
    let registered: ReleaseKey?
    let team: String?

    init(_ key: ReleaseKey) {
        id = key.id
        name = key.name
        selection = .existing(id: id, revision: key.revision)
        registered = key
        team = if case .developerID(let certificate) = key.kind { certificate.teamID } else { nil }
    }

    init(name: String, material: ReleaseKeyRequest.Material, team: String?) {
        id = UUID()
        self.name = name
        self.team = team
        selection = .register(name: name, material: material)
        registered = nil
    }
}

private struct ReleaseSetup: View {
    let model: OverviewModel
    let repository: GitHubRepository
    @State private var useConnectedAccount = true
    @State private var login = ""
    let keys: [ReleaseKey]
    let preferred: ReleaseKey?
    @State private var identity: ReleaseSelection?
    @State private var api: ReleaseSelection?
    @State private var accountStep = false
    @State private var review: DistributionAccess?
    @State private var loading = false
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    private var identities: [ReleaseKey] { keys.filter { if case .developerID = $0.kind { true } else { false } } }
    private var apis: [ReleaseKey] { keys.filter { if case .notarization = $0.kind { true } else { false } } }
    private var team: String? { identity?.team }
    private var conflictingIdentity: Bool {
        guard let pinned = api?.registered?.signing?.identity, let identity else { return false }
        return pinned != identity.id
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading) {
                Text("Distribute a Mac App Directly").font(.title2.bold())
                Text(repository.fullName).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top])
            Form {
                if let review {
                    DistributionReview(access: review, team: team, identity: identity?.registered, api: api?.registered,
                                       identityName: identity?.name, apiName: api?.name)
                } else if accountStep {
                    Section("Who can run this release?") {
                        Picker("GitHub account", selection: $useConnectedAccount) {
                            Text("Coordinator’s connected account").tag(true)
                            Text("Another account").tag(false)
                        }
                        if !useConnectedAccount {
                            TextField("GitHub username", text: $login, prompt: Text("username"))
                        }
                        Text("Choose a personal account. GitHub verifies who started the workflow and who reruns it.")
                    }
                    Section("Release") {
                        LabeledContent("Sign with", value: identity?.name ?? "")
                        LabeledContent("Notarize with", value: api?.name ?? "")
                    }
                } else {
                    ReleaseSelectionView(model: model, signing: true, keys: identities, selection: $identity)
                    ReleaseSelectionView(model: model, signing: false, keys: apis, selection: $api)
                    if let team { LabeledContent("Team ID", value: team) }
                    if conflictingIdentity {
                        ErrorText("This API key uses a different Developer ID. Choose the matching identity or change Automatic Signing in Release Keys.")
                    } else {
                        Text("Use a certificate and API key from the same team. New keys are registered only after you confirm.")
                    }
                }
            }.formStyle(.grouped)
            VStack(alignment: .leading) {
                if let issue { ErrorText(issue) }
                HStack {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if loading || model.keychain.saving { ProgressView().controlSize(.small) }
                    if accountStep {
                        Button("Back") {
                            issue = nil
                            if review != nil { review = nil } else { accountStep = false }
                        }
                    }
                    if let review {
                        Button("Allow Distribution") { save(review) }.keyboardShortcut(.defaultAction)
                    } else if accountStep {
                        Button("Review Permissions") { prepare() }.keyboardShortcut(.defaultAction)
                            .disabled(!useConnectedAccount && login.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    } else {
                        Button("Choose Account") { accountStep = true }.keyboardShortcut(.defaultAction)
                            .disabled(identity == nil || api == nil || conflictingIdentity)
                    }
                }
            }
            .padding()
        }
        .presentationSizing(.form)
        .disabled(loading || model.keychain.saving || !model.coordinator.canAdminister)
        .interactiveDismissDisabled(loading || model.keychain.saving)
        .onAppear {
            guard api == nil, identity == nil else { return }
            let preferredAPI = apis.first { $0.id == preferred?.id }
            let preferredIdentity = identities.first { $0.id == preferred?.id }
            let pinned = apis.first { $0.signing?.identity != nil && $0.signing?.identity == preferredIdentity?.id }
            let onlyAPI = apis.count == 1 && (preferredIdentity == nil || apis.first?.signing == nil) ? apis.first : nil
            api = (preferredAPI ?? pinned ?? onlyAPI).map(ReleaseSelection.init)
            identity = (preferredIdentity ?? (identities.count == 1 ? identities.first : nil)).map(ReleaseSelection.init)
        }
        .onChange(of: api?.id) {
            if identity == nil, let id = api?.registered?.signing?.identity, let pinned = identities.first(where: { $0.id == id }) {
                identity = ReleaseSelection(pinned)
            }
        }
    }

    private func prepare() {
        guard let identity, let api else { return }
        loading = true
        issue = nil
        Task {
            defer { loading = false }
            do {
                let report = try await model.coordinator.releaseKeys(useConnectedAccount ? .connectedAccount : .lookupAccount(login))
                guard let account = report.account else { throw HostSettingsError("Could not verify the GitHub account.") }
                review = DistributionAccess(repository: repository, account: account,
                                            destination: .release(identity: identity.selection, api: api.selection))
            } catch { issue = error.localizedDescription }
        }
    }

    private func save(_ access: DistributionAccess) {
        issue = nil
        loading = true
        Task {
            defer { loading = false }
            do {
                try await model.keychain.save(.allowDistribution(access), using: model)
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}

private struct ReleaseSelectionView: View {
    let model: OverviewModel
    let signing: Bool
    let keys: [ReleaseKey]
    @Binding var selection: ReleaseSelection?
    @State private var editor: ReleaseKeyEditorDraft?

    var body: some View {
        Section(signing ? "Sign the App" : "Notarize with Apple") {
            if !keys.isEmpty {
                Picker(signing ? "Developer ID Application" : "App Store Connect API Key", selection: Binding(
                    get: { selection?.id },
                    set: { id in selection = keys.first { $0.id == id }.map(ReleaseSelection.init) }
                )) {
                    Text("Choose…").tag(UUID?.none)
                    ForEach(keys) { key in Text(key.name).tag(Optional(key.id)) }
                    if let selection, selection.registered == nil {
                        Text("\(selection.name) · New").tag(Optional(selection.id))
                    }
                }
            } else if let selection {
                LabeledContent("Selected", value: selection.name)
            }
            Button(signing ? "Add Developer ID Application…" : "Add App Store Connect API Key…") {
                var draft = ReleaseKeyEditorDraft()
                draft.source = signing ? .installed : .notarization
                editor = draft
            }
        }
        .sheet(item: $editor) { draft in
            ReleaseKeyEditor(model: model, draft: draft) { name, material, team in
                selection = ReleaseSelection(name: name, material: material, team: team)
            }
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
        .presentationSizing(.form)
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
    let environment: RepositoryEnvironmentModel
    var body: some View {
        VStack(alignment: .leading) {
            if let error = signing.error { ErrorText(error) }
            else if model.localCoordinator != nil || signing.remote != nil {
                SigningView(repository: repository, settings: model.localCoordinator,
                            remote: signing.remote?.environments.first { $0.id == repository.id }, coordinator: model.coordinator,
                            takePreferredKey: environment.takePreferredKey) { request in
                    signing.remote = try await model.coordinator.distribution(request)
                }
            }
        }
    }
}
