import CryptoKit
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
        func latest(_ environment: SigningEnvironment) async throws -> Int { 2 }
        func build(_ plan: ArchivePlan, to file: URL) async throws -> (digest: String, runner: String) {
            builds += 1
            try Data(plan.commit.utf8).write(to: file, options: .withoutOverwriting)
            return (try await LocalDistributionService.digest(file), "Private Mac")
        }

        func upload(_ plan: ArchivePlan, file: URL, digest: String) async throws {
            if refuse { throw UploadPreparationFailure(errorDescription: "No certificate") }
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
        let manager = DistributionManager(root: root, service: service)
        let initial = run()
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
        await restored.maintain()
        #expect(restored.ledger.runs.first?.stage == .ready)
        #expect(service.builds == 1 && service.uploads == 1)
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
        let update = SigningUpdate(apiKey: Data("invalid".utf8))
        let old = environment()
        await #expect(throws: (any Error).self) { _ = try await update.prepare(old, previous: old) }
    }
}
