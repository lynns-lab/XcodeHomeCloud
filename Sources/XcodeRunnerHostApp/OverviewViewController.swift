import AppKit
import ParameterStoreKit
import SwiftUI
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// GitHub sign-in and repository settings.
@MainActor
final class OverviewViewController: NSHostingController<OverviewView>, SavingPaneViewController {
    let saving: any PaneSaving

    init(model: OverviewModel, window: ClientWindowModel) {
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
    let window: ClientWindowModel
    @State private var loginToDisconnect: String?

    var body: some View {
        if model.pane == .github {
            githubSettings
        } else if model.waitingForSettings {
            ProgressView("Loading repositories…")
        } else if let github = model.github {
            let messages = window.paneMessages
            repositories(github)
                .alert(messages.first ?? "", isPresented: $model.showingIssue) {
                    if model.needsPublicVM {
                        Button("Runners") { window.pane = .settings(.runners) }
                    }
                    if model.showsRetryRegistration {
                        Button("Retry Registration") { model.retryRegistration() }
                            .disabled(!model.canRetryRegistration)
                    }
                    Button("OK", role: .cancel) {}
                } message: {
                    Text(messages.dropFirst().joined(separator: "\n\n"))
                }
        }
    }

    @ViewBuilder private func repositories(_ github: GitHubReport) -> some View {
        if let coordinator = github.coordinatorName {
            ContentUnavailableView("Managed by \(coordinator)", systemImage: "desktopcomputer")
        } else if github.configurationReadError != nil {
            ContentUnavailableView("Cannot Read Repository Settings", systemImage: "exclamationmark.triangle")
        } else if github.accountLogin == nil && github.runnerStatuses.isEmpty {
            if github.hasRestored && !github.isBusy {
                ContentUnavailableView {
                    Label("GitHub Not Connected", systemImage: "person.crop.circle.badge.exclamationmark")
                } actions: {
                    if model.coordinator.canAdminister {
                        Button("Connect GitHub…") { window.pane = .settings(.github) }
                    } else {
                        Text("Ask an Admin to connect GitHub.")
                    }
                }
            }
        } else {
            if let environments = window.panes?.environments {
                RepositoryDetail(model: model, environments: environments, window: window)
            }
        }
    }

    private var githubSettings: some View {
        Form {
            if let github = model.github, github.accountLogin != nil || github.isConnecting
                || (github.hasRestored && github.coordinatorName == nil) || !model.accountErrors.isEmpty {
                account(github)
            }
            if let github = model.github, github.accountLogin != nil, github.coordinatorName == nil {
                Section("GitHub App") {
                    Button("Add Repositories on GitHub…") { model.coordinator.addRepositories() }
                    Button("Manage Repositories") { window.pane = .settings(.repositories(window.repositoryScope)) }
                }
                Section("Runner Registration") {
                    ForEach([RepositoryScope.privateRunners, .publicRunners], id: \.self) { scope in
                        LabeledContent(scope.title) {
                            Text(github.selectionSummary(in: scope))
                            Button("Manage") { window.pane = .settings(.repositories(scope)) }
                        }
                    }
                }
            } else if let manager = model.github?.coordinatorName {
                Text("Managed by \(manager)").foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// A managed runner can sign out of an earlier account stored in its Keychain.
    /// Only the coordinator needs to sign in.
    private func account(_ github: GitHubReport) -> some View {
        let showsConnect = github.hasRestored && github.coordinatorName == nil && github.accountLogin == nil && !github.isConnecting
        return Section {
            Group {
                if let login = github.accountLogin {
                    LabeledContent("Connected account") {
                        Text(login)
                        Button("Disconnect…", role: .destructive) { loginToDisconnect = login }
                            .disabled(!github.canDisconnect)
                            .alert(
                                "Disconnect GitHub from \(model.coordinator.mac.object)?",
                                isPresented: Binding(get: { loginToDisconnect != nil }, set: { if !$0 { loginToDisconnect = nil } }),
                                presenting: loginToDisconnect
                            ) { confirmedLogin in
                                Button("Cancel", role: .cancel) {}
                                Button("Disconnect", role: .destructive) { model.signOut(confirmedLogin: confirmedLogin) }
                            } message: { confirmedLogin in
                                if let coordinator = github.coordinatorName {
                                    Text("This signs out \(confirmedLogin). \(coordinator) will continue managing this Mac’s runners.")
                                } else {
                                    Text("Accepted jobs finish. New GitHub jobs stay queued until you reconnect \(confirmedLogin).")
                                }
                            }
                    }
                    if github.coordinatorName == nil {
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
                    Button("Cancel") { model.coordinator.cancelSignIn() }
                } else if showsConnect {
                    Button("Connect GitHub…") { model.coordinator.signIn() }
                        .disabled(github.isBusy)
                        .accessibilityIdentifier("github-sign-in")
                }
            }
            .disabled(!model.coordinator.canAdminister || model.connection != nil || model.coordinator.isWaitingForGitHub)
        } header: {
            GeneralSectionHeader(title: "GitHub", messages: model.accountErrors)
        } footer: {
            if showsConnect {
                Text("GitHub credentials will be saved in the Keychain on \(model.coordinator.name).")
            }
        }
    }
}

struct ThisMacSettings: View {
    let window: ClientWindowModel

    var body: some View {
        Form {
            if let notice = window.pairing.removalNotice {
                Section("Check Disconnection") {
                    Text(notice).textSelection(.enabled)
                    Button("Dismiss") { window.pairing.dismissRemovalNotice() }
                }
            }
            thisMac
            if let service = window.service, window.showingPairedHost {
                HostClientsSection(management: service.management)
            }
        }
        .formStyle(.grouped)
        .frame(minWidth: 440, idealWidth: 540, minHeight: 300, idealHeight: 440)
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
                ClientLoginToggle(login: login)
            }
            if case .remote(let hosts, let paired) = window.coordinator,
               let access = hosts.settings(of: paired.id)?.report?.access {
                LabeledContent("Access", value: access.title)
            }
            let grant = pairing.grantedHost
            let host = pairing.clientHost
            if let management = service?.management, let coordinator = management.coordinator {
                LabeledContent("Managed by") {
                    Text(coordinator.name)
                    if let mismatch = management.versionMismatches[coordinator.id] {
                        StatusDetails(title: "Update required", messages: [
                            "\(mismatch.explanation(of: coordinator.name, for: .thisMac)) Until then, \(coordinator.name) cannot manage this Mac."
                        ])
                    }
                    if let host, host.hostID == grant?.hostID {
                        if window.coordinator?.pairingID != host.id {
                            Button("Show Group") {
                                window.showPairedHost()
                                window.showDashboard()
                            }
                        }
                        DisconnectHostMenu(pairing: pairing)
                    } else if let grant, window.coordinator?.remoteHost?.hostID != grant.hostID {
                        Button("Show Group") {
                            window.showGroup()
                            window.showDashboard()
                        }
                    }
                }
            }
            if let host, host.hostID != grant?.hostID {
                LabeledContent(host.name) {
                    if window.coordinator?.pairingID != host.id {
                        Button("Show Group") {
                            window.showPairedHost()
                            window.showDashboard()
                        }
                    } else if service != nil, grant == nil {
                        Button("Show This Mac Only") {
                            window.showThisMac()
                            window.showDashboard()
                        }
                    }
                    DisconnectHostMenu(pairing: pairing)
                }
            }
        } header: {
            GeneralSectionHeader(title: "This Mac", messages: [
                service?.management.pairingMessage(for: .coordinator), service?.management.errorMessage(for: .coordinator),
                service?.managedMacs.pairingMessage, service?.pauseError, pairing.pairingMessage
            ].compactMap { $0 })
        }
    }

}

struct RepositoryList: View {
    let model: OverviewModel
    let panes: WindowPanes
    let window: ClientWindowModel

    var body: some View {
        let environments = panes.environments
        let rows = model.repositoryRows
        VStack(spacing: 0) {
            Picker("Visibility", selection: Binding(get: { model.scope ?? .privateRunners }, set: {
                window.pane = .settings(.repositories($0))
            })) {
                ForEach(panes.repositoryScopes, id: \.self) { scope in
                    Text(scope == .privateRunners ? "Private" : scope == .publicRunners ? "Public" : "Other").tag(scope)
                }
            }
            .pickerStyle(.segmented).labelsHidden().padding(12)
            List(rows, selection: Binding(get: { environments.selectedRepositoryID }, set: { id in
                if let id { environments.selectedRepositoryID = id }
            })) { row in
                HStack {
                    Label(row.name, systemImage: model.scope == .privateRunners ? "lock" : model.scope == .publicRunners ? "globe" : "folder")
                        .lineLimit(1).truncationMode(.middle)
                    Spacer()
                    if let warning = row.warning ?? row.error ?? row.guidance {
                        Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
                            .accessibilityLabel(warning).help(warning)
                    }
                    if row.selected == true, row.guidance == nil {
                        Image(systemName: "checkmark.circle").foregroundStyle(.green).accessibilityLabel("Selected")
                    }
                }
                .padding(.vertical, 6)
            }
            .listStyle(.inset)
            .overlay {
                if rows.isEmpty {
                    if model.waitingForSettings || model.github?.isLoadingRepositories == true {
                        ProgressView()
                    } else {
                        ContentUnavailableView(model.query.isEmpty && model.selectedOwner.isEmpty ? "No Repositories" : "No Matching Repositories",
                                               systemImage: "folder")
                    }
                }
            }
            Divider()
            HStack {
                Text("\(model.selection.count) selected").foregroundStyle(.secondary)
                Spacer()
                if model.showsRetryRegistration {
                    Button("Retry Registration") { model.retryRegistration() }.disabled(!model.canRetryRegistration)
                }
            }
            .padding(12)
        }
    }
}

private struct RepositoryDetail: View {
    let model: OverviewModel
    let environments: OverviewModel
    let window: ClientWindowModel

    var body: some View {
        VStack(spacing: 0) {
            if let row = model.repositoryRows.first(where: { $0.id == environments.selectedRepositoryID }) {
                RepositoryHeader(model: model, row: row)
                if let environment = environments.selectedRepositoryEnvironment,
                   model.scope == RepositoryScope(environment.repository) {
                    RepositoryEnvironmentView(model: environments, environment: environment, window: window)
                        .id(ObjectIdentifier(environment))
                } else if model.scope == .other {
                    ContentUnavailableView("Run History Only", systemImage: "clock",
                        description: Text("Selected repositories appear in Runs. Their jobs won’t run on your Macs."))
                } else if model.waitingForSettings {
                    ProgressView()
                } else {
                    ContentUnavailableView("Repository Settings", systemImage: "folder",
                        description: Text(model.coordinator.canAdminister
                            ? row.guidance ?? "Select the repository and save to configure its environment."
                            : "Ask an Admin to enable this repository."))
                }
            } else {
                ContentUnavailableView("Select a Repository", systemImage: "folder")
            }
        }
        .disabled(model.connection != nil)
    }
}

private struct RepositoryHeader: View {
    let model: OverviewModel
    let row: OverviewModel.RepositoryRow

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label(row.name, systemImage: model.scope == .privateRunners ? "lock" : "folder")
                    .font(.title2.bold()).lineLimit(1).truncationMode(.middle).help(row.name)
                Spacer()
                if row.selected != nil, model.coordinator.canAdminister {
                    Toggle("Selected", isOn: Binding(get: { model.selection.contains(row.id) }, set: { enabled in
                        if enabled { model.selection.insert(row.id) } else { model.selection.remove(row.id) }
                    }))
                    .toggleStyle(.switch)
                    .disabled(model.isSavingRepositories || model.github?.isSavingSelection == true || model.github?.accountLogin == nil)
                }
            }
            if let status = row.status {
                if row.details.isEmpty { Text(status).foregroundStyle(.secondary) }
                else { StatusDetails(title: status, messages: row.details) }
            }
        }
        .padding()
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

struct AccessView: View {
    let model: OverviewModel

    var body: some View {
        Form {
            if let management = model.coordinator.localSettings?.management {
                HostClientsSection(management: management)
            }
            if let report = model.coordinator.accessReport, model.coordinator.managedBy == nil {
                Section("Access") {
                    LabeledContent("This Mac", value: report.access.title)
                    ForEach(report.macs.filter { $0.id != model.coordinator.submitterID }) { mac in
                        Picker(selection: Binding(get: { mac.access }, set: { value in
                            model.setAccess(value, for: mac.id)
                        })) {
                            ForEach(MacAccess.allCases, id: \.self) { Text($0.title).tag($0) }
                        } label: {
                            Text(mac.name)
                            Text(String(mac.id.uuidString.prefix(8)))
                        }
                        .disabled(model.changingAccess || model.connection != nil)
                    }
                }
                Section("Access Levels") {
                    LabeledContent("Developer", value: "Submit builds and tests and review run history.")
                    LabeledContent("Admin", value: "Also manage runners, release keys and paired Macs.")
                    Text("TestFlight requires separate approval for the Mac and GitHub account.").foregroundStyle(.secondary)
                }
            }
        }
        .formStyle(.grouped)
        .alert("Couldn’t Change Access", isPresented: Binding(
            get: { model.accessError != nil }, set: { if !$0 { model.accessError = nil } }
        ), presenting: model.accessError) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
    }
}

struct ReleaseKeysList: View {
    let model: OverviewModel

    var body: some View {
        @Bindable var model = model
        let keychain = model.keychain
        List(selection: $model.selectedKeyID) {
            ForEach(["Signing Identities", "Apple Services", "Shared Secrets"], id: \.self) { group in
                Section(group) {
                    ForEach(keychain.keys.filter { $0.group == group }) { key in
                        Label(key.name, systemImage: key.symbol).tag(key.id)
                    }
                }
            }
            if model.coordinator.localSettings != nil || keychain.sync != nil {
                Button("iCloud Keychain…", systemImage: "icloud") { keychain.showingCloud = true }
                    .disabled(model.connection != nil || keychain.saving)
            }
            if keychain.sync?.problems.isEmpty == false {
                ErrorText("Some signing identities need attention. Open iCloud Keychain for details.")
            }
            if let warning = keychain.warning { ErrorText(warning) }
            if let error = keychain.issue {
                ErrorText(error)
                Button("Refresh") { keychain.update(model.coordinator, visible: true, refresh: true) }
            }
        }
        .listStyle(.inset)
        .safeAreaBar(edge: .bottom) {
            Button("Add Key…", systemImage: "plus") { keychain.editor = ReleaseKeyEditorDraft() }
                .disabled(model.connection != nil || !keychain.canEdit)
                .padding()
        }
    }
}

struct ReleaseKeysView: View {
    let model: OverviewModel

    var body: some View {
        @Bindable var keychain = model.keychain
        Group {
            if let name = model.coordinator.managedBy {
                ContentUnavailableView("Managed by \(name)", systemImage: "desktopcomputer")
            } else if let key = model.selectedKey {
                ReleaseKeyView(model: model, key: key).id(key.id)
            } else {
                ContentUnavailableView("Select a Release Key", systemImage: "key",
                    description: Text("Choose a key to review its permissions and repositories."))
            }
        }
        .disabled(model.connection != nil)
        .sheet(isPresented: $keychain.showingCloud) { ReleaseCloudView(model: model) }
        .sheet(item: $keychain.editor) { draft in ReleaseKeyEditor(model: model, draft: draft) }
        .alert("Couldn’t Update Release Key", isPresented: Binding(
            get: { keychain.changeError != nil }, set: { if !$0 { keychain.changeError = nil } }
        ), presenting: keychain.changeError) { _ in
            Button("OK", role: .cancel) {}
        } message: { Text($0) }
    }
}

struct EnvironmentsView: View {
    @Bindable var model: OverviewModel

    var body: some View {
        VStack(spacing: 0) {
            if let name = model.coordinator.managedBy {
                ContentUnavailableView("Managed by \(name)", systemImage: "desktopcomputer")
            } else if model.jobOptions != nil {
                Picker("Shared xcodebuild settings", selection: $model.sharedKind) {
                    Text("Build Settings").tag(HostJobOptions.Kind.buildSettings)
                    Text("Environment Variables").tag(HostJobOptions.Kind.environment)
                }
                .pickerStyle(.segmented).labelsHidden().padding()
                JobOptionsSection(model: model, kind: model.sharedKind).id(model.sharedKind)
            } else if !model.waitingForSettings && model.connection == nil {
                ContentUnavailableView("Shared Settings Unavailable", systemImage: "hammer")
            } else { ProgressView() }
        }
        .disabled(model.connection != nil)
        .alert(model.jobOptionsError ?? "", isPresented: $model.showingIssue) { Button("OK", role: .cancel) {} }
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
        if kind == .buildSettings {
            GroupBox("Swift Build") {
                HStack {
                    TextField("Release", text: $model.swiftBuildVersion, prompt: Text("Runner default"))
                        .accessibilityIdentifier("swift-build-release")
                    Button("Use Latest") { model.swiftBuildVersion = "latest" }
                    Button("Use Runner Defaults") { model.swiftBuildVersion = "" }
                        .disabled(model.swiftBuildVersion.isEmpty)
                }
                Text("Enter a tag such as v0.6.1. Saving downloads the selected release once and pins it for native jobs and public VMs.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.isSavingJobOptions || !model.coordinator.canAdminister)
            .padding([.horizontal, .top])
            GroupBox("Compilation Cache") {
                HStack {
                    Picker("Swift batch count", selection: Binding(
                        get: { model.swiftBatchCount != nil },
                        set: { model.swiftBatchCount = $0 ? 10 : nil }
                    )) {
                        Text("Automatic").tag(false)
                        Text("Fixed").tag(true)
                    }
                    .fixedSize()
                    if let count = model.swiftBatchCount {
                        Stepper("\(count)", value: Binding(
                            get: { model.swiftBatchCount ?? count },
                            set: { model.swiftBatchCount = $0 }
                        ), in: 1...Int.max)
                        .fixedSize()
                    }
                    Spacer()
                }
                Text("Automatic lets each Mac choose. A fixed count helps Macs with different CPU core counts reuse Swift builds.")
                    .foregroundStyle(.secondary).frame(maxWidth: .infinity, alignment: .leading)
            }
            .disabled(model.isSavingJobOptions || !model.coordinator.canAdminister)
            .padding([.horizontal, .top])
        }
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
                EnvironmentRowActions(editLabel: "Edit…", confirmation: "Delete \(option.name) from \(kind == .buildSettings ? "Build Settings" : "Environment Variables")?") {
                    model.editingOption = option
                } remove: {
                    rows.wrappedValue.removeAll { $0.id == option.id }
                }
            }
            .width(48)
        }
        .disabled(model.isSavingJobOptions || !model.coordinator.canAdminister)
        .overlay {
            if rows.wrappedValue.isEmpty {
                ContentUnavailableView("No \(kind == .buildSettings ? "Build Settings" : "Environment Variables")", systemImage: kind == .buildSettings ? "hammer" : "terminal")
            }
        }
        .safeAreaBar(edge: .bottom, alignment: .leading) {
            Text("Use only nonsecret values.").foregroundStyle(.secondary).padding()
        }
        .sheet(item: $model.editingOption) { entry in
            JobOptionEditor(entry: entry, kind: kind, model: model)
        }
    }
}

private struct JobOptionEditor: View {
    @State var entry: HostJobOptions.Entry
    let kind: HostJobOptions.Kind
    let model: OverviewModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let editing = model[jobOptions: kind].contains { $0.id == entry.id }
        Form {
            Section {
                TextField("Name", text: $entry.name)
                TextField("Value", text: $entry.value, axis: .vertical).lineLimit(1...6)
            } header: {
                let name = kind == .buildSettings ? "Build Setting" : "Environment Variable"
                Text(editing ? "Edit " + name : "Add " + name)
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
                    model.updateJobOption(entry, in: kind)
                    dismiss()
                }
            }
        }
    }
}
