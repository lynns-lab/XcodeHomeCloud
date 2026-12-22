import ArtifactStoreKit
import Foundation
import Observation
import XcodeRunnerHostProtocol

/// Shared metadata only. Key material is kept separately on the manager.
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
            throw HostSettingsError("Set up signing in Environments for this repository.")
        }
        return env
    }
}

/// The manager owns transitions even after the submitting dashboard disconnects.
@MainActor @Observable
package final class DistributionManager {
    private let root: URL
    private let artifacts: ArtifactStore
    private var file: URL { root.appending(path: "Distribution.json") }
    package private(set) var ledger = DistributionLedger()
    private(set) var readFailure: String?
    private(set) var warning: String?
    package var issue: String? { readFailure ?? warning }
    @ObservationIgnored private var active: (id: UUID, dashboard: UUID, task: Task<Void, Never>)?
    @ObservationIgnored private var cancelling = false
    @ObservationIgnored private var checking: Set<UUID> = []
    @ObservationIgnored private var offers: [UUID: (ArchivePlan, Date)] = [:]
    @ObservationIgnored private var starting: [UUID: (plan: UUID, dashboard: UUID)] = [:]
    private let service: any DistributionService
    private let audit: @MainActor (DistributionEvent) -> Void

    /// A start still needs its dashboard while the manager checks the commit and build number.
    package func preparingArchiveCount(for dashboard: UUID? = nil) -> Int {
        guard !starting.isEmpty else { return 0 }
        // A retry can overlap the original request, even after one of them has saved the run.
        let requests = starting.values.filter { dashboard == nil || $0.dashboard == dashboard }
        return Set(requests.map(\.plan)).subtracting(ledger.runs.lazy.map(\.id)).count
    }

    /// An upload requested later can depend on a different dashboard than the one that made the archive.
    package var pendingUploadDashboard: UUID? {
        guard let active, let run = ledger.runs.first(where: { $0.id == active.id }), run.needsUploadAuthorization else { return nil }
        return active.dashboard
    }

    package init(root: URL, service: any DistributionService, audit: @escaping @MainActor (DistributionEvent) -> Void = { _ in }) {
        self.audit = audit
        self.root = root
        self.artifacts = ArtifactStore(directory: root)
        self.service = service
        do {
            var state = try JSONDecoder().decode(DistributionLedger.self, from: Data(contentsOf: file))
            var recovered = false
            for index in state.runs.indices {
                let original = state.runs[index].stage
                state.runs[index].recover()
                if original != state.runs[index].stage {
                    let run = state.runs[index]
                    audit(.init("recovery", run.auditOutcome, dashboard: nil, run: run, reason: "managerRestart"))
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

    package func apply(_ proposed: SigningEnvironment, update: SigningUpdate, settings: any DistributionHost, dashboard: UUID? = nil) async throws {
        var outcome = "failed"
        defer {
            var details: [String: String] = [:]
            if outcome == "succeeded" {
                details["environmentRevision"] = ledger.environments.first { $0.id == proposed.id }?.revision.uuidString
            }
            audit(.init("saveEnvironment", outcome, dashboard: dashboard, repository: proposed.id, details: details))
        }
        guard settings.canDistribute(proposed) else { throw HostSettingsError("Save a verified private repository first.") }
        let old = ledger.environments.first { $0.id == proposed.id }
        guard old == nil || old?.revision == proposed.revision else { throw HostSettingsError("Reload the updated environment.") }
        let (entry, profiles) = try await update.prepare(proposed, previous: old)
        _ = try await settings.releaseCommit(entry)
        if let dashboard { try requireDashboard(dashboard, settings: settings) }
        guard active == nil, settings.canDistribute(entry),
              ledger.environments.first(where: { $0.id == proposed.id }) == old else {
            throw HostSettingsError("The release is busy or settings changed. Refresh and try again.")
        }
        let store = StoreCredentials.store(for: entry.id, root: root.deletingLastPathComponent())
        let backup = try store.read()
        do {
            try update.install(profiles)
            if let pem = update.apiKey, let issuer = UUID(uuidString: entry.issuerID) {
                try store.write(JSONEncoder().encode(StoreCredentials(app: entry.appID, key: entry.keyID, issuer: issuer, pem: pem)))
            }
            try configure(entry)
            outcome = "succeeded"
        } catch {
            let message = "\(error.localizedDescription) Check for imported identities and profiles on the manager."
            if update.apiKey != nil {
                do {
                    if let backup { try store.write(backup) } else { try store.remove() }
                } catch { throw HostSettingsError("\(message) Could not restore the API key: \(error.localizedDescription)") }
            }
            throw HostSettingsError(message)
        }
    }

    package func remove(_ entry: SigningEnvironment, dashboard: UUID? = nil) throws {
        var outcome = "failed"
        defer { audit(.init("removeEnvironment", outcome, dashboard: dashboard, repository: entry.id)) }
        guard try ledger.environment(entry.id).revision == entry.revision else { throw HostSettingsError("Refresh the environment.") }
        let store = StoreCredentials.store(for: entry.id, root: root.deletingLastPathComponent())
        let backup = try store.read()
        try store.remove()
        do { try configure(entry, remove: true); outcome = "succeeded" }
        catch {
            let original = error
            if let backup {
                do { try store.write(backup) }
                catch { throw HostSettingsError("\(original.localizedDescription) Could not restore the API key: \(error.localizedDescription)") }
            }
            throw original
        }
    }

    private func configure(_ environment: SigningEnvironment, remove: Bool = false) throws {
        guard active == nil else { throw HostSettingsError("Wait for the active distribution to finish.") }
        var next = ledger
        next.environments.removeAll { $0.id == environment.id }
        if !remove {
            try environment.validate()
            var entry = environment
            entry.revision = UUID()
            next.environments.append(entry)
        }
        try save(next)
    }

    private func store(_ run: DistributionRun, dashboard: UUID? = nil, runner: UUID? = nil,
                       checkingStatus: Bool = false) throws {
        let previous = ledger.runs.first { $0.id == run.id }
        let actor = dashboard ?? (!checkingStatus && active?.id == run.id ? active?.dashboard : nil)
        var next = ledger
        if let i = next.runs.firstIndex(where: { $0.id == run.id }) { next.runs[i] = run }
        else { next.runs.insert(run, at: 0) }
        do { try save(next) }
        catch {
            audit(.init("saveProgress", "failed", dashboard: actor, run: run, reason: "ledgerWriteFailed"))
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
        audit(.init(action, run.auditOutcome, dashboard: actor, run: run, runner: runner, reason: reason))
    }

    private func requireDashboard(_ id: UUID, settings: any DistributionHost) throws {
        guard settings.authorizesDashboard(id) else {
            throw HostSettingsError("The manager or dashboard pairing changed.")
        }
    }

    private func authorize(_ env: SigningEnvironment, operatorID: UUID, settings: any DistributionHost) throws {
        try requireDashboard(operatorID, settings: settings)
        guard try ledger.environment(env.id).revision == env.revision,
              settings.canDistribute(env) else {
            throw HostSettingsError("The private repository, dashboard authorization or signing environment changed.")
        }
    }

    package func answer(_ request: DistributionRequest, from id: UUID, settings: any DistributionHost) async throws -> DistributionReport {
        if let readFailure { throw HostSettingsError(readFailure) }
        try requireDashboard(id, settings: settings)
        var offer: ArchivePlan?
        switch request {
        case .list: break
        case .save(let env, let update):
            try await apply(env, update: update, settings: settings, dashboard: id)
        case .remove(let repository, let revision):
            let env = try ledger.environment(repository)
            guard env.revision == revision else { throw HostSettingsError("Refresh the environment before removing it.") }
            try remove(env, dashboard: id)
        case .prepare(let repository):
            defer { audit(.init("plan", offer == nil ? "failed" : "succeeded", dashboard: id, plan: offer, repository: repository)) }
            let env = try ledger.environment(repository)
            try authorize(env, operatorID: id, settings: settings)
            let commit = try await settings.releaseCommit(env)
            let latest = try await service.latest(env)
            try authorize(env, operatorID: id, settings: settings)
            let plan = ArchivePlan(environment: env, commit: commit, number: try ledger.nextNumber(for: env, latest: latest), delivery: .archive)
            offers[id] = (plan, Date())
            offer = plan
        case .start(let plan):
            var accepted = false
            defer {
                if !accepted {
                    let known = offers[id]?.0
                    audit(.init("archive", "refused", dashboard: id, plan: known?.id == plan.id ? known : nil,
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
            try await begin(settings: settings, dashboard: id) {
                guard try await settings.releaseCommit(plan.environment) == plan.commit else {
                    throw HostSettingsError("The branch moved. Refresh the commit and review it again.")
                }
                let latest = try await service.latest(plan.environment)
                try authorize(plan.environment, operatorID: id, settings: settings)
                guard try ledger.nextNumber(for: plan.environment, latest: latest) == plan.number else {
                    throw HostSettingsError("The build number changed. Refresh the archive plan.")
                }
                return DistributionRun(plan: plan, operatorID: id, waitingReasons: [])
            }
            accepted = true
            offers[id] = nil
        case .cancel(let runID):
            try await cancel(runID, settings: settings, dashboard: id)
            try requireDashboard(id, settings: settings)
        case .output(let runID):
            return DistributionReport(environments: [], runs: [], output: try output(for: runID, settings: settings))
        case .upload(let runID, let mode):
            var accepted = false
            defer {
                if !accepted {
                    audit(.init("upload", "refused", dashboard: id, run: ledger.runs.first { $0.id == runID },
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
            try await begin(settings: settings, dashboard: id) { run }
            accepted = true
        case .check(let runID):
            guard let run = ledger.runs.first(where: { $0.id == runID }), run.stage.checksApple else {
                throw HostSettingsError("This build does not need a status check.")
            }
            let current = try ledger.environment(run.plan.environment.id)
            try authorize(current, operatorID: id, settings: settings)
            _ = try run.resumed(with: current, forUpload: false)
            await check(run, dashboard: id)
        }
        let visible = ledger.environments.filter { settings.hasPrivateRepository($0.id) }
        return DistributionReport(environments: visible, runs: ledger.history(for: Set(visible.map(\.id))),
                                  plan: offer, warning: warning)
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

    package func cancel(_ id: UUID, settings: any DistributionHost, dashboard: UUID? = nil) async throws {
        var accepted = false
        defer {
            audit(.init("cancel", accepted ? "succeeded" : "refused", dashboard: dashboard,
                        run: ledger.runs.first { $0.id == id }))
        }
        guard let active, active.id == id, let run = history(settings: settings).first(where: { $0.id == id }), run.canCancel else {
            throw HostSettingsError("This archive can no longer be cancelled. Refresh Runs.")
        }
        accepted = true
        cancelling = true
        active.task.cancel()
        await active.task.value
    }

    private func begin(settings: any DistributionHost, dashboard: UUID,
                       prepare: @MainActor () async throws -> DistributionRun) async throws {
        let endActivity = settings.beginActivity()
        let run: DistributionRun
        do {
            run = try await prepare()
            guard active == nil, settings.isRunning else {
                throw HostSettingsError("The release runner is busy or unavailable. Try again when it is ready.")
            }
            try store(run, dashboard: dashboard)
        } catch {
            endActivity()
            throw error
        }
        active = (run.id, dashboard, Task { [self] in
            defer {
                active = nil
                cancelling = false
                endActivity()
            }
            do {
                try await execute(run) { env in
                    try authorize(env, operatorID: dashboard, settings: settings)
                    _ = try await settings.releaseCommit(env)
                    try authorize(env, operatorID: dashboard, settings: settings)
                }
            } catch {
                // Keep the same retry boundary in memory as on launch if the last write failed.
                if let index = ledger.runs.firstIndex(where: { $0.id == run.id }) {
                    let stage = ledger.runs[index].stage
                    ledger.runs[index].recover()
                    let recovered = ledger.runs[index]
                    if recovered.stage != stage {
                        audit(.init("recovery", recovered.auditOutcome, dashboard: nil, run: recovered, reason: "ledgerWriteFailed"))
                    }
                }
                warning = "Could not save distribution progress. Check the archive and Apple’s upload status. \(error.localizedDescription)"
            }
        })
    }

    func execute(_ initial: DistributionRun, authorize: (SigningEnvironment) async throws -> Void) async throws {
        var run = initial
        let path = artifacts.archive(for: run.id)
        let env = run.plan.environment
        if run.stage == .building {
            do {
                try Task.checkCancellation()
                try await authorize(env)
                try Task.checkCancellation()
                let digest = try await service.build(run.plan, to: path) { progress in
                    try Task.checkCancellation()
                    switch progress {
                    case .waiting(let reasons):
                        guard reasons != run.waitingReasons else { return }
                        run.waitingReasons = reasons
                    case .building(let runner, let id):
                        run.waitingReasons = nil
                        run.runner = runner
                        return try self.store(run, runner: id)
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
                do { try artifacts.removeArchive(for: run.id) }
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
            guard let digest = run.digest, try await ArtifactStore.digest(path) == digest else {
                throw HostSettingsError("The archived file changed. Create a new archive.")
            }
            try Task.checkCancellation()
            try await service.upload(run.plan, file: path, digest: digest) {
                try Task.checkCancellation()
                try await authorize(env)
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
        await check(run, dashboard: active?.dashboard)
    }

    func check(_ run: DistributionRun, dashboard: UUID? = nil) async {
        guard checking.insert(run.id).inserted else { return }
        defer { checking.remove(run.id) }
        var next = run
        var outcome = "pending"
        var reason: String? = "notVisibleYet"
        var checked: ArchivePlan?
        do {
            let current = try ledger.environment(run.plan.environment.id)
            let plan = try run.resumed(with: current, forUpload: false)
            checked = plan
            if let result = try await service.status(plan) {
                guard run.appleID == nil || run.appleID == result.id else {
                    throw HostSettingsError("Apple returned a different build. Verify it in App Store Connect.")
                }
                next.appleID = result.id
                next.stage = result.stage
                next.message = result.message
                outcome = next.auditOutcome
                reason = nil
            }
        } catch {
            outcome = "failed"
            reason = "statusUnavailable"
            next.message = "Could not check App Store Connect. \(error.localizedDescription)"
        }
        if let latest = ledger.runs.first(where: { $0.id == run.id }), latest.stage != run.stage { return }
        if dashboard != nil || next.stage != run.stage || next.appleID != run.appleID || next.message != run.message {
            audit(.init("appleStatus", outcome, dashboard: dashboard, run: next, plan: checked, reason: reason))
        }
        do { try store(next, dashboard: dashboard, checkingStatus: true) } catch { warning = error.localizedDescription }
    }

    package func shutdown() async {
        active?.task.cancel()
        await active?.task.value
    }

    package func maintain() async {
        for run in ledger.runs where !Task.isCancelled {
            if run.stage.checksApple && run.expires > Date() && ledger.environments.contains(where: { $0.id == run.plan.environment.id }) { await check(run) }
            guard run.expires <= Date(), !run.removed, active == nil, !checking.contains(run.id),
                  var item = ledger.runs.first(where: { $0.id == run.id }) else { continue }
            item.output = nil
            do {
                try artifacts.removeArchive(for: item.id)
                item.removed = true
                item.cleanupWarning = nil
            } catch { item.cleanupWarning = error.localizedDescription }
            do { try store(item) } catch { warning = error.localizedDescription }
        }
    }
}
