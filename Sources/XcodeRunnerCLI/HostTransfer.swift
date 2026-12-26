import Foundation
import Subprocess
import Synchronization
import XcodeRunnerHostProtocol

/// Administrator-initiated transfers share the same SSH and archive handling.
enum HostTransfer {
    static func archive(of app: URL, interrupts: AsyncStream<Int32>? = nil) async throws -> FileHandle {
        guard let file = tmpfile() else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { fclose(file) }
        let descriptor = dup(fileno(file))
        guard descriptor >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let archive = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        print("Archiving \(app.path)…")
        fflush(nil)
        let status = try await run("/usr/bin/ditto", ["-c", "-z", "--rsrc", app.path, "-"], output: archive, interrupts: interrupts)
        guard status == 0 else { throw HostSettingsError("ditto exited with status \(status).") }
        return archive
    }

    private static let archiveReceipt = Data([0] + Array("XHR_ARCHIVE_RECEIVED".utf8) + [0])
    private static let brokenPipeSignal = Mutex((users: 0, previous: nil as sig_t?))

    private static func retainBrokenPipeHandling() {
        brokenPipeSignal.withLock { state in
            if state.users == 0 { state.previous = signal(SIGPIPE, SIG_IGN) }
            state.users += 1
        }
    }

    private static func releaseBrokenPipeHandling() {
        brokenPipeSignal.withLock { state in
            state.users -= 1
            if state.users == 0 { signal(SIGPIPE, state.previous); state.previous = nil }
        }
    }

    private enum UpdateEvent: Sendable {
        case interrupted(Int32)
        case transferFailed(any Error)
        case receivedArchive
        case activationSent(Result<Void, any Error>)
        case exited
    }

    private enum UpdatePhase {
        case transferring, activating, awaitingReceiver, cancelling
    }

    /// Keep the update channel alive until the receiver has finished cancellation and recovery.
    static func runUpdate(
        _ executable: String, _ arguments: [String], archive: FileHandle? = nil,
        output: FileHandle? = nil, interrupts: AsyncStream<Int32>
    ) async throws -> Int32 {
        let sink = output ?? .standardOutput
        // Subprocess owns its input descriptor. Keep both input and progress failures throwable.
        retainBrokenPipeHandling()
        defer { releaseBrokenPipeHandling() }
        let (events, continuation) = AsyncStream<UpdateEvent>.makeStream()
        let uploadFinished = AsyncStream<Void>.makeStream()
        let outputFailure = Mutex<(any Error)?>(nil)
        let queue = DispatchQueue(label: "xcode-runner.host-update-signals")
        let forwarding = Task { for await number in interrupts { continuation.yield(.interrupted(number)) } }
        defer {
            continuation.finish()
            uploadFinished.continuation.finish()
            forwarding.cancel()
        }
        var options = PlatformOptions()
        options.createSession = true
        let result = try await Subprocess.run(
            .path(.init(executable)), arguments: .init(arguments), platformOptions: options,
            input: .inputWriter, output: .sequence, error: .currentStandardError
        ) { execution in
            let exited = DispatchSource.makeProcessSource(identifier: execution.processIdentifier.value, eventMask: .exit, queue: queue)
            exited.setEventHandler { continuation.yield(.exited); continuation.finish() }
            exited.resume()
            defer { exited.cancel() }
            return try await withThrowingTaskGroup(of: Void.self, returning: Bool.self) { group in
                var phase: UpdatePhase = archive == nil ? .awaitingReceiver : .transferring
                var receivedArchive = archive == nil
                let emit: @Sendable (Data) -> Void = { bytes in
                    outputFailure.withLock { failure in
                        guard failure == nil else { return }
                        do { try sink.write(contentsOf: bytes) }
                        catch { failure = error }
                    }
                }
                group.addTask {
                    var needsReceipt = archive != nil
                    var pending = Data()
                    do {
                        for try await chunk in execution.standardOutput {
                            let bytes = chunk.withUnsafeBytes { Data($0) }
                            guard needsReceipt else { emit(bytes); continue }
                            pending.append(bytes)
                            if let range = pending.range(of: archiveReceipt) {
                                emit(Data(pending[..<range.lowerBound]))
                                let remaining = Data(pending[range.upperBound...])
                                pending.removeAll()
                                for await _ in uploadFinished.stream {}
                                continuation.yield(.receivedArchive)
                                needsReceipt = false
                                emit(remaining)
                            } else {
                                let ready = max(0, pending.count - archiveReceipt.count + 1)
                                emit(Data(pending.prefix(ready)))
                                pending.removeFirst(ready)
                            }
                        }
                        emit(pending)
                    } catch { continuation.yield(.transferFailed(error)) }
                }
                if let archive {
                    group.addTask {
                        defer { uploadFinished.continuation.finish() }
                        do {
                            while let data = try archive.read(upToCount: 1024 * 1024), !data.isEmpty {
                                try Task.checkCancellation()
                                _ = try await execution.standardInputWriter.write(Array(data))
                            }
                        } catch { continuation.yield(.transferFailed(error)) }
                    }
                } else {
                    uploadFinished.continuation.finish()
                    try await execution.standardInputWriter.finish()
                }
                do {
                    for await event in events {
                        switch event {
                        case .receivedArchive:
                            guard case .transferring = phase else { continue }
                            receivedArchive = true
                            phase = .activating
                            group.addTask {
                                do {
                                    _ = try await execution.standardInputWriter.write(Array("start\n".utf8))
                                    continuation.yield(.activationSent(.success(())))
                                } catch { continuation.yield(.activationSent(.failure(error))) }
                            }
                        case .activationSent(let sent):
                            try sent.get()
                            if case .cancelling = phase {
                                _ = try await execution.standardInputWriter.write(Array("cancel\n".utf8))
                                try await execution.standardInputWriter.finish()
                            } else { phase = .awaitingReceiver }
                        case .transferFailed(let error):
                            if case .cancelling = phase { continue }
                            throw error
                        case .interrupted(let number):
                            switch phase {
                            case .cancelling: continue
                            case .transferring:
                                // No activation has been sent, even if SSH has buffered the archive.
                                phase = .cancelling
                                group.cancelAll()
                                if kill(-execution.processIdentifier.value, number) != 0, errno != ESRCH {
                                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                                }
                            case .activating:
                                // Receipt proves the input pipe is drained; finish this small frame, then cancel.
                                phase = .cancelling
                            case .awaitingReceiver:
                                phase = .cancelling
                                if archive != nil {
                                    _ = try await execution.standardInputWriter.write(Array("cancel\n".utf8))
                                    try await execution.standardInputWriter.finish()
                                } else if kill(execution.processIdentifier.value, number) != 0, errno != ESRCH {
                                    throw POSIXError(.init(rawValue: errno) ?? .EIO)
                                }
                            }
                        case .exited: return receivedArchive
                        }
                    }
                    return receivedArchive
                } catch {
                    group.cancelAll()
                    throw error
                }
            }
        }
        if let failure = outputFailure.withLock({ $0 }) { throw failure }
        switch result.terminationStatus {
        case .exited(let code):
            if code == 0 && !result.closureResult { throw HostSettingsError("The SSH receiver ended before acknowledging the candidate.") }
            return code
        case .signaled(let number): return 128 + number
        }
    }

    private enum SSHAuthenticationEvent: Sendable {
        case exited(Int32)
        case signalsEnded
    }

    /// Authenticate with the caller's terminal before isolating the update channel from terminal signals.
    static func runSSHUpdate(
        to destination: String, command: String, archive: FileHandle,
        executable: String = "/usr/bin/ssh", interrupts: @escaping @Sendable () -> AsyncStream<Int32>
    ) async throws -> Int32 {
        let directory = URL(filePath: "/tmp/xhr-host-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let control = directory.appending(path: "c")
        let outcome: Result<Int32, any Error>
        do {
            let status = try await withThrowingTaskGroup(of: SSHAuthenticationEvent.self, returning: Int32.self) { group in
                group.addTask {
                    .exited(try await run(executable, ["-T", "-M", "-S", control.path, "-o", "ControlPersist=30", "-f", "-N", "--", destination]))
                }
                group.addTask {
                    for await number in interrupts() { throw HostSettingsError("SSH authentication cancelled by signal \(number).") }
                    try Task.checkCancellation()
                    return .signalsEnded
                }
                defer { group.cancelAll() }
                while let event = try await group.next() {
                    if case .exited(let status) = event { return status }
                }
                return 1
            }
            guard status == 0 else { throw HostSettingsError("SSH authentication exited with status \(status).") }
            outcome = .success(try await runUpdate(executable, ["-T", "-S", control.path, "-o", "ControlMaster=no", "--", destination, command],
                                                   archive: archive, interrupts: interrupts()))
        } catch { outcome = .failure(error) }
        var cleanup: [String] = []
        if FileManager.default.fileExists(atPath: control.path) {
            do {
                let status = try await run(executable, ["-q", "-S", control.path, "-O", "exit", "--", destination])
                if status != 0 { cleanup.append("SSH control close exited with status \(status).") }
            } catch { cleanup.append(error.localizedDescription) }
        }
        if cleanup.isEmpty {
            do { try FileManager.default.removeItem(at: directory) }
            catch { cleanup.append(error.localizedDescription) }
        }
        if !cleanup.isEmpty {
            let original: String
            switch outcome {
            case .success(let status): original = "The update channel exited with status \(status)."
            case .failure(let error): original = error.localizedDescription
            }
            throw HostSettingsError(original + " SSH cleanup failed: " + cleanup.joined(separator: " ") + " Inspect \(control.path).")
        }
        return try outcome.get()
    }

    private enum PreparationEvent: Sendable {
        case exited(Int32), signalsEnded
    }

    static func run(
        _ executable: String, _ arguments: [String], input: FileHandle? = nil, output: FileHandle? = nil,
        interrupts: AsyncStream<Int32>? = nil
    ) async throws -> Int32 {
        var options = PlatformOptions()
        if interrupts != nil {
            // These steps only read the candidate or write an unlinked temporary archive; no recovery is pending.
            options.createSession = true
            options.teardownSequence = [.send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero)]
        }
        let processOptions = options
        @Sendable func spawn(_ source: some InputProtocol) async throws -> TerminationStatus {
            try await Subprocess.run(
                .path(.init(executable)), arguments: .init(arguments), platformOptions: processOptions, input: source,
                output: .fileDescriptor(.init(rawValue: (output ?? .standardOutput).fileDescriptor), closeAfterSpawningProcess: false),
                error: .currentStandardError
            ).terminationStatus
        }
        @Sendable func complete() async throws -> Int32 {
            let status = if let input {
                try await spawn(.fileDescriptor(.init(rawValue: input.fileDescriptor), closeAfterSpawningProcess: false))
            } else { try await spawn(.none) }
            switch status {
            case .exited(let code): return code
            case .signaled(let signal): return 128 + signal
            }
        }
        guard let interrupts else { return try await complete() }
        return try await withThrowingTaskGroup(of: PreparationEvent.self) { group in
            defer { group.cancelAll() }
            group.addTask { .exited(try await complete()) }
            group.addTask {
                for await _ in interrupts { throw CancellationError() }
                return .signalsEnded
            }
            while let event = try await group.next() {
                if case .exited(let status) = event { return status }
            }
            throw CancellationError()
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
