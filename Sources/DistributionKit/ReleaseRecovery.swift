import Foundation
import SecretsManagerKit
import XcodeRunnerHostProtocol

/// Safe to send to an approved dashboard. The activation and key material never travel in a report.
package struct ReleaseSync: Codable, Sendable, Equatable, Identifiable {
    package let id: UUID
    package let revision: UUID
    package let manager: String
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
}

struct ReleaseBinding: Codable {
    let activation: ReleaseActivation
    let installation: UUID
}

struct CloudReleases: Codable, Sendable {
    var activation: ReleaseActivation
    var revision = UUID()
    var manager: String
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
        return ReleaseSync(id: activation.id, revision: revision, manager: manager, updated: updated,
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
        transfer: (@Sendable (String) throws -> ReleaseIdentity)? = nil,
        checkSigning: @Sendable (ReleaseIdentity, String) async throws -> Void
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
                    if let identity = DeveloperIdentity.preferred(for: team, in: available) {
                        preferred[team] = identity
                        required.insert(identity.id)
                    } else {
                        problems[team] = "No valid Developer ID identity for team \(team) on the manager."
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
                    throw HostSettingsError("Install this identity on the manager, then choose Update Signing Identities in iCloud Keychain.")
                }
                certificates[id] = try transfer(id)
            } catch {
                let message = "Identity \(id.suffix(12)) is missing from iCloud Keychain. \(error.localizedDescription)"
                if registered.contains(id) { problems[id] = message }
                for (team, identity) in preferred where identity.id == id { problems[team] = message }
            }
        }
        // Keep the last working archive until its replacement signs successfully.
        for (team, identity) in preferred {
            guard let material = certificates[identity.id], let selector = identity.selector else { continue }
            do {
                try await checkSigning(material, selector)
                automatic[team] = identity.id
                problems[identity.id] = nil
            } catch {
                // A failed renewal does not invalidate a different, working certificate.
                if automatic[team] == identity.id { problems[identity.id] = error.localizedDescription }
                problems[team] = error.localizedDescription
            }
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
        guard let binding = local.binding else { return .success((local.entries, nil)) }
        guard try binding.installation == cloud.installationID() else {
            return .failure(HostSettingsError("To use the migrated release keys, open iCloud Keychain and choose Restore on This Mac."))
        }
        let record = try synchronized(binding.activation.id)
        guard record.activation == binding.activation else {
            return .failure(HostSettingsError("This release keychain was restored on another manager. Review iCloud Keychain on the manager."))
        }
        return .success((record.entries, record))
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

    /// Called only by the local manager's recovery sheet. Listing never installs or activates an identity.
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

    package func configureCloud(_ action: ReleaseCloudAction, manager: String,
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
                throw HostSettingsError("This manager already uses iCloud Keychain.")
            }
            previous = nil
            record = CloudReleases(activation: .init(id: UUID(), owner: UUID()), manager: manager, entries: local.entries)
            for i in record.entries.indices {
                if let item = record.entries[i].localIdentity, let team = record.entries[i].key.signing?.teamID {
                    record.certificates[item.fingerprint] = item.archive
                    record.automatic[team] = item.fingerprint
                }
                record.entries[i].localIdentity = nil
            }
            await record.updateIdentities(installed: identities, transfer: transfer, checkSigning: checkSigning)
        case .refresh:
            guard var active = try registry().cloud else { throw HostSettingsError("Enable iCloud Keychain first.") }
            await active.updateIdentities(installed: identities, transfer: transfer, checkSigning: checkSigning)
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
                throw HostSettingsError("This manager already has a different release keychain. Restoring would replace it.")
            }
            let selected = try synchronized(selection.id)
            guard selected.revision == selection.revision else {
                throw HostSettingsError("Review the latest iCloud Keychain changes before restoring.")
            }
            previous = selected
            record = selected
            record.activation = .init(id: selection.id, owner: UUID())
            record.revision = UUID()
            record.manager = manager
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
                throw HostSettingsError("\(failure.localizedDescription) Could not restore dashboard approvals. \(error.localizedDescription)")
            }
            throw failure
        }
        generation = UUID()
        if previous != nil {
            try restoreIdentities(record)
            let restored = generation
            let previousProblems = record.problems
            let previousIdentities = record.automatic
            // A restore may select a newer registered certificate. Only use received
            // archives here. Export from the login keychain requires explicit setup.
            await record.updateIdentities(installed: identities, checkSigning: checkSigning)
            guard restored == generation else {
                throw HostSettingsError("Release keys changed during the signing test. Refresh the manager’s signing identities.")
            }
            if record.problems != previousProblems || record.automatic != previousIdentities {
                do {
                    _ = try saveChanges(&record)
                    generation = UUID()
                } catch {
                    throw HostSettingsError("Restored the release keychain, but could not save the signing test results. \(error.localizedDescription)")
                }
            }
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
            try store.write(binding)
        } catch let failure {
            // Do not leave the previous manager displaced if local activation fails.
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
