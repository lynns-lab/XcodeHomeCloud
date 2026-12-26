import Darwin
import Foundation

/// Carries an existing execution owner's location to its child processes; readers still verify the live lock.
package enum HostExecutionContext: Sendable {
    case slot(kind: SlotKind, token: String, poolDirectory: URL?)
    case operation(lease: URL)

    package enum SlotKind: Sendable {
        case gitHub, localBuild

        func accepts(_ token: String) -> Bool {
            switch self {
            case .gitHub: UUID(uuidString: token) != nil
            case .localBuild: token.hasPrefix("local:") && UUID(uuidString: String(token.dropFirst(6))) != nil
            }
        }
    }

    package static let localBuildEnvironmentKey = "XCODE_RUNNER_LOCAL_BUILD"
    package static let poolEnvironmentKey = "XCODE_RUNNER_EXECUTION_POOL"
    package static let operationEnvironmentKey = "XCODE_RUNNER_REMOTE_OPERATION_LEASE"
    private static let gitHubEnvironmentKey = "XCODE_RUNNER_GITHUB_JOB"

    package init(operationLease descriptor: Int32) throws {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &path) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        self = .operation(lease: URL(filePath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)))
    }

    package var environment: [String: String] {
        switch self {
        case .slot(let kind, let token, let pool):
            var values = [kind == .gitHub ? Self.gitHubEnvironmentKey : Self.localBuildEnvironmentKey: token]
            values[Self.poolEnvironmentKey] = pool?.path(percentEncoded: false)
            return values
        case .operation(let lease):
            return [Self.operationEnvironmentKey: lease.path(percentEncoded: false)]
        }
    }

    package func adding(to environment: [String: String]) -> [String: String] {
        environment.merging(self.environment) { _, current in current }
    }

    package static func inherited(from environment: [String: String]) -> [Self] {
        let pool = environment[poolEnvironmentKey].map { URL(filePath: $0) }
        var contexts: [Self] = []
        if let token = environment[gitHubEnvironmentKey] { contexts.append(.slot(kind: .gitHub, token: token, poolDirectory: pool)) }
        if let token = environment[localBuildEnvironmentKey] { contexts.append(.slot(kind: .localBuild, token: token, poolDirectory: pool)) }
        if let path = environment[operationEnvironmentKey] { contexts.append(.operation(lease: URL(filePath: path))) }
        return contexts
    }
}
