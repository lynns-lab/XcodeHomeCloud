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
    var takePreferredKey: () -> UUID? = { nil }
    @State private var registry: ReleaseKeyReport?
    @State private var administratorError: String?
    let send: (DistributionRequest) async throws -> Void
    @State private var editing: SigningEnvironment?
    @State private var issue: String?
    @State private var confirmRemove = false
    @State private var removing = false
    @State private var selected: DistributionRun?
    @State private var permissions: DistributionAccess?
    @State private var reviewAfterSave = false

    private var existing: SigningEnvironment? {
        if let settings { return settings.distribution.ledger.environments.first { $0.id == repository.id } }
        if let environments = registry?.environments { return environments.first { $0.id == repository.id } }
        return remote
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
                    var entry = existing ?? SigningEnvironment(id: repository.id, repository: repository.fullName)
                    if existing == nil { entry.branch = registry?.workflowBranch ?? entry.branch }
                    if let preferredKey = takePreferredKey(), let preferred = registry?.keys.first(where: { $0.id == preferredKey }) {
                        switch preferred.kind {
                        case .distribution: entry.distributionIdentity = preferred.id
                        case .notarization: entry.apiKey = preferred.id
                        default: break
                        }
                    }
                    editing = entry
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
                        let read = KeyAccess.testFlight(env, upload: false, repository: repository,
                                                        actor: registry.connectedAccountID, keys: registry.keys, workflowBranch: branch)
                        let upload = KeyAccess.testFlight(env, upload: true, repository: repository,
                                                          actor: registry.connectedAccountID, keys: registry.keys, workflowBranch: branch)
                        LabeledContent("Workflow branch", value: branch)
                        ForEach([KeyGrant.Operation.read, .export, .upload], id: \.self) { action in
                            let options = KeyAccess.permissions(action, for: env, repository: repository,
                                                               actor: registry.connectedAccountID, keys: registry.keys, workflowBranch: branch)
                            LabeledContent(action.rawValue, value: options.isEmpty ? "Needs Setup" : "Granted")
                        }
                        if let user = registry.account {
                            LabeledContent("GitHub account", value: "@\(user.login)")
                            if read == nil || upload == nil {
                                if let access = testFlightAccess {
                                    Button("Review TestFlight Permissions…") {
                                        permissions = access
                                    }
                                } else { Text("Open Edit Signing to update the repository and select the matching signing keys.") }
                                Text("Use the connected GitHub account to view builds, sign and upload. Signing and upload must run in the same job.")
                            }
                        }
                        if let read, let upload {
                            let files = [read.grant.workflow, upload.grant.workflow]
                            WorkflowCheck(coordinator: coordinator, repository: repository, files: files, branch: branch,
                                          refresh: { await loadRegistry(keepVisible: true) })
                                .id([branch] + files)
                        }
                    } else if let issue = registry?.branchIssue {
                        ErrorText(issue)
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
                                        if let settings { try settings.distribution.remove(env, settings: settings) }
                                        else { try await send(.remove(env.id, env.revision)) }
                                        issue = nil
                                        await loadRegistry()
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
            } else if registry != nil {
                Button("Refresh Permissions") { Task { await loadRegistry() } }
            }
            if let error = issue ?? settings?.distribution.issue { ErrorText(error) }
        }
        .formStyle(.grouped).textSelection(.enabled).disabled(removing)
        .sheet(item: $selected) { selection in
            VStack(spacing: 0) {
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
                    .padding()
            }
            .presentationSizing(.form)
        }
        .task(id: coordinator.canAdminister) { await loadRegistry() }
        .sheet(item: $permissions) { access in
            TestFlightPermissions(coordinator: coordinator, access: access, keys: registry?.keys ?? []) {
                registry = $0
            }
        }
        .sheet(item: $editing, onDismiss: {
            if reviewAfterSave {
                permissions = testFlightAccess
                reviewAfterSave = false
            }
        }) { entry in
            SigningEditor(repository: repository, registry: registry, entry: entry) { proposed, update in
                if let settings { try await settings.distribution.apply(proposed, update: update, settings: settings) }
                else { try await send(.save(proposed, update)) }
                await loadRegistry()
                reviewAfterSave = true
            }
        }
    }

    private var testFlightAccess: DistributionAccess? {
        guard let env = existing, env.repository == repository.fullName,
              let registry, let branch = registry.workflowBranch, let user = registry.account,
              let api = registry.keys.first(where: { $0.id == env.apiKey && $0.matches(env) }),
              let identity = registry.keys.first(where: { $0.id == env.distributionIdentity && $0.matches(env) }),
              [false, true].contains(where: {
                  KeyAccess.testFlight(env, upload: $0, repository: repository, actor: user.id,
                                       keys: registry.keys, workflowBranch: branch) == nil
              }) else { return nil }
        return DistributionAccess(repository: repository, account: user, destination: .testFlight(
            env, branch: branch, identityRevision: identity.revision, apiRevision: api.revision))
    }

    private func loadRegistry(keepVisible: Bool = false) async {
        if !keepVisible { registry = nil }
        administratorError = nil
        guard coordinator.canAdminister else { registry = nil; editing = nil; permissions = nil; return }
        do {
            let result = try await coordinator.releaseKeys(.workflowBranch(repository, includeAccount: true))
            try Task.checkCancellation()
            guard coordinator.canAdminister else { registry = nil; return }
            registry = result
        } catch {
            if !Task.isCancelled { registry = nil; administratorError = error.localizedDescription }
        }
    }
}

struct WorkflowCheck: View {
    let coordinator: CoordinatorSource
    let repository: GitHubRepository
    let files: [String]
    let branch: String?
    var refresh: (() async -> Void)? = nil
    @State private var checking = false
    @State private var checked: String?
    @State private var issue: String?

    var body: some View {
        LabeledContent {
            Button(checking ? "Checking…" : "Check on GitHub") {
                checking = true
                checked = nil
                issue = nil
                Task {
                    defer { checking = false }
                    do {
                        let report = try await coordinator.releaseKeys(.checkWorkflows(repository, files: files, branch: branch))
                        checked = report.workflowBranch
                    } catch {
                        issue = error.localizedDescription
                        await refresh?()
                    }
                }
            }.disabled(checking)
        } label: {
            Text(branch != nil ? "TestFlight Workflows" : "Release Workflow")
            Text(branch != nil ? files.joined(separator: " · ") : "release.yml · release-signing")
        }
        if let checked {
            Label("Workflows enabled · \(checked) protected", systemImage: "checkmark.circle")
            Text("GitHub verifies the job and its environment at run time.").foregroundStyle(.secondary)
        } else if let issue {
            ErrorText(issue)
        }
    }
}

struct DistributionReview: View {
    let access: DistributionAccess
    let team: String?
    let identity: ReleaseKey?
    let api: ReleaseKey?
    let identityName: String?
    let apiName: String?

    var body: some View {
        switch Result(catching: { try access.grants(team: team, keys: [identity, api].compactMap { $0 }) }) {
        case .failure(let issue):
            ErrorText(issue.localizedDescription)
        case .success(let grants):
            confirmation(grants)
        }
    }

    @ViewBuilder private func confirmation(_ grants: [KeyGrant]) -> some View {
        if case .release = access.destination, let api, api.signing == nil, let identity, let team {
            let restored = api.releasePermissions(with: identity, team: team)
            if !restored.isEmpty {
                Section("Pairing these keys also restores signing and notarization for") {
                    ForEach(restored) { grant in
                        if let user = grant.user {
                            LabeledContent(grant.repository.fullName, value: "@\(user.login)")
                        }
                    }
                }
            }
        }
        Section("Allow @\(access.account.login) in \(access.repository.fullName)") {
            ForEach(grants, id: \.operation) { grant in
                let signing = grant.operation == .sign || grant.operation == .export
                let key = signing ? identity : api
                LabeledContent {
                    Text(key?.permits(grant) == true ? "Already allowed" : "Allow")
                } label: {
                    Text(grant.operation.rawValue)
                    Text((signing ? identityName : apiName) ?? "New key")
                }
            }
        }
        Section {
            if case .release = access.destination {
                if let team { LabeledContent("Developer ID team", value: team) }
                Text("Allow manual runs on the default branch and tags on commits in its history. Protect the branch and the release-signing environment on GitHub.")
                if api?.signing == nil {
                    Text("This pairs the API key with the Developer ID for the entire team.")
                }
            } else if case .testFlight(let target, let branch, _, _) = access.destination {
                LabeledContent("App", value: target.bundleID)
                LabeledContent("App Store Connect ID", value: target.appID)
                LabeledContent("Team ID", value: target.teamID)
                LabeledContent("Release source branch", value: target.branch)
                LabeledContent("Workflow branch", value: branch)
                Text("Protect this branch on GitHub before running the workflows.")
            }
            DisclosureGroup("GitHub Actions Requirements") {
                ForEach(grants.filter { $0.operation != .notarize && $0.operation != .export }, id: \.operation) { grant in
                    LabeledContent(grant.workflow, value: grant.environment)
                }
                Label("GitHub OIDC required", systemImage: "lock.fill")
            }
        }
    }
}

private struct TestFlightPermissions: View {
    let coordinator: CoordinatorSource
    let access: DistributionAccess
    let keys: [ReleaseKey]
    let update: (ReleaseKeyReport) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var saving = false
    @State private var issue: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Review TestFlight Permissions").font(.title2.bold())
                .padding([.horizontal, .top])
            if case .testFlight(let target, _, _, _) = access.destination {
                let identity = keys.first { $0.id == target.distributionIdentity }
                let api = keys.first { $0.id == target.apiKey }
                Form {
                    DistributionReview(access: access, team: target.teamID, identity: identity, api: api,
                                       identityName: identity?.name, apiName: api?.name)
                }.formStyle(.grouped)
            }
            VStack(alignment: .leading) {
                if let issue { ErrorText(issue) }
                HStack {
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Spacer()
                    if saving { ProgressView().controlSize(.small) }
                    Button("Allow TestFlight") {
                        saving = true
                        Task {
                            defer { saving = false }
                            do {
                                update(try await coordinator.releaseKeys(.allowDistribution(access)))
                                dismiss()
                            } catch { issue = error.localizedDescription }
                        }
                    }.keyboardShortcut(.defaultAction)
                        .disabled(!canAllow)
                }
            }
            .padding()
        }
        .presentationSizing(.form).disabled(saving).interactiveDismissDisabled(saving)
    }

    private var canAllow: Bool {
        guard case .testFlight(let target, _, _, _) = access.destination else { return false }
        return (try? access.grants(team: target.teamID, keys: keys)) != nil
    }
}

private struct SigningEditor: View {
    let repository: GitHubRepository
    let registry: ReleaseKeyReport?
    @State var entry: SigningEnvironment
    let apply: (SigningEnvironment, SigningUpdate) async throws -> Void
    @State private var error: String?
    private enum Step { case app, signing, access }
    @State private var step = Step.app
    @State private var number = ""
    @State private var changes = SigningUpdate()
    @State private var saving = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading) {
                Text("Signing & TestFlight").font(.title2.bold())
                Text(repository.fullName).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top])
            Form {
                switch step {
                case .app:
                    Section("iOS Release") {
                        TextField("Trusted branch", text: $entry.branch)
                        TextField("Project or workspace", text: $entry.project, prompt: Text("App.xcworkspace"))
                        TextField("Shared scheme", text: $entry.scheme)
                        TextField("Bundle ID", text: $entry.bundleID)
                        TextField("Team ID", text: $entry.teamID)
                        TextField("App Store Connect ID", text: $entry.appID, prompt: Text("Numeric Apple ID"))
                        TextField("App version", text: $entry.version)
                        TextField("Build number", text: $number, prompt: Text("Automatic"))
                        Stepper("Keep archives for \(entry.retentionDays) days", value: $entry.retentionDays, in: 1...365)
                    }
                case .signing:
                    Section("Manual Signing") {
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
                            Button(changes.apiKey == nil ? (entry.keyID.isEmpty ? "Choose…" : "Replace…") : "Selected") {
                                choose("p8") { changes.apiKey = $0.first; entry.apiKey = nil }
                            }
                        }
                    }
                case .access:
                    Section("Review Signing") {
                        LabeledContent("App", value: entry.bundleID)
                        LabeledContent("Scheme", value: entry.scheme)
                        LabeledContent("Release branch", value: entry.branch)
                        LabeledContent("Signing identity", value: changes.certificate != nil ? "New Apple Distribution" :
                            registry?.keys.first { $0.id == entry.distributionIdentity }?.name ?? String(entry.fingerprint.suffix(12)))
                        LabeledContent("API Key ID", value: entry.keyID)
                        if let user = registry?.account {
                            LabeledContent("GitHub account", value: "@\(user.login)")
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
                        Text("These Macs can request TestFlight operations. After saving, review the connected GitHub account’s permissions here.")
                    }
                }
            }.formStyle(.grouped)
            VStack(alignment: .leading) {
                if let error { ErrorText(error).lineLimit(4).help(error) }
                HStack {
                    if saving { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    if step != .app {
                        Button("Back") { step = step == .access ? .signing : .app }
                    }
                    switch step {
                    case .app:
                        Button("Choose Signing Keys") { step = .signing }.keyboardShortcut(.defaultAction)
                    case .signing:
                        Button("Review Mac Access") { step = .access }.keyboardShortcut(.defaultAction)
                    case .access:
                        Button("Save Signing Settings") { save() }.keyboardShortcut(.defaultAction)
                    }
                }
            }
            .padding()
        }
        .presentationSizing(.form).disabled(saving).interactiveDismissDisabled(saving)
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
