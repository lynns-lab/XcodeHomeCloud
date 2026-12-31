import CryptoKit
import Foundation
import SecretsManagerKit
import Security
import XcodeRunnerHostProtocol

package struct KeyGrant: Codable, Equatable, Identifiable, Sendable {
    package enum Operation: String, Codable, Sendable {
        case sign = "Sign Release"
        case notarize = "Notarize Release"
        case read = "View TestFlight Builds"
        case upload = "Upload to TestFlight"
        case export = "Sign for TestFlight"
        case test = "Test Signing"
        case development = "Sign macOS App Tests"
        case secret = "GitHub Actions"
        case privateRun = "Private XcodeHomeRunner Runs"

        package var requiresDefaultBranch: Bool {
            switch self {
            case .read, .upload, .export, .test: true
            case .sign, .notarize, .privateRun, .secret, .development: false
            }
        }

        package var workflow: String {
            switch self {
            case .read: "testflight-read"
            case .upload, .export: "testflight-upload"
            case .test: "test-signing"
            case .sign, .notarize, .secret: "release"
            case .privateRun, .development: ""
            }
        }
    }

    package let id: UUID
    package let operation: Operation
    package let repository: GitHubRepository
    package var team: String?
    package let app: String?
    package let bundle: String?
    package let source: String?
    package var workflow: String
    package var environment: String
    package var branch: String
    package var user: SigningUser?
    package var alias: String?

    package init(_ operation: Operation, repository: GitHubRepository, target: SigningEnvironment? = nil) {
        id = UUID()
        self.operation = operation
        self.repository = repository
        team = target?.teamID
        app = target?.appID
        bundle = target?.bundleID
        source = target?.branch
        workflow = operation.workflow.isEmpty ? "" : operation.workflow + ".yml"
        environment = operation == .sign || operation == .notarize ? "release-signing" : operation.workflow
        switch operation {
        case .privateRun, .development: branch = ""
        case .sign, .notarize: branch = "Default branch or release tag"
        default: branch = "main"
        }
    }

    func validate(for key: ReleaseKey) throws {
        switch (key.kind, operation) {
        case (.notarization, .read), (.notarization, .upload), (.distribution, .export):
            guard repository.allowsNativeRunner, team != nil, app != nil, bundle != nil, source != nil else {
                throw HostSettingsError("Select a private app and release branch.")
            }
        case (.developerID, .sign), (.notarization, .notarize):
            guard team != nil, workflow == "release.yml", environment == "release-signing",
                  branch == "Default branch or release tag" else { throw HostSettingsError("Choose a release team.") }
        case (.developerID, .test): break
        case (.development, .development):
            guard repository.allowsNativeRunner else { throw HostSettingsError("Select a private repository for app tests.") }
            return
        case (.shared, .privateRun), (.shared, .secret):
            guard let alias, try RepositoryEnvironmentRequest.executionName(alias) == alias,
                  operation != .privateRun || repository.allowsNativeRunner else {
                throw HostSettingsError("Choose a valid secret name and execution environment.")
            }
            if operation == .privateRun { return }
        default: throw HostSettingsError("This key cannot perform the requested operation.")
        }
        guard !branch.isEmpty, !environment.isEmpty, !workflow.contains("/"),
              workflow.hasSuffix(".yml") || workflow.hasSuffix(".yaml") else {
            throw HostSettingsError("Specify the workflow filename, branch and GitHub Environment.")
        }
    }

    package func matches(_ target: SigningEnvironment) -> Bool {
        repository.id == target.id && repository.fullName == target.repository && app == target.appID
            && team == target.teamID && bundle == target.bundleID && source?.utf8.elementsEqual(target.branch.utf8) == true
    }

    package func sameJob(as other: Self) -> Bool {
        repository == other.repository && user?.id == other.user?.id && workflow.utf8.elementsEqual(other.workflow.utf8)
            && environment.utf8.elementsEqual(other.environment.utf8) && branch.utf8.elementsEqual(other.branch.utf8)
    }
}

/// Bind the change to the repository, account and key revisions shown at review.
package struct DistributionAccess: Codable, Sendable, Identifiable {
    package var id: Int { repository.id }
    package enum Selection: Codable, Sendable {
        case existing(id: UUID, revision: UUID)
        case register(name: String, material: ReleaseKeyRequest.Material)
    }

    package enum Destination: Codable, Sendable {
        case release(identity: Selection, api: Selection)
        case testFlight(SigningEnvironment, branch: String, identityRevision: UUID, apiRevision: UUID)
    }

    package let repository: GitHubRepository
    package let account: SigningUser
    package let destination: Destination

    package init(repository: GitHubRepository, account: SigningUser, destination: Destination) {
        self.repository = repository
        self.account = account
        self.destination = destination
    }

    package func references(_ id: UUID) -> Bool {
        switch destination {
        case .release(let identity, let api):
            return [identity, api].contains {
                if case .existing(let key, _) = $0 { return key == id }
                return false
            }
        case .testFlight(let target, _, _, _):
            return target.distributionIdentity == id || target.apiKey == id
        }
    }

    package func grants(team: String?, keys: [ReleaseKey]) throws -> [KeyGrant] {
        switch destination {
        case .release:
            return [KeyGrant.Operation.sign, .notarize].map {
                var grant = KeyGrant($0, repository: repository)
                grant.team = team
                grant.user = account
                return grant
            }
        case .testFlight(let target, let branch, _, _):
            let read = KeyAccess.testFlight(target, upload: false, repository: repository, actor: account.id,
                                            keys: keys, workflowBranch: branch)?.grant
            var upload = KeyAccess.testFlight(target, upload: true, repository: repository, actor: account.id,
                                              keys: keys, workflowBranch: branch)?.grant
            if upload == nil {
                let partial = [KeyGrant.Operation.export, .upload].flatMap {
                    KeyAccess.permissions($0, for: target, repository: repository, actor: account.id,
                                          keys: keys, workflowBranch: branch)
                }
                if let first = partial.first {
                    guard partial.allSatisfy({ $0.grant.sameJob(as: first.grant) }) else {
                        throw HostSettingsError("Several TestFlight jobs have partial access. Use Custom Permission in Release Keys to complete the intended signing and upload pair.")
                    }
                    upload = first.grant
                }
            }
            return [KeyGrant.Operation.read, .export, .upload].map {
                var grant = KeyGrant($0, repository: repository, target: target)
                grant.branch = branch
                grant.user = account
                if let current = $0 == .read ? read : upload {
                    grant.workflow = current.workflow
                    grant.environment = current.environment
                }
                return grant
            }
        }
    }
}

extension ReleaseKey {
    package func matches(_ target: SigningEnvironment) -> Bool {
        switch kind {
        case .distribution(let fingerprint):
            return id == target.distributionIdentity && fingerprint == target.fingerprint
        case .notarization(let keyID, let issuer):
            return id == target.apiKey && keyID == target.keyID && issuer == UUID(uuidString: target.issuerID)
        default: return false
        }
    }

    package func releasePermissions(with identity: ReleaseKey, team: String) -> [KeyGrant] {
        permissions.filter { grant in
            grant.operation == .notarize && grant.team == team && grant.user != nil &&
                identity.permissions.contains {
                    $0.operation == .sign && $0.team == team && $0.sameJob(as: grant)
                }
        }
    }

    package func permits(_ grant: KeyGrant) -> Bool {
        permissions.contains {
            $0.operation == grant.operation && $0.sameJob(as: grant) && $0.team == grant.team &&
            $0.app == grant.app && $0.bundle == grant.bundle &&
            $0.source.map { Array($0.utf8) } == grant.source.map { Array($0.utf8) }
        }
    }
}

/// Captured before dispatch. Any edit or removal invalidates the entire request.
package struct KeyAccess: Equatable, Sendable {
    package init(key: ReleaseKey, test: KeyGrant) {
        self.keys = [key]
        self.grant = test
    }

    init(keys: [ReleaseKey], grant: KeyGrant) {
        self.keys = keys
        self.grant = grant
    }

    package let keys: [ReleaseKey]
    package let grant: KeyGrant
    package static func permissions(_ operation: KeyGrant.Operation, for environment: SigningEnvironment,
                                    repository: GitHubRepository, actor: Int?, keys: [ReleaseKey],
                                    workflowBranch: String?) -> [KeyAccess] {
        guard let actor, let key = keys.first(where: {
            $0.id == (operation == .export ? environment.distributionIdentity : environment.apiKey)
        }) else { return [] }
        guard key.matches(environment) else { return [] }
        switch (operation, key.kind) {
        case (.read, .notarization), (.upload, .notarization), (.export, .distribution): break
        default: return []
        }
        return key.permissions.compactMap { grant in
            guard grant.operation == operation, grant.matches(environment), grant.repository == repository,
                  grant.user?.id == actor, workflowBranch?.utf8.elementsEqual(grant.branch.utf8) != false else { return nil }
            return KeyAccess(keys: [key], grant: grant)
        }
    }

    package static func testFlight(_ environment: SigningEnvironment, upload: Bool, repository: GitHubRepository,
                                   actor: Int?, keys: [ReleaseKey], workflowBranch: String?) -> KeyAccess? {
        func candidates(_ operation: KeyGrant.Operation) -> [KeyAccess] {
            permissions(operation, for: environment, repository: repository, actor: actor,
                        keys: keys, workflowBranch: workflowBranch)
        }
        if !upload { return candidates(.read).first }
        let identities = candidates(.export)
        for api in candidates(.upload) {
            if let identity = identities.first(where: { api.grant.sameJob(as: $0.grant) }) {
                return KeyAccess(keys: api.keys + identity.keys, grant: api.grant)
            }
        }
        return nil
    }

    package var policy: AutomaticSigning {
        AutomaticSigning(teamID: grant.team ?? "", users: [grant.user].compactMap { $0 })
    }
}

package struct AllowedMac: Codable, Identifiable, Sendable {
    package let id: UUID
    package let name: String
    package let fingerprint: Data

    package init(id: UUID, name: String, key: Data) {
        self.id = id
        self.name = name
        fingerprint = Data(SHA256.hash(data: key))
    }
}

extension ReleaseKeychain {
    func localKeys() throws -> [Entry] {
        guard let data = try localStore?.read() else { return [] }
        return try JSONDecoder().decode([Entry].self, from: data)
    }

    func saveLocal(_ entries: [Entry]) throws {
        guard let localStore else { throw HostSettingsError("Local Coordinator Keychain is unavailable.") }
        let data = try JSONEncoder().encode(entries)
        try localStore.write(data)
        generation = UUID()
        guard try localStore.read() == data else { throw HostSettingsError("Could not verify local keys. Refresh and retry.") }
    }

    private func allEntries() throws -> [Entry] { try registry().entries + localKeys() }

    // Legacy TestFlight keys stay local, including when the release registry syncs with iCloud.
    package func register(_ proposed: SigningEnvironment, update: SigningUpdate) throws -> SigningEnvironment {
        var entry = proposed
        let existing = try allEntries()
        var additions: [Entry] = []
        func register(_ kind: ReleaseKey.Kind, secret: Data?, label: String) throws -> UUID {
            if let match = existing.first(where: { $0.key.kind == kind }) {
                guard match.privateKey == secret else {
                    throw HostSettingsError("The key ID matches a different private key. Review Apple Services.")
                }
                return match.key.id
            }
            if let secret, existing.contains(where: { $0.key.kind != .shared && $0.privateKey == secret }) {
                throw HostSettingsError("This private key has different identifiers in Apple Services.")
            }
            var name = label
            if existing.contains(where: { $0.key.name == name }) { name += " · " + entry.repository }
            var key = ReleaseKey(id: UUID(), revision: UUID(), name: name, kind: kind)
            key.localOnly = true
            additions.append(Entry(key: key, privateKey: secret))
            return key.id
        }
        if let pem = update.apiKey, let issuer = UUID(uuidString: entry.issuerID) {
            let secret = try P256.Signing.PrivateKey(pemRepresentation: String(decoding: pem, as: UTF8.self))
            entry.apiKey = try register(.notarization(keyID: entry.keyID, issuerID: issuer),
                                        secret: secret.rawRepresentation, label: "App Store Connect · " + entry.keyID)
        }
        if entry.distributionIdentity == nil || update.certificate != nil {
            entry.distributionIdentity = try register(.distribution(fingerprint: entry.fingerprint),
                secret: nil, label: "Apple Distribution · " + entry.fingerprint.suffix(10))
        }
        _ = try Self.selected(entry, in: existing + additions, signing: true)
        guard try distributionIdentities().contains(entry.fingerprint) else {
            throw HostSettingsError("Install the matching Apple Distribution identity on the coordinator and retry.")
        }
        if !additions.isEmpty { try saveLocal(localKeys() + additions) }
        return entry
    }

    func migrate(_ environment: SigningEnvironment, data: Data?) throws -> SigningEnvironment {
        var update = SigningUpdate()
        if environment.apiKey == nil {
            guard let data else { throw HostSettingsError("Register the missing App Store Connect key.") }
            let old = try JSONDecoder().decode(StoreCredentials.self, from: data)
            guard old.app == environment.appID, old.key == environment.keyID, old.issuer == UUID(uuidString: environment.issuerID)
            else { throw HostSettingsError("Check the original app and App Store Connect key IDs.") }
            update.apiKey = old.pem
        }
        return try register(environment, update: update)
    }

    func cleanUpLegacyKey(_ id: Int, digest: Data, ledger file: URL, store: any SecretStore) throws {
        guard let bytes = try store.read() else { return }
        guard Data(SHA256.hash(data: bytes)) == digest else {
            throw HostSettingsError("A different legacy key is present. Stop the older coordinator and review this repository.")
        }
        let persisted = try JSONDecoder().decode(DistributionLedger.self, from: Data(contentsOf: file))
        let old = try JSONDecoder().decode(StoreCredentials.self, from: bytes)
        let secret = try P256.Signing.PrivateKey(pemRepresentation: String(decoding: old.pem, as: UTF8.self))
        guard persisted.migratedCredentials?[id] == digest,
              let env = persisted.environments.first(where: { $0.id == id }),
              env.appID == old.app, env.keyID == old.key, UUID(uuidString: env.issuerID) == old.issuer,
              try Self.selected(env, in: allEntries(), signing: false).first?.privateKey == secret.rawRepresentation else {
            throw HostSettingsError("The migrated key changed. Review the original key in TestFlight.")
        }
        try store.remove()
    }

    static func selected(_ env: SigningEnvironment, in entries: [Entry], signing: Bool) throws -> [Entry] {
        guard let api = entries.first(where: { $0.key.id == env.apiKey }),
              case .notarization(let id, let issuer) = api.key.kind, id == env.keyID,
              issuer == UUID(uuidString: env.issuerID), api.privateKey != nil else {
            throw HostSettingsError("Select the App Store Connect API key again in TestFlight.")
        }
        guard signing else { return [api] }
        guard let identity = entries.first(where: { $0.key.id == env.distributionIdentity }),
              identity.key.kind == .distribution(fingerprint: env.fingerprint) else {
            throw HostSettingsError("Select the Apple Distribution identity and matching profiles again.")
        }
        return [api, identity]
    }

    package func access(_ environment: SigningEnvironment, upload: Bool, repository: GitHubRepository,
                        actor: Int, workflowBranch: String? = nil) throws -> KeyAccess {
        let selected = try Self.selected(environment, in: allEntries(), signing: upload)
        if upload, try !distributionIdentities().contains(environment.fingerprint) {
            throw HostSettingsError("The selected Apple Distribution identity is no longer installed.")
        }
        if let access = KeyAccess.testFlight(environment, upload: upload, repository: repository,
                                              actor: actor, keys: selected.map(\.key), workflowBranch: workflowBranch) { return access }
        throw HostSettingsError(upload
            ? "Allow Upload to TestFlight and Sign for TestFlight for the same GitHub job and account."
            : "Allow View TestFlight Builds for this app and the connected GitHub account in Apple Services.")
    }

    package func shared(_ repository: GitHubRepository, alias: String) throws -> [KeyAccess] {
        try allEntries().filter { $0.key.kind == .shared }.flatMap { entry in
            entry.key.permissions.filter { $0.operation == .secret && $0.repository == repository && $0.alias == alias }
                .map { KeyAccess(keys: [entry.key], grant: $0) }
        }
    }

    package func value(for access: KeyAccess) throws -> Data {
        guard access.grant.operation == .secret, let entry = try allEntries().first(where: { [$0.key] == access.keys }),
              entry.key.kind == .shared, entry.key.permissions.contains(access.grant), let value = entry.privateKey else {
            throw HostSettingsError("Shared secret access changed.")
        }
        return value
    }

    // Both entry writes and private-run grants check the other store on this actor before writing.
    package func repositoryEntries(_ request: RepositoryEnvironmentRequest,
                                   authorize: @MainActor @Sendable () throws -> RepositoryEnvironment) async throws -> [RepositoryEntry] {
        let environment = try await authorize()
        while true {
            try Task.checkCancellation()
            if case .set(let name, _, _) = request.action {
                let key = try RepositoryEnvironmentRequest.executionName(name)
                if try localKeys().contains(where: { entry in
                    entry.key.permissions.contains { $0.repository.id == request.repository.id && $0.operation == .privateRun && $0.alias == key }
                }) {
                    throw HostSettingsError("\(key) is a shared secret for private runs. Choose another name or revoke its permission.")
                }
            }
            let current = try environment.executionValues()
            // Keychain reads can block while the coordinator changes access. Re-read if a different
            // edit reached this actor while we checked the pairing on the main actor.
            let keys = generation, revision = environmentRevision
            _ = try await authorize()
            try Task.checkCancellation()
            guard generation == keys, revision == environmentRevision else { continue }
            let result = try environment.entries(of: request.kind, applying: request.action, to: current)
            if request.isChange { environmentRevision = UUID() }
            return result
        }
    }

    package func addingSecrets(to values: RepositoryValues, for repository: GitHubRepository) throws -> RepositoryValues {
        var result = values
        guard repository.allowsNativeRunner else { return result }
        for entry in try localKeys() where entry.key.kind == .shared {
            for grant in entry.key.permissions where grant.repository == repository && grant.operation == .privateRun {
                guard let name = grant.alias, let bytes = entry.privateKey, let value = String(data: bytes, encoding: .utf8),
                      result.secrets[name] == nil, result.variables[name] == nil else {
                    throw HostSettingsError("Check for missing or duplicate shared secrets in Release Keys.")
                }
                result.secrets[name] = value
            }
        }
        if result.secrets.count != values.secrets.count {
            // Do not issue secrets when the administrator cannot revoke them.
            _ = try registry()
        }
        return result
    }
}
