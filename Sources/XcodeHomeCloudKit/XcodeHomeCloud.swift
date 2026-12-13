public import ComputeKit
import Foundation
public import RunnerBuildKit
import Subprocess

public typealias CloudBuilds = RunnerBuildKit.CloudBuilds
public typealias CloudBuildRequest = RunnerBuildKit.CloudBuildRequest
public typealias RunnerInventory = ComputeKit.RunnerInventory
public typealias RunnerSlots = ComputeKit.RunnerSlots

/// Access the Macs paired with the installed XcodeHomeRunner dashboard.
///
/// The signed app reads its own pairing. The client never opens the dashboard's Keychain items.
public struct XcodeHomeCloud: Sendable {
    private let dashboard: Dashboard

    /// Locates an installed dashboard. Each operation uses the active pairing when it starts.
    public init(applicationURL: URL = URL(filePath: "/Applications/XcodeHomeRunner.app")) throws {
        let executable = applicationURL.appending(path: "Contents/MacOS/XcodeHomeRunner")
        guard applicationURL.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path(percentEncoded: false)) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: executable])
        }
        dashboard = Dashboard(executable: executable)
    }

    public var compute: Compute { Compute(dashboard: dashboard) }
    public var builds: CloudBuilds { CloudBuilds(executable: dashboard.executable) }

    /// Select a private repository by its GitHub `owner/name`.
    public func repository(_ name: String) -> Repository {
        Repository(secrets: Secrets(dashboard: dashboard, repository: name))
    }

    public struct Compute: Sendable {
        fileprivate let dashboard: Dashboard

        /// Reads native slots and public VM status. Check the inventory's warning for partial results.
        public func runners() async throws -> RunnerInventory {
            let data = try await dashboard.read(["runners"], failureReason: RunnerInventory.failureReason)
            return try RunnerInventory(report: data)
        }
    }

    public struct Repository: Sendable {
        public let secrets: Secrets
    }

    public struct Secrets: Sendable {
        fileprivate let dashboard: Dashboard
        fileprivate let repository: String

        /// Lists names from the managing Mac's Keychain. GitHub Actions has a separate secret store.
        public func list() async throws -> [String] {
            let data = try await dashboard.read(["secrets", "--repository=" + repository])
            return try JSONDecoder().decode([String].self, from: data)
        }
    }
}

private struct Dashboard: Sendable {
    let executable: URL

    func read(_ command: [String], failureReason: (@Sendable (Data) -> String?)? = nil) async throws -> Data {
        try Task.checkCancellation()
        let result = try await Subprocess.run(
            .path(.init(executable.path(percentEncoded: false))), arguments: .init(["--control", "--"] + command),
            output: .bytes(limit: .max), error: .string(limit: .max)
        )
        try Task.checkCancellation()
        guard result.terminationStatus.isSuccess else {
            let message = failureReason?(Data(result.standardOutput))
                ?? result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CommandError(errorDescription: message.isEmpty ? "Dashboard command failed (\(result.terminationStatus))." : message)
        }
        return Data(result.standardOutput)
    }

    struct CommandError: LocalizedError {
        let errorDescription: String?
    }
}
