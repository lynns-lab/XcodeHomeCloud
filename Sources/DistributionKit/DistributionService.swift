import Foundation

/// The only input that may cross the coordinator-to-runner link in addition to source bytes.
package struct ArchiveJob: Codable, Sendable {
    package let runID: UUID
    let project: String
    let scheme: String
    let number: Int
    let team: String
    let bundleID: String
    let bundleIDs: Set<String>
    let version: String

    package init(_ plan: ArchivePlan) {
        runID = plan.id
        project = plan.environment.project
        scheme = plan.environment.scheme
        number = plan.number
        team = plan.environment.teamID
        bundleID = plan.environment.bundleID
        bundleIDs = Set(plan.environment.profiles.keys)
        version = plan.environment.version
    }
}

package enum ArchiveProgress: Sendable {
    case waiting([String])
    case building(String, mac: UUID? = nil)
    case collecting
}

package struct ArchiveOutput: Codable, Sendable {
    package let step: String
    package let truncated: Bool
    // Only the ledger and the failing runner's reply include the text.
    var text: String?
}

package struct ArchiveFailure: LocalizedError, Codable, Sendable {
    package let message: String
    var output: ArchiveOutput?
    package var cleanupWarning: String?
    package var errorDescription: String? { message }

    package init(_ error: any Error, warnings: [String] = []) {
        if let failure = error as? Self { self = failure }
        else { message = error.localizedDescription }
        if !warnings.isEmpty {
            cleanupWarning = ([cleanupWarning].compactMap { $0 } + warnings).joined(separator: " ")
        }
    }
}

/// Check the live job after the repository check and before persisting the transfer boundary.
package typealias BeginTransfer = @MainActor (_ authorizeJob: @MainActor () async throws -> Void) async throws -> Void

@MainActor
package protocol DistributionService {
    func latest(_ environment: SigningEnvironment, client: UUID) async throws -> Int
    func build(_ plan: ArchivePlan, to file: URL,
               progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String
    func upload(_ plan: ArchivePlan, file: URL, digest: String, client: UUID, willSend: BeginTransfer) async throws
    func statuses(_ plans: [ArchivePlan], client: UUID?) async throws -> [UUID: Result<TestFlightStatus?, any Error>]
}


/// Read through to the current pairing and repository selection after each asynchronous operation.
@MainActor
package protocol DistributionHost: AnyObject {
    var beginActivity: @Sendable () -> () -> Void { get }
    var isRunning: Bool { get }
    func requireDistributionAdmission() throws
    func requireAdmin(_ client: UUID) throws
    func approvedMacs(_ proposed: [UUID: Data]) throws -> [UUID: Data]
    func mayRequest(_ env: SigningEnvironment, from client: UUID) -> Bool
    func authorizesClient(_ id: UUID) -> Bool
    func hasPrivateRepository(_ id: Int) -> Bool
    func canDistribute(_ environment: SigningEnvironment) -> Bool
    func releaseCommit(_ environment: SigningEnvironment) async throws -> String
}
