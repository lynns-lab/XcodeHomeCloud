import Foundation
import Subprocess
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
