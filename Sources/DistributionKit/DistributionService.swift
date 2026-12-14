import Foundation

/// The only input that may cross the manager-to-runner link in addition to source bytes.
package struct ArchiveJob: Codable, Sendable {
    let project: String
    let scheme: String
    let number: Int
    let team: String
    let bundleID: String
    let bundleIDs: Set<String>
    let version: String

    package init(_ plan: ArchivePlan) {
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
    case building(String)
}

@MainActor
package protocol DistributionService {
    func latest(_ environment: SigningEnvironment) async throws -> Int
    func build(_ plan: ArchivePlan, to file: URL,
               progress: @escaping @MainActor @Sendable (ArchiveProgress) throws -> Void) async throws -> String
    func upload(_ plan: ArchivePlan, file: URL, digest: String, willSend: @MainActor () async throws -> Void) async throws
    func status(_ plan: ArchivePlan) async throws -> TestFlightStatus?
}


/// Read through to the current pairing and repository selection after each asynchronous operation.
@MainActor
package protocol DistributionHost: AnyObject {
    var isRunning: Bool { get }
    func authorizesDashboard(_ id: UUID) -> Bool
    func hasPrivateRepository(_ id: Int) -> Bool
    func canDistribute(_ environment: SigningEnvironment) -> Bool
    func releaseCommit(_ environment: SigningEnvironment) async throws -> String
}
