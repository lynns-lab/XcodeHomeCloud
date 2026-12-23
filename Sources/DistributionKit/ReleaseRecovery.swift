import Foundation
import SecretsManagerKit
import XcodeRunnerHostProtocol

/// Safe to send to an approved client. The activation and key material never travel in a report.
package struct ReleaseSync: Codable, Sendable, Equatable, Identifiable {
    package let id: UUID
    package let revision: UUID
    package let coordinator: String
    package let updated: Date
    package let identities: Int
    package let problems: [String]
}

package struct ReleaseRecovery: Identifiable, Sendable {
    package var id: UUID { sync.id }
    package let sync: ReleaseSync
    package let keys: [ReleaseKey]
}

package enum ReleaseCloudAction: Sendable {
    case enable
    case startNew
    case refresh
    case restore(ReleaseSync)
}

/// Local records from previous releases remain untouched until enrollment. For a
/// synchronized registry, the login keychain holds only this Mac's activation.
struct ReleaseActivation: Codable, Equatable, Sendable {
    let id: UUID
    let owner: UUID

    init(id: UUID, owner: UUID) {
        self.id = id
        self.owner = owner
    }

    private enum CodingKeys: CodingKey { case id, owner, activeManager }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        owner = try container.decode(UUID.self, forKey: container.contains(.activeManager) ? .activeManager : .owner)
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(owner, forKey: .activeManager)
    }
}

struct ReleaseBinding: Codable {
    let activation: ReleaseActivation
    let installation: UUID
}

struct CloudReleases: Codable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case activation, revision, updated, entries, certificates, automatic, problems
        case coordinator = "manager"
    }
    var activation: ReleaseActivation
    var revision = UUID()
    var coordinator: String
    var updated = Date()
    var entries: [ReleaseKeychain.Entry]
    var certificates: [String: ReleaseIdentity] = [:]
    var automatic: [String: String] = [:]
    var problems: [String: String] = [:]

    var restorable: [String: ReleaseIdentity] {
        let now = Date()
        return certificates.filter { ($0.value.expiration ?? .distantFuture) > now }
    }

    var summary: ReleaseSync {
        let usable = restorable
        let expired = certificates.keys.filter { usable[$0] == nil }.map { id in
            "Developer ID \(id.suffix(12)) has expired. Replace it before restoring signing."
        }.sorted()
        return ReleaseSync(id: activation.id, revision: revision, coordinator: coordinator, updated: updated,
                           identities: usable.count, problems: Set(problems.values).sorted() + expired)
    }

    var keys: [ReleaseKey] { entries.map(\.key) }

    fileprivate var teams: Set<String> { Set(keys.compactMap { $0.signing?.teamID }) }
    private var registered: Set<String> {
        Set(keys.compactMap { key in
            if case .developerID(let certificate) = key.kind { return certificate.id }
            return nil
        })
    }

    func preparedIdentity(for team: String, fingerprint: String) -> ReleaseIdentity? {
        guard automatic[team] == fingerprint, problems[fingerprint] == nil else { return nil }
        return certificates[fingerprint]
    }

    @concurrent mutating func updateIdentities(
        replacing previous: Self? = nil, team: String? = nil, certificate: String? = nil,
        installed: @Sendable () throws -> [DeveloperIdentity],
        transfer: (@Sendable (String) throws -> ReleaseIdentity)? = nil
    ) async {
        let teams = teams
        let registered = registered
        automatic = automatic.filter { teams.contains($0.key) }
        // Permission edits and removals must not wait for private-key export prompts.
        var required = registered.subtracting(previous?.registered ?? [])
        if let certificate { required.insert(certificate) }
        var preferred: [String: DeveloperIdentity] = [:]
        var refresh = teams.subtracting(previous?.teams ?? [])
        if let team, teams.contains(team) { refresh.insert(team) }
        for team in refresh { problems[team] = nil }
        if !refresh.isEmpty {
            do {
                let available = try installed()
                for team in refresh.sorted() {
                    let selected = keys.first { $0.signing?.teamID == team }?.signing?.identity
                    if let key = keys.first(where: { $0.id == selected }), case .developerID(let identity) = key.kind,
                       identity.teamID == team, available.contains(identity) {
                        preferred[team] = identity
                        required.insert(identity.id)
                    } else {
                        problems[team] = "No valid Developer ID identity for team \(team) on the coordinator."
                    }
                }
            } catch {
                for team in refresh { problems[team] = error.localizedDescription }
            }
        }
        for id in required.sorted() {
            guard certificates[id] == nil else { continue }
            problems[id] = nil
            do {
                guard let transfer else {
                    throw HostSettingsError("Install this identity on the coordinator, then choose Update Signing Identities in iCloud Keychain.")
                }
                certificates[id] = try transfer(id)
            } catch {
                let message = "Identity \(id.suffix(12)) is missing from iCloud Keychain. \(error.localizedDescription)"
                if registered.contains(id) { problems[id] = message }
                for (team, identity) in preferred where identity.id == id { problems[team] = message }
            }
        }
        for (team, identity) in preferred where certificates[identity.id] != nil {
            automatic[team] = identity.id
            problems[identity.id] = nil
        }
        let retained = registered.union(automatic.values)
        certificates = certificates.filter { retained.contains($0.key) }
        problems = problems.filter { id, _ in
            teams.contains(id) || automatic.values.contains(id) || (registered.contains(id) && certificates[id] == nil)
        }
    }
}

extension ReleaseKeychain {
    private func local() throws -> (entries: [Entry], binding: ReleaseBinding?) {
        guard let data = try store.read() else { return ([], nil) }
        if data.starts(with: "bplist00".utf8) {
            return ([], try PropertyListDecoder().decode(ReleaseBinding.self, from: data))
        }
        // The local-only registry is the JSON array written before iCloud enrollment.
        return (try JSONDecoder().decode([Entry].self, from: data), nil)
    }

    private func synchronized(_ id: UUID) throws -> CloudReleases {
        guard let record = try received(id) else {
            throw HostSettingsError("This release keychain is not available. Check iCloud Passwords & Keychain on this Mac and refresh.")
        }
        return record
    }

    private func received(_ id: UUID) throws -> CloudReleases? {
        guard let data = try cloud.read(id) else { return nil }
        let record = try PropertyListDecoder().decode(CloudReleases.self, from: data)
        guard record.activation.id == id else { throw CocoaError(.coderInvalidValue) }
        return record
    }

    typealias Registry = (entries: [Entry], cloud: CloudReleases?)

    func registry() throws -> Registry {
        try registryAccess().get()
    }

    func registryAccess() throws -> Result<Registry, HostSettingsError> {
        let local = try local()
        guard let binding = local.binding else {
            var entries = local.entries
            if try pinLegacy(&entries, automatic: [:]) {
                let bytes = try JSONEncoder().encode(entries)
                try store.write(bytes)
                guard try store.read() == bytes else { throw HostSettingsError("Could not verify migrated signing keys.") }
            }
            return .success((entries, nil))
        }
        guard try binding.installation == cloud.installationID() else {
            return .failure(HostSettingsError("To use the migrated release keys, open iCloud Keychain and choose Restore on This Mac."))
        }
        var record = try synchronized(binding.activation.id)
        guard record.activation == binding.activation else {
            return .failure(HostSettingsError("This release keychain was restored on another coordinator. Review iCloud Keychain on the coordinator."))
        }
        if try pinLegacy(&record.entries, automatic: record.automatic) {
            _ = try saveChanges(&record)
            guard try synchronized(record.activation.id).revision == record.revision else {
                throw HostSettingsError("Could not verify the migrated iCloud keychain. Refresh and retry.")
            }
        }
        return .success((record.entries, record))
    }

    /// Older coordinators prepared an identity per team, sometimes without registering it.
    /// Bind only the prepared fingerprint. A registered identity retains its own narrower grants.
    private func pinLegacy(_ entries: inout [Entry], automatic: [String: String]) throws -> Bool {
        var changed = false
        var installed: [DeveloperIdentity]?
        for index in entries.indices {
            guard case .developerID(let item) = entries[index].key.kind, item.teamID == nil || item.selector == nil else { continue }
            if installed == nil { installed = try identities() }
            guard let complete = installed?.first(where: { $0.id == item.id }),
                  complete.teamID != nil, complete.selector != nil else { continue }
            entries[index].key.kind = .developerID(complete)
            entries[index].key.revision = UUID()
            changed = true
        }
        for index in entries.indices {
            guard let signing = entries[index].key.signing, signing.identity == nil,
                  let fingerprint = automatic[signing.teamID] ?? entries[index].localIdentity?.fingerprint else { continue }
            let id: UUID
            if let existing = entries.firstIndex(where: { entry in
                if case .developerID(let item) = entry.key.kind { return item.id == fingerprint }
                return false
            }) {
                guard case .developerID(let item) = entries[existing].key.kind,
                      item.teamID == signing.teamID, item.selector != nil else { continue }
                id = entries[existing].key.id
            } else {
                guard let identity = try identities().first(where: { $0.id == fingerprint && $0.teamID == signing.teamID }) else { continue }
                id = UUID()
                entries.append(Entry(key: ReleaseKey(id: id, revision: UUID(), name: "\(identity.name) · \(fingerprint.suffix(12))",
                                                     kind: .developerID(identity), repositories: entries[index].key.repositories)))
            }
            guard let selected = entries.firstIndex(where: { $0.key.id == id }) else { continue }
            for repository in entries[index].key.repositories where entries[selected].key.allows(repository) {
                for user in signing.users {
                    for (target, operation) in [(index, KeyGrant.Operation.notarize), (selected, .sign)] {
                        var grant = KeyGrant(operation, repository: repository)
                        grant.user = user
                        grant.team = signing.teamID
                        entries[target].key.grants = entries[target].key.permissions + [grant]
                    }
                }
            }
            entries[index].key.signing?.identity = id
            entries[index].key.signing?.users = []
            entries[selected].key.revision = UUID()
            entries[index].key.revision = UUID()
            changed = true
        }
        return changed
    }

    private func write(_ record: CloudReleases, replacing previous: UUID?) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try cloud.save(encoder.encode(record), id: record.activation.id, revision: record.revision, replacing: previous)
    }

    func saveChanges(_ record: inout CloudReleases) throws -> ReleaseSync {
        let previous = record.revision
        record.revision = UUID()
        record.updated = Date()
        try write(record, replacing: previous)
        return record.summary
    }

    /// Called only by the local coordinator's recovery sheet. Listing never installs or activates an identity.
    package func recoveryChoices() throws -> (choices: [ReleaseRecovery], problems: [String], missing: Bool) {
        var choices: [ReleaseRecovery] = []
        var problems: [String] = []
        let accounts = try cloud.accounts()
        let missing = try local().binding.map { !accounts.contains($0.activation.id) } ?? false
        for id in accounts {
            do {
                let record = try synchronized(id)
                choices.append(ReleaseRecovery(sync: record.summary, keys: record.keys))
            } catch {
                problems.append("Could not load release keychain \(id.uuidString.prefix(8)). \(error.localizedDescription)")
            }
        }
        return (choices.sorted { $0.sync.updated > $1.sync.updated }, problems, missing)
    }

    package typealias UndoApprovalChange = @MainActor @Sendable () throws -> Void

    package enum RecoveryStep: Sendable {
        case activated([ReleaseKey])
        case rolledBackCloud(Bool)
    }

    package func configureCloud(_ action: ReleaseCloudAction, coordinator: String,
                                progress: @Sendable (RecoveryStep) -> Void = { _ in },
                                authorize: @MainActor @Sendable () throws -> UndoApprovalChange?) async throws -> ReleaseKeyReport {
        guard !activating else { throw HostSettingsError("Wait for the current iCloud Keychain change to finish.") }
        activating = true
        defer { activating = false }
        let base = generation
        let local = try local()
        let previous: CloudReleases?
        var record: CloudReleases
        switch action {
        case .enable, .startNew:
            if case .startNew = action {
                guard let binding = local.binding, try cloud.read(binding.activation.id) == nil else {
                    throw HostSettingsError("The release keychain changed. Refresh and review it first.")
                }
            } else if local.binding != nil {
                throw HostSettingsError("This coordinator already uses iCloud Keychain.")
            }
            previous = nil
            record = CloudReleases(activation: .init(id: UUID(), owner: UUID()), coordinator: coordinator, entries: local.entries)
            for i in record.entries.indices {
                if let item = record.entries[i].localIdentity, let team = record.entries[i].key.signing?.teamID {
                    record.certificates[item.fingerprint] = item.archive
                    record.automatic[team] = item.fingerprint
                }
                record.entries[i].localIdentity = nil
            }
            _ = try pinLegacy(&record.entries, automatic: record.automatic)
            await record.updateIdentities(installed: identities, transfer: transfer)
        case .refresh:
            guard var active = try registry().cloud else { throw HostSettingsError("Enable iCloud Keychain first.") }
            await active.updateIdentities(installed: identities, transfer: transfer)
            _ = try await authorize()
            try Task.checkCancellation()
            guard base == generation else { throw HostSettingsError("Release keys changed. Refresh and try again.") }
            let sync = try saveChanges(&active)
            generation = UUID()
            return ReleaseKeyReport(keys: active.keys, sync: sync)
        case .restore(let selection):
            var existing = local.entries
            if let binding = local.binding, binding.activation.id != selection.id,
               try binding.installation == cloud.installationID(),
               let current = try received(binding.activation.id), current.activation == binding.activation {
                existing = current.entries
            }
            guard existing.isEmpty else {
                throw HostSettingsError("This coordinator already has a different release keychain. Restoring would replace it.")
            }
            let selected = try synchronized(selection.id)
            guard selected.revision == selection.revision else {
                throw HostSettingsError("Review the latest iCloud Keychain changes before restoring.")
            }
            previous = selected
            record = selected
            record.activation = .init(id: selection.id, owner: UUID())
            record.revision = UUID()
            record.coordinator = coordinator
            record.updated = Date()
        }

        try Task.checkCancellation()
        guard base == generation else { throw HostSettingsError("Release keys changed. Refresh and try again.") }
        let undoApprovalChange = try await authorize()
        do {
            guard base == generation else { throw HostSettingsError("Release keys changed. Refresh and try again.") }
            try Task.checkCancellation()
            if case .startNew = action, let binding = local.binding, try cloud.read(binding.activation.id) != nil {
                throw HostSettingsError("The previous release keychain arrived. Refresh and review it first.")
            }
            try activate(record, replacing: previous, progress: progress)
            progress(.activated(record.keys))
        } catch let failure {
            do { try await undoApprovalChange?() }
            catch {
                throw HostSettingsError("\(failure.localizedDescription) Could not restore client approvals. \(error.localizedDescription)")
            }
            throw failure
        }
        generation = UUID()
        if previous != nil {
            try restoreIdentities(record)
            if try pinLegacy(&record.entries, automatic: record.automatic) { _ = try saveChanges(&record) }
            let issues = record.problems.filter { record.teams.contains($0.key) }
            if !issues.isEmpty {
                throw HostSettingsError("Restored the release keychain. " + issues.values.sorted().joined(separator: "\n"))
            }
        }
        return ReleaseKeyReport(keys: record.keys, sync: record.summary)
    }

    private func activate(_ record: CloudReleases, replacing previous: CloudReleases?, progress: (RecoveryStep) -> Void) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let binding = try encoder.encode(ReleaseBinding(activation: record.activation, installation: cloud.installationID()))
        try write(record, replacing: previous?.revision)
        do {
            guard try synchronized(record.activation.id).revision == record.revision else {
                throw HostSettingsError("The iCloud keychain changed during activation.")
            }
            try store.write(binding)
        } catch let failure {
            // Do not leave the previous coordinator displaced if local activation fails.
            do {
                if let previous { try write(previous, replacing: record.revision) }
                else { try cloud.remove(record.activation.id, revision: record.revision) }
                progress(.rolledBackCloud(true))
            } catch {
                progress(.rolledBackCloud(false))
                throw HostSettingsError("Could not activate this Mac. \(failure.localizedDescription) Could not undo the iCloud change. \(error.localizedDescription)")
            }
            throw failure
        }
    }

    private func restoreIdentities(_ record: CloudReleases) throws {
        let usable = record.restorable
        guard !usable.isEmpty else { return }
        let existing: [DeveloperIdentity]
        do { existing = try identities() }
        catch { throw HostSettingsError("Restored release settings, but could not check installed identities. \(error.localizedDescription)") }
        var failed: [String] = []
        for (id, identity) in usable where !existing.contains(where: { $0.id == id }) {
            do { try installIdentity(identity, id) }
            catch { failed.append("\(id.suffix(12)): \(error.localizedDescription)") }
        }
        if !failed.isEmpty {
            throw HostSettingsError("Restored the release keychain. Could not install \(failed.count) identities. \(failed.joined(separator: "\n"))")
        }
    }
}
