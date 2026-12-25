import CryptoKit
import Foundation

/// The coordinator keeps one immutable zip per run. A missing file also counts as removed after a restart.
package struct ArtifactStore: Sendable {
    private let directory: URL

    package init(directory: URL) {
        self.directory = directory
    }

    package func archive(for id: UUID) -> URL {
        directory.appending(path: id.uuidString + ".zip")
    }

    @concurrent package func removeArchive(for id: UUID) async throws {
        do { try FileManager.default.removeItem(at: archive(for: id)) }
        catch CocoaError.fileNoSuchFile {}
    }

    @concurrent package static func digest(_ url: URL) async throws -> String {
        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        var hash = SHA256()
        while let data = try input.read(upToCount: 1 << 20), !data.isEmpty { hash.update(data: data) }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    package static func output(_ url: URL) throws -> FileHandle {
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    @concurrent package static func stream(_ url: URL, send: @Sendable (Data) async throws -> Void) async throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        while let bytes = try file.read(upToCount: 256 * 1024), !bytes.isEmpty {
            try Task.checkCancellation()
            try await send(bytes)
        }
    }
}
