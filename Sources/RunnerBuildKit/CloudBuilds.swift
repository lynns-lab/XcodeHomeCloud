import Foundation
import Subprocess

/// Builds submitted through the dashboard's pairing. The dashboard sends the checkout including uncommitted edits.
public struct CloudBuilds: Sendable {
    private let executable: URL

    package init(executable: URL) {
        self.executable = executable
    }

    /// Runs a build or test to completion and streams its output, including dashboard progress.
    ///
    /// - Parameters:
    ///   - outputDirectory: Where to receive results. Each run gets its own subdirectory.
    ///   - repositoryEnvironment: Set this to `owner/name` only for trusted private code.
    ///     This opts the checkout into the manager's variables and secrets for that repository.
    ///   - submissionID: A fresh ID for this invocation. Pass a UUID to follow the run with
    ///     `host audit trace --submission ID` before it finishes. The dashboard generates one if omitted.
    /// - Returns: The unique destination for this run's results.
    /// - Throws: A `Failure` if the dashboard or the build exits unsuccessfully.
    public func run(
        _ request: CloudBuildRequest, outputDirectory: URL,
        repositoryEnvironment: String? = nil, submissionID: UUID? = nil, onOutput: (@Sendable (Data) throws -> Void)? = nil
    ) async throws -> URL {
        let invocation = try request.invocation()
        guard outputDirectory.isFileURL else { throw RemoteOperationFailure("Choose a results folder on this Mac.") }
        _ = try request.source.checkResourceIsReachable()
        let checkout = try await Checkout.containing(invocation.directory)
        try await checkout.requireBuildSource(request.source)
        let destination = outputDirectory.appending(component: UUID().uuidString, directoryHint: .isDirectory)
        let arguments = DashboardCommand.run(invocation.command, outputDirectory: destination, repositoryEnvironment: repositoryEnvironment, submissionID: submissionID)
        try Task.checkCancellation()
        var options = PlatformOptions()
        // The dashboard handles SIGTERM by cancelling the paired operation.
        options.teardownSequence = [.gracefulShutDown(allowedDurationToNextStep: .seconds(30))]
        let result = try await Subprocess.run(
            .path(.init(executable.path(percentEncoded: false))), arguments: .init(arguments),
            workingDirectory: .init(invocation.directory.path(percentEncoded: false)),
            platformOptions: options, input: .none, output: .sequence, error: .combinedWithOutput
        ) { process in
            var tail = Data()
            for try await buffer in process.standardOutput {
                let bytes = buffer.withUnsafeBytes { Data($0) }
                try onOutput?(bytes)
                tail.append(bytes)
                if tail.count > 4096 { tail.removeFirst(tail.count - 4096) }
            }
            return tail
        }
        try Task.checkCancellation()
        guard result.terminationStatus.isSuccess else {
            throw Failure(outputDirectory: destination, status: "\(result.terminationStatus)",
                          diagnostic: String(decoding: result.closureResult, as: UTF8.self))
        }
        return destination
    }

    /// A failed operation can still return logs and test results.
    public struct Failure: LocalizedError {
        public let outputDirectory: URL
        public let status: String
        /// The last 4 KiB of the command's output.
        public let diagnostic: String
        public var errorDescription: String? { "Dashboard operation failed (\(status)). \(diagnostic)" }
    }
}
