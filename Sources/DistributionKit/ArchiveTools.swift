import ArtifactStoreKit
import Foundation
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// The runner creates the archive without a distribution identity. Only the coordinator exports and uploads it.
package struct ArchiveTools {
    let root: URL
    let developer: String?
    let lease: Int32
    var archiveURL: URL { root.appending(path: "App.xcarchive") }
    var options: URL { root.appending(path: "ExportOptions.plist") }

    package init(root: URL, developer: String?, lease: Int32) {
        self.root = root
        self.developer = developer
        self.lease = lease
    }

    private enum Command {
        case archiveFiles
        case build(slot: Int32, service: URL?)
        case upload(key: Int32)
        case standard

        var isArchiveStep: Bool {
            switch self {
            case .archiveFiles, .build: true
            case .upload, .standard: false
            }
        }
    }

    private func command(_ executable: String, _ arguments: [String], step: String, kind: Command = .standard,
                         capture: Bool = false) async throws -> String {
        if kind.isArchiveStep { try Task.checkCancellation() }
        let log = root.appending(path: "build.log")
        let fd = open(log.path, (kind.isArchiveStep ? O_RDWR : O_WRONLY) | O_TRUNC | O_CREAT | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(fd) }
        var environment = ["HOME": NSHomeDirectory(), "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "GIT_TERMINAL_PROMPT": "0"]
        environment = try HostExecutionContext(operationLease: lease).adding(to: environment)
        if let developer { environment["DEVELOPER_DIR"] = developer }
        var platform = PlatformOptions()
        let slot: Int32?
        switch kind {
        case .build(let descriptor, let service):
            slot = descriptor
            if let service { environment["SWBBUILDSERVICE_PATH"] = service.path(percentEncoded: false) }
            platform.inheritHostDescriptors(lease)
        case .upload(let key):
            slot = nil
            platform.inheritHostDescriptors(lease, key)
        case .archiveFiles, .standard:
            slot = nil
            platform.inheritHostDescriptors(lease)
        }
        if kind.isArchiveStep {
            platform.createSession = true
            platform.teardownSequence = [.send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero)]
        }
        let tool = Subprocess.Configuration(executable: .path(.init(executable)), arguments: .init(arguments),
            environment: .custom(Dictionary(uniqueKeysWithValues: environment.map { (Environment.Key(stringLiteral: $0.key), $0.value) })),
            workingDirectory: .init(root.path), platformOptions: platform)
        let process = try await tool.run(inheritingSlot: slot, input: .none,
            output: .fileDescriptor(.init(rawValue: fd), closeAfterSpawningProcess: false),
            error: .fileDescriptor(.init(rawValue: fd), closeAfterSpawningProcess: false)) { _ in }
        guard process.terminationStatus.isSuccess else {
            let message = "\(step) failed (\(process.terminationStatus)). Check the \(NSUserName()) account’s Xcode and signing settings."
            guard kind.isArchiveStep, !Task.isCancelled else { throw HostSettingsError(message) }
            var failure = ArchiveFailure(HostSettingsError(message))
            do {
                failure.output = try Self.output(of: step, from: FileHandle(fileDescriptor: fd, closeOnDealloc: false))
            } catch {
                throw HostSettingsError("\(message) Could not read the output. \(error.localizedDescription)")
            }
            throw failure
        }
        return capture ? try String(contentsOf: log, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) : ""
    }

    // Snapshot the failed command's own descriptor before the workspace is cleaned up.
    private static func output(of step: String, from log: FileHandle) throws -> ArchiveOutput? {
        let limit: UInt64 = 64 * 1024
        let length = try log.seekToEnd()
        let truncated = length > limit
        try log.seek(toOffset: truncated ? length - limit : 0)
        guard var bytes = try log.read(upToCount: Int(limit)) else { return nil }
        if truncated {
            // The missing prefix could contain the credential name used for masking.
            guard let newline = bytes.firstIndex(of: UInt8(ascii: "\n")) else { return nil }
            bytes.removeSubrange(...newline)
        }
        guard !bytes.isEmpty else { return nil }
        var text = String(decoding: bytes, as: UTF8.self)
        // Build scripts can print credentials even with the shell environment hidden.
        text = text.replacingOccurrences(
            of: #"(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----.*?(?:-----END [A-Z ]*PRIVATE KEY-----|\z)"#,
            with: "***", options: .regularExpression)
        if truncated, let end = text.range(of: #"-----END [A-Z ]*PRIVATE KEY-----"#, options: .regularExpression) {
            text.replaceSubrange(..<end.upperBound, with: "***")
        }
        // Mask credentials in assignments and command options while keeping diagnostics like "unexpected token".
        let credentialName = #"[\w-]*(?:token|password|secret|authorization|(?:api|access)[_-]?key)[\w-]*["']?"#
        let assignment = #"(?<![\w-])\#(credentialName)\h*\\?[=:]\h*\S"#
        let argument = #"(?:^|\h)["']?-\#(credentialName)\h+\S"#
        text = text.replacingOccurrences(
            of: #"(?im)^.*(?:bearer\s+|\#(assignment)|\#(argument)|https?://[^\s/]+@|gh[pousr]_|github_pat_).*$"#,
            with: "***", options: .regularExpression)
        return ArchiveOutput(step: step, truncated: truncated, text: text)
    }

    static func buildArguments(_ job: ArchiveJob, source: URL, root: URL) throws -> [String] {
        let project = source.appending(path: job.project).resolvingSymlinksInPath().standardizedFileURL
        guard project.path.hasPrefix(source.resolvingSymlinksInPath().standardizedFileURL.path + "/"),
              job.project.hasSuffix(".xcworkspace") || job.project.hasSuffix(".xcodeproj"),
              !job.scheme.isEmpty, !job.scheme.hasPrefix("-") else {
            throw HostSettingsError("The project and shared scheme must belong to the release checkout.")
        }
        return ["archive", job.project.hasSuffix(".xcworkspace") ? "-workspace" : "-project", project.path,
                "-scheme", job.scheme, "-configuration", "Release", "-destination", "generic/platform=iOS", "-hideShellScriptEnvironment",
                "-archivePath", root.appending(path: "App.xcarchive").path, "-derivedDataPath", root.appending(path: "DerivedData").path,
                "DEVELOPMENT_TEAM=\(job.team)", "CODE_SIGNING_ALLOWED=NO", "CURRENT_PROJECT_VERSION=\(job.number)"]
    }

    package func archive(_ job: ArchiveJob, source: URL, zip: URL, slot: Int32, xcodebuild: String = "/usr/bin/xcodebuild",
                         buildService: URL? = nil) async throws {
        let checkout = root.appending(path: "Source")
        try FileManager.default.createDirectory(at: checkout, withIntermediateDirectories: false)
        _ = try await command("/usr/bin/tar", ["-xzf", source.path, "-C", checkout.path, "--strip-components", "1"], step: "Open checkout", kind: .archiveFiles)
        let args = try Self.buildArguments(job, source: checkout, root: root)
        _ = try await command(xcodebuild, args, step: "Archive", kind: .build(slot: slot, service: buildService))
        try await verify(job, applications: archiveURL.appending(path: "Products/Applications"), signed: false)
        _ = try await command("/usr/bin/ditto", ["-c", "-k", "--keepParent", archiveURL.path, zip.path], step: "Save archive", kind: .archiveFiles)
    }

    func verify(_ job: ArchiveJob, applications: URL, signed: Bool) async throws {
        let apps = try FileManager.default.contentsOfDirectory(at: applications, includingPropertiesForKeys: nil).filter { $0.pathExtension == "app" }
        guard apps.count == 1, let app = apps.first else { throw HostSettingsError("Expected one iOS app in this archive.") }
        if signed { _ = try await command("/usr/bin/codesign", ["--verify", "--deep", "--strict", app.path], step: "Verify code signature") }
        let fm = FileManager.default
        var failed: (any Error)?
        guard let contents = fm.enumerator(at: app, includingPropertiesForKeys: nil, errorHandler: { _, error in
            failed = error
            return false
        }) else { throw CocoaError(.fileReadUnknown) }
        let bundles = [app] + contents.compactMap { $0 as? URL }.filter { ["appex", "app"].contains($0.pathExtension) }
        if let failed { throw failed }
        for bundle in bundles {
            let info = try Data(contentsOf: bundle.appending(path: "Info.plist"))
            let plist = try PropertyListSerialization.propertyList(from: info, format: nil) as? [String: Any]
            guard let identifier = plist?["CFBundleIdentifier"] as? String, job.bundleIDs.contains(identifier),
                  bundle != app || (identifier == job.bundleID && plist?["DTPlatformName"] as? String == "iphoneos"),
                  plist?["CFBundleShortVersionString"] as? String == job.version,
                  plist?["CFBundleVersion"] as? String == String(job.number) else {
                throw HostSettingsError("Check the bundle IDs, platform, version and build number of the archived app and extensions.")
            }
            guard signed else { continue }
            let identity = try await command("/usr/bin/codesign", ["-d", "--verbose=2", bundle.path], step: "Verify team", capture: true)
            let lines = identity.split(separator: "\n")
            guard lines.contains("TeamIdentifier=\(job.team)"), lines.contains("Identifier=\(identifier)"),
                  lines.contains(where: { $0.hasPrefix("Authority=Apple Distribution:") }) else {
                throw HostSettingsError("The archive was not signed by the expected distribution team.")
            }
        }
    }

    static func exportOptions(_ plan: ArchivePlan) throws -> Data {
        guard plan.delivery != .archive else { throw HostSettingsError("Choose a TestFlight destination.") }
        return try PropertyListSerialization.data(fromPropertyList: [
            "method": "app-store-connect", "destination": "export", "teamID": plan.environment.teamID,
            "manageAppVersionAndBuildNumber": false, "testFlightInternalTestingOnly": plan.delivery == .internalOnly,
            "signingStyle": "manual", "signingCertificate": plan.environment.fingerprint, "provisioningProfiles": plan.environment.profiles
        ], format: .xml, options: 0)
    }

    func prepareUpload(_ plan: ArchivePlan, zip: URL,
                       authorize: @MainActor @Sendable () async throws -> Void) async throws -> URL {
        let input = root.appending(path: "Input")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: false)
        _ = try await command("/usr/bin/ditto", ["-x", "-k", zip.path, input.path], step: "Open archive")
        let archive = input.appending(path: "App.xcarchive")
        try await verify(ArchiveJob(plan), applications: archive.appending(path: "Products/Applications"), signed: false)
        try Self.exportOptions(plan).write(to: options, options: .withoutOverwriting)
        let output = root.appending(path: "Export")
        try await authorize()
        _ = try await command("/usr/bin/xcodebuild", ["-exportArchive", "-archivePath", archive.path,
            "-exportOptionsPlist", options.path, "-exportPath", output.path], step: "Sign and export")
        let packages = try FileManager.default.contentsOfDirectory(at: output, includingPropertiesForKeys: nil).filter { $0.pathExtension == "ipa" }
        guard packages.count == 1, let ipa = packages.first else { throw HostSettingsError("Expected a single signed iOS package.") }
        let check = root.appending(path: "Check")
        _ = try await command("/usr/bin/ditto", ["-x", "-k", ipa.path, check.path], step: "Read signed app")
        try await verify(ArchiveJob(plan), applications: check.appending(path: "Payload"), signed: true)
        return ipa
    }

    @MainActor func upload(_ ipa: URL, credentials: StoreCredentials, willSend: @MainActor () async throws -> Void) async throws {
        // altool accepts a descriptor path. Unlink the file before putting key bytes in it, including on crash.
        let key = try Self.authenticationFile(credentials.pem)
        defer { try? key.close() }
        try await willSend()
        _ = try await command("/usr/bin/xcrun", ["altool", "--upload-package", ipa.path,
            "--p8-file-path", "/dev/fd/\(key.fileDescriptor)", "--api-key", credentials.key,
            "--api-issuer", credentials.issuer.uuidString.lowercased()], step: "Upload", kind: .upload(key: key.fileDescriptor))
    }

    static func authenticationFile(_ data: Data) throws -> FileHandle {
        var name = Array(URL.temporaryDirectory.appending(path: "xhr-upload-XXXXXX").path.utf8CString)
        let fd = mkstemp(&name)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        guard unlink(name) == 0, fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        try handle.write(contentsOf: data)
        try handle.seek(toOffset: 0)
        return handle
    }
}

extension ArchiveTools {
    @concurrent private static func copyArchive(_ file: URL, to copy: URL, expected: String) async throws {
        try FileManager.default.copyItem(at: file, to: copy)
        guard try await ArtifactStore.digest(copy) == expected else { throw HostSettingsError("Archive changed before signing.") }
    }

    @MainActor
    package func deliver(_ plan: ArchivePlan, archive: URL, digest: String, store: AppStoreConnect,
                         willSend: BeginTransfer) async throws {
        try store.requireUpload(for: plan.environment)
        let copy = root.appending(path: "Archive.zip")
        try await Self.copyArchive(archive, to: copy, expected: digest)
        let package = try await prepareUpload(plan, zip: copy, authorize: store.authorize)
        try Task.checkCancellation()
        guard try await store.status(plan) == nil else { throw HostSettingsError("The build is already on App Store Connect.") }
        try await store.authorize()
        try await upload(package, credentials: store.credentials) {
            try await willSend(store.authorize)
        }
    }
}
