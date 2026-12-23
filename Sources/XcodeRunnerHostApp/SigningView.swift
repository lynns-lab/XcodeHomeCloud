import AppKit
import DistributionKit
import SwiftUI
import XcodeRunnerHostProtocol

/// Both coordinator and client use the same editor. Only uploaded replacements enter a write request.
struct SigningView: View {
    let repository: GitHubRepository
    let settings: HostSettingsModel?
    let remote: SigningEnvironment?
    let coordinator: CoordinatorSource
    @State private var registry: ReleaseKeyReport?
    @State private var administratorError: String?
    let send: (DistributionRequest) async throws -> Void
    @State private var editing: SigningEnvironment?
    @State private var issue: String?
    @State private var confirmRemove = false
    @State private var removing = false
    @State private var selected: DistributionRun?

    private var existing: SigningEnvironment? {
        settings?.distribution.ledger.environments.first { $0.id == repository.id } ?? remote
    }

    private var archives: [DistributionRun] {
        guard let settings else { return [] }
        return settings.distribution.history(settings: settings).filter { $0.plan.environment.id == repository.id }
    }

    var body: some View {
        Form {
            Section("iOS Release") {
                LabeledContent("Repository", value: repository.fullName)
                if let env = existing {
                    if env.repository != repository.fullName {
                        Text("Previously configured for \(env.repository). Review and save signing settings for the new name before archiving.")
                    }
                    LabeledContent("Branch", value: env.branch)
                    LabeledContent("Project", value: env.project)
                    LabeledContent("Scheme", value: env.scheme)
                    LabeledContent("Version", value: env.version)
                    LabeledContent("Build number", value: env.buildNumber.map(String.init) ?? "Automatic")
                    LabeledContent("Keep archives", value: "\(env.retentionDays) days")
                } else {
                    Text("Optional. Configure signing only to archive an iOS app or upload it to TestFlight. Builds and tests work without it.").foregroundStyle(.secondary)
                }
                Button(existing == nil ? "Set Up Signing…" : "Edit Signing…") {
                    editing = existing ?? SigningEnvironment(id: repository.id, repository: repository.fullName)
                }
                .disabled(!coordinator.canAdminister || registry == nil)
            }
            if let env = existing {
                Section("Signing · Coordinator") {
                    LabeledContent("Team ID", value: env.teamID)
                    LabeledContent("Bundle ID", value: env.bundleID)
                    LabeledContent("App Store Connect ID", value: env.appID)
                    LabeledContent("Apple Distribution", value: String(env.fingerprint.suffix(12)))
                    LabeledContent("API Key ID", value: env.keyID)
                    Label("GitHub OIDC Required", systemImage: "lock.fill")
                    if let registry, let branch = registry.workflowBranch {
                        let upload = KeyAccess.testFlight(env, upload: true, repository: repository,
                                                          actor: registry.connectedAccountID, keys: registry.keys, workflowBranch: branch)
                        LabeledContent("Workflow branch", value: branch)
                        ForEach([KeyGrant.Operation.read, .export, .upload], id: \.self) { action in
                            let options = KeyAccess.permissions(action, for: env, repository: repository,
                                                               actor: registry.connectedAccountID, keys: registry.keys, workflowBranch: branch)
                            LabeledContent(action.rawValue, value: options.isEmpty ? "Needs Setup" : "Granted")
                        }
                        if upload == nil {
                            Text("Signing and upload need the same workflow, environment and account. Review both permissions.")
                        }
                    } else if let issue = registry?.branchIssue {
                        ErrorText("Could not check the workflow branch. " + issue)
                    }
                    if let registry, let selected = registry.keys.first(where: { $0.id == env.apiKey }),
                       case .notarization(let id, let issuer) = selected.kind,
                       id != env.keyID || issuer != UUID(uuidString: env.issuerID) {
                        Text("The API key changed. Open Edit Signing and save the updated key and issuer IDs.")
                    }
                    ForEach(env.profiles.keys.sorted(), id: \.self) { key in
                        LabeledContent(key, value: env.profiles[key] ?? "")
                    }
                    Button("Remove Signing…", role: .destructive) { confirmRemove = true }
                        .disabled(!coordinator.canAdminister)
                        .confirmationDialog("Remove signing settings? Shared keys, installed certificates and profiles will stay on the coordinator.", isPresented: $confirmRemove) {
                            Button("Remove", role: .destructive) {
                                removing = true
                                Task {
                                    defer { removing = false }
                                    do {
                                        if let settings { try settings.distribution.remove(env) }
                                        else { try await send(.remove(env.id, env.revision)) }
                                        issue = nil
                                    } catch { issue = error.localizedDescription }
                                }
                            }
                        }
                }
            }
            if !archives.isEmpty {
                Section("Archives") {
                    ForEach(archives) { run in
                        Button { selected = run } label: {
                            LabeledContent(run.title, value: run.status)
                        }
                    }
                }
            }
            if !coordinator.canAdminister {
                Text("Ask an Admin to edit signing settings or add this Mac to Allowed Macs for TestFlight.")
                    .foregroundStyle(.secondary)
            } else if let administratorError {
                Text(administratorError).foregroundStyle(.secondary)
                Button("Retry") { Task { await loadRegistry() } }
            }
            if let error = issue ?? settings?.distribution.issue { ErrorText(error) }
        }
        .formStyle(.grouped).textSelection(.enabled).disabled(removing)
        .sheet(item: $selected) { selection in
            VStack {
                if let settings, let run = archives.first(where: { $0.id == selection.id }) {
                    Form {
                        ArchiveDetails(run: run, signingMac: HostPane.macName) {
                            try await settings.distribution.cancel(run.id, settings: settings)
                        } loadOutput: {
                            try settings.distribution.output(for: run.id, settings: settings)
                        }
                    }.formStyle(.grouped).textSelection(.enabled)
                } else {
                    ContentUnavailableView("Run no longer in history", systemImage: "clock")
                }
                Button("Done") { selected = nil }.keyboardShortcut(.defaultAction)
            }.padding().frame(width: 500, height: 500)
        }
        .task(id: coordinator.canAdminister) { await loadRegistry() }
        .sheet(item: $editing) { entry in
            SigningEditor(repository: repository, registry: registry, entry: entry) { proposed, update in
                if let settings { try await settings.distribution.apply(proposed, update: update, settings: settings) }
                else { try await send(.save(proposed, update)) }
                await loadRegistry()
            }
        }
    }

    private func loadRegistry() async {
        registry = nil
        administratorError = nil
        guard coordinator.canAdminister else { editing = nil; return }
        do {
            let result = try await coordinator.releaseKeys(.workflowBranch(repository))
            try Task.checkCancellation()
            registry = result
        } catch {
            if !Task.isCancelled { administratorError = error.localizedDescription }
        }
    }
}

private struct SigningEditor: View {
    let repository: GitHubRepository
    let registry: ReleaseKeyReport?
    @State var entry: SigningEnvironment
    let apply: (SigningEnvironment, SigningUpdate) async throws -> Void
    @State private var error: String?
    @State private var number = ""
    @State private var changes = SigningUpdate()
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            Text("Signing & TestFlight").font(.title2.bold())
            Text(repository.fullName).foregroundStyle(.secondary)
            Form {
                Section("iOS Release") {
                    TextField("Trusted branch", text: $entry.branch)
                    TextField("Project or workspace", text: $entry.project, prompt: Text("App.xcworkspace"))
                    TextField("Shared scheme", text: $entry.scheme)
                    TextField("App version", text: $entry.version)
                    TextField("Build number", text: $number, prompt: Text("Automatic"))
                    Stepper("Keep archives for \(entry.retentionDays) days", value: $entry.retentionDays, in: 1...365)
                }
                Section("Manual Signing") {
                    TextField("Team ID", text: $entry.teamID)
                    TextField("Bundle ID", text: $entry.bundleID)
                    Picker("Signing Identity", selection: $entry.distributionIdentity) {
                        Text("Import a certificate…").tag(UUID?.none)
                        ForEach(registry?.keys ?? []) { key in
                            if case .distribution = key.kind { Text(key.name).tag(Optional(key.id)) }
                        }
                    }.onChange(of: entry.distributionIdentity, initial: true) {
                        guard let key = registry?.keys.first(where: { $0.id == entry.distributionIdentity }),
                              case .distribution(let fingerprint) = key.kind else { return }
                        changes.certificate = nil
                        entry.fingerprint = fingerprint
                    }
                    LabeledContent("Apple Distribution (.p12)") {
                        Button(changes.certificate == nil ? (entry.fingerprint.isEmpty ? "Choose…" : "Replace…") : "Selected") {
                            choose("p12") { changes.certificate = $0.first; entry.distributionIdentity = nil }
                        }
                    }
                    if changes.certificate != nil { SecureField("Certificate password", text: $changes.password) }
                    LabeledContent("Provisioning profiles") {
                        Button(changes.profiles.isEmpty ? (entry.profiles.isEmpty ? "Choose…" : "Replace All…") : "\(changes.profiles.count) selected") {
                            choose("mobileprovision", multiple: true) { changes.profiles = $0 }
                        }
                    }
                    Text("Select a profile for every bundle, including app extensions.").foregroundStyle(.secondary)
                }
                Section("App Store Connect") {
                    TextField("App ID", text: $entry.appID, prompt: Text("Numeric Apple ID"))
                    Picker("API Key", selection: $entry.apiKey) {
                        Text("Import an API key…").tag(UUID?.none)
                        ForEach(registry?.keys ?? []) { key in
                            if case .notarization = key.kind { Text(key.name).tag(Optional(key.id)) }
                        }
                    }.onChange(of: entry.apiKey, initial: true) {
                        guard let key = registry?.keys.first(where: { $0.id == entry.apiKey }),
                              case .notarization(let id, let issuer) = key.kind else { return }
                        changes.apiKey = nil
                        entry.keyID = id
                        entry.issuerID = issuer.uuidString
                    }
                    TextField("Issuer ID", text: $entry.issuerID).disabled(entry.apiKey != nil)
                    TextField("Key ID", text: $entry.keyID).disabled(entry.apiKey != nil)
                    LabeledContent("Team API key (.p8)") {
                        Button(changes.apiKey == nil ? (entry.fingerprint.isEmpty ? "Choose…" : "Replace…") : "Selected") {
                            choose("p8") { changes.apiKey = $0.first; entry.apiKey = nil }
                        }
                    }
                }
                Section("Allowed Macs") {
                    Label("Coordinator", systemImage: "checkmark")
                    ForEach(registry?.macs ?? []) { mac in
                        Toggle(mac.name, isOn: Binding(get: { entry.allowedMacs?[mac.id] == mac.fingerprint }, set: { allowed in
                            var approved = entry.allowedMacs ?? [:]
                            approved[mac.id] = allowed ? mac.fingerprint : nil
                            entry.allowedMacs = approved
                        }))
                    }
                    Text("Allowed Macs can request TestFlight operations. Set permissions on each key in Coordinator Keychain.")
                }
            }.formStyle(.grouped)
            if let error { ErrorText(error).lineLimit(4).help(error) }
            HStack {
                if saving { ProgressView().controlSize(.small) }
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
            }
        }.padding().frame(width: 510, height: 560).disabled(saving).interactiveDismissDisabled(saving)
        .onAppear {
            number = entry.buildNumber.map(String.init) ?? ""
            if let macs = registry?.macs {
                entry.allowedMacs = entry.allowedMacs?.filter { id, key in macs.contains { $0.id == id && $0.fingerprint == key } }
            }
        }
    }

    private func choose(_ ext: String, multiple: Bool = false, use: ([Data]) -> Void) {
        let panel = NSOpenPanel()
        panel.message = "Choose \(multiple ? "the" : "a") .\(ext) file\(multiple ? "s" : "")."
        panel.allowsMultipleSelection = multiple
        guard panel.runModal() == .OK else { return }
        do {
            let data = try panel.urls.map { file in
                guard file.pathExtension.lowercased() == ext else { throw HostSettingsError("Select .\(ext) files.") }
                return try Data(contentsOf: file)
            }
            use(data)
            error = nil
        } catch { self.error = error.localizedDescription }
    }

    private func save() {
        entry.repository = repository.fullName
        entry.buildNumber = Int(number)
        guard number.isEmpty || entry.buildNumber != nil else { error = "Use an integer build number."; return }
        saving = true
        Task {
            defer { saving = false }
            do {
                try await apply(entry, changes)
                changes = SigningUpdate()
                dismiss()
            } catch { self.error = error.localizedDescription }
        }
    }
}
