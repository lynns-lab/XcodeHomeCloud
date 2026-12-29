import ArtifactStoreKit
import CryptoKit
import Foundation
import SecretsManagerKit
import Observation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// Shared metadata only. Key material is kept separately on the coordinator.
package struct SigningEnvironment: Codable, Equatable, Sendable, Identifiable {
    package let id: Int
    package var revision = UUID()
    package var repository: String
    package var branch = "main"
    package var project = ""
    package var scheme = ""
    package var version = ""
    package var bundleID = ""
    package var teamID = ""
    package var appID = ""
    package var apiKey: UUID?
    package var distributionIdentity: UUID?
    package var allowedMacs: [UUID: Data]?
    package var fingerprint = ""
    package var keyID = ""
    package var issuerID = ""
    package var profiles: [String: String] = [:]
    package var retentionDays = 14
    package var buildNumber: Int?

    func validate() throws {
        guard repository.split(separator: "/", omittingEmptySubsequences: false).count == 2,
              repository.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "-_/.".contains($0)) }),
              !repository.split(separator: "/").contains(where: { $0 == "." || $0 == ".." }),
              !branch.isEmpty, !branch.hasPrefix("-"),
              branch.split(separator: "/", omittingEmptySubsequences: false).allSatisfy({ !$0.isEmpty && $0 != ".." && $0 != "." }),
              !branch.contains(where: { $0.isWhitespace || $0.isNewline || "~^:?*[\\@".contains($0) }) else {
            throw HostSettingsError("Enter a GitHub repository and a branch name.")
        }
        guard !project.hasPrefix("/"), !project.split(separator: "/").contains(".."),
              project.hasSuffix(".xcworkspace") || project.hasSuffix(".xcodeproj"),
              !scheme.isEmpty, !scheme.hasPrefix("-") else {
            throw HostSettingsError("Choose a project or workspace relative to the repository and a shared scheme.")
        }
        guard !teamID.isEmpty, !appID.isEmpty, appID.utf8.allSatisfy({ (48...57).contains($0) }),
              !bundleID.isEmpty, !version.isEmpty, profiles[bundleID] != nil,
              profiles.allSatisfy({ !$0.key.isEmpty && !$0.value.isEmpty }),
              (buildNumber ?? 1) > 0, (1...365).contains(retentionDays) else {
            throw HostSettingsError("Check the team, numeric app ID, version, build number and provisioning profiles.")
        }
        guard fingerprint.count == 40, fingerprint.allSatisfy(\.isHexDigit), !keyID.isEmpty, keyID.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }), UUID(uuidString: issuerID) != nil else {
            throw HostSettingsError("Choose an Apple Distribution identity and an App Store Connect team key.")
        }
    }
}

extension SigningEnvironment {
    package init(id: Int, repository: String) {
        self.id = id
        self.repository = repository
    }
}

package enum Delivery: String, Codable, Sendable {
    case archive, standard, internalOnly
    package var label: String {
        switch self {
        case .archive: "Archive Only"
        case .standard: "TestFlight"
        case .internalOnly: "TestFlight · Internal only"
        }
    }
}

package struct ArchivePlan: Codable, Equatable, Identifiable, Sendable {
    package var id = UUID()
    package var environment: SigningEnvironment
    package let commit: String
    package let number: Int
    package var delivery: Delivery
    package var version: String { "\(environment.version) (\(number))" }
}

package struct DistributionRun: Codable, Identifiable, Sendable {
    package enum Stage: String, Codable, Sendable {
        case building = "Archiving"
        case interrupted = "Archive interrupted"
        case buildFailed = "Archive failed"
        case archived = "Archived"
        case preparing = "Preparing upload"
        case failed = "Upload failed before transfer"
        case sending = "Uploading"
        case unknown = "Upload unconfirmed"
        case processing = "Processing"
        case compliance = "Export compliance required"
        case rejected = "Rejected"
        case ready = "Ready for internal testing"
        case testing = "Testing"
        case expired = "Expired"

        package var checksApple: Bool { [.processing, .unknown, .compliance].contains(self) }
        package var inProgress: Bool { [.building, .preparing, .sending, .processing].contains(self) }
        package var succeeded: Bool { [.ready, .testing, .archived].contains(self) }
    }

    package var plan: ArchivePlan
    package let operatorID: UUID
    package var created = Date()
    package var stage: Stage = .building
    package var waitingReasons: [String]?
    package var cancelled: Bool?
    package var runner: String?
    package var digest: String?
    package var attempts = 0
    package var checkedAt: Date?
    package var appleID: String?
    package var message: String?
    package var output: ArchiveOutput?
    package var cleanupWarning: String?
    package var removed = false
    package var id: UUID { plan.id }
    package var isWaiting: Bool { stage == .building && waitingReasons != nil }
    package var status: String {
        if cancelled == true { return stage == .interrupted ? "Archive cancelled" : "Upload cancelled" }
        return isWaiting ? "Waiting for a runner" : stage.rawValue
    }
    package var canCancel: Bool { stage == .building || stage == .preparing }
    package var expires: Date { created.addingTimeInterval(Double(plan.environment.retentionDays) * 86_400) }
    package var canUpload: Bool { !removed && (stage == .archived || stage == .failed) && digest != nil }
    package var needsUploadAuthorization: Bool {
        plan.delivery != .archive && (stage == .building || stage == .preparing)
    }
    package var title: String { "\(plan.delivery == .archive ? "Archive" : "TestFlight") · \(plan.version)" }
    package var appURL: URL? {
        let base = URL(string: "https://appstoreconnect.apple.com/apps/\(plan.environment.appID)/testflight")
        return appleID.map { base?.appending(path: "ios/\($0)") } ?? base
    }

    func resumed(with current: SigningEnvironment, forUpload: Bool) throws -> ArchivePlan {
        let saved = plan.environment
        guard current.id == saved.id, current.appID == saved.appID, current.teamID == saved.teamID,
              current.bundleID == saved.bundleID, !forUpload || (current.branch == saved.branch && current.repository == saved.repository) else {
            throw HostSettingsError("The app, team or approved release source changed. Review this build in App Store Connect.")
        }
        var result = plan
        result.environment.revision = current.revision
        if !forUpload {
            result.environment.repository = current.repository
            result.environment.branch = current.branch
        }
        result.environment.apiKey = current.apiKey
        result.environment.distributionIdentity = current.distributionIdentity
        result.environment.allowedMacs = current.allowedMacs
        result.environment.keyID = current.keyID
        result.environment.issuerID = current.issuerID
        result.environment.fingerprint = current.fingerprint
        result.environment.profiles = current.profiles
        return result
    }

    mutating func recover() {
        switch stage {
        case .building:
            waitingReasons = nil
            stage = .interrupted
        case .preparing:
            attempts += 1
            stage = .failed
        case .sending: stage = .unknown
        default: break
        }
    }
}

package enum DistributionRequest: Codable, Sendable {
    case list
    case save(SigningEnvironment, SigningUpdate)
    case remove(Int, UUID)
    case prepare(Int)
    case start(ArchivePlan)
    case cancel(UUID)
    case output(UUID)
    case upload(UUID, Delivery)
    case check(UUID)

    var requiresAdmission: Bool {
        switch self {
        case .list, .output, .cancel: false
        case .save, .remove, .prepare, .start, .upload, .check: true
        }
    }
}

package struct KeyJobStatus: Codable, Sendable, Identifiable {
    package let id: UUID
    package let repository: Int
    package let operation: String
    package var canCancel = false
    package var run: URL?
    package var state: String

    package init(id: UUID, grant: KeyGrant) {
        self.id = id
        repository = grant.repository.id
        operation = grant.operation.rawValue
        state = "Starting GitHub Actions"
    }
}

package struct DistributionReport: Codable, Sendable {
    package var environments: [SigningEnvironment]
    package var runs: [DistributionRun]
    package var plan: ArchivePlan?
    package var warning: String?
    package var output: String?
}

package struct DistributionLedger: Codable {
    package var environments: [SigningEnvironment] = []
    var migratedCredentials: [Int: Data]?
    package var runs: [DistributionRun] = []

    func nextNumber(for environment: SigningEnvironment, latest: Int) throws -> Int {
        let previous = runs.lazy.map(\.plan).filter { $0.environment.appID == environment.appID }.map(\.number).max() ?? 0
        let last = max(previous, latest)
        guard last < Int.max else { throw HostSettingsError("The last build number is too large.") }
        if let fixed = environment.buildNumber {
            guard fixed > last else { throw HostSettingsError("That build number has already been reserved. Choose a new number in Signing.") }
            return fixed
        }
        return last + 1
    }

    func history(for repositories: Set<Int>, now: Date = Date()) -> [DistributionRun] {
        var results: [DistributionRun] = []
        for var run in runs where repositories.contains(run.plan.environment.id) {
            let retained = !run.removed && (run.digest != nil || run.output != nil) && run.expires > now
            if results.count < 200 || retained || run.stage.inProgress || run.stage.checksApple {
                if !retained { run.output = nil }
                run.output?.text = nil
                results.append(run)
            }
        }
        return results
    }

    func environment(_ id: Int) throws -> SigningEnvironment {
        guard let env = environments.first(where: { $0.id == id }) else {
            throw HostSettingsError("Open Repositories and set up signing under Distribution.")
        }
        return env
    }
}

/// The coordinator owns transitions even after the submitting client disconnects.
@MainActor @Observable
package final class DistributionManager {
    private let root: URL
    private let archiveStorage: (@MainActor () throws -> HostInstallation.Storage)?

    private func artifacts() async throws -> ArtifactStore {
        guard let storage = try archiveStorage?() else { return ArtifactStore(directory: root) }
        return ArtifactStore(directory: try await storage.archiveDirectory())
    }

    private var file: URL { root.appending(path: "Distribution.json") }
    package private(set) var ledger = DistributionLedger()
    private(set) var readFailure: String?
    private(set) var warning: String?
    package var issue: String? { readFailure ?? setupWarning ?? warning }
    @ObservationIgnored private var active: (id: UUID, client: UUID, archive: ArchiveProgress?, task: Task<Void, Never>)?
    package var archiveProgress: ArchiveProgress? { active?.archive }
    @ObservationIgnored private var cancelling = false
    @ObservationIgnored private var checking: Set<UUID> = []
    @ObservationIgnored private var postUpload: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored private var statusChecks: [Int: Task<Void, Never>] = [:]
    @ObservationIgnored private var offers: [UUID: (ArchivePlan, Date)] = [:]
    @ObservationIgnored package private(set) var activeRequestCount = 0
    @ObservationIgnored private var starting: [UUID: (plan: UUID, client: UUID)] = [:]
    private let service: any DistributionService
    private let keys: ReleaseKeychain?
    private let legacyStore: (Int) -> any SecretStore
    private var migrationIssues: [Int: String] = [:]
    package var setupWarning: String? {
        migrationIssues.isEmpty ? nil : migrationIssues.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n")
    }
    package func issue(visibleTo settings: any DistributionHost) -> String? {
        let visible = migrationIssues.filter { settings.hasPrivateRepository($0.key) }
        return readFailure ?? (visible.isEmpty ? warning : visible.sorted { $0.key < $1.key }.map(\.value).joined(separator: "\n"))
    }

    private let audit: @MainActor (DistributionEvent) -> Void

    /// A start still needs its client while the coordinator checks the commit and build number.
    package func preparingArchiveCount(for client: UUID? = nil) -> Int {
        guard !starting.isEmpty else { return 0 }
        // A retry can overlap the original request, even after one of them has saved the run.
        let requests = starting.values.filter { client == nil || $0.client == client }
        return Set(requests.map(\.plan)).subtracting(ledger.runs.lazy.map(\.id)).count
    }

    /// An upload requested later can depend on a different client than the one that made the archive.
    package var pendingUploadClient: UUID? {
        guard let active, let run = ledger.runs.first(where: { $0.id == active.id }), run.needsUploadAuthorization else { return nil }
        return active.client
    }

    package init(root: URL, service: any DistributionService, keys: ReleaseKeychain? = nil,
                 archiveStorage: (@MainActor () throws -> HostInstallation.Storage)? = nil,
                 legacyStore: ((Int) -> any SecretStore)? = nil, audit: @escaping @MainActor (DistributionEvent) -> Void = { _ in }) {
        self.keys = keys
        self.legacyStore = legacyStore ?? { StoreCredentials.store(for: $0, root: root.deletingLastPathComponent()) }
        self.audit = audit
        self.root = root
        self.archiveStorage = archiveStorage
        self.service = service
        do {
            var state = try JSONDecoder().decode(DistributionLedger.self, from: Data(contentsOf: file))
            var recovered = false
            for index in state.runs.indices {
                let original = state.runs[index].stage
                state.runs[index].recover()
                if original != state.runs[index].stage {
                    let run = state.runs[index]
                    audit(.init("recovery", run.auditOutcome, client: nil, run: run, reason: "coordinatorRestart"))
                    recovered = true
                }
            }
            ledger = state
            if recovered {
                do { try save(state) }
                catch { warning = "Could not save recovered distribution stages. \(error.localizedDescription)" }
            }
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            readFailure = "Could not read distribution history. The original file is unchanged. \(error.localizedDescription)"
        }
    }

    private func save(_ next: DistributionLedger) throws {
        if let readFailure { throw HostSettingsError(readFailure) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(next).write(to: file, options: .atomic)
        ledger = next
        warning = nil
    }

    package func migrateKeys() async {
        guard let keys, readFailure == nil else { return }
        for env in ledger.environments where env.apiKey == nil || env.distributionIdentity == nil {
            do {
                let bytes = try env.apiKey == nil ? legacyStore(env.id).read() : nil
                var updated = try await keys.migrate(env, data: bytes)
                guard let index = ledger.environments.firstIndex(of: env) else { continue }
                updated.revision = UUID()
                var next = ledger
                next.environments[index] = updated
                if let bytes {
                    var migrated = next.migratedCredentials ?? [:]
                    migrated[env.id] = Data(SHA256.hash(data: bytes))
                    next.migratedCredentials = migrated
                }
                try save(next)
                migrationIssues[env.id] = nil
                audit(.init("migrateKeys", "succeeded", client: nil, repository: env.id))
            } catch {
                guard ledger.environments.contains(env) else { continue }
                migrationIssues[env.id] = "\(env.repository) needs setup. \(error.localizedDescription)"
                audit(.init("migrateKeys", "failed", client: nil, repository: env.id))
            }
        }
        // Remove a duplicate only after the new registry and ledger are durable.
        // A replaced legacy credential belongs to a different write and must survive.
        for (id, digest) in ledger.migratedCredentials ?? [:] {
            do {
                try await keys.cleanUpLegacyKey(id, digest: digest, ledger: file, store: legacyStore(id))
                guard ledger.migratedCredentials?[id] == digest else { continue }
                var next = ledger
                next.migratedCredentials?[id] = nil
                try save(next)
                migrationIssues[id] = nil
            } catch {
                migrationIssues[id] = "Migrated repository \(id). Could not finish legacy key cleanup. \(error.localizedDescription)"
                audit(.init("cleanupLegacyKey", "failed", client: nil, repository: id))
            }
        }
    }

    package func apply(_ proposed: SigningEnvironment, update: SigningUpdate, settings: any DistributionHost, client: UUID? = nil) async throws {
        try settings.requireDistributionAdmission()
        activeRequestCount += 1
        defer { activeRequestCount -= 1 }
        let operationID = UUID()
        var outcome = "failed"
        defer {
            var details: [String: String] = [:]
            if outcome == "succeeded" {
                details["environmentRevision"] = ledger.environments.first { $0.id == proposed.id }?.revision.uuidString
            }
            audit(.init("saveEnvironment", outcome, client: client, repository: proposed.id, operationID: operationID, details: details))
        }
        guard settings.canDistribute(proposed) else { throw HostSettingsError("Save a verified private repository first.") }
        let old = ledger.environments.first { $0.id == proposed.id }
        guard old == nil || old?.revision == proposed.revision else { throw HostSettingsError("Reload the updated environment.") }
        if let client { try settings.requireAdmin(client) }
        var (entry, profiles) = try await update.prepare(proposed, previous: old)
        _ = try await settings.releaseCommit(entry)
        if let client { try requireClient(client, settings: settings) }
        guard active == nil, settings.canDistribute(entry),
              ledger.environments.first(where: { $0.id == proposed.id }) == old else {
            throw HostSettingsError("The release is busy or settings changed. Refresh and try again.")
        }
        guard let keys else { throw HostSettingsError("Coordinator Keychain is unavailable.") }
        if let client { try settings.requireAdmin(client) }
        entry.allowedMacs = try settings.approvedMacs(entry.allowedMacs ?? [:])
        try update.install(profiles) { fingerprint in
            audit(.init("certificateInstalled", "succeeded", client: client, repository: proposed.id,
                        operationID: operationID, restricted: true, details: ["fingerprint": fingerprint]))
        }
        entry = try await keys.register(entry, update: update)
        if let client { try settings.requireAdmin(client) }
        guard settings.canDistribute(entry), ledger.environments.first(where: { $0.id == entry.id }) == old else {
            throw HostSettingsError("Keys were registered. Refresh the environment before saving.")
        }
        try configure(entry)
        recordAccessChanges(from: old, to: entry, client: client, operationID: operationID)
        outcome = "succeeded"
    }

    package func remove(_ entry: SigningEnvironment, settings: any DistributionHost, client: UUID? = nil) throws {
        try settings.requireDistributionAdmission()
        let operationID = UUID()
        var outcome = "failed"
        defer { audit(.init("removeEnvironment", outcome, client: client, repository: entry.id, operationID: operationID)) }
        guard try ledger.environment(entry.id).revision == entry.revision else { throw HostSettingsError("Refresh the environment.") }
        try configure(entry, remove: true)
        recordAccessChanges(from: entry, to: nil, client: client, operationID: operationID)
        outcome = "succeeded"
    }

    private func recordAccessChanges(from old: SigningEnvironment?, to new: SigningEnvironment?, client: UUID?, operationID: UUID) {
        let before = old?.allowedMacs ?? [:]
        let after = new?.allowedMacs ?? [:]
        for id in Set(before.keys).union(after.keys) where before[id] != after[id] {
            for allowed in [false, true] where (allowed ? after : before)[id] != nil {
                audit(.init(allowed ? "grantTestFlight" : "revokeTestFlight", "succeeded",
                            client: client, repository: new?.id ?? old?.id, operationID: operationID, restricted: true,
                            details: ["clientID": id.uuidString]))
            }
        }
    }

    private func configure(_ environment: SigningEnvironment, remove: Bool = false) throws {
        guard active == nil else { throw HostSettingsError("Wait for the active distribution to finish.") }
        var next = ledger
        next.environments.removeAll { $0.id == environment.id }
        if remove {
            // Without a saved reference we can no longer prove which copy to remove.
            next.migratedCredentials?[environment.id] = nil
        } else {
            try environment.validate()
            var entry = environment
            entry.revision = UUID()
            next.environments.append(entry)
        }
        try save(next)
        migrationIssues[environment.id] = nil
    }

    private func store(_ run: DistributionRun, client: UUID? = nil, runner: UUID? = nil,
                       checkingStatus: Bool = false) throws {
        let previous = ledger.runs.first { $0.id == run.id }
        let actor = client ?? (!checkingStatus && active?.id == run.id ? active?.client : nil)
        var next = ledger
        if let i = next.runs.firstIndex(where: { $0.id == run.id }) { next.runs[i] = run }
        else { next.runs.insert(run, at: 0) }
        do { try save(next) }
        catch {
            audit(.init("saveProgress", "failed", client: actor, run: run, reason: "ledgerWriteFailed"))
            throw error
        }
        guard !checkingStatus else { return }
        let action: String
        if run.stage == .building, run.runner != nil { action = "runnerSelected" }
        else if previous?.stage == run.stage { return }
        else if run.stage == .building { action = "archive" }
        else if run.stage == .preparing { action = "prepareUpload" }
        else if run.stage == .sending { action = "transfer" }
        else if run.stage == .processing { action = "uploadConfirmed" }
        else { action = "stage" }
        let reason: String? = switch run.stage {
        case .failed: "beforeTransfer"
        case .unknown: "transferUnconfirmed"
        case .buildFailed: "archiveFailed"
        default: nil
        }
        audit(.init(action, run.auditOutcome, client: actor, run: run, runner: runner, reason: reason))
    }

    private func requireClient(_ id: UUID, settings: any DistributionHost) throws {
        guard settings.authorizesClient(id) else {
            throw HostSettingsError("The coordinator or client pairing changed.")
        }
    }

    private func authorize(_ env: SigningEnvironment, operatorID: UUID, settings: any DistributionHost) throws {
        try requireClient(operatorID, settings: settings)
        guard try ledger.environment(env.id).revision == env.revision,
              settings.canDistribute(env), settings.mayRequest(env, from: operatorID) else {
            throw HostSettingsError("The private repository, client authorization or signing environment changed.")
        }
    }

    private func verifySource(_ plan: ArchivePlan, client: UUID, settings: any DistributionHost) async throws {
        guard try await settings.releaseCommit(plan.environment) == plan.commit else {
            throw HostSettingsError("The branch moved. Refresh the commit and review it again.")
        }
        try Task.checkCancellation()
        try authorize(plan.environment, operatorID: client, settings: settings)
    }

    package func answer(_ request: DistributionRequest, from id: UUID, settings: any DistributionHost) async throws -> DistributionReport {
        if let readFailure { throw HostSettingsError(readFailure) }
        try requireClient(id, settings: settings)
        if case .start(let plan) = request, ledger.runs.contains(where: { $0.id == plan.id && $0.operatorID == id }) {
            return report(settings: settings)
        }
        if request.requiresAdmission {
            try settings.requireDistributionAdmission()
            activeRequestCount += 1
        }
        defer { if request.requiresAdmission { activeRequestCount -= 1 } }
        await migrateKeys()
        try requireClient(id, settings: settings)
        var offer: ArchivePlan?
        switch request {
        case .list: break
        case .save(let env, let update):
            try await apply(env, update: update, settings: settings, client: id)
        case .remove(let repository, let revision):
            try settings.requireAdmin(id)
            let env = try ledger.environment(repository)
            guard env.revision == revision else { throw HostSettingsError("Refresh the environment before removing it.") }
            try remove(env, settings: settings, client: id)
        case .prepare(let repository):
            defer { audit(.init("plan", offer == nil ? "failed" : "succeeded", client: id, plan: offer, repository: repository)) }
            let env = try ledger.environment(repository)
            try authorize(env, operatorID: id, settings: settings)
            let commit = try await settings.releaseCommit(env)
            try Task.checkCancellation()
            try authorize(env, operatorID: id, settings: settings)
            let latest = try await service.latest(env, client: id)
            try Task.checkCancellation()
            try authorize(env, operatorID: id, settings: settings)
            let plan = ArchivePlan(environment: env, commit: commit, number: try ledger.nextNumber(for: env, latest: latest), delivery: .archive)
            offers[id] = (plan, Date())
            offer = plan
        case .start(let plan):
            var accepted = false
            defer {
                if !accepted {
                    let known = offers[id]?.0
                    audit(.init("archive", "refused", client: id, plan: known?.id == plan.id ? known : nil,
                                repository: plan.environment.id, reason: "startRejected"))
                }
            }
            if ledger.runs.contains(where: { $0.id == plan.id && $0.operatorID == id }) { accepted = true; break }
            guard let (proposal, date) = offers[id], Date().timeIntervalSince(date) < 900 else {
                throw HostSettingsError("Prepare the archive again to confirm the current commit and build number.")
            }
            var expected = proposal
            expected.delivery = plan.delivery
            guard plan == expected else { throw HostSettingsError("Review the updated archive plan before starting.") }
            try authorize(plan.environment, operatorID: id, settings: settings)
            let requestID = UUID()
            starting[requestID] = (plan.id, id)
            defer { starting[requestID] = nil }
            try await begin(settings: settings, client: id) {
                try await verifySource(plan, client: id, settings: settings)
                let latest = try await service.latest(plan.environment, client: id)
                try await verifySource(plan, client: id, settings: settings)
                guard try ledger.nextNumber(for: plan.environment, latest: latest) == plan.number else {
                    throw HostSettingsError("The build number changed. Refresh the archive plan.")
                }
                return DistributionRun(plan: plan, operatorID: id, waitingReasons: [])
            }
            accepted = true
            offers[id] = nil
        case .cancel(let runID):
            try await cancel(runID, settings: settings, client: id)
            try requireClient(id, settings: settings)
        case .output(let runID):
            return DistributionReport(environments: [], runs: [], output: try output(for: runID, settings: settings))
        case .upload(let runID, let mode):
            var accepted = false
            defer {
                if !accepted {
                    audit(.init("upload", "refused", client: id, run: ledger.runs.first { $0.id == runID },
                                reason: "uploadRejected", details: ["requestedDelivery": mode.rawValue]))
                }
            }
            guard var run = ledger.runs.first(where: { $0.id == runID }), run.canUpload,
                  mode != .archive, run.expires > Date(), run.stage == .archived || mode == run.plan.delivery else {
                throw HostSettingsError("This archive is no longer eligible for upload. Refresh Runs.")
            }
            run.plan = try run.resumed(with: ledger.environment(run.plan.environment.id), forUpload: true)
            run.plan.delivery = mode
            try authorize(run.plan.environment, operatorID: id, settings: settings)
            run.stage = .preparing
            run.cancelled = nil
            run.message = nil
            try await begin(settings: settings, client: id) { run }
            accepted = true
        case .check(let runID):
            guard let run = ledger.runs.first(where: { $0.id == runID }), run.stage.checksApple else {
                throw HostSettingsError("This build does not need a status check.")
            }
            let current = try ledger.environment(run.plan.environment.id)
            try authorize(current, operatorID: id, settings: settings)
            _ = try run.resumed(with: current, forUpload: false)
            await check(run, client: id)
        }
        return report(settings: settings, offer: offer)
    }

    private func report(settings: any DistributionHost, offer: ArchivePlan? = nil) -> DistributionReport {
        let visible = ledger.environments.filter { settings.hasPrivateRepository($0.id) }
        return DistributionReport(environments: visible, runs: ledger.history(for: Set(visible.map(\.id))),
                                  plan: offer, warning: issue(visibleTo: settings))
    }

    package func history(settings: any DistributionHost) -> [DistributionRun] {
        let visible = ledger.environments.filter { settings.hasPrivateRepository($0.id) }
        return ledger.history(for: Set(visible.map(\.id)))
    }

    package func output(for id: UUID, settings: any DistributionHost) throws -> String {
        guard history(settings: settings).contains(where: { $0.id == id && $0.output != nil }),
              let text = ledger.runs.first(where: { $0.id == id })?.output?.text else {
            throw HostSettingsError("The archive output is no longer available.")
        }
        return text
    }

    package func cancel(_ id: UUID, settings: any DistributionHost, client: UUID? = nil) async throws {
        var accepted = false
        defer {
            audit(.init("cancel", accepted ? "succeeded" : "refused", client: client,
                        run: ledger.runs.first { $0.id == id }))
        }
        guard let active, active.id == id, let run = history(settings: settings).first(where: { $0.id == id }), run.canCancel else {
            throw HostSettingsError("This archive can no longer be cancelled. Refresh Runs.")
        }
        if let client {
            let environment = try ledger.environment(run.plan.environment.id)
            guard settings.mayRequest(environment, from: client) else {
                throw HostSettingsError("This Mac cannot cancel a distribution for this repository.")
            }
        }
        accepted = true
        cancelling = true
        active.task.cancel()
        await active.task.value
    }

    private func begin(settings: any DistributionHost, client: UUID,
                       prepare: @MainActor () async throws -> DistributionRun) async throws {
        let endActivity = settings.beginActivity()
        let run: DistributionRun
        do {
            run = try await prepare()
            try Task.checkCancellation()
            guard active == nil, settings.isRunning else {
                throw HostSettingsError("The release runner is busy or unavailable. Try again when it is ready.")
            }
            try store(run, client: client)
        } catch {
            endActivity()
            throw error
        }
        active = (run.id, client, nil, Task { [self] in
            defer {
                active = nil
                cancelling = false
                endActivity()
            }
            do {
                try await execute(run) { env in
                    try authorize(env, operatorID: client, settings: settings)
                    _ = try await settings.releaseCommit(env)
                    try authorize(env, operatorID: client, settings: settings)
                }
            } catch {
                // Keep the same retry boundary in memory as on launch if the last write failed.
                if let index = ledger.runs.firstIndex(where: { $0.id == run.id }) {
                    let stage = ledger.runs[index].stage
                    ledger.runs[index].recover()
                    let recovered = ledger.runs[index]
                    if recovered.stage != stage {
                        audit(.init("recovery", recovered.auditOutcome, client: nil, run: recovered, reason: "ledgerWriteFailed"))
                    }
                }
                warning = "Could not save distribution progress. Check the archive and Apple’s upload status. \(error.localizedDescription)"
            }
        })
    }

    func execute(_ initial: DistributionRun, authorize: (SigningEnvironment) async throws -> Void) async throws {
        var run = initial
        let env = run.plan.environment
        if run.stage == .building {
            do {
                try Task.checkCancellation()
                try await authorize(env)
                try Task.checkCancellation()
                let path = try await artifacts().archive(for: run.id)
                defer { active?.archive = nil }
                let digest = try await service.build(run.plan, to: path) { progress in
                    try Task.checkCancellation()
                    self.active?.archive = progress
                    switch progress {
                    case .waiting(let reasons):
                        guard reasons != run.waitingReasons else { return }
                        run.waitingReasons = reasons
                    case .building(let runner, let id):
                        run.waitingReasons = nil
                        run.runner = runner
                        return try self.store(run, runner: id)
                    case .collecting:
                        return
                    }
                    try self.store(run)
                }
                try Task.checkCancellation()
                run.digest = digest
            } catch {
                run.waitingReasons = nil
                run.cleanupWarning = (error as? ArchiveFailure)?.cleanupWarning
                if Task.isCancelled {
                    run.stage = .interrupted
                    if cancelling {
                        run.cancelled = true
                        run.message = "The archive was cancelled."
                    }
                } else {
                    run.stage = .buildFailed
                    run.message = error.localizedDescription
                    run.output = (error as? ArchiveFailure)?.output
                }
                do { try await artifacts().removeArchive(for: run.id) }
                catch { run.cleanupWarning = [run.cleanupWarning, error.localizedDescription].compactMap { $0 }.joined(separator: " ") }
                try store(run)
                return
            }
            run.stage = run.plan.delivery == .archive ? .archived : .preparing
            try store(run)
        }
        guard run.stage == .preparing else { return }
        run.attempts += 1
        run.message = nil
        do {
            try Task.checkCancellation()
            try await authorize(env)
            let path = try await artifacts().archive(for: run.id)
            guard let digest = run.digest, try await ArtifactStore.digest(path) == digest else {
                throw HostSettingsError("The archived file changed. Create a new archive.")
            }
            try Task.checkCancellation()
            try await service.upload(run.plan, file: path, digest: digest, client: active?.client ?? run.operatorID) { authorizeJob in
                try Task.checkCancellation()
                try await authorize(env)
                try await authorizeJob()
                try Task.checkCancellation()
                var sending = run
                sending.stage = .sending
                try self.store(sending)
                run = sending
            }
            run.stage = .processing
        } catch {
            run.message = error.localizedDescription
            if let warning = (error as? ArchiveFailure)?.cleanupWarning { run.cleanupWarning = warning }
            if run.stage == .preparing {
                run.stage = .failed
                if cancelling {
                    run.cancelled = true
                    run.message = "The upload was cancelled. You can retry it with this archive."
                }
                try store(run)
                return
            }
            run.stage = .unknown
        }
        try store(run)
        let client = active?.client
        postUpload[run.id] = Task { [run] in
            defer { postUpload[run.id] = nil }
            guard !Task.isCancelled, let latest = ledger.runs.first(where: { $0.id == run.id }),
                  latest.stage.checksApple else { return }
            await check(latest, client: client)
        }
    }

    func check(_ run: DistributionRun, client: UUID? = nil) async {
        await check([run], client: client)
    }

    private func check(_ candidates: [DistributionRun], client: UUID?) async {
        var plans: [ArchivePlan] = []
        var available: [DistributionRun] = []
        for run in candidates where !checking.contains(run.id) {
            do {
                let current = try ledger.environment(run.plan.environment.id)
                plans.append(try run.resumed(with: current, forUpload: false))
                available.append(run)
                checking.insert(run.id)
            } catch { recordStatus(run, plan: nil, result: .failure(error), client: client) }
        }
        guard !plans.isEmpty else { return }
        defer { checking.subtract(available.map(\.id)) }
        let results: [UUID: Result<TestFlightStatus?, any Error>]
        do { results = try await service.statuses(plans, client: client) }
        catch {
            for (run, plan) in zip(available, plans) { recordStatus(run, plan: plan, result: .failure(error), client: client) }
            return
        }
        for (run, plan) in zip(available, plans) {
            recordStatus(run, plan: plan, result: results[run.id] ?? .failure(HostSettingsError("Missing Apple response.")), client: client)
        }
    }

    private func recordStatus(_ run: DistributionRun, plan checked: ArchivePlan?, result: Result<TestFlightStatus?, any Error>, client: UUID?) {
        var next = run
        var outcome = "pending"
        var reason: String? = "notVisibleYet"
        do {
            let status = try result.get()
            next.checkedAt = Date()
            if let result = status {
                guard run.appleID == nil || run.appleID == result.id else {
                    throw HostSettingsError("Apple returned a different build. Verify it in App Store Connect.")
                }
                next.appleID = result.id
                next.stage = result.stage
                next.message = result.message
                outcome = next.auditOutcome
                reason = nil
            } else if next.message?.hasPrefix("Could not check App Store Connect.") == true {
                next.message = nil
            }
        } catch {
            outcome = "failed"
            reason = "statusUnavailable"
            next.message = "Could not check App Store Connect. \(error.localizedDescription)"
        }
        if let latest = ledger.runs.first(where: { $0.id == run.id }), latest.stage != run.stage { return }
        if client != nil || next.stage != run.stage || next.appleID != run.appleID || next.message != run.message {
            audit(.init("appleStatus", outcome, client: client, run: next, plan: checked, reason: reason))
        }
        do { try store(next, client: client, checkingStatus: true) } catch { warning = error.localizedDescription }
    }

    package func shutdown() async {
        active?.task.cancel()
        await active?.task.value
        let pending = Array(postUpload.values) + statusChecks.values
        for task in pending { task.cancel() }
        for task in pending { await task.value }
    }

    package func maintain() async {
        await migrateKeys()
        // Each repository can have one scheduled authorization in flight. A queued job
        // cannot delay archive cleanup or the next maintenance pass.
        for env in ledger.environments where statusChecks[env.id] == nil && !Task.isCancelled {
            guard ledger.runs.contains(where: { $0.plan.environment.id == env.id && $0.stage.checksApple && $0.expires > Date() }) else { continue }
            statusChecks[env.id] = Task {
                defer { statusChecks[env.id] = nil }
                guard !Task.isCancelled else { return }
                let waiting = ledger.runs.filter { $0.plan.environment.id == env.id && $0.stage.checksApple && $0.expires > Date() }
                await check(waiting, client: nil)
            }
        }
        for run in ledger.runs where !Task.isCancelled {
            guard run.expires <= Date(), !run.removed, active == nil, checking.insert(run.id).inserted else { continue }
            defer { checking.remove(run.id) }
            let failure: String?
            do {
                try await artifacts().removeArchive(for: run.id)
                failure = nil
            } catch { failure = error.localizedDescription }
            guard var item = ledger.runs.first(where: { $0.id == run.id }) else { continue }
            item.output = nil
            item.removed = failure == nil
            item.cleanupWarning = failure
            do { try store(item) } catch { warning = error.localizedDescription }
        }
    }
}
