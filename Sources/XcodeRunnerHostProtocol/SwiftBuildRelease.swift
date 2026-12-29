import CryptoKit
import Darwin
import Foundation
import Subprocess
import Synchronization

/// The coordinator pins a release once. Runners and disposable guests never resolve "latest".
package struct SwiftBuildRelease: Codable, Equatable, Sendable {
    private static let archiveName = "custom-xcode-build-service-darwin-arm64.tar.gz"
    package let version: String
    package let digest: Data
    private static let publication = Mutex(())

    package init(version: String, archive: Data, expectedDigest: String) throws {
        self.version = version
        digest = Data(SHA256.hash(data: archive))
        guard expectedDigest == "sha256:" + hexDigest else {
            throw HostSettingsError("The Swift Build download does not match the release checksum.")
        }
    }

    package var hexDigest: String { digest.map { String(format: "%02x", $0) }.joined() }
    private func folder(in root: URL) -> URL {
        root.appending(path: "JobDefaults/SwiftBuild/sha256-" + hexDigest)
    }

    private static let bundle = "libexec/swift-build/SWBBuildService.bundle"
    private static let executablePath = bundle + "/SWBBuildServiceBundle"

    private static func executable(inPackage folder: URL) -> URL {
        folder.appending(path: executablePath)
    }

    package func executable(in root: URL) throws -> URL {
        let url = Self.executable(inPackage: folder(in: root))
        guard isInstalled(in: root) else {
            throw HostSettingsError("Swift Build \(version) is missing on this Mac. Sync job defaults from the coordinator.")
        }
        return url
    }

    // Status refreshes run frequently. A replacement or an in-place write changes the
    // file identity or change time, even when the caller preserves the modification date.
    private struct FileState: Codable, Equatable {
        let inode: ino_t
        let seconds: Int
        let nanoseconds: Int

        init(_ path: String) throws {
            var info = stat()
            guard lstat(path, &info) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            inode = info.st_ino
            seconds = info.st_ctimespec.tv_sec
            nanoseconds = info.st_ctimespec.tv_nsec
        }
    }

    private struct Receipt: Codable {
        let version: String
        let files: [String: FileState]
    }

    private static func recordInstallation(in folder: URL, version: String) throws {
        let prefix = folder.path + "/"
        let resources = try FileManager.default.subpathsOfDirectory(atPath: prefix + bundle)
        var receipt = [archiveName: try FileState(prefix + archiveName)]
        for resource in resources {
            let name = bundle + "/" + resource
            receipt[name] = try FileState(prefix + name)
        }
        try JSONEncoder().encode(Receipt(version: version, files: receipt))
            .write(to: folder.appending(component: "installed.json"))
    }

    package func isInstalled(in root: URL) -> Bool {
        let package = folder(in: root)
        let prefix = package.path + "/"
        guard let receipt = try? Data(contentsOf: package.appending(component: "installed.json")),
              let installed = try? JSONDecoder().decode(Receipt.self, from: receipt), installed.version == version,
              installed.files[Self.archiveName] != nil, installed.files[Self.executablePath] != nil,
              FileManager.default.isExecutableFile(atPath: prefix + Self.executablePath) else { return false }
        return installed.files.allSatisfy { name, state in
            (try? FileState(prefix + name)) == state
        }
    }

    package func configure(_ environment: inout [String: String], in root: URL) throws {
        environment["SWBBUILDSERVICE_PATH"] = try executable(in: root).path(percentEncoded: false)
        environment["XCODE_RUNNER_SWIFT_BUILD"] = version
    }

    package func archiveURL(in root: URL) -> URL {
        folder(in: root).appending(component: Self.archiveName)
    }

    package func archive(in root: URL) throws -> Data {
        let data = try Data(contentsOf: archiveURL(in: root))
        guard SHA256.hash(data: data).elementsEqual(digest) else {
            throw HostSettingsError("The saved Swift Build archive is damaged. Select \(version) again on the coordinator.")
        }
        return data
    }

    /// Package paths never change during a build, including while an administrator switches versions.
    @concurrent package func install(_ archive: Data, in root: URL) async throws {
        guard SHA256.hash(data: archive).elementsEqual(digest) else {
            throw HostSettingsError("The Swift Build package does not match the coordinator's checksum.")
        }
        if isInstalled(in: root) { return }

        let files = FileManager.default
        let destination = folder(in: root)
        let staging = destination.deletingLastPathComponent().appending(component: UUID().uuidString)
        try files.createDirectory(at: staging, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        do {
            let file = staging.appending(component: Self.archiveName)
            try archive.write(to: file)
            let result = try await Subprocess.run(
                .path("/usr/bin/tar"), arguments: ["-xzf", file.path, "-C", staging.path],
                output: .discarded, error: .string(limit: 4096)
            )
            guard result.terminationStatus.isSuccess else {
                throw HostSettingsError("Cannot unpack Swift Build \(version). \(result.standardError)")
            }
            struct Manifest: Decodable {
                let architecture: String
                let version: String
            }
            let manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: staging.appending(component: "manifest.json")))
            let executable = Self.executable(inPackage: staging)
            guard manifest.version == version, manifest.architecture == "arm64",
                  try executable.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true,
                  files.isExecutableFile(atPath: executable.path) else {
                throw HostSettingsError("The package does not contain Swift Build \(version) for Apple silicon.")
            }
            try Self.recordInstallation(in: staging, version: version)
            try Task.checkCancellation()
            // Two VM slots may finish unpacking the same release together.
            try Self.publication.withLock { _ in
                if !files.fileExists(atPath: destination.path) {
                    try files.moveItem(at: staging, to: destination)
                } else if isInstalled(in: root) {
                    try files.removeItem(at: staging)
                } else {
                    _ = try files.replaceItemAt(destination, withItemAt: staging)
                }
            }
        } catch {
            let cause = error
            if files.fileExists(atPath: staging.path) {
                do { try files.removeItem(at: staging) }
                catch { throw HostSettingsError("\(cause.localizedDescription) Cleanup failed. \(error.localizedDescription)") }
            }
            throw cause
        }
    }
}
