import Foundation
import Observation
import Testing

@MainActor func waitForObservation(_ condition: @escaping @MainActor () -> Bool) async throws {
    for await ready in Observations(condition) where ready { return }
    throw CancellationError()
}

/// Polls until the condition holds.
///
/// There is no deadline because how long fake tools and processes take to
/// start depends on the machine. The suite's time limit fails a test whose
/// condition never holds.
nonisolated(nonsending) func waitUntil(_ condition: () async throws -> Bool) async throws {
    while try await !condition() {
        try await Task.sleep(for: .milliseconds(20))
    }
}

/// Blocking the main actor during image creation can outlast another test's pairing deadline.
func runFixtureTool(_ path: String, _ arguments: [String], in directory: URL? = nil) async throws {
    let process = Process()
    process.executableURL = URL(filePath: path)
    process.arguments = arguments
    process.currentDirectoryURL = directory
    process.standardOutput = FileHandle.nullDevice
    // A cancelled test also waits for termination before it can read the exit status.
    try await withCheckedThrowingContinuation { (exit: CheckedContinuation<Void, any Error>) in
        process.terminationHandler = { _ in exit.resume() }
        do { try process.run() } catch { exit.resume(throwing: error) }
    }
    try #require(process.terminationStatus == 0, "Failed to run \(path)")
}
