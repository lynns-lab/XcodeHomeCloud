import AppKit
import DistributionKit
import SwiftUI
import SecretsManagerKit
import XcodeRunnerHostProtocol

extension ReleaseKey {
    var typeName: String {
        switch kind {
        case .developerID: "Developer ID Application"
        case .notarization: "Notarization key"
        }
    }

    var symbol: String {
        switch kind {
        case .developerID: "signature"
        case .notarization: "key"
        }
    }
}

@MainActor @Observable
final class ReleaseKeychainModel {
    private(set) var keys: [ReleaseKey] = []
    private(set) var issue: String?
    var changeError: String?
    private(set) var saving = false
    var editor: ReleaseKeyEditorDraft?
    var showingCloud = false
    private(set) var sync: ReleaseSync?
    private let read = RefreshTask()
    @ObservationIgnored private var active = false

    func update(_ manager: ManagerSource, visible: Bool, refresh: Bool) {
        guard visible else {
            if active { read.stop() }
            active = false
            return
        }
        guard !saving, !active || refresh else { return }
        active = true
        read.start { [weak self] in await self?.reload(manager) }
    }

    func refresh(_ manager: ManagerSource) async {
        await read.stopAndWait()
        await reload(manager)
    }

    private func reload(_ manager: ManagerSource) async {
        do {
            let result = try await manager.releaseKeys(.list)
            try Task.checkCancellation()
            keys = result.keys
            sync = result.sync
            issue = nil
        } catch {
            if !Task.isCancelled {
                keys = []
                sync = nil
                editor = nil
                issue = error.localizedDescription
            }
        }
    }

    func configure(_ action: ReleaseCloudAction, on settings: HostSettingsModel) async throws {
        guard !saving else { throw HostSettingsError("Wait for the current change to finish.") }
        saving = true
        defer { saving = false }
        await read.stopAndWait()
        do {
            let report = try await settings.configureReleaseCloud(action)
            keys = report.keys
            sync = report.sync
            issue = nil
        } catch {
            active = false
            throw error
        }
    }

    @discardableResult func save(_ request: ReleaseKeyRequest, using model: OverviewModel) async throws -> ReleaseKeyReport {
        guard !saving else { throw HostSettingsError("Wait for the current change to finish.") }
        saving = true
        defer { saving = false }
        let report = try await model.manager.releaseKeys(request)
        await read.stopAndWait()
        keys = report.keys
        sync = report.sync
        issue = nil
        if let id = report.saved { model.selectedEnvironment = .releaseKey(id) }
        if case .releaseKey(let id) = model.selectedEnvironment, !keys.contains(where: { $0.id == id }) {
            model.selectedEnvironment = nil
        }
        return report
    }

    func change(_ request: ReleaseKeyRequest, using model: OverviewModel) {
        Task {
            do { try await save(request, using: model) }
            catch { changeError = error.localizedDescription }
        }
    }
}

struct RepositoryReleaseKeys: View {
    let model: OverviewModel
    let repository: GitHubRepository

    var body: some View {
        let keys = model.keychain.keys.filter { $0.allows(repository) }
        if !model.keychain.keys.isEmpty {
            DisclosureGroup("Manager Keychain (\(keys.count))") {
                if keys.isEmpty { Text("No keys allowed for this repository.") }
                ForEach(keys) { key in
                    Button {
                        model.selectedEnvironment = .releaseKey(key.id)
                    } label: {
                        LabeledContent {
                            Text(key.typeName)
                        } label: {
                            Label(key.name, systemImage: key.symbol)
                        }
                    }.buttonStyle(.link)
                }
            }.padding()
        }
    }
}

struct ReleaseKeyView: View {
    let model: OverviewModel
    let key: ReleaseKey
    @State private var removing = false

    var body: some View {
        let repositories = model.environmentRepositories
        let inactive = key.repositories.filter { !repositories.contains($0) }
        Form {
            Section {
                LabeledContent("Stored in", value: "\(model.manager.mac.subject) · Keychain")
                switch key.kind {
                case .developerID(let identity):
                    LabeledContent("Certificate", value: identity.name)
                    LabeledContent("SHA-256", value: identity.id).textSelection(.enabled)
                case .notarization(let id, let issuer):
                    LabeledContent("Key ID", value: id)
                    LabeledContent("Issuer ID", value: issuer.uuidString).textSelection(.enabled)
                }
                Button("Edit Key…") { model.keychain.editor = ReleaseKeyEditorDraft(key: key) }
            } header: {
                Label(key.typeName, systemImage: key.symbol)
            }
            if case .notarization = key.kind {
                SigningAccess(model: model, key: key)
            }
            Section {
                if repositories.isEmpty {
                    Text("Select repositories on the manager to allow access.")
                }
                ForEach(repositories) { repo in
                    HStack {
                        Toggle(isOn: Binding(get: { key.allows(repo) }, set: { change(repo, allow: $0) })) {
                            Label(repo.fullName, systemImage: repo.allowsNativeRunner ? "lock" : "globe")
                        }.toggleStyle(.checkbox)
                        Spacer()
                        Button("Show \(repo.fullName)", systemImage: "chevron.right") {
                            model.selectedEnvironment = .repository(repo.id)
                        }.labelStyle(.iconOnly).buttonStyle(.borderless)
                    }
                }
            } header: {
                Text("Allowed Repositories (\(repositories.filter(key.allows).count))")
            } footer: {
                if key.signing != nil {
                    Text("Allowed accounts can sign for every selected repository through its release workflow.")
                } else {
                    Text("Registry access alone does not enable automatic signing.")
                }
            }
            if !inactive.isEmpty {
                Section {
                    ForEach(inactive) { repo in
                        LabeledContent(repo.fullName) {
                            Button("Revoke", role: .destructive) { change(repo, allow: false) }
                        }
                    }
                } header: {
                    Text("Inactive Permissions")
                } footer: {
                    Text("These repositories are unavailable or have changed. A permission applies again if the original repository and visibility are restored.")
                }
            }
            Section {
                Button("Remove Key…", role: .destructive) { removing = true }
                    .confirmationDialog("Remove \(key.name) and all its repository permissions?", isPresented: $removing) {
                        Button("Remove", role: .destructive) {
                            model.keychain.change(.remove(id: key.id, revision: key.revision), using: model)
                        }
                    } message: {
                        switch key.kind {
                        case .developerID: Text("The signing identity stays installed on the manager.")
                        case .notarization: Text("This deletes the saved API key from the manager. Keep a backup of the .p8 file.")
                        }
                    }
            }
        }
        .formStyle(.grouped)
        .disabled(model.keychain.saving)
    }

    private func change(_ repository: GitHubRepository, allow: Bool) {
        model.keychain.change(.access(id: key.id, revision: key.revision, repository: repository, allow: allow), using: model)
    }
}

private struct SigningAccess: View {
    let model: OverviewModel
    let key: ReleaseKey
    @State private var identities: [DeveloperIdentity] = []
    @State private var login = ""
    @State private var issue: String?
    @State private var loading = true
    @State private var disabling = false
    @State private var tested: (revision: UUID, identity: String, syncRevision: UUID?)?

    var body: some View {
        Section {
            if let signing = key.signing {
                LabeledContent("Team ID", value: signing.teamID)
                if let identity = DeveloperIdentity.preferred(for: signing.teamID, in: identities) {
                    LabeledContent("Developer ID", value: "\(identity.name) · \(identity.id.suffix(12))")
                } else if !loading {
                    Text("Install a valid Developer ID Application identity for this team on the manager.")
                }
                Button("Prepare and Test Signing") { prepare(signing.teamID) }
                if let tested, tested.revision == key.revision, tested.syncRevision == model.keychain.sync?.revision,
                   tested.identity == DeveloperIdentity.preferred(for: signing.teamID, in: identities)?.id {
                    Label("Signing test passed on the manager", systemImage: "checkmark.circle")
                }
                Button("Disable Automatic Signing…", role: .destructive) { disabling = true }
                    .confirmationDialog("Disable signing and remove the allowed accounts?", isPresented: $disabling) {
                        Button("Disable", role: .destructive) {
                            model.keychain.change(.automatic(id: key.id, revision: key.revision, team: nil), using: model)
                        }
                    }
            } else if identities.isEmpty && !loading {
                Text("Install a Developer ID Application identity on the manager to enable automatic signing.")
            } else {
                ForEach(Set(identities.compactMap(\.teamID)).sorted(), id: \.self) { team in
                    Button("Enable for Team \(team)") { prepare(team) }
                }
            }
            if loading { ProgressView().controlSize(.small) }
            if let issue { ErrorText(issue) }
            Button("Refresh Identities") { Task { await refresh() } }.disabled(loading)
        } header: {
            Text("Automatic Signing")
        } footer: {
            Text("Setup tests the team’s latest valid Developer ID identity. Allow key export on the manager if asked. Each approved job signs in a temporary keychain. After renewing a certificate, prepare signing again.")
        }.task { await refresh() }
        if let signing = key.signing {
            Section {
                ForEach(signing.users) { user in
                    LabeledContent("@\(user.login) · \(String(user.id))") {
                        Button("Revoke", role: .destructive) {
                            model.keychain.change(.removeUser(id: key.id, revision: key.revision, user: user.id), using: model)
                        }
                    }
                }
                HStack {
                    TextField("GitHub username", text: $login)
                    Button("Allow") {
                        let request = ReleaseKeyRequest.addUser(id: key.id, revision: key.revision, login: login)
                        Task {
                            do {
                                try await model.keychain.save(request, using: model)
                                login = ""
                            } catch { model.keychain.changeError = error.localizedDescription }
                        }
                    }.disabled(login.isEmpty)
                }
            } header: {
                Text("Allowed GitHub Accounts (\(signing.users.count))")
            } footer: {
                Text("Both the original actor and anyone who reruns release.yml must be allowed. An empty list blocks all signing requests.")
            }
        }
    }

    private func prepare(_ team: String) {
        Task {
            tested = nil
            do {
                let request = ReleaseKeyRequest.automatic(id: key.id, revision: key.revision, team: team)
                let report = try await model.keychain.save(request, using: model)
                await refresh()
                guard let fingerprint = report.testedIdentity, let saved = report.keys.first(where: { $0.id == key.id }) else {
                    issue = "The manager did not confirm a signing test. Update XcodeHomeRunner on the manager and retry."
                    return
                }
                tested = (saved.revision, fingerprint, report.sync?.revision)
            } catch { model.keychain.changeError = error.localizedDescription }
        }
    }

    private func refresh() async {
        loading = true
        defer { loading = false }
        do {
            identities = try await model.manager.releaseKeys(.identities).identities
            issue = nil
        } catch {
            identities = []
            issue = error.localizedDescription
        }
    }
}

struct ReleaseKeyEditorDraft: Identifiable {
    enum Source { case installed, thisMac, certificate, notarization }
    let id = UUID()
    let key: ReleaseKey?
    var name: String
    var source: Source = .installed
    var identity = ""
    var keyID = ""
    var issuer = ""
    var certificate: Data?
    var certificateName: String?
    var password = ""
    var apiKey: Data?
    var apiKeyName: String?

    init(key: ReleaseKey? = nil) {
        self.key = key
        name = key?.name ?? ""
        switch key?.kind {
        case .developerID(let existing): identity = existing.id
        case .notarization(let id, let issuerID):
            source = .notarization
            keyID = id
            issuer = issuerID.uuidString
        case nil: break
        }
    }

    var currentIdentity: String? {
        if source == .installed, case .developerID(let existing) = key?.kind { return existing.id }
        return nil
    }

    mutating func selectAPIKey(_ data: Data, filename: String) {
        // Key IDs are assigned by App Store Connect and aren't encoded in the private key.
        if apiKey != nil || key != nil { keyID = "" }
        apiKey = data
        apiKeyName = filename
    }

    func request(local: ReleaseKeyRequest.Material? = nil) throws -> ReleaseKeyRequest {
        let material: ReleaseKeyRequest.Material?
        switch source {
        case .installed:
            if case .developerID(let existing) = key?.kind, existing.id == identity { material = nil }
            else {
                guard !identity.isEmpty else { throw HostSettingsError("Select a signing identity.") }
                material = .installed(fingerprint: identity)
            }
        case .thisMac:
            guard let local else { throw HostSettingsError("Choose a Developer ID identity on this Mac.") }
            material = local
        case .certificate:
            guard let certificate else { throw HostSettingsError("Choose a .p12 file.") }
            material = .certificate(certificate, password: password)
        case .notarization:
            guard let uuid = UUID(uuidString: issuer.trimmingCharacters(in: .whitespacesAndNewlines)) else {
                throw HostSettingsError("Enter the issuer UUID.")
            }
            if let apiKey {
                guard !keyID.isEmpty else { throw HostSettingsError("Enter the key ID for the selected .p8 file.") }
                material = .notarization(keyID: keyID, issuerID: uuid, pem: apiKey)
            }
            else if key?.kind == .notarization(keyID: keyID, issuerID: uuid) { material = nil }
            else { throw HostSettingsError("Choose the .p8 file for this API key.") }
        }
        if let key { return .edit(id: key.id, revision: key.revision, name: name, replacement: material) }
        guard let material else { throw HostSettingsError("Choose a key.") }
        return .add(name: name, material: material)
    }
}

struct ReleaseKeyEditor: View {
    let model: OverviewModel
    @State var draft: ReleaseKeyEditorDraft
    @State private var identities: [DeveloperIdentity] = []
    @State private var exporting = false
    @State private var loading = false
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack {
            Form {
                Section(draft.key == nil ? "Add Key" : "Edit Key") {
                    TextField("Name", text: $draft.name)
                    Picker("Source", selection: $draft.source) {
                        if case .notarization = draft.key?.kind {
                            Text("App Store Connect (.p8)").tag(ReleaseKeyEditorDraft.Source.notarization)
                        } else {
                            Text("Manager Keychain").tag(ReleaseKeyEditorDraft.Source.installed)
                            if model.manager.localSettings == nil {
                                Text("Developer ID on This Mac").tag(ReleaseKeyEditorDraft.Source.thisMac)
                            }
                            Text("Developer ID Application (.p12)").tag(ReleaseKeyEditorDraft.Source.certificate)
                            if draft.key == nil {
                                Text("App Store Connect (.p8)").tag(ReleaseKeyEditorDraft.Source.notarization)
                            }
                        }
                    }.disabled(draft.key != nil && draft.source == .notarization)
                }
                Section {
                    switch draft.source {
                    case .installed, .thisMac:
                        if loading { ProgressView().controlSize(.small) }
                        else if identities.isEmpty && draft.currentIdentity == nil {
                            Text("No Developer ID Application identities found on \(draft.source == .thisMac ? "this Mac" : model.manager.mac.object).")
                        }
                        else {
                            Picker("Identity", selection: $draft.identity) {
                                Text("Select…").tag("")
                                if let id = draft.currentIdentity, !identities.contains(where: { $0.id == id }) {
                                    Text("Current identity (unavailable) · \(id.suffix(12))").tag(id)
                                }
                                ForEach(identities) { identity in
                                    let expiry = identity.expiration?.formatted(date: .numeric, time: .omitted) ?? ""
                                    Text("\(identity.name) · \(expiry) · \(identity.id.suffix(12))").tag(identity.id)
                                }
                            }
                        }
                        if draft.source == .thisMac {
                            Text("Save transfers the selected certificate and private key over the paired connection and installs them on \(model.manager.mac.object). Native jobs under the same macOS account may use this identity.")
                        }
                    case .certificate:
                        LabeledContent(draft.certificateName ?? "Developer ID Application (.p12)") {
                            Button(draft.certificate == nil ? "Choose…" : "Replace…") { choose("p12") }
                        }
                        SecureField("Certificate password", text: $draft.password)
                        Text("Save installs this identity on \(model.manager.mac.object). Native jobs under the same macOS account may use it independently of repository permissions.")
                    case .notarization:
                        LabeledContent(draft.apiKeyName ?? "Team API key (.p8)") {
                            Button(draft.apiKey == nil ? "Choose…" : "Replace…") { choose("p8") }
                        }
                        TextField("Issuer ID", text: $draft.issuer)
                        TextField("Key ID", text: $draft.keyID)
                            .disabled(draft.key != nil && draft.apiKey == nil)
                    }
                } footer: {
                    if model.keychain.sync != nil {
                        Text("The manager saves release keys and permissions in iCloud Keychain.")
                    }
                    if let key = draft.key {
                        Text("Replacement keeps permissions for \(key.repositories.count) repositories.")
                    } else {
                        Text("New keys start without repository access.")
                    }
                }
            }.formStyle(.grouped)
            if let issue { ErrorText(issue) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding().frame(width: 490, height: 420)
        .disabled(model.keychain.saving || exporting).interactiveDismissDisabled(model.keychain.saving || exporting)
        .task(id: draft.source) {
            issue = nil
            identities = []
            draft.identity = draft.currentIdentity ?? ""
            guard draft.source == .installed || draft.source == .thisMac else { return }
            loading = true
            do {
                let available = if draft.source == .thisMac {
                    try await DeveloperIdentity.onThisMac()
                } else {
                    try await model.manager.releaseKeys(.identities).identities
                }
                guard !Task.isCancelled else { return }
                identities = available
            } catch {
                guard !Task.isCancelled else { return }
                issue = error.localizedDescription
            }
            loading = false
        }
    }

    private func choose(_ ext: String) {
        let panel = NSOpenPanel()
        panel.message = "Choose a .\(ext) file."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            guard url.pathExtension.lowercased() == ext else { throw HostSettingsError("Choose a .\(ext) file.") }
            let data = try Data(contentsOf: url)
            if ext == "p12" {
                draft.certificate = data
                draft.certificateName = url.lastPathComponent
            } else {
                draft.selectAPIKey(data, filename: url.lastPathComponent)
            }
            issue = nil
        } catch { issue = error.localizedDescription }
    }

    private func save() {
        Task {
            do {
                exporting = true
                defer { exporting = false }
                let local: ReleaseKeyRequest.Material?
                if draft.source == .thisMac {
                    guard identities.contains(where: { $0.id == draft.identity }) else {
                        throw HostSettingsError("Select a signing identity on this Mac.")
                    }
                    local = try await DeveloperIdentity.registration(draft.identity)
                } else { local = nil }
                try await model.keychain.save(draft.request(local: local), using: model)
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}

struct ReleaseCloudView: View {
    let model: OverviewModel
    @Environment(\.dismiss) private var dismiss
    @State private var choices: [ReleaseRecovery] = []
    @State private var restoring: ReleaseSync?
    @State private var enabling = false
    @State private var missing = false
    @State private var startingNew = false
    @State private var loading = false
    @State private var issue: String?
    @State private var received: Bool?
    @State private var checked: UUID?

    private var keychain: ReleaseKeychainModel { model.keychain }

    var body: some View {
        VStack {
            Form {
                Section {
                    if let sync = keychain.sync {
                        LabeledContent("Manager", value: sync.manager)
                        LabeledContent("Last change", value: sync.updated.formatted())
                        LabeledContent("Signing identities saved", value: String(sync.identities))
                        ForEach(sync.problems, id: \.self) { message in ErrorText(message) }
                        if let settings = model.manager.localSettings {
                            Button("Update Signing Identities") { configure(.refresh, on: settings) }
                            Button("Restore on This Mac…") { restoring = sync }
                        } else if let received, checked == sync.revision {
                            Label(received ? "Latest change received on this Mac" : "Latest change not received on this Mac",
                                  systemImage: received ? "checkmark.icloud" : "icloud")
                        }
                    } else if let error = keychain.issue {
                        ErrorText(error)
                        if missing, let settings = model.manager.localSettings {
                            Button("Start a New Release Keychain…") { startingNew = true }
                                .confirmationDialog("Start a new release keychain?", isPresented: $startingNew) {
                                    Button("Start New") { configure(.startNew, on: settings) }
                                } message: {
                                    Text("This Mac will use an empty keychain. The previous iCloud record stays untouched. You’ll need to approve dashboards again. If you expect your keys to arrive, wait and refresh first.")
                                }
                        }
                    } else if let settings = model.manager.localSettings {
                        Button("Enable iCloud Keychain…") { enabling = true }
                            .confirmationDialog("Save this manager’s release keys in iCloud Keychain?", isPresented: $enabling) {
                                Button("Enable") { configure(.enable, on: settings) }
                            } message: {
                                Text("This includes registered and automatically selected Developer ID private keys, notarization keys and permissions. Changes and removals sync to your other Macs.")
                            }
                    }
                } header: {
                    Label("iCloud Keychain", systemImage: "icloud")
                } footer: {
                    Text("Turn on Passwords & Keychain in iCloud settings. Verify the latest change on an approved dashboard signed in to the same Apple Account before erasing this Mac.")
                }
                if model.manager.localSettings != nil && keychain.keys.isEmpty {
                    Section {
                        if choices.isEmpty && !loading && issue == nil && keychain.sync == nil {
                            Text("No release keychains received yet.")
                        }
                        ForEach(choices) { choice in
                            DisclosureGroup {
                                ForEach(choice.keys) { key in
                                    Label(key.name, systemImage: key.symbol)
                                    if let policy = key.signing {
                                        Text("Team \(policy.teamID)")
                                        ForEach(policy.users) { user in Text("@\(user.login) · \(String(user.id))") }
                                    }
                                    ForEach(key.repositories) { repo in Text(repo.fullName) }
                                }
                                ForEach(choice.sync.problems, id: \.self) { message in ErrorText(message) }
                                Button("Restore on This Mac…") { restoring = choice.sync }
                            } label: {
                                Text(choice.sync.manager)
                                Text("\(choice.sync.updated.formatted()) · \(choice.sync.identities) signing identities")
                            }
                        }
                    } header: {
                        Text("Restore from iCloud Keychain")
                    } footer: {
                        Text("Stop the previous manager and check the saved permissions before restoring. A restore installs private keys in this Mac’s login keychain. Only run trusted native jobs on this Mac.")
                    }
                }
                if let issue { ErrorText(issue) }
            }.formStyle(.grouped).disabled(loading)
            HStack {
                Button("Refresh") { Task { await load() } }.disabled(loading)
                if loading || keychain.saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding().frame(width: 530, height: 450)
        .disabled(keychain.saving).interactiveDismissDisabled(keychain.saving)
        .task { await load() }
        .confirmationDialog("Restore release keys and permissions on this Mac?", isPresented: Binding(
            get: { restoring != nil }, set: { if !$0 { restoring = nil } }
        ), presenting: restoring) { record in
            Button("Restore") {
                if let settings = model.manager.localSettings { configure(.restore(record), on: settings) }
            }
        } message: { record in
            Text("This Mac will take over from \(record.manager). The previous manager loses access when the change arrives. Review repository and GitHub account permissions and approve each dashboard again.")
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        issue = nil
        received = nil
        choices = []
        missing = false
        await keychain.refresh(model.manager)
        guard !Task.isCancelled else { return }
        do {
            if let settings = model.manager.localSettings {
                if keychain.keys.isEmpty {
                    let report = try await settings.releaseRecoveryChoices()
                    missing = report.missing
                    choices = report.choices.filter { $0.id != keychain.sync?.id }
                    if !report.problems.isEmpty { issue = report.problems.joined(separator: "\n") }
                }
            } else if let sync = keychain.sync {
                received = try await Self.checkReceipt(sync)
                checked = sync.revision
            }
        } catch {
            issue = error.localizedDescription
        }
    }

    @concurrent private static func checkReceipt(_ sync: ReleaseSync) async throws -> Bool {
        try ICloudReleaseStore().received(sync.id, revision: sync.revision)
    }

    private func configure(_ action: ReleaseCloudAction, on settings: HostSettingsModel) {
        Task {
            do {
                try await keychain.configure(action, on: settings)
                choices.removeAll { $0.id == keychain.sync?.id }
                issue = nil
            } catch {
                await load()
                issue = error.localizedDescription
            }
        }
    }
}
