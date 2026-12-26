import Darwin
import Foundation
import Testing
@testable import XcodeRunnerCLI

@Suite(.timeLimit(.minutes(1)))
struct HostTransferTests {
    enum Route: String, CaseIterable { case local, remote, stalled, unacknowledged }

    @Test(arguments: Route.allCases)
    func cancellationWaitsForReceiverRecovery(_ route: Route) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = root.appending(path: "restored")
        let payload = root.appending(path: "candidate.zip")
        try Data("data".utf8).write(to: payload)
        if route == .stalled {
            let large = try FileHandle(forWritingTo: payload)
            try large.truncate(atOffset: 64 * 1024 * 1024)
            try large.close()
        }
        let archive = try FileHandle(forReadingFrom: payload)
        defer { try? archive.close() }
        let output = Pipe()
        let ready = AsyncStream<Void>.makeStream()
        output.fileHandleForReading.readabilityHandler = { handle in
            if !handle.availableData.isEmpty { ready.continuation.yield() }
        }
        let signals = AsyncStream<Int32>.makeStream()
        defer {
            output.fileHandleForReading.readabilityHandler = nil
            ready.continuation.finish()
            signals.continuation.finish()
        }
        let code = #"""
        import os,pathlib,signal,sys
        def recovered(*_):
            pathlib.Path(sys.argv[1]).write_text('restored')
            sys.exit(41)
        if sys.argv[2] == 'remote':
            assert sys.stdin.buffer.read(4) == b'data'
            os.write(1,b'\x00XHR_ARCHIVE_RECEIVED\x00')
            assert sys.stdin.buffer.readline() == b'start\n'
            print('ready',flush=True)
            assert sys.stdin.buffer.readline() == b'cancel\n'
            recovered()
        else:
            if sys.argv[2] == 'unacknowledged':
                assert sys.stdin.buffer.read(4) == b'data'
            signal.signal(signal.SIGTERM,recovered)
            print('ready'+' '*64,flush=True)
            signal.pause()
        """#
        let receiver = Task {
            defer { ready.continuation.finish() }
            return try await HostTransfer.runUpdate("/usr/bin/python3", ["-c", code, restored.path, route.rawValue],
                                             archive: route == .local ? nil : archive, output: output.fileHandleForWriting,
                                             interrupts: signals.stream)
        }
        defer { receiver.cancel() }
        for await _ in ready.stream { break }
        signals.continuation.yield(SIGTERM)
        signals.continuation.yield(SIGTERM)
        let status = try await receiver.value
        #expect(status == 41)
        #expect(try String(contentsOf: restored, encoding: .utf8) == "restored")
    }
    @Test(arguments: [false, true])
    func outputFailureKeepsReceiverAlive(closedPipe: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = root.appending(path: "restored")
        let sink = root.appending(path: "read-only-output")
        try Data().write(to: sink)
        let pipe = Pipe()
        try pipe.fileHandleForReading.close()
        let output = try closedPipe ? pipe.fileHandleForWriting : FileHandle(forReadingFrom: sink)
        defer { try? output.close() }
        let signals = AsyncStream<Int32>.makeStream()
        defer { signals.continuation.finish() }
        let code = "import os,pathlib,sys; os.write(1,b'x'*1048576); pathlib.Path(sys.argv[1]).write_text('restored')"
        do {
            _ = try await HostTransfer.runUpdate("/usr/bin/python3", ["-c", code, restored.path], output: output, interrupts: signals.stream)
            Issue.record("A failed output write was reported as success")
        } catch {
            #expect(FileManager.default.fileExists(atPath: restored.path))
        }
    }

    @Test func closedInputReportsTransferFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let payload = root.appending(path: "candidate.zip")
        try Data(repeating: 0, count: 1024 * 1024).write(to: payload)
        let archive = try FileHandle(forReadingFrom: payload)
        defer { try? archive.close() }
        let signals = AsyncStream<Int32>.makeStream()
        defer { signals.continuation.finish() }
        await #expect(throws: (any Error).self) {
            _ = try await HostTransfer.runUpdate("/usr/bin/python3", ["-c", "import os,signal; os.close(0); signal.pause()"], archive: archive, interrupts: signals.stream)
        }
    }

}
