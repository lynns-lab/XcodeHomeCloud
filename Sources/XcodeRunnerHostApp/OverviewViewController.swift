import AppKit
import SwiftUI
import XcodeRunnerHostSupport
import XcodeRunnerHostProtocol

/// The Settings pane: a Mac's roles, GitHub sign-in, repositories, and pairings with other Macs.
@MainActor
final class OverviewViewController: NSHostingController<OverviewView>, SavingPaneViewController {
    let saving: any PaneSaving

    init(model: OverviewModel) {
        saving = model
        super.init(rootView: OverviewView(model: model))
        // The split view and the window decide the pane's size.
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

@MainActor
struct OverviewView: View {
    let model: OverviewModel
    @State private var loginToDisconnect: String?
    @State private var query = ""
    @State private var owner = ""

    var body: some View {
        Form {
            if let connection = model.connection {
                Section { MacConnectionRows(connection: connection) }
            }
            if model.scope == .other, let management = model.management {
                MacRolesSection(model: model, management: management)
            }
            if let github = model.github {
                if model.scope == .other || github.managerName != nil || github.accountLogin == nil {
                    account(github).disabled(model.isWaitingForGitHub)
                }
                if github.managerName == nil {
                    if github.accountLogin != nil || !github.runnerStatuses.isEmpty,
                       model.scope != .other || !model.repositories.isEmpty || !unlisted(github).isEmpty {
                        repositories(github).disabled(model.isWaitingForGitHub)
                    } else if let error = github.errorMessage, github.accountLogin != nil {
                        ErrorText(error)
                        if model.canRetryRegistration {
                            Button("Retry Registration") { model.retryRegistration() }
                        }
                    }
                }
                if model.scope == .other, github.managerName == nil {
                    Section("Pairing") {
                        Button("Add Mac…") { model.addManagedMac() }
                            .disabled(!model.canAddManagedMac)
                            .accessibilityIdentifier("add-mac")
                    }
                }
                if model.scope == .other, let management = model.management {
                    HostDashboardsSection(management: management)
                }
            }
            if !model.notices.isEmpty {
                Section { ForEach(model.notices, id: \.self) { ErrorText($0) } }
            }
        }
        .formStyle(.grouped)
        .onChange(of: model.github?.accountLogin) {
            query = ""
            owner = ""
        }
        .task { await model.watch() }
    }

    /// The Mac's sign-in. A managed Mac needs none, so it is offered none, and it can end the one that it has from
    /// before, which stays in its Keychain.
    private func account(_ github: GitHubReport) -> some View {
        Section {
            if let manager = github.managerName {
                Text("\(manager) registers runners on \(model.mac.object) for the repositories selected there.")
                    .foregroundStyle(.secondary)
            }
            if let login = github.accountLogin {
                LabeledContent("Connected account") {
                    HStack {
                        Text(login)
                        Button("Disconnect…", role: .destructive) { loginToDisconnect = login }
                            .disabled(!github.canDisconnect)
                            .alert(
                                "Disconnect GitHub from \(model.mac.object)?",
                                isPresented: Binding(get: { loginToDisconnect != nil }, set: { if !$0 { loginToDisconnect = nil } }),
                                presenting: loginToDisconnect
                            ) { confirmedLogin in
                                Button("Cancel", role: .cancel) {}
                                Button("Disconnect", role: .destructive) { model.signOut(confirmedLogin: confirmedLogin) }
                            } message: { confirmedLogin in
                                if let manager = github.managerName {
                                    Text("This signs out \(confirmedLogin). \(manager) will continue managing this Mac’s runners.")
                                } else {
                                    Text("Accepted jobs finish. New GitHub jobs stay queued until you reconnect \(confirmedLogin).")
                                }
                            }
                    }
                }
                if github.managerName == nil, let url = github.addOrganizationURL {
                    Link("Add Organization…", destination: url)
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
                } else {
                    ProgressView("Contacting GitHub…")
                }
                Button("Cancel") { model.cancelSignIn() }
            } else if github.hasRestored, github.managerName == nil {
                Text("Connect GitHub to register runners for your repositories. The sign-in is saved in \(model.mac.possessive) Keychain.")
                    .foregroundStyle(.secondary)
                Button("Connect GitHub…") { model.signIn() }
                    .disabled(github.isBusy)
                    .accessibilityIdentifier("github-sign-in")
            }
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
        let currentOwner = owners.contains(owner) ? owner : ""
        let filtered = !isSignedIn ? choices.filter { statuses[$0.id] != nil } : choices.filter {
            (currentOwner.isEmpty || $0.ownerName == currentOwner) && (query.isEmpty || $0.fullName.localizedStandardContains(query))
        }
        Section {
            if isSignedIn {
                HStack {
                    Button("Add Repositories on GitHub…") { model.addRepositories() }
                        .disabled(github.isBusy)
                    Spacer()
                    if github.isSavingSelection || github.isSynchronizing {
                        ProgressView().controlSize(.small).accessibilityLabel("Synchronizing runner registrations")
                    }
                    Text("\(selection.count) of \(choices.count) selected").foregroundStyle(.secondary)
                }
                if !choices.isEmpty {
                    TextField("Search repositories", text: $query, prompt: Text("Owner or repository name"))
                        .accessibilityIdentifier("repository-search")
                    Picker("Owner", selection: Binding(get: { currentOwner }, set: { owner = $0 })) {
                        Text("All Owners").tag("")
                        ForEach(owners, id: \.self) { name in
                            Text(name == github.accountLogin ? "\(name) · Personal" : name).tag(name)
                        }
                    }
                    if let url = github.addOrganizationURL { Link("Add Organization…", destination: url) }
                    if let url = github.ownerSettings?[currentOwner] {
                        Link("Manage \(currentOwner) on GitHub…", destination: url)
                    }
                }
                if github.supportsRepositoryEdits != true {
                    ErrorText("Update XcodeHomeRunner on the managing host to edit each group separately.")
                }
                if let error = github.errorMessage { ErrorText(error) }
                if model.canRetryRegistration {
                    Button("Retry Registration") { model.retryRegistration() }
                } else if github.supportsRegistrationRetry != true && github.hasRegistrationError {
                    Text("This host retries registration periodically. Update the host to retry immediately.")
                        .font(.callout).foregroundStyle(.secondary)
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
                if github.isLoadingRepositories {
                    ProgressView()
                        .controlSize(.mini)
                        .accessibilityLabel("Loading repositories")
                        .transition(.opacity)
                } else if isSignedIn {
                    Button("Reload", systemImage: "arrow.clockwise") { model.reloadRepositories() }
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
                            if github.changedVisibility?.contains(repository.id) == true {
                                Text("Visibility changed. Deselect and save, then select again to authorize jobs.")
                            } else if github.savedRepositoryIDs.contains(repository.id), let state = model.publicAvailability(for: repository.id) {
                                Text(state)
                            } else if repository.visibility == "internal" {
                                Text("Internal · Native execution disabled")
                            } else if repository.isPrivate == false && repository.visibility == nil {
                                Text("Public · Older hosts can run jobs directly. Update the host before using runners.")
                            } else if model.scope == .other {
                                Text("Visibility unverified · Runner registration unavailable")
                            }
                            if let status = statuses[repository.id] { registrationStatus(status) }
                        }
                        .disabled(model.isSavingRepositories || github.isBusy || !isSignedIn || github.supportsRepositoryEdits != true)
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
        model.editsEnvironment = true
        saving = model
        super.init(rootView: EnvironmentsView(model: model))
        sizingOptions = []
    }

    required init?(coder: NSCoder) { nil }
}

struct EnvironmentsView: View {
    let model: OverviewModel
    enum Selection: Hashable {
        case shared(HostJobOptions.Kind)
        case signing(Int)
    }
    @State private var selected: Selection? = .shared(.buildSettings)
    @State private var remote: DistributionReport?
    @State private var error: String?

    private var repositories: [GitHubRepository] {
        guard let github = model.github, github.managerName == nil else { return [] }
        return github.repositories(in: .privateRunners).filter { github.savedRepositoryIDs.contains($0.id) }
    }

    var body: some View {
        HSplitView {
            List(selection: $selected) {
                Section("Shared · xcodebuild") {
                    Label("Build Settings", systemImage: "hammer").tag(Selection.shared(.buildSettings))
                    Label("Environment Variables", systemImage: "terminal").tag(Selection.shared(.environment))
                }
                Section("Private Repositories") {
                    ForEach(repositories) { repo in
                        Label(repo.fullName, systemImage: "lock").tag(Selection.signing(repo.id))
                    }
                }
            }
            .listStyle(.inset)
            .frame(minWidth: 180, idealWidth: 210, maxWidth: 300)
            VStack(alignment: .leading) {
                if let connection = model.connection {
                    Form { MacConnectionRows(connection: connection) }.formStyle(.grouped)
                } else if let manager = model.github?.managerName {
                    ContentUnavailableView("Managed by \(manager)", systemImage: "desktopcomputer",
                        description: Text("Edit shared settings on \(manager)."))
                } else if case .signing(let id) = selected, let repo = repositories.first(where: { $0.id == id }) {
                    SigningView(repository: repo, settings: model.localManager,
                                remote: remote?.environments.first { $0.id == id }) { request in
                        remote = try await model.distributionReport(request)
                    }.id(id)
                    if let error { ErrorText(error) }
                } else if case .shared(let kind) = selected, model.jobOptions != nil {
                    JobOptionsSection(model: model, kind: kind).id(kind)
                } else if model.jobOptionsError == nil {
                    ContentUnavailableView("No shared settings", systemImage: "key",
                        description: Text("Choose a category on the managing host."))
                }
                if let error = model.jobOptionsError { ErrorText(error) }
            }
            .padding().frame(minWidth: 300, maxWidth: .infinity, maxHeight: .infinity)
        }
        .task { await model.watch() }
        .task(id: selected) {
            guard case .signing = selected else { return }
            error = nil
            remote = nil
            do {
                let report = try await model.distributionReport()
                if !Task.isCancelled { remote = report }
            } catch { if !Task.isCancelled { self.error = error.localizedDescription } }
        }
    }
}

private struct JobOptionsSection: View {
    let model: OverviewModel
    let kind: HostJobOptions.Kind
    @State private var selection: HostJobOptions.Entry.ID?

    var body: some View {
        let rows = Binding(get: { model[jobOptions: kind] }, set: { model[jobOptions: kind] = $0 })
        VStack(alignment: .leading, spacing: 8) {
            Text(kind == .buildSettings ? "Build Settings" : "Environment Variables").font(.title2.bold())
            Text("Shared with this host and its runners. Use only nonsecret values.").foregroundStyle(.secondary)
            VStack(alignment: .leading, spacing: 4) {
                Table(rows, selection: $selection) {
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
