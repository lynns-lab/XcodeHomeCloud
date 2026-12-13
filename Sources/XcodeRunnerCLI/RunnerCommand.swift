import ArgumentParser
import Foundation
import XcodeRunnerHostSupport
import XcodeRunnerSkill

/// The CLI's entry point. Each `xcode-runner` executable calls `main()` from its `main.swift`.
public enum RunnerCommandLine {
    public static func main() async {
        do { await RunnerCommand.main(try BuildOptions.commandArguments(Array(CommandLine.arguments.dropFirst()))) }
        catch { RunnerCommand.exit(withError: error) }
    }
}

struct RunnerCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcode-runner",
        abstract: "Build and test a checkout on a paired Mac or locally.",
        discussion: """
            xcode-runner -workspace App.xcworkspace -scheme App test
            xcode-runner test --package . -scheme MyLibrary -only-testing:MyLibraryTests

            The bundled CLI sends the working tree, including uncommitted edits, to your paired host. \
            Use --local to stay on this Mac. Logs and result bundles go to XcodeRunnerOutput by default.
            """,
        version: version,
        subcommands: [InstallSkill.self, Build.self, BuildForTesting.self, Test.self, TestWithoutBuilding.self, Workflow.self, Pool.self, Host.self, SettingsMCP.self]
    )

    private static var version: String {
        guard let build = BuildProvenance.current else { return "xcode-runner (build provenance unknown)" }
        let commit = build.sourceCommit ?? "unknown"
        let dirty = build.hasUncommittedChanges == true ? " (uncommitted changes)" : ""
        return "xcode-runner \(commit)\(dirty), built \(build.builtAt)"
    }
}

struct Workflow: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Run a GitHub Actions workflow with the current checkout on a paired runner.",
        subcommands: [Run.self]
    )

    struct Run: AsyncParsableCommand {
        @Argument(help: "Workflow YAML, relative to the current directory.") var file: String
        @Option(help: "GitHub event to simulate.") var event = "workflow_dispatch"
        @Option(help: "Target branch for a pull request event (defaults to origin’s default branch).") var base: String?
        @Option(help: "Where this Mac receives the workflow log and artifacts.") var outputDirectory = "XcodeRunnerOutput"

        @Option(help: "Use the managing Mac’s secrets and variables for this trusted private checkout (OWNER/REPO).")
        var repositoryEnvironment: String?
        @Flag(help: "Print a compact JSON result with the job outcomes and local artifact paths.") var json = false
        @Flag(help: "Stream every workflow step to the terminal.") var verbose = false

        func run() throws {
            guard !(json && verbose) else { throw ValidationError("Choose --json or --verbose.") }
            guard let app = HostApp.executable() else {
                throw ValidationError("Workflow runs need the CLI inside the paired XcodeHomeRunner.app.")
            }
            let repositoryOptions = repositoryEnvironment.map { ["--repository-environment=" + $0] } ?? []
            try HostApp.replaceProcess(with: [
                app.path(percentEncoded: false), "--run-on-host", "--output-directory",
                URL(filePath: outputDirectory).standardizedFileURL.path(percentEncoded: false),
            ] + repositoryOptions + ["--", "workflow", file, event, base ?? "", json ? "json" : (verbose ? "verbose" : "concise"),
            ])
        }
    }
}
