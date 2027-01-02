import AppKit
import DistributionKit
import SwiftUI
import SecretsManagerKit
import XcodeRunnerHostProtocol

private extension DevelopmentProvisioning.Mac {
    var label: String { "\(name) (\(id))" }
}

extension ReleaseKey {
    var isDevelopment: Bool {
        if case .development = kind { return true }
        return false
    }

    var typeName: String {
        switch kind {
        case .developerID: "Developer ID Application"
        case .notarization: "App Store Connect API Key"
        case .distribution: "Apple Distribution"
        case .development: "Apple Development"
        case .shared: "Shared Secret"
        }
    }

    var group: String {
        switch kind {
        case .notarization: "Apple Services"
        case .distribution, .developerID, .development: "Signing Identities"
        case .shared: "Shared Secrets"
        }
    }

    var symbol: String {
        switch kind {
        case .developerID, .development: "signature"
        case .notarization: "key"
        case .distribution: "signature"
        case .shared: "lock"
        }
    }
}

@MainActor @Observable
final class ReleaseKeychainModel {
    private(set) var loaded = false
    var canEdit: Bool { loaded && !saving }
    private(set) var keys: [ReleaseKey] = []
    private(set) var environments: [SigningEnvironment] = []
    private(set) var warning: String?
    private(set) var issue: String?
    var changeError: String?
    private(set) var saving = false
    var editor: ReleaseKeyEditorDraft?
    var showingCloud = false
    private(set) var sync: ReleaseSync?
    private let read = RefreshTask()
    @ObservationIgnored private var activeAdmin: Bool?

    func update(_ coordinator: CoordinatorSource, visible: Bool, refresh: Bool) {
        guard visible, coordinator.managedBy == nil else {
            if activeAdmin != nil { read.stop() }
            activeAdmin = nil
            // Revocation switches the window away from Release Keys before this update.
            if coordinator.managedBy != nil || coordinator.accessReport?.access == .developer {
                showingCloud = false
                clearKeys()
            }
            return
        }
        let admin = coordinator.canAdminister
        guard !saving, activeAdmin != admin || refresh else { return }
        if !admin {
            showingCloud = false
            clearKeys()
        }
        activeAdmin = admin
        read.start { [weak self] in await self?.reload(coordinator) }
    }

    func refresh(_ coordinator: CoordinatorSource) async {
        await read.stopAndWait()
        await reload(coordinator)
    }

    private func reload(_ coordinator: CoordinatorSource) async {
        do {
            loaded = false
            let report = try await coordinator.access(.list)
            try Task.checkCancellation()
            guard report.access == .admin, coordinator.managedBy == nil else {
                showingCloud = false
                clearKeys()
                issue = nil
                return
            }
            let result = try await coordinator.releaseKeys(.list)
            try Task.checkCancellation()
            guard coordinator.managedBy == nil else { return }
            loaded = true
            keys = result.keys
            environments = result.environments ?? []
            warning = result.warning
            sync = result.sync
            issue = nil
        } catch {
            if !Task.isCancelled {
                clearKeys()
                issue = error.localizedDescription
            }
        }
    }

    private func clearKeys() {
        loaded = false
        keys = []
        environments = []
        sync = nil
        editor = nil
        warning = nil
    }

    func configure(_ action: ReleaseCloudAction, on settings: HostSettingsModel) async throws {
        guard !saving else { throw HostSettingsError("Wait for the current change to finish.") }
        saving = true
        defer { saving = false }
        await read.stopAndWait()
        do {
            _ = try await settings.configureReleaseCloud(action)
            await reload(.local(settings))
        } catch {
            activeAdmin = nil
            throw error
        }
    }

    @discardableResult func save(_ request: ReleaseKeyRequest, using model: OverviewModel) async throws -> ReleaseKeyReport {
        guard !saving else { throw HostSettingsError("Wait for the current change to finish.") }
        saving = true
        defer { saving = false }
        let wasAdmin = model.coordinator.canAdminister
        let report = try await model.coordinator.releaseKeys(request)
        await read.stopAndWait()
        if model.coordinator.managedBy != nil || wasAdmin && model.coordinator.accessReport?.access == .developer { return report }
        loaded = true
        keys = report.keys
        environments = report.environments ?? environments
        warning = report.warning
        sync = report.sync
        issue = nil
        if let id = report.saved { model.selectedKeyID = id }
        if let id = model.selectedKeyID, !keys.contains(where: { $0.id == id }) {
            model.selectedKeyID = nil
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
        let keys = model.keychain.keys.filter { key in
            key.kind == .shared && key.permissions.contains { $0.repository == repository }
        }
        if !model.keychain.keys.isEmpty {
            DisclosureGroup("Shared Secrets (\(keys.count))") {
                if keys.isEmpty { Text("Add a Shared Secret in Release Keys and grant access to this repository.") }
                ForEach(keys) { key in
                    Button {
                        model.openKey(key.id)
                    } label: {
                        LabeledContent {
                            Text(key.permissions.filter { $0.repository == repository }.compactMap(\.alias).joined(separator: ", "))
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
        Form {
            Section {
                LabeledContent("Stored in", value: "\(model.coordinator.mac.subject) · Keychain")
                switch key.kind {
                case .shared:
                    Text("Workflows receive the value under the name in Permissions. Replace the value in Edit Key.")
                case .distribution(let fingerprint):
                    LabeledContent("Certificate SHA-1", value: fingerprint).textSelection(.enabled)
                case .development(nil):
                    Text("No certificate has been issued yet.")
                case .development(let identity?):
                    LabeledContent("Certificate", value: identity.certificate.name)
                    LabeledContent("SHA-256", value: identity.certificate.id).textSelection(.enabled)
                    if let date = identity.certificate.expiration {
                        LabeledContent("Certificate expires", value: date.formatted(date: .long, time: .omitted))
                    }
                    ForEach(identity.profiles) { profile in
                        LabeledContent(profile.bundle) {
                            Text("Expires \(profile.expires.formatted(date: .long, time: .omitted))")
                        }
                    }
                case .developerID(let identity):
                    LabeledContent("Certificate", value: identity.name)
                    LabeledContent("SHA-256", value: identity.id).textSelection(.enabled)
                case .notarization(let id, let issuer):
                    LabeledContent("Key ID", value: id)
                    LabeledContent("Issuer ID", value: issuer.uuidString).textSelection(.enabled)
                }
                if case .developerID = key.kind, key.localTest == true {
                    Label("GitHub OIDC Required for Releases", systemImage: "lock.fill")
                } else if key.kind != .shared && !key.isDevelopment {
                    Label("GitHub OIDC Required", systemImage: "lock.fill")
                }
                if key.localOnly == true { Text("Stored only on this coordinator.").foregroundStyle(.secondary) }
                if let issue = key.provisioningIssue { ErrorText(issue) }
                Button("Edit Key…") { model.keychain.editor = ReleaseKeyEditorDraft(key: key) }
            } header: {
                Label(key.typeName, systemImage: key.symbol)
            }
            if let policy = key.provisioning {
                Section("Automatic Development Signing") {
                    if let api = model.keychain.keys.first(where: { DevelopmentProvisioning.APIKey($0) == policy.api }) {
                        LabeledContent("Team API key", value: api.name)
                    } else {
                        ErrorText("Select a current team API key in Edit Key to resume renewal.")
                    }
                    LabeledContent("Team ID", value: policy.team)
                    LabeledContent("Bundle IDs", value: policy.bundles.joined(separator: "\n"))
                    LabeledContent("Macs", value: policy.macs.map(\.label).joined(separator: "\n"))
                    Text("The coordinator checks for renewal when a test requests signing, starting 30 days before expiration.")
                    Button("Check Now") {
                        model.keychain.change(.edit(id: key.id, revision: key.revision, name: key.name,
                                                   replacement: .automaticDevelopment(policy)), using: model)
                    }
                }
            }
            if case .notarization = key.kind {
                SigningAccess(model: model, key: key)
            }
            KeyPermissions(model: model, key: key)
            Section {
                Button("Remove Key…", role: .destructive) { removing = true }
                    .confirmationDialog("Remove \(key.name) and all its repository permissions?", isPresented: $removing) {
                        Button("Remove", role: .destructive) {
                            model.keychain.change(.remove(id: key.id, revision: key.revision), using: model)
                        }
                    } message: {
                        switch key.kind {
                        case .shared: Text("Jobs will lose access to this secret.")
                        case .development: Text("New tests will lose access to this development identity and its profiles.")
                        case .distribution, .developerID: Text("The signing identity stays installed on the coordinator.")
                        case .notarization: Text("This deletes the saved API key from the coordinator. Keep a backup of the .p8 file.")
                        }
                    }
            }
        }
        .formStyle(.grouped)
        .disabled(model.keychain.saving)
    }

}

private struct SigningAccess: View {
    let model: OverviewModel
    let key: ReleaseKey

    var body: some View {
        Section("Automatic Signing") {
            Picker("Developer ID Application", selection: Binding(
                get: { key.signing?.identity },
                set: { id in
                    if let id { model.keychain.change(.pin(key.id, key.revision, identity: id), using: model) }
                    else { model.keychain.change(.automatic(id: key.id, revision: key.revision, team: nil), using: model) }
                }
            )) {
                Text("None").tag(UUID?.none)
                ForEach(model.keychain.keys) { item in
                    if case .developerID(let certificate) = item.kind {
                        Text("\(item.name) · \(certificate.teamID ?? "") · \(certificate.id.suffix(10))").tag(Optional(item.id))
                    }
                }
            }
            if let signing = key.signing {
                LabeledContent("Team ID", value: signing.teamID)
                if !model.keychain.keys.contains(where: { $0.id == signing.identity }) {
                    ErrorText("Choose the prepared Developer ID identity to resume release signing.")
                }
            }
            Text("Allow Sign Release and Notarize Release on both keys for the same repository and GitHub account.")
                .foregroundStyle(.secondary)
        }
    }
}

struct ReleaseKeyEditorDraft: Identifiable {
    enum Source {
        case installed, thisMac, certificate, notarization, distribution, shared, development, developmentHere, automaticDevelopment

        var isDevelopment: Bool { self == .development || self == .developmentHere }
    }
    var profiles: [Data] = []
    var provisioningAPI: DevelopmentProvisioning.APIKey?
    var team = ""
    var bundles = ""
    var macs: [DevelopmentProvisioning.Mac] = []
    var secret = ""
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
        case .distribution: source = .distribution
        case .development(let identity):
            source = .development
            team = identity?.certificate.teamID ?? ""
            bundles = identity?.profiles.map(\.bundle).filter { !$0.contains("*") }.joined(separator: "\n") ?? ""
            if let policy = key?.provisioning {
                source = .automaticDevelopment
                provisioningAPI = policy.api
                team = policy.team
                bundles = policy.bundles.joined(separator: "\n")
                macs = policy.macs
            }
        case .shared: source = .shared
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

    var hasDevelopmentIdentity: Bool {
        if case .development(.some) = key?.kind { return true }
        return false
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
        case .shared: material = secret.isEmpty && key != nil ? nil : .shared(secret)
        case .automaticDevelopment:
            guard let provisioningAPI else { throw HostSettingsError("Choose an App Store Connect team API key.") }
            let targets = bundles.split { $0 == "," || $0.isWhitespace }.map(String.init)
            let policy = DevelopmentProvisioning(api: provisioningAPI, team: team, bundles: targets, macs: macs)
            try policy.validate()
            material = .automaticDevelopment(policy)
        case .development, .developmentHere:
            if let local { material = local }
            else if !hasDevelopmentIdentity {
                throw HostSettingsError("Choose an Apple Development identity.")
            } else if certificate == nil && profiles.isEmpty && key != nil && key?.provisioning == nil {
                material = nil
            } else {
                material = .development(archive: nil, profiles: profiles)
            }
        case .distribution: material = certificate.map { .distribution($0, password: password) }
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
    var stage: ((String, ReleaseKeyRequest.Material, String?) -> Void)? = nil
    @State private var identities: [DeveloperIdentity] = []
    @State private var exporting = false
    @State private var loading = false
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section(stage != nil ? (draft.source == .notarization ? "App Store Connect API Key" : "Developer ID Application") : (draft.key == nil ? "Add Key" : "Edit Key")) {
                    TextField("Name", text: $draft.name)
                    Picker("Source", selection: $draft.source) {
                        if case .shared = draft.key?.kind {
                            Text("Shared Secret").tag(ReleaseKeyEditorDraft.Source.shared)
                        } else if draft.key?.isDevelopment == true {
                            Text("Apple Development (Automatic)").tag(ReleaseKeyEditorDraft.Source.automaticDevelopment)
                            Text("Apple Development on This Mac").tag(ReleaseKeyEditorDraft.Source.developmentHere)
                            Text("Apple Development (.p12)").tag(ReleaseKeyEditorDraft.Source.development)
                        } else if case .distribution = draft.key?.kind {
                            Text("Apple Distribution (.p12)").tag(ReleaseKeyEditorDraft.Source.distribution)
                        } else if draft.source == .notarization && (draft.key != nil || stage != nil) {
                            Text("App Store Connect (.p8)").tag(ReleaseKeyEditorDraft.Source.notarization)
                        } else {
                            Text("Coordinator Keychain").tag(ReleaseKeyEditorDraft.Source.installed)
                            if model.coordinator.localSettings == nil {
                                Text("Developer ID on This Mac").tag(ReleaseKeyEditorDraft.Source.thisMac)
                            }
                            Text("Developer ID Application (.p12)").tag(ReleaseKeyEditorDraft.Source.certificate)
                            if draft.key == nil && stage == nil {
                                Text("Apple Development (Automatic)").tag(ReleaseKeyEditorDraft.Source.automaticDevelopment)
                                Text("Apple Development on This Mac").tag(ReleaseKeyEditorDraft.Source.developmentHere)
                                Text("Apple Development (.p12)").tag(ReleaseKeyEditorDraft.Source.development)
                                Text("Shared Secret").tag(ReleaseKeyEditorDraft.Source.shared)
                                Text("Apple Distribution (.p12)").tag(ReleaseKeyEditorDraft.Source.distribution)
                                Text("App Store Connect (.p8)").tag(ReleaseKeyEditorDraft.Source.notarization)
                            }
                        }
                    }.disabled(draft.key != nil && draft.source == .notarization)
                }
                Section {
                    switch draft.source {
                    case .automaticDevelopment:
                        DevelopmentProvisioningFields(model: model, draft: $draft)
                    case .installed, .thisMac, .developmentHere:
                        if loading { ProgressView().controlSize(.small) }
                        else if identities.isEmpty && draft.currentIdentity == nil {
                            if draft.source == .developmentHere { Text("No Apple Development identities found on this Mac.") }
                            else { Text("No Developer ID Application identities found on \(draft.source == .thisMac ? "this Mac" : model.coordinator.mac.object).") }
                        }
                        else {
                            Picker("Identity", selection: $draft.identity) {
                                Text(draft.source == .developmentHere && draft.hasDevelopmentIdentity ? "Keep current identity" : "Select…").tag("")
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
                            Text("Save transfers the selected certificate and private key over the paired connection and installs them on \(model.coordinator.mac.object). Native jobs under the same macOS account may use this identity.")
                        }
                    case .shared:
                        SecureField(draft.key == nil ? "Secret" : "Replacement value", text: $draft.secret)
                        Button("Import Text File…") { choose("pem") }
                        Text("Jobs receive this value. Register Apple keys under Apple Services or Signing Identities.")
                    case .certificate, .distribution, .development:
                        LabeledContent(draft.certificateName ?? "Certificate (.p12)") {
                            Button(draft.certificate == nil ? "Choose…" : "Replace…") { choose("p12") }
                        }
                        SecureField("Certificate password", text: $draft.password)
                        if draft.source != .development {
                            Text("Save installs this identity on \(model.coordinator.mac.object). Native jobs under the same macOS account may use it independently of repository permissions.")
                        }
                    case .notarization:
                        LabeledContent(draft.apiKeyName ?? "Team API key (.p8)") {
                            Button(draft.apiKey == nil ? "Choose…" : "Replace…") { choose("p8") }
                        }
                        TextField("Issuer ID", text: $draft.issuer)
                        TextField("Key ID", text: $draft.keyID)
                            .disabled(draft.key != nil && draft.apiKey == nil)
                    }
                    if draft.source.isDevelopment {
                        if draft.key?.provisioning != nil && draft.hasDevelopmentIdentity {
                            Text("Saving turns off automatic renewal. Leave the files unchanged to keep the current signing identity and profiles.")
                        }
                        LabeledContent("Mac development profiles") {
                            Button(draft.profiles.isEmpty ? (draft.key == nil ? "Choose…" : "Replace All…") : "\(draft.profiles.count) selected") {
                                choose("provisionprofile")
                            }
                        }
                        Text("Include the test host, its extensions and all runner Macs. The coordinator sends the identity and profiles to authorized native runners for testing.")
                    }
                } footer: {
                    if draft.source == .shared || draft.source == .distribution || draft.source.isDevelopment || draft.source == .automaticDevelopment || draft.key?.localOnly == true {
                        Text("Stored only on this coordinator.")
                    } else if model.keychain.sync != nil {
                        Text("The coordinator saves release keys and permissions in iCloud Keychain.")
                    }
                    if stage != nil {
                        Text("The key will be registered when you confirm the distribution permissions.")
                    } else if let key = draft.key {
                        Text("Replacement keeps \(key.permissions.count) permissions.")
                    } else {
                        Text("New keys start without repository access.")
                    }
                }
            }.formStyle(.grouped)
            VStack(alignment: .leading) {
                if let issue { ErrorText(issue) }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button(stage == nil ? "Save" : "Use Key") { save() }.keyboardShortcut(.defaultAction)
                        .disabled(draft.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
            .padding()
        }
        .presentationSizing(.form)
        .disabled(model.keychain.saving || exporting).interactiveDismissDisabled(model.keychain.saving || exporting)
        .onChange(of: draft.source) {
            draft.certificate = nil
            draft.certificateName = nil
            draft.password = ""
        }
        .task(id: draft.source) {
            issue = nil
            identities = []
            draft.identity = draft.currentIdentity ?? ""
            guard draft.source == .installed || draft.source == .thisMac || draft.source == .developmentHere else { return }
            loading = true
            do {
                let available = if draft.source == .developmentHere {
                    try await DevelopmentIdentity.onThisMac()
                } else if draft.source == .thisMac {
                    try await DeveloperIdentity.onThisMac()
                } else {
                    try await model.coordinator.releaseKeys(.identities).identities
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
        panel.allowsMultipleSelection = ext == "provisionprofile"
        guard panel.runModal() == .OK else { return }
        do {
            if ext == "provisionprofile" {
                draft.profiles = try panel.urls.map { try Data(contentsOf: $0) }
                issue = nil
                return
            }
            guard let url = panel.url, ext == "pem" || url.pathExtension.lowercased() == ext else { throw HostSettingsError("Choose a .\(ext) file.") }
            let data = try Data(contentsOf: url)
            if ext == "pem" {
                guard let secret = String(data: data, encoding: .utf8) else { throw HostSettingsError("Choose a UTF-8 text file.") }
                draft.secret = secret
            }
            else if ext == "p12" {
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
                if draft.source == .developmentHere, !draft.identity.isEmpty {
                    local = try await DevelopmentIdentity.registration(draft.identity, profiles: draft.profiles)
                } else if draft.source == .development, let certificate = draft.certificate {
                    local = try await DevelopmentIdentity.registration(certificate, password: draft.password, profiles: draft.profiles)
                } else if draft.source == .thisMac {
                    guard identities.contains(where: { $0.id == draft.identity }) else {
                        throw HostSettingsError("Select a signing identity on this Mac.")
                    }
                    local = try await DeveloperIdentity.registration(draft.identity)
                } else { local = nil }
                let request = try draft.request(local: local)
                if let stage, case .add(let name, let material) = request {
                    let team: String?
                    switch material {
                    case .installed(let id): team = identities.first { $0.id == id }?.teamID
                    case .certificate(let data, let password):
                        team = try await DeveloperIdentity.teamID(in: data, password: password)
                    default: team = nil
                    }
                    stage(name, material, team)
                } else {
                    try await model.keychain.save(request, using: model)
                }
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}

private struct DevelopmentProvisioningFields: View {
    let model: OverviewModel
    @Binding var draft: ReleaseKeyEditorDraft
    @State private var registered: [DevelopmentProvisioning.Mac]?
    @State private var issue: String?

    var body: some View {
        Picker("Team API key", selection: $draft.provisioningAPI) {
            Text("Select…").tag(DevelopmentProvisioning.APIKey?.none)
            ForEach(model.keychain.keys) { key in
                if let api = DevelopmentProvisioning.APIKey(key) {
                    Text(key.name).tag(Optional(api))
                }
            }
        }
        .onChange(of: draft.provisioningAPI) { draft.macs = [] }
        .task(id: draft.provisioningAPI) {
            issue = nil
            registered = nil
            guard let api = draft.provisioningAPI else { return }
            do {
                let report = try await model.coordinator.releaseKeys(.developmentMacs(api))
                guard !Task.isCancelled else { return }
                registered = report.developmentMacs ?? []
            } catch {
                if !Task.isCancelled { issue = error.localizedDescription }
            }
        }
        if !model.keychain.keys.contains(where: { DevelopmentProvisioning.APIKey($0) != nil }) {
            Text("Add an App Store Connect team API key with access to Certificates, Identifiers & Profiles first.")
        }
        TextField("Team ID", text: $draft.team)
        TextField("Bundle IDs", text: $draft.bundles, prompt: Text("Test host and extensions, one per line"), axis: .vertical)
            .lineLimit(2...5)
        if let issue {
            ErrorText(issue)
        } else if let registered {
            if registered.isEmpty { Text("Register your runner Macs in Apple Developer first.") }
            ForEach(draft.macs.filter { chosen in !registered.contains { $0.id == chosen.id } }) { mac in
                LabeledContent("\(mac.label) (Unavailable)") {
                    Button("Remove") { draft.macs.removeAll { $0.id == mac.id } }
                }
            }
            ForEach(registered) { mac in
                Toggle(mac.label, isOn: Binding(
                    get: { draft.macs.contains { $0.id == mac.id } },
                    set: { selected in
                        draft.macs.removeAll { $0.id == mac.id }
                        if selected { draft.macs.append(mac) }
                    }
                ))
            }
        } else if draft.provisioningAPI != nil {
            ProgressView("Loading registered Macs…").controlSize(.small)
        }
        Text("Select all Macs that can run these tests. This selection controls signing access and leaves job scheduling unchanged.")
        Text("Save allows the coordinator to renew the development certificate and profiles. Signing jobs receive only the test identity and profiles. The API key keeps its existing Keychain sync settings.")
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
        VStack(spacing: 0) {
            Form {
                Section {
                    if let sync = keychain.sync {
                        LabeledContent("Coordinator", value: sync.coordinator)
                        LabeledContent("Last change", value: sync.updated.formatted())
                        LabeledContent("Signing identities saved", value: String(sync.identities))
                        ForEach(sync.problems, id: \.self) { message in ErrorText(message) }
                        if let settings = model.coordinator.localSettings {
                            Button("Update Signing Identities") { configure(.refresh, on: settings) }
                            Button("Restore on This Mac…") { restoring = sync }
                        } else if let received, checked == sync.revision {
                            Label(received ? "Latest change received on this Mac" : "Latest change not received on this Mac",
                                  systemImage: received ? "checkmark.icloud" : "icloud")
                        }
                    } else if let error = keychain.issue {
                        ErrorText(error)
                        if missing, let settings = model.coordinator.localSettings {
                            Button("Start a New Release Keychain…") { startingNew = true }
                                .confirmationDialog("Start a new release keychain?", isPresented: $startingNew) {
                                    Button("Start New") { configure(.startNew, on: settings) }
                                } message: {
                                    Text("This Mac will use an empty keychain. The previous iCloud record stays untouched. You’ll need to approve clients again. If you expect your keys to arrive, wait and refresh first.")
                                }
                        }
                    } else if let settings = model.coordinator.localSettings {
                        Button("Enable iCloud Keychain…") { enabling = true }
                            .confirmationDialog("Save this coordinator’s release keys in iCloud Keychain?", isPresented: $enabling) {
                                Button("Enable") { configure(.enable, on: settings) }
                            } message: {
                                Text("Developer ID identities, API keys and permissions sync to your other Macs. Keys marked as local stay on this coordinator.")
                            }
                    }
                } header: {
                    Label("iCloud Keychain", systemImage: "icloud")
                } footer: {
                    Text("Turn on Passwords & Keychain in iCloud settings. Verify the latest change on an approved client signed in to the same Apple Account before erasing this Mac.")
                }
                if model.coordinator.localSettings != nil && keychain.keys.allSatisfy({ $0.localOnly == true }) {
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
                                    if key.grants == nil {
                                        ForEach(key.repositories) { repo in Text(repo.fullName) }
                                    }
                                    ForEach(key.permissions) { grant in
                                        Text([grant.operation.rawValue, grant.repository.fullName, grant.user?.login].compactMap { $0 }.joined(separator: " · "))
                                    }
                                }
                                ForEach(choice.sync.problems, id: \.self) { message in ErrorText(message) }
                                Button("Restore on This Mac…") { restoring = choice.sync }
                            } label: {
                                Text(choice.sync.coordinator)
                                Text("\(choice.sync.updated.formatted()) · \(choice.sync.identities) signing identities")
                            }
                        }
                    } header: {
                        Text("Restore from iCloud Keychain")
                    } footer: {
                        Text("Stop the previous coordinator and check the saved permissions before restoring. A restore installs private keys in this Mac’s login keychain. Only run trusted native jobs on this Mac.")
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
            .padding()
        }
        .presentationSizing(.form)
        .disabled(keychain.saving).interactiveDismissDisabled(keychain.saving)
        .task { await load() }
        .confirmationDialog("Restore release keys and permissions on this Mac?", isPresented: Binding(
            get: { restoring != nil }, set: { if !$0 { restoring = nil } }
        ), presenting: restoring) { record in
            Button("Restore") {
                if let settings = model.coordinator.localSettings { configure(.restore(record), on: settings) }
            }
        } message: { record in
            Text("This Mac will take over from \(record.coordinator). The previous coordinator loses access when the change arrives. Review repository and GitHub account permissions and approve each paired Mac again.")
        }
    }

    private func load() async {
        loading = true
        defer { loading = false }
        issue = nil
        received = nil
        choices = []
        missing = false
        await keychain.refresh(model.coordinator)
        guard !Task.isCancelled else { return }
        do {
            if let settings = model.coordinator.localSettings {
                if keychain.keys.allSatisfy({ $0.localOnly == true }) {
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
