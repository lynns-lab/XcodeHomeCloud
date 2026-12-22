import CryptoKit
import Foundation
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

package enum ReleaseSigningStep: Equatable, Sendable {
    case sign, notarize, repackage
}

/// Only file contents and relative names cross the job boundary. The manager never
/// runs a build script, mounts a disk image or takes tool arguments from the job.
struct ReleaseSigner {
    let root: URL
    let lease: Int32
    let identity: String
    let keyID: String
    let issuer: UUID
    let privateKey: Data

    private var options: PlatformOptions {
        var options = PlatformOptions()
        options.inheritRemoteOperation(lease)
        return options
    }

    struct Product {
        let url: URL
        let targets: [URL]
        var isDiskImage: Bool { url.pathExtension.lowercased() == "dmg" }
    }

    private struct Entry: Decodable {
        let path: String
        let size: Int?
        let executable: Bool?
        let link: String?
        let sign: Bool?
    }

    static func unpack(_ input: URL, into directory: URL) throws -> Product {
        let invalid = HostSettingsError("Invalid release package or signing target.")
        let files = FileManager.default
        let source = try FileHandle(forReadingFrom: input)
        defer { try? source.close() }
        func next() throws -> Entry? {
            try Task.checkCancellation()
            guard let prefix = try source.read(upToCount: 4), !prefix.isEmpty else { return nil }
            let length = prefix.reduce(0) { $0 * 256 + Int($1) }
            guard prefix.count == 4, length <= 65536, let data = try source.read(upToCount: length),
                  data.count == length else { throw invalid }
            return try JSONDecoder().decode(Entry.self, from: data)
        }

        // Small files consume whole blocks. Check the actual filesystem as it
        // fills instead of guessing the allocation for every entry in advance.
        func requireSpace(for bytes: Int) throws {
            var volume = statfs()
            guard fstatfs(source.fileDescriptor, &volume) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            guard let count = UInt64(exactly: bytes), volume.f_bavail > 0,
                  count < volume.f_bavail * UInt64(volume.f_bsize) else {
                throw HostSettingsError("The release product does not fit on the manager’s build volume.")
            }
        }
        try files.createDirectory(at: directory, withIntermediateDirectories: false)
        var name: String?
        var links: [(URL, String)] = []
        var targets: [URL] = []
        while let entry = try next() {
            let parts = entry.path.components(separatedBy: "/")
            guard let first = parts.first, name == nil || name == first,
                  !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." || $0.utf8.contains(0) }) else { throw invalid }
            name = first
            try requireSpace(for: entry.size ?? 0)
            let path = directory.appending(path: entry.path, directoryHint: .notDirectory)
            if let link = entry.link {
                guard entry.size == nil, entry.sign != true, !link.hasPrefix("/"), !link.utf8.contains(0) else { throw invalid }
                links.append((path, link))
            } else if var remaining = entry.size {
                guard remaining >= 0, !files.fileExists(atPath: path.path),
                      files.createFile(atPath: path.path, contents: nil,
                                       attributes: [.posixPermissions: entry.executable == true ? 0o755 : 0o644]) else { throw invalid }
                let file = try FileHandle(forWritingTo: path)
                while remaining > 0 {
                    try Task.checkCancellation()
                    guard let bytes = try source.read(upToCount: min(remaining, 1024 * 1024)), !bytes.isEmpty else { throw invalid }
                    try file.write(contentsOf: bytes)
                    remaining -= bytes.count
                }
                try file.close()
            } else {
                try files.createDirectory(at: path, withIntermediateDirectories: false)
            }
            if entry.sign == true { targets.append(path) }
        }
        guard let name, !targets.isEmpty else { throw invalid }
        let product = directory.appending(path: name)
        // No writes through links, including chains whose intermediate link points outside the product.
        for (path, _) in links {
            guard files.fileExists(atPath: path.deletingLastPathComponent().path) else { throw invalid }
        }
        for (path, link) in links {
            try Task.checkCancellation()
            try requireSpace(for: link.utf8.count)
            try files.createSymbolicLink(atPath: path.path, withDestinationPath: link)
        }
        let base = product.resolvingSymlinksInPath().path + "/"
        for (path, _) in links {
            guard files.fileExists(atPath: path.path), path.resolvingSymlinksInPath().path.hasPrefix(base) else { throw invalid }
        }
        return Product(url: product, targets: targets.sorted { $0.pathComponents.count > $1.pathComponents.count })
    }

    // notarytool requires a file. Unlink it before writing any PEM bytes. The descriptor
    // belongs to this submission only and closes even if the manager is terminated.
    private func notarize(_ submission: URL) async throws -> Data {
        let file = root.appending(path: "notary")
        let fd = open(file.path, O_EXCL | O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        try FileManager.default.removeItem(at: file)
        let pem = try P256.Signing.PrivateKey(rawRepresentation: privateKey).pemRepresentation
        try handle.write(contentsOf: Data(pem.utf8))
        try handle.seek(toOffset: 0)
        try Task.checkCancellation()
        let result = try await Subprocess.run(.path("/usr/bin/xcrun"),
            arguments: ["notarytool", "submit", submission.path, "--key", "/dev/fd/0", "--key-id", keyID,
                        "--issuer", issuer.uuidString, "--wait", "--output-format", "json"],
            environment: .custom(["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
            workingDirectory: .init(root.path), platformOptions: options, input: .fileDescriptor(.init(rawValue: fd), closeAfterSpawningProcess: false),
            output: .bytes(limit: 1024 * 1024), error: .discarded)
        guard result.terminationStatus.isSuccess else { throw HostSettingsError("Notarization failed on the manager.") }
        return Data(result.standardOutput)
    }

    private func run(_ executable: String, _ args: [String], step: String) async throws {
        try Task.checkCancellation()
        let result = try await Subprocess.run(.path(.init(executable)), arguments: .init(args),
            environment: .custom(["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
            workingDirectory: .init(root.path), platformOptions: options, output: .discarded, error: .discarded)
        guard result.terminationStatus.isSuccess else { throw HostSettingsError("\(step) failed on the manager (\(result.terminationStatus)).") }
    }

    func signTargets(_ product: Product) async throws {
        for target in product.targets {
            if try target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                let bundle = Bundle(url: target)
                guard let executable = bundle?.executableURL,
                      executable.resolvingSymlinksInPath().path.hasPrefix(target.resolvingSymlinksInPath().path + "/") else {
                    throw HostSettingsError("Invalid executable in the release bundle.")
                }
            }
            var args = ["--force", "--timestamp", "--sign", identity]
            if !product.isDiskImage { args += ["--options", "runtime", "--preserve-metadata=identifier,entitlements"] }
            try await run("/usr/bin/codesign", args + [target.path], step: "Code signing")
            try await run("/usr/bin/codesign", ["--verify", "--strict", target.path], step: "Signature verification")
        }
    }

    func sign(_ input: URL, before: @MainActor @Sendable (ReleaseSigningStep) async throws -> Void) async throws -> URL {
        let product = try Self.unpack(input, into: root.appending(path: "product"))
        try FileManager.default.removeItem(at: input)
        let image = product.isDiskImage
        let app = product.url.pathExtension.lowercased() == "app"
        try await before(.sign)
        try await signTargets(product)

        let zip = root.appending(path: "release.zip")
        func package() async throws {
            let folder = try product.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            let args = ["-c", "-k"] + (folder ? ["--keepParent"] : []) + [product.url.path, zip.path]
            try await run("/usr/bin/ditto", args, step: "Create ZIP")
        }
        if !image { try await package() }
        let submission = image ? product.url : zip
        try await before(.notarize)
        let response = try await notarize(submission)
        struct Submission: Decodable { let status, id: String }
        let result = try JSONDecoder().decode(Submission.self, from: response)
        guard result.status == "Accepted" else { throw HostSettingsError("Apple did not accept submission \(result.id).") }
        if image || app {
            try await run("/usr/bin/xcrun", ["stapler", "staple", product.url.path], step: "Stapling")
            if app {
                try FileManager.default.removeItem(at: zip)
                try await before(.repackage)
                try await package()
            }
        }
        return submission
    }
}
