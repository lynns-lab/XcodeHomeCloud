import DistributionKit
import SwiftUI
import XcodeRunnerHostProtocol

struct KeyPermissions: View {
    let model: OverviewModel
    let key: ReleaseKey
    @State private var adding = false
    @State private var confirmTest = false
    @State private var testedRevision: UUID?
    @State private var testedFingerprint: String?

    private var requiresPrivateRepository: Bool {
        if case .distribution = key.kind { return true }
        return false
    }

    private var configurations: [SigningEnvironment] {
        model.keychain.environments.filter { $0.apiKey == key.id || $0.distributionIdentity == key.id }
    }

    private var automatic: [ReleaseKey] {
        model.keychain.keys.filter { $0.signing != nil && ($0.id == key.id || $0.signing?.identity == key.id) }
    }

    private var development: [ReleaseKey] {
        model.keychain.keys.filter { $0.provisioning?.api.id == key.id }
    }

    var body: some View {
        Section("Permissions") {
            if key.permissions.isEmpty {
                Text(key.isDevelopment ? "No repositories have access." : "No workflows have access.").foregroundStyle(.secondary)
            }
            ForEach(key.permissions) { grant in
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(grant.operation.rawValue).fontWeight(.medium)
                        Text([grant.repository.fullName, grant.alias, grant.bundle, grant.team].compactMap { $0 }.joined(separator: " · "))
                        if let user = grant.user {
                            Text("\(grant.workflow) · \(grant.environment) · \(grant.branch) · @\(user.login)")
                                .foregroundStyle(.secondary)
                        } else { Text("Without GitHub OIDC").foregroundStyle(.orange) }
                    }
                    Spacer()
                    if grant.operation == .test {
                        Button("Test Signing") { runTest(grant) }
                    }
                    Button("Revoke", role: .destructive) {
                        model.keychain.change(.revoke(key.id, key.revision, grant.id), using: model)
                    }
                }
            }
            if key.kind != .shared && !key.isDevelopment {
                Menu("Set Up in Repository") {
                    ForEach(model.environmentRepositories) { repo in
                        Button(repo.fullName) {
                            model.openRepository(repo.id, section: .distribution)
                            guard let environment = model.selectedRepositoryEnvironment else { return }
                            environment.preferredKey = key.id
                        }.disabled(!repo.allowsNativeRunner && requiresPrivateRepository)
                    }
                }.disabled(model.environmentRepositories.isEmpty)
            }
            Button(key.kind == .shared || key.isDevelopment ? "Add Permission…" : "Custom Permission…") { adding = true }
                .disabled(model.environmentRepositories.isEmpty)
                .sheet(isPresented: $adding) { GrantEditor(model: model, key: key) }
            if case .developerID = key.kind {
                Toggle("Allow local signing tests", isOn: Binding(get: { key.localTest == true }, set: { allow in
                    if allow { confirmTest = true }
                    else { model.keychain.change(.localTest(key.id, key.revision, allow: false), using: model) }
                }))
                .confirmationDialog("Allow Admins to sign the coordinator’s test sample without GitHub OIDC?",
                                    isPresented: $confirmTest) {
                    Button("Allow Local Tests") { model.keychain.change(.localTest(key.id, key.revision, allow: true), using: model) }
                }
                if key.localTest == true { Button("Test Signing Locally") { runTest(nil) } }
                if case .developerID(let identity) = key.kind, key.revision == testedRevision, identity.id == testedFingerprint {
                    Label("Signing test passed", systemImage: "checkmark.circle")
                }
            }
        }
        Section("Configured In") {
            ForEach(configurations) { env in
                LabeledContent("\(env.repository) · \(env.bundleID)") {
                    Button("Open TestFlight") {
                        model.openRepository(env.id, section: .testFlight)
                    }
                }
            }
            ForEach(automatic) { api in
                LabeledContent("Automatic Signing · \(api.signing?.teamID ?? "")") {
                    Button(api.name) { model.openKey(api.id) }.buttonStyle(.link)
                }
            }
            ForEach(development) { identity in
                LabeledContent("Automatic Development Signing") {
                    Button(identity.name) { model.openKey(identity.id) }.buttonStyle(.link)
                }
            }
            if key.kind == .shared || key.isDevelopment {
                ForEach(key.permissions) { grant in
                    LabeledContent(grant.repository.fullName, value: grant.alias ?? grant.operation.rawValue)
                }
            } else if configurations.isEmpty && automatic.isEmpty && development.isEmpty {
                Text("No signing or distribution settings reference this key.").foregroundStyle(.secondary)
            }
        }
    }

    private func runTest(_ grant: KeyGrant?) {
        testedRevision = nil
        Task {
            do {
                let report = try await model.keychain.save(.test(key.id, key.revision, grant: grant), using: model)
                testedFingerprint = report.testedIdentity
                testedRevision = key.revision
            } catch { model.keychain.changeError = error.localizedDescription }
        }
    }
}

private struct GrantEditor: View {
    let model: OverviewModel
    let key: ReleaseKey
    @State private var repositoryID: Int?
    @State private var operation: KeyGrant.Operation?
    @State private var login = ""
    @State private var branch = ""
    @State private var branchRepository: Int?
    @State private var branchIssue: String?
    @State private var retry = 0
    @State private var alias = ""
    @State private var workflow = ""
    @State private var environment = ""
    @State private var confirmation = false
    @State private var issue: String?
    @Environment(\.dismiss) private var dismiss

    private var repo: GitHubRepository? { model.environmentRepositories.first { $0.id == repositoryID } }
    private var target: SigningEnvironment? { model.keychain.environments.first { $0.id == repositoryID } }
    private var operations: [KeyGrant.Operation] {
        switch key.kind {
        case .shared: repo?.allowsNativeRunner == true ? [.secret, .privateRun] : [.secret]
        case .distribution: [.export]
        case .development: [.development]
        case .developerID: [.sign, .test]
        case .notarization: [.read, .upload, .notarize]
        }
    }
    private var testFlight: Bool { operation == .read || operation == .upload || operation == .export }
    private var release: Bool { operation == .sign || operation == .notarize }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading) {
                Text(key.kind == .shared || key.isDevelopment ? "Add Permission" : "Custom Permission").font(.title2.bold())
                Text(key.name).foregroundStyle(.secondary)
            }
            .padding([.horizontal, .top])
            Form {
                Picker("Repository", selection: $repositoryID) {
                    Text("Choose…").tag(Int?.none)
                    ForEach(model.environmentRepositories.filter { !key.isDevelopment || $0.allowsNativeRunner }) {
                        Text($0.fullName).tag(Optional($0.id))
                    }
                }
                if repo != nil {
                    Picker("Operation", selection: $operation) {
                        Text("Choose…").tag(KeyGrant.Operation?.none)
                        ForEach(operations, id: \.self) { Text($0.rawValue).tag(Optional($0)) }
                    }
                }
                if testFlight {
                    if let target {
                        LabeledContent("App", value: "\(target.bundleID) · \(target.appID)")
                        LabeledContent("Release branch", value: target.branch)
                    } else { Text("Set up TestFlight for this private repository first.") }
                }
                if key.kind == .shared { TextField("Secret name in job", text: $alias) }
                if operation == .development {
                    Label("Trust this repository’s native jobs and paired Macs. Test builds may use the signing key without GitHub OIDC. Other processes under the same macOS account may use it while a test runs.", systemImage: "exclamationmark.triangle")
                } else if operation == .privateRun {
                    Label("Private runs receive this value without GitHub OIDC.", systemImage: "exclamationmark.triangle")
                } else if operation != nil {
                    TextField("GitHub username", text: $login)
                    TextField("Workflow", text: $workflow).disabled(release)
                    TextField("Environment", text: $environment).disabled(release)
                    if operation?.requiresDefaultBranch == true, let repo {
                        Group {
                            if let branchIssue {
                                ErrorText(branchIssue)
                                Button("Retry") { retry += 1 }
                            } else if branch.isEmpty {
                                ProgressView("Reading the default branch…")
                            } else {
                                LabeledContent("Workflow branch", value: branch)
                            }
                        }
                        .task(id: retry) { await loadBranch(repo) }
                        .id(repo.id)
                    } else {
                        TextField("Workflow branch", text: $branch).disabled(release)
                    }
                    Label("GitHub OIDC Required", systemImage: "lock.fill")
                }
            }.formStyle(.grouped)
            VStack(alignment: .leading) {
                if let issue { ErrorText(issue) }
                HStack {
                    Spacer()
                    Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Allow") {
                        if operation == .privateRun || operation == .development { confirmation = true } else { save() }
                    }.keyboardShortcut(.defaultAction)
                        .disabled(repo == nil || operation == nil || (testFlight && target == nil) || (operation?.requiresDefaultBranch == true && branch.isEmpty))
                        .confirmationDialog(key.isDevelopment ? "Allow development signing for this repository’s macOS tests?" : "Share this secret with private runs without GitHub OIDC?", isPresented: $confirmation) {
                            Button("Allow Without OIDC") { save() }
                        }
                }
            }
            .padding()
        }
        .presentationSizing(.form).disabled(model.keychain.saving)
        .onChange(of: repositoryID) {
            operation = operations.count == 1 ? operations.first : nil
            login = ""
            loadDefaults()
        }
        .onChange(of: operation) { loadDefaults() }
    }

    private func loadDefaults() {
        guard let operation, let repo else { return }
        let rule = KeyGrant(operation, repository: repo)
        workflow = rule.workflow
        environment = rule.environment
        if operation.requiresDefaultBranch {
            if branchRepository != repo.id { branch = "" }
        } else {
            branch = rule.branch
            branchRepository = nil
        }
    }

    private func loadBranch(_ repo: GitHubRepository) async {
        branch = ""
        branchIssue = nil
        branchRepository = repo.id
        do {
            let report = try await model.coordinator.releaseKeys(.workflowBranch(repo))
            try Task.checkCancellation()
            branch = report.workflowBranch ?? ""
            branchIssue = report.branchIssue
        } catch {
            if !Task.isCancelled { branchIssue = error.localizedDescription }
        }
    }

    private func save() {
        guard let operation, let repo else { return }
        var grant = KeyGrant(operation, repository: repo, target: testFlight ? target : nil)
        grant.workflow = workflow
        grant.environment = environment
        grant.branch = branch
        if key.kind == .shared { grant.alias = alias.uppercased() }
        Task {
            do {
                try await model.keychain.save(.grant(key.id, key.revision, grant, login: login), using: model)
                dismiss()
            } catch { issue = error.localizedDescription }
        }
    }
}
