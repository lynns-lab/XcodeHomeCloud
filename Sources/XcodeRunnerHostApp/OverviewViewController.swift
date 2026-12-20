import AppKit
import ParameterStoreKit
import SwiftUI
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// General and the repository panes: a Mac's roles, GitHub sign-in, repositories, and pairings with other Macs.
@MainActor
final class OverviewViewController: NSHostingController<OverviewView>, SavingPaneViewController {
    let saving: any PaneSaving

    init(model: OverviewModel, window: DashboardWindowModel? = nil) {
        saving = model
        super.init(rootView: OverviewView(model: model, window: window))
        // The split view and the window decide the pane's size.
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
struct OverviewView: View {
    @Bindable var model: OverviewModel
    let window: DashboardWindowModel?
    @State private var loginToDisconnect: String?

    var body: some View {
        if window == nil, model.waitingForSettings {
            ContentUnavailableView("Waiting for \(model.manager.name)", systemImage: "network")
        } else {
            settings
        }
    }

    private var settings: some View {
        Form {
            if let window {
                thisMac(window)
            }
            Group {
                if let github = model.github {
                    let showsAccount = model.scope == .other || github.managerName != nil || github.accountLogin == nil
                    if showsAccount {
                        account(github).disabled(model.manager.isWaitingForGitHub)
                    }
                    if let error = github.configurationReadError {
                        Section {
                            ErrorText("Cannot save your repository selection. \(error)")
                            Button("Reload", systemImage: "arrow.clockwise") { model.manager.reloadRepositories() }
                                .disabled(!github.canReloadRepositories || model.manager.isWaitingForGitHub)
                                .accessibilityIdentifier("reload-repositories")
                            if !showsAccount { githubActionError }
                        }
                    }
                    if github.managerName == nil {
                        if github.configurationReadError == nil, github.accountLogin != nil || !github.runnerStatuses.isEmpty,
                           model.scope != .other || !model.repositories.isEmpty || !unlisted(github).isEmpty {
                            repositories(github).disabled(model.manager.isWaitingForGitHub)
                        } else if let error = github.errorMessage, github.accountLogin != nil {
                            ErrorText(error)
                            if model.canRetryRegistration {
                                Button("Retry Registration") { model.retryRegistration() }
                            }
                        }
                    }
                    if model.scope == .other, github.managerName == nil {
                        Section("Pairing") {
                            Button("Add Runner…") { model.addManagedMac() }
                                .disabled(!model.manager.canAddManagedMac)
                                .accessibilityIdentifier("add-mac")
                        }
                    }
                }
            }
            .disabled(model.connection != nil)
            if let errors = model.manager.localSettings?.managedMacs.settingsSyncErrors(), !errors.isEmpty {
                Section { ForEach(errors, id: \.self) { ErrorText($0) } }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.github?.accountLogin) {
            model.query = ""
            model.owner = ""
        }
    }

    @ViewBuilder
    private func thisMac(_ window: DashboardWindowModel) -> some View {
        if let service = window.service {
            MacRolesSection(service: service)
            HostDashboardsSection(management: service.management)
            let pairing = window.pairing
            if !pairing.macs.isEmpty || pairing.pairingMessage != nil || (pairing.grantedHost != nil && !window.showingPairedHost) {
                Section("Dashboard on This Mac") {
                    if let grant = pairing.grantedHost, window.manager?.remoteHost?.hostID != grant.hostID {
                        LabeledContent(grant.name) { Button("Show Group") { window.showGroup() } }
                    }
                    if let host = pairing.dashboardHost {
                        LabeledContent(host.name) {
                            if window.manager?.pairingID != host.id {
                                Button("Show Group") { window.showPairedHost() }
                            } else if pairing.grantedHost == nil {
                                Button("Show This Mac Only") { window.showThisMac() }
                            }
                        }
                    }
                    if let recovery = pairing.legacyHostMessage { Text(recovery) }
                    if let message = pairing.managedHostPairingMessage { Text(message) }
                    if !pairing.macs.isEmpty {
                        DisconnectHostMenu(pairing: pairing)
                    }
                    if let message = pairing.pairingMessage { ErrorText(message) }
                }
            }
        }
        if let login = window.login {
            Section("Dashboard on This Mac") {
                DashboardLoginToggle(login: login)
                if let message = window.pairing.pairingMessage { ErrorText(message) }
            }
            if let setup = login.setup {
                ThisMacSection(setup: setup, window: window)
            }
        }
    }

    @ViewBuilder private var githubActionError: some View {
        if let error = model.manager.githubActionError, error != model.github?.errorMessage { ErrorText(error) }
    }

    /// A managed runner can sign out of an earlier account stored in its Keychain.
    /// Only the manager needs to sign in.
    private func account(_ github: GitHubReport) -> some View {
        Section {
            if let manager = github.managerName {
                Text("\(manager) registers runners on \(model.manager.mac.object) for the repositories you select on the manager.")
                    .foregroundStyle(.secondary)
            }
            if let login = github.accountLogin {
                LabeledContent("Connected account") {
                    HStack {
                        Text(login)
                        Button("Disconnect…", role: .destructive) { loginToDisconnect = login }
                            .disabled(!github.canDisconnect)
                            .alert(
                                "Disconnect GitHub from \(model.manager.mac.object)?",
                                isPresented: Binding(get: { loginToDisconnect != nil }, set: { if !$0 { loginToDisconnect = nil } }),
                                presenting: loginToDisconnect
                            ) { confirmedLogin in
                                Button("Cancel", role: .cancel) {}
                                Button("Disconnect", role: .destructive) { model.manager.signOut(confirmedLogin: confirmedLogin) }
                            } message: { confirmedLogin in
                                if let manager = github.managerName {
                                    Text("This signs out \(confirmedLogin). \(manager) will continue managing this Mac’s runners.")
                                } else {
                                    Text("Accepted jobs finish. New GitHub jobs stay queued until you reconnect \(confirmedLogin).")
                                }
                            }
                    }
                }
                if github.managerName == nil {
                    Link("Add Organization…", destination: github.addOrganizationURL)
                        .accessibilityIdentifier("add-github-organization")
                }
            } else if github.isConnecting {
                if let code = github.signInCode {
                    LabeledContent("Code", value: code.userCode)
                        .font(.title3.monospaced())
                        .textSelection(.enabled)
                    Text("Enter this code on the GitHub page that opened, then authorize the app. Enter it only on a page you opened from these settings.")
                        .font(.callout).foregroundStyle(.secondary)
                    Link("Open GitHub", destination: code.verificationURI)
                } else if model.connection == nil {
                    ProgressView("Contacting GitHub…")
                }
                Button("Cancel") { model.manager.cancelSignIn() }
            } else if github.hasRestored, github.managerName == nil {
                Text("Connect GitHub to register runners for your repositories. The sign-in is saved in \(model.manager.mac.possessive) Keychain.")
                    .foregroundStyle(.secondary)
                Button("Connect GitHub…") { model.manager.signIn() }
                    .disabled(github.isBusy)
                    .accessibilityIdentifier("github-sign-in")
            }
            githubActionError
            // The repositories' section shows this on a Mac that is signed in and selects its repositories.
            if github.accountLogin == nil || github.managerName != nil, let error = github.errorMessage { ErrorText(error) }
        } header: {
            Text("GitHub")
        }
    }

    private func unlisted(_ github: GitHubReport) -> [RepositoryRunnerReport] {
        guard model.scope == .other else { return [] }
        let listed = Set(github.selectableRepositories.map(\.id))
        return github.runnerStatuses.filter { !listed.contains($0.id) }
    }

    @ViewBuilder private func repositories(_ github: GitHubReport) -> some View {
        let isSignedIn = github.accountLogin != nil
        let statuses = Dictionary(github.runnerStatuses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let choices = github.repositories(in: model.scope)
        let selection = model.selection
        let owners = Set(choices.map(\.ownerName)).sorted()
        let currentOwner = owners.contains(model.owner) ? model.owner : ""
        let filtered = !isSignedIn ? choices.filter { statuses[$0.id] != nil } : choices.filter {
            (currentOwner.isEmpty || $0.ownerName == currentOwner) && (model.query.isEmpty || $0.fullName.localizedStandardContains(model.query))
        }
        Section {
            if isSignedIn {
                HStack {
                    Button("Add Repositories on GitHub…") { model.manager.addRepositories() }
                        .disabled(github.isBusy)
                    Spacer()
                    if model.connection == nil, github.isSavingSelection || github.isSynchronizing {
                        ProgressView().controlSize(.small).accessibilityLabel("Synchronizing runner registrations")
                    }
                    Text("\(selection.count) of \(choices.count) selected").foregroundStyle(.secondary)
                }
                if model.scope != .other { githubActionError }
                if !choices.isEmpty {
                    TextField("Search repositories", text: $model.query, prompt: Text("Owner or repository name"))
                        .accessibilityIdentifier("repository-search")
                    Picker("Owner", selection: Binding(get: { currentOwner }, set: { model.owner = $0 })) {
                        Text("All Owners").tag("")
                        ForEach(owners, id: \.self) { name in
                            Text(name == github.accountLogin ? "\(name) · Personal" : name).tag(name)
                        }
                    }
                    Link("Add Organization…", destination: github.addOrganizationURL)
                    if let url = github.ownerSettings[currentOwner] {
                        Link("Manage \(currentOwner) on GitHub…", destination: url)
                    }
                }
                if let error = github.errorMessage { ErrorText(error) }
                if model.canRetryRegistration {
                    Button("Retry Registration") { model.retryRegistration() }
                }
                if model.scope == .publicRunners, let runners = model.publicRunners,
                   !runners.contains(where: { ($0.details?.vmCount ?? 1) > 0 }) {
                    LabeledContent("No public VMs configured") {
                        if let show = model.showRunners { Button("All Runners", action: show) }
                    }
                }
                if let warning = github.queueAccessWarning, model.scope != .publicRunners { ErrorText(warning) }
                if filtered.isEmpty && !github.isLoadingRepositories {
                    Text(choices.isEmpty ? "Add repositories on GitHub, then reload this list." : "No matching repositories.")
                        .foregroundStyle(.secondary)
                }
            }
        } header: {
            HStack {
                Text(model.scope == .other ? model.scope.title : "GitHub Actions")
                Spacer()
                // The list reloads in place, so its progress takes the button's place.
                if github.isLoadingRepositories && model.connection == nil {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Loading repositories")
                        .transition(.opacity)
                } else if isSignedIn {
                    Button("Reload", systemImage: "arrow.clockwise") { model.manager.reloadRepositories() }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.borderless)
                        .disabled(!github.canReloadRepositories)
                        .help("Reload the repositories that the app is installed on")
                        .accessibilityIdentifier("reload-repositories")
                        .transition(.opacity)
                }
            }
            .animation(.default, value: github.isLoadingRepositories)
        }
        ForEach([true, false], id: \.self) { enabled in
            let group = filtered.filter { selection.contains($0.id) == enabled }
            if !group.isEmpty {
                Section("\(enabled ? "Enabled" : "Disabled") (\(group.count))") {
                    ForEach(group) { repository in
                        Toggle(isOn: Binding(
                            get: { selection.contains(repository.id) },
                            set: { selected in
                                if selected { model.selection.insert(repository.id) } else { model.selection.remove(repository.id) }
                            }
                        )) {
                            Text(repository.fullName)
                            if github.changedVisibility.contains(repository.id) {
                                Text("Visibility changed. Deselect and save, then select again to authorize jobs.")
                            } else if github.savedRepositoryIDs.contains(repository.id), let state = model.publicAvailability(for: repository.id) {
                                Text(state)
                            } else if repository.visibility == "internal" {
                                Text("Internal · Native execution disabled")
                            } else if model.scope == .other {
                                Text("Visibility unverified · Runner registration unavailable")
                            }
                            if let status = statuses[repository.id] { registrationStatus(status) }
                        }
                        .disabled(model.isSavingRepositories || github.isBusy || !isSignedIn)
                    }
                }
            }
        }
        Section {
            // A repository that the app can no longer reach has no switch, and its runners are listed all the same.
            ForEach(unlisted(github)) { status in
                VStack(alignment: .leading, spacing: 4) {
                    Text(status.fullName)
                    registrationStatus(status)
                }
            }
        } footer: {
            switch model.scope {
            case .privateRunners: Text("Selected private repositories use native runners on your Macs.")
            case .publicRunners: Text("Public jobs require a single-use VM and approval for all external contributors on GitHub.")
            case .other: Text("Internal repositories and repositories with unknown visibility cannot register native runners.")
            }
        }
    }

    /// Pending changes and errors that affect this repository's selection.
    @ViewBuilder
    private func registrationStatus(_ status: RepositoryRunnerReport) -> some View {
        if status.isUnlinked && status.registeredCount > 0 { Text("Removing…").font(.callout).foregroundStyle(.secondary) }
        if let error = status.errorMessage { ErrorText(error) }
    }


}

extension GitHubRepository {
    var ownerName: String { String(fullName.prefix { $0 != "/" }) }
}

@MainActor
final class EnvironmentsController: NSHostingController<EnvironmentsView>, SavingPaneViewController {
    let saving: any PaneSaving

    init(model: OverviewModel) {
        saving = model
        super.init(rootView: EnvironmentsView(model: model))
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

struct EnvironmentsList: View {
    let model: OverviewModel
    private typealias Selection = OverviewModel.EnvironmentSelection

    @ViewBuilder private func repositorySection(isPrivate: Bool) -> some View {
        let items = model.environmentRepositories.filter { $0.allowsNativeRunner == isPrivate }
        if !items.isEmpty {
            Section(isPrivate ? "Private Repositories" : "Public Repositories") {
                ForEach(items) { repo in
                    Label(repo.fullName, systemImage: isPrivate ? "lock" : "globe").tag(Selection.repository(repo.id))
                }
            }
        }
    }

    var body: some View {
        @Bindable var model = model
        List(selection: $model.selectedEnvironment) {
            Section("Shared · xcodebuild") {
                Label("Build Settings", systemImage: "hammer").tag(Selection.shared(.buildSettings))
                Label("Environment Variables", systemImage: "terminal").tag(Selection.shared(.environment))
            }
            repositorySection(isPrivate: true)
            repositorySection(isPrivate: false)
        }
        .listStyle(.inset)
    }
}

struct EnvironmentsView: View {
    let model: OverviewModel

    var body: some View {
        VStack(alignment: .leading) {
            if model.waitingForSettings {
                ContentUnavailableView("Waiting for \(model.manager.name)", systemImage: "network")
            } else if let manager = model.github?.managerName {
                ContentUnavailableView("Managed by \(manager)", systemImage: "desktopcomputer",
                    description: Text("Edit shared settings on \(manager)."))
            } else if case .repository(let id) = model.selectedEnvironment, let environment = model.repositoryEnvironment,
                      environment.login == model.github?.accountLogin, environment.repository.id == id,
                      model.environmentRepositories.contains(environment.repository) {
                RepositoryEnvironmentView(model: model, environment: environment)
                    .id(ObjectIdentifier(environment))
            } else if case .shared(let kind) = model.selectedEnvironment, model.jobOptions != nil {
                JobOptionsSection(model: model, kind: kind).id(kind)
            } else if model.connection == nil && model.jobOptionsError == nil {
                ContentUnavailableView("No shared settings", systemImage: "key",
                    description: Text("Choose a category on the manager."))
            }
            if let error = model.jobOptionsError { ErrorText(error) }
        }
        .disabled(model.connection != nil)
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct JobOptionsSection: View {
    let model: OverviewModel
    let kind: HostJobOptions.Kind
    private var selection: HostJobOptions.Entry.ID? {
        get { model.selectedEntries[kind] }
        nonmutating set { model.selectedEntries[kind] = newValue }
    }

    var body: some View {
        let rows = Binding(get: { model[jobOptions: kind] }, set: { model[jobOptions: kind] = $0 })
        VStack(alignment: .leading, spacing: 8) {
            Text(kind == .buildSettings ? "Build Settings" : "Environment Variables").font(.title2.bold())
            Text("Shared by the manager and its runners. Use only nonsecret values.").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Table(rows, selection: Binding(get: { selection }, set: { selection = $0 })) {
                    TableColumn("Enabled") { entry in
                        Toggle("Enabled", isOn: entry.isEnabled)
                            .toggleStyle(.checkbox).labelsHidden()
                    }
                    .width(56)
                    TableColumn("Name") { entry in
                        TextField("Name", text: entry.name).textFieldStyle(.plain)
                    }
                    TableColumn("Value") { entry in
                        TextField("Value", text: entry.value).textFieldStyle(.plain)
                    }
                }
                HStack {
                    Button("Add", systemImage: "plus") {
                        let entry = HostJobOptions.Entry()
                        rows.wrappedValue.append(entry)
                        selection = entry.id
                    }
                    Button("Remove", systemImage: "minus") {
                        rows.wrappedValue.removeAll { $0.id == selection }
                        selection = nil
                    }
                    .disabled(selection == nil)
                }
                .labelStyle(.iconOnly)
            }
            .disabled(model.isSavingJobOptions)
        }
    }
}
