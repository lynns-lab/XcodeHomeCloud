import Foundation
import XcodeRunnerKit

/// A single opted-in execution, sent over the selected worker connection and the child's stdin.
package struct RepositoryValues: Codable, Sendable {
    package var secrets: [String: String] = [:]
    package var variables: [String: String] = [:]
    package init() {}

    package func apply(to request: inout XcodeBuildRequest) {
        for (name, value) in variables {
            request.environment[name] = value
            request.environment["TEST_RUNNER_" + name] = value
        }
        if !secrets.isEmpty {
            for (name, value) in secrets {
                request.secretEnvironment[name] = value
                request.secretEnvironment["TEST_RUNNER_" + name] = value
            }
            request.arguments.append("-hideShellScriptEnvironment")
        }
    }
}

/// The hosted CLI holds the connection until xcodebuild exits. The runner
/// acknowledges cleanup before the CLI reports the result. No key crosses it.
package enum DevelopmentSigningStatus: Codable, Sendable {
    package static let variable = "XCODE_RUNNER_DEVELOPMENT_SIGNING_SOCKET"

    case ready, finished, failure(String)
}
