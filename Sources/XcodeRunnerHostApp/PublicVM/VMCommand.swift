import ArgumentParser
import Foundation

struct VMCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vm", abstract: "Prepare and verify isolated public runners.",
        subcommands: [Setup.self] + localCommands
    )

    private static var localCommands: [any ParsableCommand.Type] {
        #if arch(arm64)
        if #available(macOS 27, *) {
            return [Install.self, Provision.self, Seed.self, Verify.self, Attach.self, Serve.self, AuthorizeRelease.self, Agent.self]
        }
        return [AuthorizeRelease.self, Agent.self]
        #else
        return []
        #endif
    }

    struct Setup: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Set up public VMs on a runner. The XcodeHomeRunner service must be running. Follow progress with xcode-runner host status. Public jobs stay off."
        )
        @OptionGroup var mac: MacOption
        @Option(help: "New image folder on the runner, or the trusted template folder with --existing.") var image: String?
        @Flag(help: "Verify and register a prepared template instead of creating one.") var existing = false
        @Option(help: "Path to the installed Xcode app on the runner.") var xcode: String?
        @Option(help: "Path to a macOS IPSW on the runner. By default the runner downloads macOS from Apple.") var restoreImage: String?
        @Option(name: .customLong("ios-runtime-build"), help: "Include an installed iOS Simulator build (for example, 24C64). Repeat for multiple builds.")
        var iOSRuntimeBuilds: [String] = []
        @Flag(help: "Authorize Xcode license acceptance inside the new guest.") var acceptGuestXcodeLicense = false
        @Flag(name: .customLong("accept-guest-macos-license"), help: "Authorize Setup Assistant to accept the macOS license in a macOS 26 guest.")
        var acceptGuestMacOSLicense = false

        func request() throws -> VMSetupRequest {
            if existing {
                guard let image, xcode == nil, restoreImage == nil, iOSRuntimeBuilds.isEmpty,
                      !acceptGuestXcodeLicense, !acceptGuestMacOSLicense else {
                    throw ValidationError("Use --existing with --image and no installation options.")
                }
                return .existing(directory: image)
            }
            guard let xcode, acceptGuestXcodeLicense else {
                throw ValidationError("To create a template, specify --xcode and --accept-guest-xcode-license.")
            }
            return .create(directory: image, xcode: xcode, restoreImage: restoreImage,
                           acceptGuestXcodeLicense: acceptGuestXcodeLicense, acceptGuestMacOSLicense: acceptGuestMacOSLicense,
                           iOSRuntimeBuilds: iOSRuntimeBuilds)
        }

        @MainActor func run() async throws {
            try await HostControl.perform(.prepareVM(request()), host: mac.destination(), mac: mac.mac)
        }
    }
}

#if arch(arm64)
import Virtualization
import XcodeRunnerHostService
import XcodeRunnerVM

@available(macOS 27, *)
extension VMCommand {
    struct Options: ParsableArguments {
        @Option(help: "Local directory for this runner image.") var image: String
        @MainActor func perform(_ body: @MainActor (VMImage) async throws -> Void) async throws {
            let image = try VMImage(root: URL(filePath: image, directoryHint: .isDirectory))
            try await body(image)
        }
    }

    struct Install: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Install macOS from an Apple restore image.")
        @OptionGroup var options: Options
        @Option var restoreImage: String
        @Option(name: .customLong("ios-runtime-build"), help: "Reserve space for an installed iOS Simulator build. Repeat for multiple builds.")
        var iOSRuntimeBuilds: [String] = []

        @MainActor func run() async throws {
            let bytes = try await VMDeployment.runtimeBytes(
                for: iOSRuntimeBuilds, developerDirectory: ProcessInfo.processInfo.environment["DEVELOPER_DIR"]
            )
            let restore = try await VZMacOSRestoreImage.image(from: URL(filePath: restoreImage))
            try await options.perform { image in try await image.install(from: restore, runtimeBytes: bytes) }
        }
    }

    struct Provision: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Boot the trusted image for first-time setup.")
        @OptionGroup var options: Options
        @Option var tools: String
        @Option(help: "File containing the builder password. macOS 26 Setup Assistant uses printable ASCII on a US keyboard.")
        var passwordFile: String
        @Flag(name: .customLong("accept-guest-macos-license"), help: "Authorize Setup Assistant to accept the macOS license in a macOS 26 guest.")
        var acceptGuestMacOSLicense = false

        @MainActor func run() async throws {
            let password = try String(contentsOf: URL(filePath: passwordFile), encoding: .utf8).trimmingCharacters(in: .newlines)
            try await options.perform { image in
                try await image.provision(tools: URL(filePath: tools), password: password) { machine in
                    try VMSetupAssistant.requireConsent(acceptGuestMacOSLicense)
                    try await VMSetupAssistant.run(machine, password: password)
                }
            }
        }
    }

    struct Seed: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Build the trusted compiler cache in a fresh guest.")
        @OptionGroup var options: Options
        @MainActor func run() async throws {
            try await options.perform { image in try await image.publishCache() }
        }
    }

    struct Verify: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Test two guests without registering a GitHub runner.")
        @OptionGroup var options: Options
        @MainActor func run() async throws {
            try await options.perform { image in try await VMWorker.verify(image) }
        }
    }

    struct Attach: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Verify and attach a VM template to this Mac. New runners start with public jobs off.")
        @OptionGroup var options: Options
        @Option(help: "Keep a dedicated installation restricted to this repository ID.") var repositoryID: Int?
        @Flag(help: "Import a stopped VM-only service, keeping its VM count and disabling all native slots.") var adopt = false

        @MainActor func run() async throws {
            try await VMDeployment.attach(URL(filePath: options.image, directoryHint: .isDirectory), repositoryID: repositoryID, adopt: adopt)
        }
    }

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Accept public Actions jobs on a dedicated runner paired with the manager until interrupted.")
        @OptionGroup var options: Options
        @Option(help: "Pin this service to one selected public repository.") var repositoryID: Int?
        @Flag(help: "Serve the public repositories selected on the paired manager.") var selectedRepositories = false

        func validate() throws {
            guard (repositoryID != nil) != selectedRepositories else {
                throw ValidationError("Pass either --selected-repositories or --repository-id ID.")
            }
        }

        @MainActor func run() async throws {
            try await VMImage.serve(initial: URL(filePath: options.image, directoryHint: .isDirectory), repositoryID: repositoryID)
        }
    }
}

extension VMCommand {
    struct AuthorizeRelease: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Request release network access for this GitHub Actions VM.")
        @Flag(help: "Request Apple signing and notarization access instead of GitHub release uploads.") var signing = false
        func run() async throws { try await VMGuest.authorizeRelease(signing: signing) }
    }

    struct Agent: AsyncParsableCommand {
        static let configuration = CommandConfiguration(shouldDisplay: false)
        @Flag var clock = false
        @Flag var workerStarted = false
        func run() async throws {
            if clock { try await VMGuest.syncTime() }
            else if workerStarted { try VMGuest.connect(to: VMWire.worker).close() }
            else { try await VMGuest.run() }
        }
    }
}
#endif
