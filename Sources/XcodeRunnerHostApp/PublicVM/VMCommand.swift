#if arch(arm64)
import ArgumentParser
import Foundation
import XcodeRunnerHostService
import XcodeRunnerVM

@available(macOS 27, *)
struct VMCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "vm", abstract: "Prepare and verify isolated public runners on this Mac.",
        subcommands: [Install.self, Provision.self, Seed.self, Verify.self, Attach.self, Serve.self, Agent.self]
    )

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
        @MainActor func run() async throws {
            try await options.perform { image in try await image.install(from: URL(filePath: restoreImage)) }
        }
    }

    struct Provision: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Boot the trusted image for first-time setup.")
        @OptionGroup var options: Options
        @Option var tools: String
        @Option var passwordFile: String
        @MainActor func run() async throws {
            let password = try String(contentsOf: URL(filePath: passwordFile), encoding: .utf8).trimmingCharacters(in: .newlines)
            try await options.perform { image in try await image.provision(tools: URL(filePath: tools), password: password) }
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
        static let configuration = CommandConfiguration(abstract: "Verify and attach a VM template to this Mac. New hosts start with public jobs off.")
        @OptionGroup var options: Options
        @Option(help: "Keep a dedicated installation restricted to this repository ID.") var repositoryID: Int?
        @Flag(help: "Import a stopped VM-only service, keeping its VM count and disabling all native slots.") var adopt = false

        @MainActor func run() async throws {
            try await VMDeployment.attach(URL(filePath: options.image, directoryHint: .isDirectory), repositoryID: repositoryID, adopt: adopt)
        }
    }

    struct Serve: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Accept public Actions jobs on a dedicated paired Mac until interrupted.")
        @OptionGroup var options: Options
        @Option(help: "Pin this service to one selected public repository.") var repositoryID: Int?
        @Flag(help: "Serve the public repositories selected on the paired host.") var selectedRepositories = false

        func validate() throws {
            guard (repositoryID != nil) != selectedRepositories else {
                throw ValidationError("Pass either --selected-repositories or --repository-id ID.")
            }
        }

        @MainActor func run() async throws {
            try await VMImage.serve(initial: URL(filePath: options.image, directoryHint: .isDirectory), repositoryID: repositoryID)
        }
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
