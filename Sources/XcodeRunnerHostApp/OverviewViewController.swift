import AppKit
import ParameterStoreKit
import SwiftUI
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// General and the repository panes: a Mac's roles, GitHub sign-in, repositories, and pairings with other Macs.
@MainActor
final class OverviewViewController: NSHostingController<OverviewView>, SavingPaneViewController {
    let saving: any PaneSaving

    init(model: OverviewModel, window: DashboardWindowModel) {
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
    let window: DashboardWindowModel
    @State private var loginToDisconnect: String?

    var body: some View {
        if model.pane == .general {
            general
        } else if model.waitingForSettings {
            Color.clear
        } else if let github = model.github {
            repositories(github)
                .alert(model.repositoryMessages.first ?? "", isPresented: $model.showingIssue) {
                    if model.needsPublicVM {
                        Button("All Runners") { window.pane = .settings(.runners) }
                    }
                    if model.showsRetryRegistration {
                        Button("Retry Registration") { model.retryRegistration() }
                            .disabled(!model.canRetryRegistration)
                    }
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(model.repositoryMessages.dropFirst().joined(separator: "\n\n"))
                }
        }
    }

    @ViewBuilder private func repositories(_ github: GitHubReport) -> some View {
        if let manager = github.managerName {
            ContentUnavailableView("Managed by \(manager)", systemImage: "desktopcomputer")
        } else if github.configurationReadError != nil {
            ContentUnavailableView("Cannot Read Repository Settings", systemImage: "exclamationmark.triangle")
        } else if github.accountLogin == nil && github.runnerStatuses.isEmpty {
            if github.hasRestored && !github.isBusy {
                ContentUnavailableView {
                    Label("GitHub Not Connected", systemImage: "person.crop.circle.badge.exclamationmark")
                } actions: {
                    Button("Connect GitHub in General…") { window.pane = .settings(.general) }
                }
            }
        } else {
            RepositoryList(model: model, github: github, window: window)
        }
    }

    private var general: some View {
        Form {
            if let github = model.github, github.accountLogin != nil || github.isConnecting
                || (github.hasRestored && github.managerName == nil) || !model.accountErrors.isEmpty {
                account(github)
            }
            if let service = window.service {
                HostDashboardsSection(management: service.management)
            }
            thisMac
        }
        .formStyle(.grouped)
    }

    private var thisMac: some View {
        let pairing = window.pairing
        let service = window.service
        return Section {
            if let service {
                MacRoleRows(service: service)
            }
            if let login = window.login {
                if let setup = login.setup { ThisMacSetupRow(setup: setup, window: window) }
                DashboardLoginToggle(login: login)
            }
            let grant = pairing.grantedHost
            let host = pairing.dashboardHost
            if let management = service?.management, let manager = management.manager {
                LabeledContent("Managed by") {
                    Text(manager.name)
                    if let mismatch = management.versionMismatches[manager.id] {
                        StatusDetails(title: "Update required", messages: [
                            "\(mismatch.explanation(of: manager.name, for: .thisMac)) Until then, \(manager.name) cannot manage this Mac."
                        ])
                    }
                    if let host, host.hostID == grant?.hostID {
                        if window.manager?.pairingID != host.id {
                            Button("Show Group") { window.showPairedHost() }
                        }
                        DisconnectHostMenu(pairing: pairing)
                    } else if let grant, window.manager?.remoteHost?.hostID != grant.hostID {
                        Button("Show Group") { window.showGroup() }
                    }
                }
            }
            if let host, host.hostID != grant?.hostID {
                LabeledContent(host.name) {
                    if window.manager?.pairingID != host.id {
                        Button("Show Group") { window.showPairedHost() }
                    } else if service != nil, grant == nil {
                        Button("Show This Mac Only") { window.showThisMac() }
                    }
                    DisconnectHostMenu(pairing: pairing)
                }
            } else if let recovery = pairing.legacyHostMessage {
                Text(recovery)
                DisconnectHostMenu(pairing: pairing)
            }
        } header: {
            GeneralSectionHeader(title: "This Mac", messages: [
                service?.management.pairingMessage(for: .manager), service?.management.errorMessage(for: .manager),
                service?.managedMacs.pairingMessage, service?.pauseError, pairing.pairingMessage
            ].compactMap { $0 })
        }
    }

    /// A managed runner can sign out of an earlier account stored in its Keychain.
    /// Only the manager needs to sign in.
    private func account(_ github: GitHubReport) -> some View {
        let showsConnect = github.hasRestored && github.managerName == nil && github.accountLogin == nil && !github.isConnecting
        return Section {
            Group {
                if let login = github.accountLogin {
                    LabeledContent("Connected account") {
                        Text(login)
                        Button("Disconnect…", role: .destructive) { loginToDisconnect = login }
                            .disabled(!github.canDisconnect)
                            .alert(
                                "Disconnect GitHub from \(model.manager.mac.object)?",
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
                    }
                    Button("Cancel") { model.manager.cancelSignIn() }
                } else if showsConnect {
                    Button("Connect GitHub…") { model.manager.signIn() }
                        .disabled(github.isBusy)
                        .accessibilityIdentifier("github-sign-in")
                }
            }
            .disabled(model.connection != nil || model.manager.isWaitingForGitHub)
        } header: {
            GeneralSectionHeader(title: "GitHub", messages: model.accountErrors)
        } footer: {
            if showsConnect {
                Text("GitHub credentials will be saved in the Keychain on \(model.manager.name).")
            }
        }
    }
}

private struct RepositoryList: View {
    let model: OverviewModel
    let github: GitHubReport
    let window: DashboardWindowModel

    var body: some View {
        let owner = model.selectedOwner
        let query = model.query
        let matches = { (name: String) in
            (owner.isEmpty || name.hasPrefix(owner + "/")) && (query.isEmpty || name.localizedStandardContains(query))
        }
        let repositories = model.repositories.filter { matches($0.fullName) }
        let unlisted = model.unlisted.filter { matches($0.fullName) }
        let statuses = Dictionary(github.runnerStatuses.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let vmErrors = model.publicRepositoryErrors
        let selection = model.selection
        Form {
            Section {
                ForEach(repositories) { repository in
                    let id = repository.id
                    LabeledContent(repository.fullName) {
                        if github.changedVisibility.contains(id) {
                            StatusDetails(title: "Visibility changed", messages: [
                                "Deselect and save, then select again to authorize jobs."
                            ])
                        } else if let error = statuses[id]?.errorMessage ?? (selection.contains(id) ? vmErrors[id] : nil) {
                            StatusDetails(title: error, messages: [error])
                        } else if model.scope == .other && repository.visibility != "internal" {
                            Text("Visibility unverified")
                        }
                        Toggle(repository.fullName, isOn: Binding(
                            get: { selection.contains(id) },
                            set: { if $0 { model.selection.insert(id) } else { model.selection.remove(id) } }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .disabled(model.connection != nil || model.isSavingRepositories || github.isSavingSelection || github.accountLogin == nil)
                    }
                }
                ForEach(unlisted) { status in
                    LabeledContent(status.fullName) {
                        if let error = status.errorMessage { StatusDetails(title: error, messages: [error]) }
                    }
                }
            } footer: {
                if github.accountLogin == nil {
                    Button("Connect GitHub in General…") { window.pane = .settings(.general) }
                } else if model.showsRetryRegistration && model.repositoryMessages.isEmpty {
                    Button("Retry Registration") { model.retryRegistration() }
                        .disabled(!model.canRetryRegistration)
                }
            }
        }
        .formStyle(.grouped)
        .overlay {
            if repositories.isEmpty && unlisted.isEmpty {
                if !query.isEmpty || !owner.isEmpty {
                    ContentUnavailableView("No Matching Repositories", systemImage: "magnifyingglass")
                } else if !github.isLoadingRepositories && !model.manager.isWaitingForGitHub && model.repositoryMessages.isEmpty {
                    ContentUnavailableView("No Repositories", systemImage: "folder")
                }
            }
        }
    }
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
    @Bindable var model: OverviewModel

    var body: some View {
        Group {
            if let manager = model.github?.managerName {
                ContentUnavailableView("Managed by \(manager)", systemImage: "desktopcomputer")
            } else if let environment = model.selectedRepositoryEnvironment {
                RepositoryEnvironmentView(model: model, environment: environment)
                    .id(ObjectIdentifier(environment))
            } else if case .shared(let kind) = model.selectedEnvironment, model.jobOptions != nil {
                JobOptionsSection(model: model, kind: kind).id(kind)
            } else if !model.waitingForSettings && model.connection == nil {
                if case .shared = model.selectedEnvironment {
                    ContentUnavailableView("Shared Settings Unavailable", systemImage: "key")
                } else if model.selectedEnvironment == nil {
                    ContentUnavailableView("Select an Environment", systemImage: "key")
                }
            }
        }
        .disabled(model.connection != nil)
        .alert(model.environmentMessages.first ?? "", isPresented: $model.showingIssue) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.environmentMessages.dropFirst().joined(separator: "\n\n"))
        }
    }
}

struct EnvironmentRowActions: View {
    let editLabel: String
    let confirmation: String
    let edit: () -> Void
    let remove: () -> Void
    @State private var confirming = false

    var body: some View {
        ControlGroup {
            Button(editLabel, systemImage: "pencil", action: edit).help(editLabel)
            Button("Delete…", systemImage: "trash", role: .destructive) { confirming = true }
                .help("Delete…")
        }
        .labelStyle(.iconOnly)
        .controlSize(.small)
        .confirmationDialog(confirmation, isPresented: $confirming, titleVisibility: .visible) {
            Button("Delete", role: .destructive, action: remove)
        }
    }
}

private struct JobOptionsSection: View {
    @Bindable var model: OverviewModel
    let kind: HostJobOptions.Kind

    var body: some View {
        let rows = Binding(get: { model[jobOptions: kind] }, set: { model[jobOptions: kind] = $0 })
        Table(rows) {
            TableColumn("Enabled") { entry in
                Toggle("Enabled", isOn: entry.isEnabled)
                    .toggleStyle(.checkbox).labelsHidden()
            }
            .width(56)
            TableColumn("Name") { entry in Text(entry.wrappedValue.name).lineLimit(1) }
                .width(min: 54, ideal: 76)
            TableColumn("Value") { entry in Text(entry.wrappedValue.value).lineLimit(1).textSelection(.enabled) }
                .width(min: 48, ideal: 68)
            TableColumn("") { entry in
                let option = entry.wrappedValue
                EnvironmentRowActions(editLabel: "Edit…", confirmation: "Delete \(option.name) from \(model.environmentTitle)?") {
                    model.editingOption = option
                } remove: {
                    rows.wrappedValue.removeAll { $0.id == option.id }
                }
            }
            .width(48)
        }
        .disabled(model.isSavingJobOptions)
        .overlay {
            if rows.wrappedValue.isEmpty {
                ContentUnavailableView("No \(model.environmentTitle)", systemImage: kind == .buildSettings ? "hammer" : "terminal")
            }
        }
        .safeAreaBar(edge: .bottom, alignment: .leading) {
            Text("Use only nonsecret values.").foregroundStyle(.secondary).padding()
        }
        .sheet(item: $model.editingOption) { entry in
            JobOptionEditor(entry: entry, kind: kind, rows: rows)
        }
    }
}

private struct JobOptionEditor: View {
    @State var entry: HostJobOptions.Entry
    let kind: HostJobOptions.Kind
    @Binding var rows: [HostJobOptions.Entry]
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let index = rows.firstIndex { $0.id == entry.id }
        Form {
            Section {
                TextField("Name", text: $entry.name)
                TextField("Value", text: $entry.value, axis: .vertical).lineLimit(1...6)
            } header: {
                let name = kind == .buildSettings ? "Build Setting" : "Environment Variable"
                Text(index == nil ? "Add " + name : "Edit " + name)
            }
        }
        .formStyle(.grouped)
        .frame(width: 420, height: 148)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("Cancel") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button("Done") {
                    if let index { rows[index] = entry }
                    else { rows.append(entry) }
                    dismiss()
                }
            }
        }
    }
}
