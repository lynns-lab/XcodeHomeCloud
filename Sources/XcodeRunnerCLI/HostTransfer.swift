import Foundation
import Subprocess
import Synchronization
import XcodeRunnerHostProtocol

/// Administrator-initiated transfers share the same SSH and archive handling.
enum HostTransfer {
    static func archive(of app: URL) async throws -> FileHandle {
        guard let file = tmpfile() else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { fclose(file) }
        let descriptor = dup(fileno(file))
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let archive = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        print("Archiving \(app.path)…")
        fflush(nil)
        let status = try await run("/usr/bin/ditto", ["-c", "-z", "--rsrc", app.path, "-"], output: archive)
        guard status == 0 else { throw HostSettingsError("ditto exited with status \(status).") }
        return archive
    }

    /// Keep the update channel alive until the receiver has finished cancellation and recovery.
    static func runUpdate(
        _ executable: String, _ arguments: [String], archive: FileHandle? = nil,
        output: FileHandle? = nil, interrupts: AsyncStream<Int32>
    ) async throws -> Int32 {
        let (events, continuation) = AsyncStream<Int32>.makeStream()
        let queue = DispatchQueue(label: "xcode-runner.host-update-signals")
        let forwarding = Task { for await number in interrupts { continuation.yield(number) } }
        defer {
            continuation.finish()
            forwarding.cancel()
        }
        var options = PlatformOptions()
        // A terminal signal reaches the CLI; the receiver gets exactly one forwarded request.
        options.createSession = true
        let result = try await Subprocess.run(
            .path(.init(executable)), arguments: .init(arguments), platformOptions: options,
            input: .inputWriter,
            output: .fileDescriptor(.init(rawValue: (output ?? .standardOutput).fileDescriptor), closeAfterSpawningProcess: false),
            error: .currentStandardError
        ) { execution in
            let exited = DispatchSource.makeProcessSource(identifier: execution.processIdentifier.value, eventMask: .exit, queue: queue)
            exited.setEventHandler { continuation.finish() }
            exited.resume()
            defer { exited.cancel() }
            if let archive {
                while let data = try archive.read(upToCount: 1024 * 1024), !data.isEmpty {
                    _ = try await execution.standardInputWriter.write(Array(data))
                }
            } else {
                try await execution.standardInputWriter.finish()
            }
            var cancelled = false
            for await number in events {
                guard !cancelled else { continue }
                cancelled = true
                if archive != nil {
                    _ = try await execution.standardInputWriter.write(Array("cancel\n".utf8))
                    try await execution.standardInputWriter.finish()
                } else if kill(execution.processIdentifier.value, number) != 0, errno != ESRCH {
                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                }
            }
        }
        switch result.terminationStatus {
        case .exited(let code): return code
        case .signaled(let number): return 128 + number
        }
    }

    static func run(
        _ executable: String, _ arguments: [String], input: FileHandle? = nil, output: FileHandle? = nil
    ) async throws -> Int32 {
        func spawn(_ source: some InputProtocol) async throws -> TerminationStatus {
            try await Subprocess.run(
                .path(.init(executable)), arguments: .init(arguments), input: source,
                output: .fileDescriptor(.init(rawValue: (output ?? .standardOutput).fileDescriptor), closeAfterSpawningProcess: false),
                error: .currentStandardError
            ).terminationStatus
        }
        let status = if let input {
            try await spawn(.fileDescriptor(.init(rawValue: input.fileDescriptor), closeAfterSpawningProcess: false))
        } else { try await spawn(.none) }
        switch status {
        case .exited(let code): return code
        case .signaled(let signal): return 128 + signal
        }
    }
}

/// Cancellation belongs to the whole sequential update, including gaps between destinations.
final class HostUpdateCancellation: @unchecked Sendable {
    private enum State: Sendable {
        case active(AsyncStream<Int32>.Continuation?)
        case cancelled(Int32)
    }
    private let state = Mutex<State>(.active(nil))
    private var sources: [(Int32, sig_t?, any DispatchSourceSignal)] = []

    init() {
        let queue = DispatchQueue(label: "xcode-runner.host-update-cancellation")
        sources = [SIGINT, SIGTERM, SIGHUP].map { number in
            let previous = signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: queue)
            source.setEventHandler { [weak self] in self?.cancel(number) }
            source.resume()
            return (number, previous, source)
        }
    }

    private func cancel(_ number: Int32) {
        state.withLock { value in
            if case .active(let observer) = value {
                value = .cancelled(number)
                observer?.yield(number)
                observer?.finish()
            }
        }
    }

    func subscribe() -> AsyncStream<Int32> {
        let (stream, continuation) = AsyncStream<Int32>.makeStream()
        state.withLock { value in
            switch value {
            case .active(let previous):
                previous?.finish()
                value = .active(continuation)
            case .cancelled(let number):
                continuation.yield(number)
                continuation.finish()
            }
        }
        return stream
    }

    func check() throws {
        try state.withLock { value in
            if case .cancelled(let number) = value { throw HostSettingsError("Host update cancelled by signal \(number).") }
        }
    }

    func finish() {
        for (number, previous, source) in sources {
            source.cancel()
            signal(number, previous)
        }
        sources = []
    }
}
