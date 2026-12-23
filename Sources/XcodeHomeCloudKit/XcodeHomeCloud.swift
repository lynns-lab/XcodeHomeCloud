public import ComputeKit
import Foundation
public import RunnerBuildKit
import Subprocess

public typealias CloudBuilds = RunnerBuildKit.CloudBuilds
public typealias CloudBuildRequest = RunnerBuildKit.CloudBuildRequest
public typealias RunnerInventory = ComputeKit.RunnerInventory
public typealias RunnerSlots = ComputeKit.RunnerSlots

/// Access the Macs paired with the installed XcodeHomeRunner app.
///
/// The signed app reads its own pairing. The client never opens the paired Mac's Keychain items.
public struct XcodeHomeCloud: Sendable {
    private let client: Client

    /// Locates an installed client. Each operation uses the active pairing when it starts.
    public init(applicationURL: URL = URL(filePath: "/Applications/XcodeHomeRunner.app")) throws {
        let executable = applicationURL.appending(path: "Contents/MacOS/XcodeHomeRunner")
        guard applicationURL.isFileURL, FileManager.default.isExecutableFile(atPath: executable.path(percentEncoded: false)) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSURLErrorKey: executable])
        }
        client = Client(executable: executable)
    }

    public var compute: Compute { Compute(client: client) }
    public var builds: CloudBuilds { CloudBuilds(executable: client.executable) }

    /// Select a private repository by its GitHub `owner/name`.
    public func repository(_ name: String) -> Repository {
        Repository(secrets: Secrets(client: client, repository: name))
    }

    public struct Compute: Sendable {
        fileprivate let client: Client

        /// Reads native slots and public VM status. Check the inventory's warning for partial results.
        public func runners() async throws -> RunnerInventory {
            let data = try await client.read(["runners"], failureReason: RunnerInventory.failureReason)
            return try RunnerInventory(report: data)
        }
    }

    public struct Repository: Sendable {
        public let secrets: Secrets
    }

    public struct Secrets: Sendable {
        fileprivate let client: Client
        fileprivate let repository: String

        /// Lists names from the coordinator's Keychain. GitHub Actions has a separate secret store.
        public func list() async throws -> [String] {
            let data = try await client.read(["secrets", "--repository=" + repository])
            return try JSONDecoder().decode([String].self, from: data)
        }
    }
}

private struct Client: Sendable {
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
            throw CommandError(errorDescription: message.isEmpty ? "Client command failed (\(result.terminationStatus))." : message)
        }
        return Data(result.standardOutput)
    }

    struct CommandError: LocalizedError {
        let errorDescription: String?
    }
}
