import CryptoKit
import Foundation
import Security
import Subprocess
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

extension ReleaseIdentity {
    // Xcode discovers identities through the user search list. SecKeychainDelete
    // also updates that list, so serialize it with additions from overlapping jobs.
    private static let searchList = Mutex<Void>(())

    static func includeInSearchList(_ keychain: SecKeychain) throws {
        try searchList.withLock { _ in
            var result: CFArray?
            let read = SecKeychainCopyDomainSearchList(.user, &result)
            guard read == errSecSuccess, var list = result as? [SecKeychain] else {
                throw HostSettingsError("Could not read the Keychain search list (OSStatus \(read)).")
            }
            guard !list.contains(keychain) else { return }
            list.append(keychain)
            let status = SecKeychainSetDomainSearchList(.user, list as CFArray)
            guard status == errSecSuccess else {
                throw HostSettingsError("Could not make the development identity available to Xcode (OSStatus \(status)).")
            }
        }
    }

    // codesign --keychain requires a file-based keychain. macOS exposes its per-tool
    // access list through the legacy Security APIs, not the data protection keychain.
    @concurrent func withSigningKeychain(in directory: URL, forXcode: Bool = false, perform: @Sendable (URL) async throws -> Void) async throws {
        try await Self.withTemporaryKeychain(in: directory, forXcode: forXcode) { path, keychain in
            var tool: SecTrustedApplication?
            try Self.check(SecTrustedApplicationCreateFromPath("/usr/bin/codesign", &tool), "configure")
            guard let tool else { throw HostSettingsError("Could not identify codesign.") }
            var access: SecAccess?
            try Self.check(SecAccessCreate("XcodeHomeCloud signing" as CFString, [tool] as CFArray, &access), "configure")
            guard let access else { throw HostSettingsError("Could not restrict access to codesign.") }
            let options: [CFString: Any] = [kSecImportExportKeychain: keychain, kSecImportExportAccess: access,
                                            kSecImportExportPassphrase: password]
            var items: CFArray?
            try Self.check(SecPKCS12Import(data as CFData, options as CFDictionary, &items), "populate")
            try Task.checkCancellation()
            if forXcode { try Self.includeInSearchList(keychain) }
            try await perform(path)
        }
    }

    // SecItemExport needs a file-backed identity. Rewrap a supplied archive
    // on the admin Mac so its original password never leaves registration.
    @concurrent static func transfer(_ data: Data, password: String, in directory: URL) async throws -> Self {
        try await withTemporaryKeychain(in: directory, forXcode: false) { _, keychain in
            let options: [CFString: Any] = [kSecImportExportKeychain: keychain, kSecImportExportPassphrase: password]
            var items: CFArray?
            let status = SecPKCS12Import(data as CFData, options as CFDictionary, &items)
            guard status == errSecSuccess, let list = items as? [[String: Any]], list.count == 1,
                  let item = list.first?[kSecImportItemIdentity as String],
                  CFGetTypeID(item as CFTypeRef) == SecIdentityGetTypeID() else {
                throw HostSettingsError("Check the .p12 password and signing identity (OSStatus \(status)).")
            }
            try Task.checkCancellation()
            return try export(item as! SecIdentity)
        }
    }

    @concurrent static func development(certificate: Data, privateKey: Data, in directory: URL = .temporaryDirectory) async throws -> Self {
        try await DevelopmentIdentity.withRegistration(in: directory) { folder in
            try await withTemporaryKeychain(in: folder, forXcode: false) { _, keychain in
                guard let leaf = SecCertificateCreateWithData(nil, certificate as CFData) else {
                    throw HostSettingsError("Apple returned an invalid development certificate.")
                }
                var format = SecExternalFormat.formatOpenSSL
                var kind = SecExternalItemType.itemTypePrivateKey
                try check(SecItemImport(privateKey as CFData, nil, &format, &kind, [], nil, keychain, nil), "populate")
                try check(SecCertificateAddToKeychain(leaf, keychain), "populate")
                var identity: SecIdentity?
                try check(SecIdentityCreateWithCertificate(keychain, leaf, &identity), "match")
                guard let identity else { throw HostSettingsError("The issued certificate does not match the signing request.") }
                return try export(identity)
            }
        }
    }

    private static func check(_ status: OSStatus, _ operation: String) throws {
        guard status == errSecSuccess else {
            throw HostSettingsError("Could not \(operation) the temporary signing keychain (OSStatus \(status)).")
        }
    }

    private static func withTemporaryKeychain<Value: Sendable>(
        in directory: URL, forXcode: Bool, perform: @Sendable (URL, SecKeychain) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let path = directory.appending(path: UUID().uuidString + ".keychain-db")
        let secret = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0).base64EncodedString() }
        var created: SecKeychain?
        try check(secret.withCString { SecKeychainCreate(path.path, UInt32(secret.utf8.count), $0, false, nil, &created) }, "create")
        guard let keychain = created else { throw HostSettingsError("Missing temporary signing keychain.") }
        let result: Result<Value, any Error>
        do {
            if forXcode {
                // A clean build can spend several minutes compiling before the
                // first signature. The job owns the unlock and deletion lifetime.
                var settings = SecKeychainSettings(version: UInt32(SEC_KEYCHAIN_SETTINGS_VERS1),
                                                   lockOnSleep: false, useLockInterval: false, lockInterval: UInt32(Int32.max))
                try check(SecKeychainSetSettings(keychain, &settings), "configure")
            }
            result = .success(try await perform(path, keychain))
        } catch { result = .failure(error) }
        // Security calls remain synchronous even after cancellation.
        do { try deleteTemporaryKeychain(keychain) }
        catch {
            var message = error.localizedDescription
            if case .failure(let failure) = result { message = failure.localizedDescription + " " + message }
            if forXcode { throw DevelopmentSigning.CleanupFailure(items: [path], message: message) }
            throw HostSettingsError(message)
        }
        return try result.get()
    }

    static func recoverTemporaryKeychain(_ file: URL) throws {
        guard file.pathExtension == "keychain-db", UUID(uuidString: file.deletingPathExtension().lastPathComponent) != nil,
              try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { return }
        var keychain: SecKeychain?
        let status = SecKeychainOpen(file.path, &keychain)
        guard status == errSecSuccess, let keychain else {
            throw HostSettingsError("Could not open a temporary signing keychain (OSStatus \(status)).")
        }
        try deleteTemporaryKeychain(keychain)
    }

    static func deleteTemporaryKeychain(_ keychain: SecKeychain) throws {
        let lock = SecKeychainLock(keychain)
        let status = searchList.withLock { _ in SecKeychainDelete(keychain) }
        guard status == errSecSuccess else {
            let extra = lock == errSecSuccess ? "" : " Lock failed (OSStatus \(lock))."
            throw HostSettingsError("Could not delete the temporary signing keychain (OSStatus \(status))." + extra)
        }
    }

    @concurrent func checkSigning(selector: String) async throws {
        let files = FileManager.default
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        var failure: (any Error)?
        do {
            let sample = directory.appending(path: "check")
            try files.copyItem(at: URL(filePath: "/usr/bin/true"), to: sample)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sample.path)
            try await withSigningKeychain(in: directory) { keychain in
                try await Self.codesign(sample, selector: selector, keychain: keychain, dryRun: true)
            }
        } catch { failure = error }
        do { try files.removeItem(at: directory) }
        catch {
            let original = failure.map { "\($0.localizedDescription) " } ?? ""
            throw HostSettingsError(original + "Could not clean up the signing check. \(error.localizedDescription)")
        }
        if let failure { throw failure }
    }

    static func codesign(_ target: URL, selector: String, keychain: URL, image: Bool = false,
                         dryRun: Bool = false, lease: Int32? = nil) async throws {
        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try Task.checkCancellation()
                var args = ["--force", "--keychain", keychain.path, "--sign", selector]
                args += dryRun ? ["--dryrun", "--timestamp=none"] : ["--timestamp"]
                if image { args.append("--preserve-metadata=identifier") }
                else { args += ["--options", "runtime", "--preserve-metadata=identifier,entitlements"] }
                var options = PlatformOptions()
                if let lease { options.inheritHostDescriptors(lease) }
                let result = try await Subprocess.run(.path("/usr/bin/codesign"), arguments: .init(args + [target.path]),
                    environment: .custom(["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
                    workingDirectory: .init(keychain.deletingLastPathComponent().path), platformOptions: options,
                    output: .discarded, error: .discarded)
                guard result.terminationStatus.isSuccess else {
                    throw HostSettingsError("Code signing failed on the coordinator (\(result.terminationStatus)). Check the Developer ID certificate chain and run Prepare and Test Signing.")
                }
            }
            group.addTask {
                try await Task.sleep(for: .seconds(90))
                throw HostSettingsError("Code signing timed out. Run Prepare and Test Signing on the coordinator and check the timestamp service.")
            }
            defer { group.cancelAll() }
            try await group.next()
        }
    }
}

package enum ReleaseSigningProgress: Sendable {
    case identity(String)
    case signed
    case notarization(UUID, accepted: Bool)
}

package enum ReleaseSigningStep: Equatable, Sendable {
    case sign, notarize, repackage
}

package struct SignedRelease: Sendable {
    package let file: URL
    package let submissionID: UUID
    package let certificateSHA1: String
}

/// Only file contents and relative names cross the job boundary. The coordinator never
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
        options.inheritHostDescriptors(lease)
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
                throw HostSettingsError("The release product does not fit on the coordinator’s build volume.")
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
    // belongs to this submission only and closes even if the coordinator is terminated.
    private func notaryTool(_ arguments: [String]) async throws -> Data {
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
            arguments: .init(["notarytool"] + arguments + ["--key", "/dev/fd/0", "--key-id", keyID,
                                                           "--issuer", issuer.uuidString]),
            environment: .custom(["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
            workingDirectory: .init(root.path), platformOptions: options, input: .fileDescriptor(.init(rawValue: fd), closeAfterSpawningProcess: false),
            output: .bytes(limit: 1024 * 1024), error: .discarded)
        guard result.terminationStatus.isSuccess else { throw HostSettingsError("Notarization failed on the coordinator.") }
        return Data(result.standardOutput)
    }

    static func verifyNotaryLog(_ data: Data, submissionID: UUID, image: URL) throws {
        struct Log: Decodable {
            let jobId: UUID
            let status, sha256: String
        }
        let log = try JSONDecoder().decode(Log.self, from: data)
        let file = try FileHandle(forReadingFrom: image)
        defer { try? file.close() }
        var digest = SHA256()
        while let chunk = try file.read(upToCount: 1024 * 1024), !chunk.isEmpty {
            try Task.checkCancellation()
            digest.update(data: chunk)
        }
        let sha256 = digest.finalize().map { String(format: "%02x", $0) }.joined()
        guard log.jobId == submissionID, log.status == "Accepted", log.sha256.lowercased() == sha256 else {
            throw HostSettingsError("The notarization log does not match the submitted disk image (\(submissionID)).")
        }
    }

    private func run(_ executable: String, _ args: [String], step: String) async throws {
        try Task.checkCancellation()
        let result = try await Subprocess.run(.path(.init(executable)), arguments: .init(args),
            environment: .custom(["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]),
            workingDirectory: .init(root.path), platformOptions: options, output: .discarded, error: .discarded)
        guard result.terminationStatus.isSuccess else { throw HostSettingsError("\(step) failed on the coordinator (\(result.terminationStatus)).") }
    }

    func signTargets(_ product: Product, keychain: URL,
                     before: @MainActor @Sendable (ReleaseSigningStep) async throws -> Void) async throws {
        for target in product.targets {
            if try target.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true {
                let bundle = Bundle(url: target)
                guard let executable = bundle?.executableURL,
                      executable.resolvingSymlinksInPath().path.hasPrefix(target.resolvingSymlinksInPath().path + "/") else {
                    throw HostSettingsError("Invalid executable in the release bundle.")
                }
            }
            try await before(.sign)
            try await ReleaseIdentity.codesign(target, selector: identity, keychain: keychain, image: product.isDiskImage, lease: lease)
            try await run("/usr/bin/codesign", ["--verify", "--strict", target.path], step: "Signature verification")
        }
    }

    func sign(_ input: URL, using archive: ReleaseIdentity,
              progress: @MainActor @Sendable (ReleaseSigningProgress) -> Void = { _ in },
              before: @MainActor @Sendable (ReleaseSigningStep) async throws -> Void) async throws -> SignedRelease {
        let product = try Self.unpack(input, into: root.appending(path: "product"))
        try FileManager.default.removeItem(at: input)
        let image = product.isDiskImage
        let app = product.url.pathExtension.lowercased() == "app"
        try await before(.sign)
        try await archive.withSigningKeychain(in: root) { keychain in
            try await signTargets(product, keychain: keychain, before: before)
            await progress(.signed)
        }

        let zip = root.appending(path: "release.zip")
        func package() async throws {
            let folder = try product.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
            let args = ["-c", "-k"] + (folder ? ["--keepParent"] : []) + [product.url.path, zip.path]
            try await run("/usr/bin/ditto", args, step: "Create ZIP")
        }
        if !image { try await package() }
        let submission = image ? product.url : zip
        try await before(.notarize)
        let response = try await notaryTool(["submit", submission.path, "--wait", "--output-format", "json"])
        struct Submission: Decodable {
            let status: String
            let id: UUID
        }
        let result = try JSONDecoder().decode(Submission.self, from: response)
        await progress(.notarization(result.id, accepted: result.status == "Accepted"))
        guard result.status == "Accepted" else { throw HostSettingsError("Apple did not accept submission \(result.id).") }
        if image {
            // Stapling changes the bytes covered by Apple's submission digest.
            let log = root.appending(path: "notary-log.json")
            try await before(.notarize)
            _ = try await notaryTool(["log", result.id.uuidString.lowercased(), log.path])
            try Self.verifyNotaryLog(Data(contentsOf: log, options: .mappedIfSafe), submissionID: result.id, image: submission)
        }
        if image || app {
            try await run("/usr/bin/xcrun", ["stapler", "staple", product.url.path], step: "Stapling")
            if app {
                try FileManager.default.removeItem(at: zip)
                try await before(.repackage)
                try await package()
            }
        }
        return SignedRelease(file: submission, submissionID: result.id, certificateSHA1: identity)
    }
}
