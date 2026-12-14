import ArtifactStoreKit
@testable import DistributionKit
import Foundation
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
@testable import XcodeRunnerHostApp

@MainActor @Suite(.timeLimit(.minutes(2)))
struct DistributionTests {
    private final class Service: DistributionService {
        var builds = 0
        var uploads = 0
        var status: TestFlightStatus?
        var disconnect = false
        var refuse = false
        var observeProgress: (() -> Void)?
        func latest(_ environment: SigningEnvironment) async throws -> Int { 2 }
        func build(_ plan: ArchivePlan, to file: URL,
                   progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String {
            builds += 1
            try progress(.waiting(["Studio is offline."]))
            observeProgress?()
            try progress(.building("Private Mac"))
            observeProgress?()
            try Data(plan.commit.utf8).write(to: file, options: .withoutOverwriting)
            return try await ArtifactStore.digest(file)
        }

        func upload(_ plan: ArchivePlan, file: URL, digest: String, willSend: @MainActor () async throws -> Void) async throws {
            if refuse { throw HostSettingsError("No certificate") }
            try await willSend()
            uploads += 1
            if disconnect { throw HostLinkError.timedOut }
        }

        func status(_ plan: ArchivePlan) async throws -> TestFlightStatus? { status }
    }

    private func environment() -> SigningEnvironment {
        SigningEnvironment(id: 17, repository: "owner/Project", project: "Project.xcodeproj", scheme: "Project",
                           version: "1.0", bundleID: "app.test", teamID: "TESTTEAM01", appID: "1234",
                           fingerprint: String(repeating: "E", count: 40), keyID: "TESTKEY", issuerID: UUID().uuidString,
                           profiles: ["app.test": "profile"])
    }

    private func run() -> DistributionRun {
        let plan = ArchivePlan(environment: environment(), commit: String(repeating: "a", count: 40), number: 3, delivery: .archive)
        return DistributionRun(plan: plan, operatorID: UUID())
    }

    @Test func archiveShowsWaitReasonsAndRunnerBeforeCompletion() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let manager = DistributionManager(root: root, service: service)
        var snapshots: [DistributionRun] = []
        service.observeProgress = { snapshots += manager.ledger.runs }
        try await manager.execute(run()) { _ in }
        service.observeProgress = nil
        #expect(snapshots.map(\.status) == ["Waiting for a runner", "Archiving"])
        #expect(snapshots.first?.waitingReasons == ["Studio is offline."])
        #expect(snapshots.last?.waitingReasons == nil)
        #expect(snapshots.last?.runner == "Private Mac")
        #expect(snapshots.last?.digest == nil)
        #expect(manager.ledger.runs.first?.status == "Archived")
    }

    @Test func archiveHistoryRemainsCompatibleWithoutWaitDetails() throws {
        struct PreviousRun: Codable {
            enum Stage: String, Codable { case building = "Archiving", archived = "Archived" }
            let plan: ArchivePlan
            let operatorID: UUID
            let created: Date
            let stage: Stage
            var runner: String?
            var digest: String?
            var attempts = 0
            var removed = false
        }
        struct PreviousLedger: Codable {
            let environments: [SigningEnvironment]
            let runs: [PreviousRun]
        }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var item = run()
        let previous = PreviousRun(plan: item.plan, operatorID: item.operatorID, created: item.created, stage: .building)
        let data = try JSONEncoder().encode(previous)
        #expect(try JSONDecoder().decode(DistributionRun.self, from: data).status == "Archiving")
        let archived = PreviousRun(plan: run().plan, operatorID: item.operatorID, created: item.created,
                                   stage: .archived, runner: "Studio", digest: "digest")
        let ledger = PreviousLedger(environments: [item.plan.environment], runs: [previous, archived])
        try JSONEncoder().encode(ledger).write(to: root.appending(path: "Distribution.json"))
        let restored = DistributionManager(root: root, service: Service())
        #expect(restored.issue == nil)
        #expect(restored.ledger.runs.map(\.status) == ["Archive interrupted", "Archived"])
        #expect(restored.ledger.runs.last?.canUpload == true)
        item.waitingReasons = []
        let report = DistributionReport(environments: ledger.environments, runs: [item])
        let old = try JSONDecoder().decode(PreviousLedger.self, from: JSONEncoder().encode(report))
        #expect(old.runs.first?.stage == .building)
        item.recover()
        #expect(item.waitingReasons == nil)
        #expect(item.status == "Archive interrupted")
    }

    @Test func runnerRequestContainsNoSigningCredentialsOrProfiles() throws {
        var example = run()
        let env = example.plan.environment
        try env.validate()
        let job = ArchiveJob(example.plan)
        let request = try JSONEncoder().encode(HostLinkRequest.buildArchive(job))
        let text = String(decoding: request, as: UTF8.self)
        #expect(!text.contains(env.fingerprint))
        #expect(!text.contains(env.keyID))
        #expect(!text.contains("profile"))
        let root = FileManager.default.temporaryDirectory
        let args = try ArchiveTools.buildArguments(job, source: root, root: root)
        #expect(args.contains("CODE_SIGNING_ALLOWED=NO"))
        #expect(args.contains("CURRENT_PROJECT_VERSION=3"))
        #expect(throws: HostSettingsError.self) { _ = try ArchiveTools.exportOptions(example.plan) }
        example.plan.delivery = .internalOnly
        let data = try ArchiveTools.exportOptions(example.plan)
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
        #expect(plist["testFlightInternalTestingOnly"] as? Bool == true)
        #expect(plist["manageAppVersionAndBuildNumber"] as? Bool == false)
        #expect(plist["signingCertificate"] as? String == env.fingerprint)
        #expect(plist["destination"] as? String == "export")
    }

    @Test func checkoutRequiresCurrentPrivateIdentityAndExactBranch() async throws {
        let transport = GitHubTestTransport([
            .init(path: "/repositories/17", body: #"{"id":17,"full_name":"owner/Project","private":false,"visibility":"public"}"#),
            .init(path: "/repositories/17", body: #"{"id":17,"full_name":"owner/Project","private":true,"visibility":"private"}"#),
            .init(path: "/repositories/17/branches/main", body: #"{"name":"main","commit":{"sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}"#)
        ])
        let client = await transport.client
        let env = environment()
        await #expect(throws: HostSettingsError.self) { _ = try await client.releaseCommit(env, accessToken: "token") }
        let sha = try await client.releaseCommit(env, accessToken: "token")
        #expect(sha == run().plan.commit)
        #expect(await transport.requests.count == 3)
    }

    @Test func retryUsesTheOriginalArchiveAndChecksUnknownDelivery() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let initial = run()
        let settings = DistributionLedger(environments: [initial.plan.environment])
        try JSONEncoder().encode(settings).write(to: root.appending(path: "Distribution.json"))
        let manager = DistributionManager(root: root, service: service)
        try await manager.execute(initial) { _ in }
        var archive = try #require(manager.ledger.runs.first)
        #expect(archive.canUpload && archive.stage == .archived)
        #expect(archive.runner == "Private Mac")
        #expect(service.uploads == 0)
        #expect(try manager.ledger.nextNumber(for: initial.plan.environment, latest: 2) == 4)
        service.refuse = true
        archive.plan.delivery = .standard
        archive.stage = .preparing
        try await manager.execute(archive) { _ in }
        var retry = try #require(manager.ledger.runs.first)
        #expect(retry.canUpload && retry.stage == .failed)
        service.refuse = false
        service.disconnect = true
        retry.stage = .preparing
        try await manager.execute(retry) { _ in }
        let restored = DistributionManager(root: root, service: service)
        let unknown = try #require(restored.ledger.runs.first)
        #expect(!unknown.canUpload && unknown.stage == .unknown)
        service.status = .init(id: "build", processing: "VALID", beta: "MISSING_EXPORT_COMPLIANCE")
        await restored.check(unknown)
        #expect(restored.ledger.runs.first?.stage == .compliance)
        service.status = .init(id: "build", processing: "VALID", beta: "READY_FOR_BETA_TESTING")
        let file = root.appending(path: "Distribution.json")
        let original = root.appending(path: "Saved.json")
        try FileManager.default.moveItem(at: file, to: original)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        await restored.maintain()
        #expect(restored.issue != nil)
        #expect(restored.ledger.runs.first?.stage == .compliance)
        try FileManager.default.removeItem(at: file)
        try FileManager.default.moveItem(at: original, to: file)
        await restored.maintain()
        #expect(restored.issue == nil)
        #expect(restored.ledger.runs.first?.stage == .ready)
        #expect(service.builds == 1 && service.uploads == 1)
    }

    @Test func retainedArchivesStayAvailableOutsideRecentHistory() throws {
        var archive = run()
        archive.stage = .archived
        archive.digest = "digest"
        var recent = run()
        recent.stage = .ready
        var ledger = DistributionLedger(runs: Array(repeating: recent, count: 200) + [archive])
        #expect(ledger.history(for: [17]).last?.id == archive.id)
        #expect(ledger.history(for: [17], now: archive.expires).count == 200)
        #expect(ledger.history(for: [18]).isEmpty)
        for stage: DistributionRun.Stage in [.preparing, .sending, .processing, .ready] {
            ledger.runs[200].stage = stage
            #expect(ledger.history(for: [17]).last?.id == archive.id)
        }
    }

    @Test func maintenanceRemovesOnlyExpiredArchivesAndRecoversAfterDeletion() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let manager = DistributionManager(root: root, service: service)
        let recent = run()
        var expired = run()
        expired.created = Date.distantPast
        try await manager.execute(recent) { _ in }
        try await manager.execute(expired) { _ in }
        let file = root.appending(path: "Distribution.json")
        let beforeCleanup = try Data(contentsOf: file)
        await manager.maintain()
        #expect(!FileManager.default.fileExists(atPath: root.appending(path: expired.id.uuidString + ".zip").path))
        #expect(try Data(contentsOf: root.appending(path: recent.id.uuidString + ".zip")) == Data(recent.plan.commit.utf8))

        // Resume after a crash between deleting the archive and saving the ledger.
        try beforeCleanup.write(to: file, options: .atomic)
        let restored = DistributionManager(root: root, service: service)
        await restored.maintain()
        let saved = try JSONDecoder().decode(DistributionLedger.self, from: Data(contentsOf: file))
        #expect(saved.runs.filter(\.removed).map(\.id) == [expired.id])
        #expect(saved.runs.filter(\.canUpload).map(\.id) == [recent.id])
    }

    @Test func integerBuildNumbersAdvancePastDottedBuilds() throws {
        let latest = try AppStoreConnect.buildNumberFloor("42.3.1")
        var env = environment()
        let ledger = DistributionLedger()
        #expect(try ledger.nextNumber(for: env, latest: latest) == 43)
        env.buildNumber = 44
        #expect(try ledger.nextNumber(for: env, latest: latest) == 44)
        env.buildNumber = 42
        #expect(throws: HostSettingsError.self) { _ = try ledger.nextNumber(for: env, latest: latest) }
    }

    @Test func changedArchiveCannotBeUploaded() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let manager = DistributionManager(root: root, service: service)
        let initial = run()
        try await manager.execute(initial) { _ in }
        try Data("replaced".utf8).write(to: root.appending(path: initial.id.uuidString + ".zip"))
        var item = try #require(manager.ledger.runs.first)
        item.stage = .preparing
        item.plan.delivery = .standard
        try await manager.execute(item) { _ in }
        #expect(service.uploads == 0)
        #expect(manager.ledger.runs.first?.message?.contains("changed") == true)
    }

    @Test func releasePermissionIsCheckedAfterSigningAndBeforeTransfer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let service = Service()
        let manager = DistributionManager(root: root, service: service)
        var initial = run()
        initial.plan.delivery = .standard
        var checks = 0
        try await manager.execute(initial) { _ in
            checks += 1
            if checks == 3 {
                let restored = DistributionManager(root: root, service: service)
                #expect(restored.ledger.runs.first?.canUpload == true)
                throw HostSettingsError("Unpaired during export")
            }
        }
        #expect(manager.ledger.runs.first?.stage == .failed)
        #expect(manager.ledger.runs.first?.message == "Unpaired during export")
        #expect(service.uploads == 0)
    }

    @Test func anArchiveKeepsItsVersionAfterSettingsChange() throws {
        let item = run()
        var next = item.plan.environment
        next.revision = UUID()
        next.version = "2.0"
        next.retentionDays = 2
        next.keyID = "ROTATED"
        let resumed = try item.resumed(with: next, forUpload: true)
        #expect(resumed.environment.keyID == "ROTATED")
        #expect(resumed.version == item.plan.version)
        next.branch = "different"
        #expect(throws: HostSettingsError.self) { _ = try item.resumed(with: next, forUpload: true) }
        #expect(try item.resumed(with: next, forUpload: false).version == item.plan.version)
        next.appID = "4321"
        #expect(throws: HostSettingsError.self) { _ = try item.resumed(with: next, forUpload: false) }
    }

    @Test func interruptionAfterExportDoesNotAutomaticallyRepeatTheUpload() {
        var item = run()
        item.stage = .sending
        item.recover()
        #expect(item.stage == .unknown && !item.canUpload)
        #expect(TestFlightStatus(id: "1", processing: "VALID", beta: nil).stage == .processing)
    }

    @Test func invalidSigningInputsLeaveTheExistingSelectionAlone() async throws {
        var env = environment()
        env.project = "../Project.xcodeproj"
        #expect(throws: HostSettingsError.self) { try env.validate() }
        env = environment()
        env.keyID = "../test"
        #expect(throws: HostSettingsError.self) { try env.validate() }
        var update = SigningUpdate()
        update.apiKey = Data("invalid".utf8)
        let old = environment()
        await #expect(throws: (any Error).self) { _ = try await update.prepare(old, previous: old) }
    }
}
