import ArgumentParser
import Foundation
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

extension Host {
    struct InstallXcode: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "install-xcode",
            abstract: "Copy a local Xcode app to runner Macs over SSH and select it for jobs.",
            discussion: "Connect as the runner account. Each Mac installs the app under its original name in /Applications."
        )

        @Argument(help: "Path to the local Xcode.app bundle.") var application: String
        @Argument(help: "One or more SSH destinations, such as runner@build-mac.local.") var destinations: [String]
        @Flag(help: "Run Xcode’s first-launch setup if needed, installing components and accepting its license.")
        var runFirstLaunch = false
        @Flag(help: "Authorize the enrolled first-launch helper with sudo if setup is needed. This includes accepting the Xcode license.")
        var authorizeFirstLaunch = false
        @Option(help: "Install the Simulator runtime for this Xcode’s SDK. Repeat for iOS, watchOS, tvOS, or visionOS.",
                transform: { name in
                    guard let platform = SimulatorRuntimeVersion.Platform.allCases.first(where: {
                        $0.rawValue.caseInsensitiveCompare(name) == .orderedSame
                    }) else { throw ValidationError("Choose iOS, watchOS, tvOS, or visionOS.") }
                    return platform.rawValue
                })
        var platform: [String] = []

        func run() async throws {
            let app = URL(filePath: application, relativeTo: .currentDirectory()).standardizedFileURL
            guard app.pathExtension == "app", Bundle(url: app)?.bundleIdentifier == "com.apple.dt.Xcode" else {
                throw ValidationError("Choose an Xcode app bundle.")
            }
            struct Version: Decodable {
                let build: String
                enum CodingKeys: String, CodingKey { case build = "ProductBuildVersion" }
            }
            let build = try PropertyListDecoder().decode(
                Version.self, from: Data(contentsOf: app.appending(path: "Contents/version.plist"))
            ).build
            lazy var archive = Task { try await makeArchive(of: app) }
            var failures: [String] = []
            for host in destinations {
                do {
                    print("Checking \(host)…")
                    fflush(nil)
                    var status = try await contact(host, app: app, build: build, mode: "select")
                    if status == 42 { // The receiver needs the bundle.
                        let input = try await archive.value
                        print("Sending \(app.lastPathComponent) to \(host)…")
                        fflush(nil)
                        try input.seek(toOffset: 0)
                        status = try await contact(host, app: app, build: build, mode: "install", archive: input)
                    }
                    if status == 43 && authorizeFirstLaunch {
                        print("Authorizing Xcode setup on \(host)…")
                        fflush(nil)
                        try await authorizeSetup(on: host, app: app, build: build)
                        status = try await contact(host, app: app, build: build, mode: "finish")
                    }
                    guard status == 0 else { throw HostSettingsError("Installation exited with status \(status).") }
                    print("\(host): saved /Applications/\(app.lastPathComponent) (\(build)) as the job default.")
                } catch let error as SubprocessError {
                    failures.append("\(host): \(error)")
                } catch {
                    failures.append("\(host): \(error.localizedDescription)")
                }
            }
            if !failures.isEmpty { throw HostSettingsError(failures.joined(separator: "\n")) }
        }

        private func makeArchive(of app: URL) async throws -> FileHandle {
            // tmpfile unlinks the archive immediately, including for a command interrupted during transfer.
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

        private func contact(_ host: String, app: URL, build: String, mode: String, archive: FileHandle? = nil) async throws -> Int32 {
            // SSH passes this command through the account's login shell. Keep the script and paths
            // out of shell syntax, and leave stdin available for the archive.
            let receiver = Data(PackageResources.install_xcode_py).base64EncodedString()
            let setup = authorizeFirstLaunch ? "admin" : runFirstLaunch ? "setup" : "check"
            let options = try JSONEncoder().encode([mode, app.lastPathComponent, build, setup] + platform).base64EncodedString()
            let command = "python3 -c 'import base64,sys; exec(base64.b64decode(sys.argv.pop(1)))' \(receiver) \(options)"
            return try await run("/usr/bin/ssh", ["-T", "--", host, command], input: archive)
        }

        private func authorizeSetup(on host: String, app: URL, build: String) async throws {
            // Only the helper enrolled by the Mac's administrator runs under sudo.
            let interactive = isatty(STDIN_FILENO) == 1
            let name = Data(app.lastPathComponent.utf8).base64EncodedString()
            let version = Data(build.utf8).base64EncodedString()
            let helper = "/Library/PrivilegedHelperTools/lynnpd.xcodehomerunner.first-launch"
            let command = "/usr/bin/sudo -H \(interactive ? "" : "-n ")-- \(helper) \(name) \(version)"
            let status = try await run("/usr/bin/ssh", [interactive ? "-t" : "-T", "--", host, command],
                                       input: interactive ? .standardInput : nil)
            guard status == 0 else {
                let prompt = interactive ? "" : " Run from a terminal if sudo requires a password."
                throw HostSettingsError("Administrator setup exited with status \(status).\(prompt)")
            }
        }

        private func run(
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
            } else {
                try await spawn(.none)
            }
            switch status {
            case .exited(let code): return code
            case .signaled(let signal): return 128 + signal
            }
        }
    }
}
