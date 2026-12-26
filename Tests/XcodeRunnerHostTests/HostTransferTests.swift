import Darwin
import Foundation
import Testing
@testable import XcodeRunnerCLI

@Suite(.timeLimit(.minutes(1)))
struct HostTransferTests {
    @Test(arguments: [false, true])
    func cancellationWaitsForReceiverRecovery(_ remote: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let restored = root.appending(path: "restored")
        let payload = root.appending(path: "candidate.zip")
        try Data("data".utf8).write(to: payload)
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
            print('ready',flush=True)
            assert sys.stdin.buffer.readline() == b'cancel\n'
            recovered()
        else:
            signal.signal(signal.SIGTERM,recovered)
            print('ready',flush=True)
            signal.pause()
        """#
        let receiver = Task {
            defer { ready.continuation.finish() }
            return try await HostTransfer.runUpdate("/usr/bin/python3", ["-c", code, restored.path, remote ? "remote" : "local"],
                                             archive: remote ? archive : nil, output: output.fileHandleForWriting,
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
}
