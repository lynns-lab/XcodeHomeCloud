import AppKit
import ParameterStoreKit
import SwiftUI
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// General and the repository panes: a Mac's roles, GitHub sign-in, repositories, and pairings with other Macs.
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
        if model.pane == .general {
            general
        } else if model.waitingForSettings {
            Color.clear
        } else if let github = model.github {
            repositories(github)
                .disabled(!model.coordinator.canAdminister)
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
        if let coordinator = github.coordinatorName {
            ContentUnavailableView("Managed by \(coordinator)", systemImage: "desktopcomputer")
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
                || (github.hasRestored && github.coordinatorName == nil) || !model.accountErrors.isEmpty {
                account(github)
            }
            if let service = window.service {
                HostClientsSection(management: service.management)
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
                            Button("Show Group") { window.showPairedHost() }
                        }
                        DisconnectHostMenu(pairing: pairing)
                    } else if let grant, window.coordinator?.remoteHost?.hostID != grant.hostID {
                        Button("Show Group") { window.showGroup() }
                    }
                }
            }
            if let host, host.hostID != grant?.hostID {
                LabeledContent(host.name) {
                    if window.coordinator?.pairingID != host.id {
                        Button("Show Group") { window.showPairedHost() }
                    } else if service != nil, grant == nil {
                        Button("Show This Mac Only") { window.showThisMac() }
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

private struct RepositoryList: View {
    let model: OverviewModel
    let github: GitHubReport
    let window: ClientWindowModel

    var body: some View {
        let rows = model.repositoryRows
        Form {
            Section {
                ForEach(rows) { row in
                    LabeledContent(row.name) {
                        if let error = row.warning {
                            Image(systemName: "exclamationmark.triangle")
                                .foregroundStyle(.orange)
                                .accessibilityLabel(error)
                                .help(error)
                        }
                        if let status = row.status {
                            if row.details.isEmpty { Text(status) }
                            else { StatusDetails(title: status, messages: row.details) }
                        }
                        if let selected = row.selected {
                            Toggle(row.name, isOn: Binding(
                                get: { selected },
                                set: { if $0 { model.selection.insert(row.id) } else { model.selection.remove(row.id) } }
                            ))
                            .toggleStyle(.switch)
                            .labelsHidden()
                            .disabled(model.connection != nil || model.isSavingRepositories || github.isSavingSelection || github.accountLogin == nil)
                        }
                    }
                }
            } footer: {
                if model.scope == .other, rows.contains(where: { $0.selected != nil }) {
                    Text("Selecting a repository here shows its runs in Runs, but its jobs won’t run on your Macs.")
                }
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
            if rows.isEmpty {
                if !model.query.isEmpty || !model.selectedOwner.isEmpty {
                    ContentUnavailableView("No Matching Repositories", systemImage: "magnifyingglass")
                } else if !github.isLoadingRepositories && !model.coordinator.isWaitingForGitHub && model.repositoryMessages.isEmpty {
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
            repositorySection(isPrivate: true)
            repositorySection(isPrivate: false)
            if model.github?.coordinatorName == nil {
                Section("Coordinator Keychain") {
                    if let report = model.coordinator.accessReport {
                        DisclosureGroup("Macs and Access") {
                            LabeledContent("This Mac", value: report.access.title)
                            ForEach(report.macs.filter { $0.id != model.coordinator.submitterID }) { mac in
                                Picker(selection: Binding(get: { mac.access }, set: { value in
                                    model.keychain.setAccess(value, for: mac.id, using: model.coordinator)
                                })) {
                                    ForEach(MacAccess.allCases, id: \.self) { Text($0.title).tag($0) }
                                } label: {
                                    Text(mac.name)
                                    Text(String(mac.id.uuidString.prefix(8)))
                                }
                                .disabled(model.keychain.saving || model.connection != nil)
                            }
                        }
                    }
                    if model.coordinator.localSettings != nil || model.keychain.sync != nil {
                        Button("iCloud Keychain…", systemImage: "icloud") { model.keychain.showingCloud = true }
                            .disabled(model.connection != nil || model.keychain.saving)
                    }
                    if let problems = model.keychain.sync?.problems, !problems.isEmpty {
                        ErrorText("Some signing identities need attention. Open iCloud Keychain for details.")
                    }
                    if let warning = model.keychain.warning { ErrorText(warning) }
                    ForEach(["Shared Secrets", "Signing Identities", "Apple Services"], id: \.self) { group in
                        DisclosureGroup(group) {
                            ForEach(model.keychain.keys.filter { $0.group == group }) { key in
                                Label(key.name, systemImage: key.symbol).tag(Selection.releaseKey(key.id))
                            }
                        }
                    }
                    Button("Add Key…", systemImage: "plus") { model.keychain.editor = ReleaseKeyEditorDraft() }
                        .disabled(model.connection != nil || !model.keychain.canEdit)
                    if let error = model.keychain.issue {
                        ErrorText(error)
                        Button("Refresh") { model.keychain.update(model.coordinator, visible: true, refresh: true) }
                    }
                }
            }
            Section("Shared · xcodebuild") {
                Label("Build Settings", systemImage: "hammer").tag(Selection.shared(.buildSettings))
                Label("Environment Variables", systemImage: "terminal").tag(Selection.shared(.environment))
            }
        }
        .listStyle(.inset)
    }
}

struct EnvironmentsView: View {
    @Bindable var model: OverviewModel

    var body: some View {
        @Bindable var keychain = model.keychain
        Group {
            if let coordinator = model.github?.coordinatorName {
                ContentUnavailableView("Managed by \(coordinator)", systemImage: "desktopcomputer")
            } else if case .releaseKey(let id) = model.selectedEnvironment {
                if let key = model.keychain.keys.first(where: { $0.id == id }) {
                    ReleaseKeyView(model: model, key: key).id(key.id)
                } else {
                    ContentUnavailableView("Key Unavailable", systemImage: "key")
                }
            } else if let environment = model.selectedRepositoryEnvironment {
                RepositoryEnvironmentView(model: model, environment: environment)
                    .id(ObjectIdentifier(environment))
            } else if case .shared(let kind) = model.selectedEnvironment, model.jobOptions != nil {
                JobOptionsSection(model: model, kind: kind).id(kind)
            } else if !model.waitingForSettings && model.connection == nil {
                if case .shared = model.selectedEnvironment {
                    ContentUnavailableView("Shared Settings Unavailable", systemImage: "key")
                } else if model.selectedEnvironment == nil {
                    ContentUnavailableView("Select a Repository", systemImage: "shippingbox",
                        description: Text("Choose a repository to set up app distribution, secrets and variables."))
                }
            }
        }
        .disabled(model.connection != nil)
        .sheet(isPresented: $keychain.showingCloud) {
            ReleaseCloudView(model: model)
        }
        .sheet(item: $keychain.editor) { draft in
            ReleaseKeyEditor(model: model, draft: draft)
        }
        .alert("Couldn’t Update Release Key", isPresented: Binding(
            get: { keychain.changeError != nil },
            set: { if !$0 { keychain.changeError = nil } }
        ), presenting: keychain.changeError) { _ in
            Button("OK", role: .cancel) {}
        } message: { error in
            Text(error)
        }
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
                EnvironmentRowActions(editLabel: "Edit…", confirmation: "Delete \(option.name) from \(model.environmentTitle)?") {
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
                ContentUnavailableView("No \(model.environmentTitle)", systemImage: kind == .buildSettings ? "hammer" : "terminal")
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
