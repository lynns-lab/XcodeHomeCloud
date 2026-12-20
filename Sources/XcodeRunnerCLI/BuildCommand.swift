import ArgumentParser
import Darwin
import Dispatch
import Foundation
import OSLog
import ParameterStoreKit
import RunnerBuildKit
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

protocol BuildActionCommand: AsyncParsableCommand {
    static var action: XcodeBuildAction { get }
    var options: BuildOptions { get }
}

extension BuildActionCommand {
    mutating func run() async throws {
        try await options.run(Self.action)
    }
}

struct Build: BuildActionCommand {
    static let configuration = CommandConfiguration(abstract: "Build an Xcode project, workspace, or package.", discussion: BuildOptions.usage)
    static let action = XcodeBuildAction.build
    @OptionGroup var options: BuildOptions
}

struct BuildForTesting: BuildActionCommand {
    static let configuration = CommandConfiguration(commandName: "build-for-testing", abstract: "Build test products for later execution.", discussion: BuildOptions.usage)
    static let action = XcodeBuildAction.buildForTesting
    @OptionGroup var options: BuildOptions
}

struct Test: BuildActionCommand {
    static let configuration = CommandConfiguration(abstract: "Build and run tests.", discussion: BuildOptions.usage)
    static let action = XcodeBuildAction.test
    @OptionGroup var options: BuildOptions
}

struct TestWithoutBuilding: BuildActionCommand {
    static let configuration = CommandConfiguration(commandName: "test-without-building", abstract: "Run tests locally from an existing DerivedData directory.", discussion: BuildOptions.usage)
    static let action = XcodeBuildAction.testWithoutBuilding
    @OptionGroup var options: BuildOptions
}

struct BuildOptions: ParsableArguments {
    static let usage = """
        Supply one workspace, project or package and a scheme. The action can come first or last. \
        Use a relative path for a remote checkout.

        xcode-runner -workspace App.xcworkspace -scheme App test
        xcode-runner test --package . -scheme Lib -only-testing:LibTests
        xcode-runner -project App.xcodeproj -scheme App build CODE_SIGNING_ALLOWED=NO

        Use -destination, -configuration and -testPlan as in xcodebuild. Pass other options after --. \
        Use --local for a custom DerivedData path or build service.
        """

    /// Keep option values together while moving the action and separating runner options from Xcode arguments.
    static func commandArguments(_ input: [String]) throws -> [String] {
        guard let first = input.first else { return input }
        if first == "-version" { return ["--version"] }
        if first.hasPrefix("--generate-completion-script") || first == "--experimental-dump-help" || first == "--help-hidden" {
            return input
        }
        guard XcodeBuildAction(rawValue: first) != nil || first.hasPrefix("-") || first.contains("=") else { return input }
        let aliases = [
            "-workspace": "--workspace", "-project": "--project", "-package": "--package",
            "-only-testing": "--only-testing", "-skip-testing": "--skip-testing",
            "-scheme": "--scheme", "-destination": "--destination", "-derivedDataPath": "--derived-data", "-xcconfig": "--xcconfig",
        ]
        let xcodeOptions: Set<String> = [
            "-configuration", "-sdk", "-arch", "-toolchain", "-jobs", "-destination-timeout",
            "-testPlan", "-only-test-configuration", "-skip-test-configuration",
            "-parallel-testing-enabled", "-parallel-testing-worker-count", "-maximum-parallel-testing-workers",
            "-enableCodeCoverage", "-enableAddressSanitizer", "-enableThreadSanitizer", "-enableUndefinedBehaviorSanitizer",
            "-test-iterations", "-scmProvider",
        ]
        let xcodeFlags: Set<String> = [
            "-quiet", "-verbose", "-parallelizeTargets", "-skipMacroValidation", "-skipPackagePluginValidation",
            "-disableAutomaticPackageResolution", "-onlyUsePackageVersionsFromResolvedFile", "-skipPackageUpdates",
            "-allowProvisioningUpdates", "-hideShellScriptEnvironment", "-retry-tests-on-failure",
        ]
        let runnerFlags: Set<String> = [
            "--local", "--fresh-simulator", "--cache-diagnostics", "--map-source-directory", "--no-map-source-directory",
        ]
        var action: XcodeBuildAction?
        var runner: [String] = []
        var xcode: [String] = []
        var arguments = input[...]
        while let word = arguments.popFirst() {
            if word == "--" {
                xcode += arguments
                break
            }
            if let next = XcodeBuildAction(rawValue: word) {
                guard action == nil else { throw ValidationError("Choose one build or test action per run.") }
                action = next
            } else if word == "-help" || word == "-h" || word == "--help" || word == "--version" {
                return (action.map { [$0.rawValue] } ?? []) + [word == "-help" ? "--help" : word]
            } else if aliases[word] != nil || xcodeOptions.contains(word) {
                guard let value = arguments.popFirst(), !value.hasPrefix("-") else {
                    throw ValidationError("Missing value for \(word).")
                }
                if let option = aliases[word] { runner += [option, value] }
                else { xcode += [word, value] }
            } else if word.hasPrefix("--") {
                runner.append(word)
                if !word.contains("="), !runnerFlags.contains(word), let value = arguments.popFirst() {
                    runner.append(value)
                }
            } else if word.hasPrefix("-only-testing:") || word.hasPrefix("-skip-testing:") || xcodeFlags.contains(word)
                        || (!word.hasPrefix("-") && word.contains("=")) {
                xcode.append(word)
            } else if word == "-resultBundlePath" {
                throw ValidationError("Use --output-directory to choose where each run saves its log and Results.xcresult.")
            } else if word.hasPrefix("-") {
                throw ValidationError("Unknown option '\(word)'. To pass it to xcodebuild, put it after --.")
            } else {
                throw ValidationError("Unexpected argument '\(word)'. Choose build, test, build-for-testing or test-without-building.")
            }
        }
        return [(action ?? .build).rawValue] + runner + (xcode.isEmpty ? [] : ["--"] + xcode)
    }

    @Option(help: "Workspace to build (-workspace).") var workspace: String?
    @Option(help: "Project to build (-project).") var project: String?
    @Option(help: "Swift package directory, such as the current directory (.).") var package: String?
    @Option(help: "Build configuration file relative to the checkout invocation directory (-xcconfig).")
    var xcconfig: String?
    @Option(help: "Include tests by identifier or @file (-only-testing).") var onlyTesting: [String] = []
    @Option(help: "Exclude tests by identifier or @file (-skip-testing).") var skipTesting: [String] = []
    @Option(help: "Shared Xcode scheme (-scheme).") var scheme: String
    @Option(name: .customLong("destination"), help: "Xcode destination (-destination). Repeat for multiple devices on one runner. Defaults to platform=macOS.")
    var destinations: [String] = []
    @Flag(help: "Run on this Mac even when using the CLI inside XcodeHomeRunner.app.")
    var local = false
    @Option(help: .hidden) var reservedSlot: Int32?
    @Option(help: "Parent folder for logs and result bundles.") var outputDirectory: String?
    @Option(help: "Include a path relative to the current directory in the remote checkout, even if Git ignores it. May be repeated.")
    var includePath: [String] = []
    @Option(help: "Use the manager’s secrets and variables for this trusted private checkout (OWNER/REPO).")
    var repositoryEnvironment: String?
    @Option(help: "Reuse a local DerivedData folder (-derivedDataPath).") var derivedData: String?
    @Option(help: "Xcode Contents/Developer directory on the executing Mac.") var developerDirectory: String?
    @Option(help: "Custom build service executable. Overrides the runner's saved selection.")
    var buildServicePath: String?
    @Option(help: "Shared compiler CAS directory; DerivedData remains isolated.")
    var compilationCache: String?
    @Flag(help: "Emit compilation cache diagnostic remarks.")
    var cacheDiagnostics = false
    @Flag(inversion: .prefixedNo, help: "Enable project and source mapping explicitly, or disable automatic checkout and package mapping with --no-map-source-directory.")
    var mapSourceDirectory: Bool?
    @Option(name: .customLong("prefix-mapping"), help: "Extra path=canonical-prefix mapping. May be repeated.")
    var prefixMappings: [String] = []
    @Option(help: "Runtime identifier for a Simulator reused between operations.")
    var simulatorRuntime: String?
    @Option(help: "Device type supported by --simulator-runtime.")
    var simulatorDeviceType: String?
    @Flag(help: "Create a separate Simulator and delete it after this operation. Requires the Simulator runtime and device type.")
    var freshSimulator = false
    @Option(help: "Local directory shared by every repository runner on this Mac.")
    var poolDirectory: String?
    @Option(name: .customLong("setting"), help: "A build setting in NAME=VALUE form. May be repeated.")
    var settings: [String] = []
    @Option(name: .customLong("environment"), help: "A child environment value in NAME=VALUE form. May be repeated.")
    var environment: [String] = []
    @Option(help: "Pass the runner's checkout root to the tests as this environment variable (without the TEST_RUNNER_ prefix).")
    var testSourceRootVariable: String?
    @Argument(parsing: .remaining, help: "Additional xcodebuild arguments after --.")
    var additionalArguments: [String] = []

    // The SDK supplies the first destination. Keep the others with the arguments used for workload selection.
    private var xcodeArguments: [String] {
        destinations.dropFirst().flatMap { ["-destination", $0] } + additionalArguments
    }

    func run(_ action: XcodeBuildAction) async throws {
        let requestedAt = Date()
        let processEnvironment = ProcessInfo.processInfo.environment
        let host = try HostInstallation.hostedConfiguration()
        if host == nil, !local, action != .testWithoutBuilding, HostApp.executable() != nil,
           ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] != "true" {
            try runRemotely(action)
        }
        guard repositoryEnvironment == nil else {
            throw ValidationError("--repository-environment requires a remote build or test from a paired dashboard.")
        }
        guard includePath.isEmpty else {
            throw ValidationError("--include-path requires a remote build or test from the dashboard.")
        }
        let sources: [XcodeBuildSource] = [
            workspace.map { .workspace(Self.url($0)) },
            project.map { .project(Self.url($0)) },
            package.map { .package(Self.url($0)) },
        ].compactMap { $0 }
        guard sources.count == 1, let source = sources.first else {
            throw ValidationError("Specify exactly one of --workspace, --project, or --package.")
        }
        let defaultOutput: URL?
        if host?.isWorkflow == true, processEnvironment["XCODE_RUNNER_PRIVATE_WORKFLOW"] == "1",
           let scratch = processEnvironment["XCODE_RUNNER_WORKFLOW_DIRECTORY"] {
            defaultOutput = Self.url(scratch)
        } else {
            defaultOutput = host?.storage.buildDirectory
        }
        var request = XcodeBuildRequest(
            source: source, scheme: scheme, destination: try requestedDestination(),
            outputDirectory: outputDirectory.map(Self.url) ?? defaultOutput ?? Self.url("XcodeRunnerOutput")
        )
        request.derivedDataDirectory = derivedData.map(Self.url)
        let dashboardCheckout = host == nil ? nil : processEnvironment["XCODE_RUNNER_DASHBOARD_CHECKOUT"]
        let isDashboardJob = dashboardCheckout != nil || host?.isWorkflow == true
        let dashboardNamespace = isDashboardJob ? processEnvironment["XCODE_RUNNER_DASHBOARD_CACHE_NAMESPACE"] : nil
        // The namespace isolates repositories. Remap paths within each namespace, including private dashboard checkouts.
        let publicCache = processEnvironment["XCODE_RUNNER_PUBLIC_CACHE"]
        let socket = processEnvironment["XCODE_RUNNER_CACHE_SOCKET"]
        let usesPublicCache = host == nil && publicCache != nil && (compilationCache == nil || compilationCache == publicCache)
        let usesRepositoryMapping = isDashboardJob ? dashboardNamespace != nil : host != nil || usesPublicCache
        let checkoutRoot: URL?
        if let dashboardCheckout {
            checkoutRoot = Self.url(dashboardCheckout)
        } else if let workspace = processEnvironment["GITHUB_WORKSPACE"].map(Self.url),
                  (usesRepositoryMapping && mapSourceDirectory == nil) || testSourceRootVariable != nil {
            checkoutRoot = try await Self.checkoutRoot(for: source, in: workspace)
        } else {
            checkoutRoot = nil
        }
        let cache: CompilationCache?
        if let compilationCache {
            cache = CompilationCache(directory: Self.url(compilationCache))
        } else if let host, let dashboardNamespace {
            cache = CompilationCache(directory: host.storage.compilationCacheDirectory, namespace: dashboardNamespace)
        } else if let host, host.isWorkflow {
            cache = CompilationCache(directory: host.storage.compilationCacheDirectory.appending(path: "remote"))
        } else if let host {
            guard let value = processEnvironment["GITHUB_REPOSITORY_ID"],
                  let identifier = Int(value), identifier > 0 else {
                throw ValidationError("GITHUB_REPOSITORY_ID must be a positive integer to select the runner's repository compilation cache.")
            }
            cache = CompilationCache(directory: host.storage.compilationCacheDirectory, namespace: String(identifier))
        } else if let publicCache {
            cache = CompilationCache(directory: Self.url(publicCache))
        } else {
            cache = nil
        }
        if var cache {
            if usesPublicCache || (host != nil && publicCache == nil && compilationCache == nil) {
                cache.serviceSocket = socket
            }
            cache.enablesDiagnosticRemarks = cacheDiagnostics
            cache.mapsSourceDirectory = mapSourceDirectory == true
            cache.keepsPackageSourcePaths = mapSourceDirectory == false
            if mapSourceDirectory == nil, usesRepositoryMapping {
                cache.repositoryRoot = checkoutRoot
            }
            cache.prefixMappings = try Self.assignments(prefixMappings).sorted(by: { $0.key < $1.key }).map {
                CompilationCache.PrefixMapping(
                    source: URL(filePath: $0.key, relativeTo: URL.currentDirectory()).absoluteURL,
                    replacement: $0.value
                )
            }
            request.compilationCache = cache
        } else if cacheDiagnostics || mapSourceDirectory == true || !prefixMappings.isEmpty {
            throw ValidationError("Specify --compilation-cache with cache diagnostics, source directory mapping, or prefix mappings.")
        }
        request.environment = try Self.assignments(environment)
        // The worker provides the same default Xcode as its routing labels. Workflow and CLI overrides
        // still apply, even if the manager's job defaults changed after it registered the labels.
        let pinsXcode = ProcessInfo.processInfo.environment["XCODE_RUNNER_GITHUB_XCODE_PINNED"] == "1"
        let explicitXcode = request.environment["DEVELOPER_DIR"]
        request.buildSettings = try Self.assignments(settings)
        // xcodebuild starts beside the project. Resolve the path here, after any checkout transfer.
        if let xcconfig { request.arguments = ["-xcconfig", Self.url(xcconfig).path(percentEncoded: false)] }
        for (option, filters) in [("-only-testing", onlyTesting), ("-skip-testing", skipTesting)] {
            for filter in filters {
                let value = filter.hasPrefix("@") && filter.count > 1
                    ? "@" + Self.url(String(filter.dropFirst())).path(percentEncoded: false) : filter
                request.arguments += [option, value]
            }
        }
        request.arguments += xcodeArguments
        if let host, host.jobOptions.hasEnabledEntries {
            // The live pairing owns these defaults. Disk state alone cannot establish who manages a runner.
            let app = ProcessInfo.processInfo.environment["XCODE_RUNNER_HOST_EXECUTABLE"].map { URL(filePath: $0) }
                ?? HostApp.executable()
            guard let app else { throw ValidationError("XcodeHomeRunner must identify the owner of its build settings.") }
            let owner = try await Subprocess.run(
                .path(.init(app.path(percentEncoded: false))),
                arguments: ["--job-options-owner", host.hostRoot.path(percentEncoded: false)],
                output: .bytes(limit: 1024), error: .string(limit: 4096)
            )
            guard owner.terminationStatus.isSuccess else { throw ValidationError(owner.standardError) }
            let manager = try JSONDecoder().decode(UUID?.self, from: Data(owner.standardOutput))
            try host.jobOptions.options(managedBy: manager).apply(to: &request)
            if pinsXcode { request.environment["DEVELOPER_DIR"] = explicitXcode }
        }
        if dashboardCheckout != nil, processEnvironment["XCODE_RUNNER_REPOSITORY_INPUT"] == "1" {
            unsetenv("XCODE_RUNNER_REPOSITORY_INPUT")
            let input = try FileHandle.standardInput.readToEnd() ?? Data()
            let values = try JSONDecoder().decode(RepositoryValues.self, from: input)
            values.apply(to: &request)
        }
        if let testSourceRootVariable {
            guard !testSourceRootVariable.isEmpty, !testSourceRootVariable.contains("=") else {
                throw ValidationError("--test-source-root-variable requires an environment variable name.")
            }
            guard let checkoutRoot else {
                throw ValidationError("--test-source-root-variable requires a dashboard or GitHub Actions checkout.")
            }
            request.environment["TEST_RUNNER_" + testSourceRootVariable] = checkoutRoot.path(percentEncoded: false)
        }
        if host?.usesPackageAccess == true, !additionalArguments.contains("-scmProvider") {
            request.arguments += ["-scmProvider", "system"]
        }
        // The runner's saved Xcode is for operations that name none, in an option or in DEVELOPER_DIR.
        let inheritsXcode = pinsXcode || request.environment["DEVELOPER_DIR"] != nil
            || ProcessInfo.processInfo.environment["DEVELOPER_DIR"] != nil
        var runner = XcodeRunner(
            developerDirectory: developerDirectory.map(Self.url) ?? (inheritsXcode ? nil : host?.developerDirectory)
        )
        if let host, let cache {
            let maintenance = CompilationCacheMaintenance(directory: host.storage.compilationCacheDirectory, storage: host.storage)
            runner.prepareHostedCompilationCache = { await maintenance.stageBeforeBuild(cache.directory) }
        }
        runner.removesImplicitDerivedData = action == .test || action == .testWithoutBuilding
        let operationLease: FileHandle?
        if host != nil, let path = ProcessInfo.processInfo.environment["XCODE_RUNNER_REMOTE_OPERATION_LEASE"] {
            let descriptor = open(path, O_RDONLY | O_SHLOCK | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            operationLease = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
            runner.remoteOperationLease = descriptor
        } else {
            operationLease = nil
        }
        defer { withExtendedLifetime(operationLease) {} }
        if host != nil, let path = ProcessInfo.processInfo.environment["XCODE_RUNNER_PACKAGE_WORKSPACES"] {
            runner.packageWorkspacesDirectory = URL(filePath: path)
        }
        if let storage = host?.storage, storage.volumeUUID != nil {
            let root = storage.directory.standardizedFileURL.pathComponents
            let paths = [request.source.workingDirectory, request.outputDirectory, request.derivedDataDirectory, request.compilationCache?.directory,
                         runner.packageWorkspacesDirectory].compactMap { $0 }
            runner.validateHostedStorage = {
                for path in paths {
                    var ancestor = path.standardizedFileURL
                    if !ancestor.pathComponents.starts(with: root) {
                        while ancestor.path != "/", !FileManager.default.fileExists(atPath: ancestor.path) {
                            ancestor.deleteLastPathComponent()
                        }
                        let resolved = ancestor.resolvingSymlinksInPath()
                        guard let physical = try resolved.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath,
                              URL(filePath: physical).pathComponents.starts(with: root) else { continue }
                    }
                    try storage.checkSelectedVolume()
                    return
                }
            }
        }
        runner.buildServiceExecutableURL = buildServicePath.map(Self.url) ?? host?.buildServiceExecutableURL
        let requestedPool = poolDirectory.map(Self.url)
        let workload = simulatorRuntime == nil ? RunnerWorkload(destination: destinations.first ?? "platform=macOS", additionalArguments: request.arguments) : .simulator
        if let host, let job = ProcessInfo.processInfo.environment["XCODE_RUNNER_GITHUB_JOB"],
           requestedPool == nil || requestedPool?.resolvingSymlinksInPath().standardizedFileURL.pathComponents == host.poolDirectory.resolvingSymlinksInPath().standardizedFileURL.pathComponents,
           let reserved = try HostExecutionPool(directory: host.poolDirectory).workloadForGitHubJob(job) {
            let base = HostExecutionPool(directory: host.poolDirectory)
            if workload == .simulator, reserved != .simulator {
                runner.executionPool = base
            } else {
                runner.simulatorPool = base.simulatorPool
            }
        } else if let requestedPool {
            runner.executionPool = HostExecutionPool(directory: requestedPool)
        } else if let host {
            let pool = HostExecutionPool(directory: host.poolDirectory)
            if let reservedSlot {
                try pool.useHostedSlot(reservedSlot)
                runner.simulatorPool = pool.simulatorPool
            } else if host.isWorkflow {
                runner.simulatorPool = pool.simulatorPool
            } else {
                let selected = workload.pool(in: pool)
                runner.executionPool = try selected.configuration() == nil ? pool : selected
            }
        } else if local {
            let base = HostExecutionPool(directory: HostInstallation().poolDirectory)
            if try base.configuration() != nil {
                let selected = workload.pool(in: base)
                runner.executionPool = try selected.configuration() == nil ? base : selected
            }
        }
        // The Git adapter may start after xcodebuild has already been reaped.
        request.environment["XCODE_RUNNER_BUILD_SUPERVISOR_PID"] = String(getpid())
        let configuredRunner = runner
        let packageFailure = host.map { PrivatePackageFailure(hostRoot: $0.hostRoot, quiet: request.arguments.contains("-quiet")) }
        let task = Task {
            do {
                let result = try await configuredRunner.run(action, request: request, requestedAt: requestedAt) { data in
                    packageFailure?.observe(data)
                    try FileHandle.standardOutput.write(contentsOf: data)
                }
                print("Log: \(result.logURL.path(percentEncoded: false))")
                if request.secretEnvironment.isEmpty {
                    print("Result bundle: \(result.resultBundleURL.path(percentEncoded: false))")
                } else {
                    print("Result bundles stay on the runner until cleanup because this run used secrets.")
                }
            } catch let failure as XcodeBuildFailure {
                if let result = failure.result {
                    Self.writeError("Log: " + result.logURL.path(percentEncoded: false))
                }
                let exitCode: Int32
                switch failure.result?.status {
                case .exited(let code)? where code != 0: exitCode = code
                case .terminated(let number)?: exitCode = 128 + number
                case .cancelled?: exitCode = 130
                case .exited?, .executionFailed?, nil:
                    guard failure.underlyingError is CancellationError else { throw failure }
                    exitCode = 130
                }
                // An exit code alone would hide cleanup failures that need attention.
                if !failure.cleanupErrors.isEmpty {
                    Self.writeError("Error: " + failure.localizedDescription)
                }
                if let result = failure.result, case .exited(let code) = result.status, code != 0 {
                    await packageFailure?.report(in: result.logURL)
                }
                throw ExitCode(exitCode)
            }
        }
        let shutdownQueue = DispatchQueue(label: "xcode-runner.shutdown")
        let deadline = host.map { _ in
            let timer = DispatchSource.makeTimerSource(queue: .global())
            timer.setEventHandler {
                Logger(subsystem: "lynnpd.xcodehomerunner", category: "Build")
                    .error("Build cleanup did not finish within 20 seconds of cancellation.")
                // Cleanup and output may both block. The runner can recover from the
                // inherited leases, and must be able to reap the supervisor.
                _exit(130)
            }
            timer.resume()
            return timer
        }
        let signals = [SIGINT, SIGTERM].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: shutdownQueue)
            source.setEventHandler { @Sendable in
                guard !task.isCancelled else { return }
                deadline?.schedule(deadline: .now() + .seconds(20))
                task.cancel()
            }
            source.resume()
            return source
        }
        defer {
            for source in signals { source.cancel() }
            deadline?.cancel()
        }
        try await task.value
    }

    /// Replaces this process with the app, which sends the checkout to the manager and shows the operation's output.
    ///
    /// The pairings with managers are in the app's Keychain item, and macOS gives it to the app alone.
    private func runRemotely(_ action: XcodeBuildAction) throws -> Never {
        let localFolders = [
            ("--derived-data", derivedData), ("--compilation-cache", compilationCache), ("--pool-directory", poolDirectory),
            ("--build-service-path", buildServicePath),
        ].filter { $0.1 != nil }.map(\.0)
        guard localFolders.isEmpty else {
            throw ValidationError("\(localFolders.joined(separator: ", ")) requires --local. The runner uses its own folders and build service.")
        }
        let sources = [workspace, project, package].compactMap { $0 }
        guard sources.count == 1, let source = sources.first else {
            throw ValidationError("Specify exactly one of --workspace, --project, or --package.")
        }
        // The runner runs the operation in its copy of the current directory.
        guard !source.hasPrefix("/") else {
            throw ValidationError("For a remote operation, name the workspace, project, or package relative to the current directory.")
        }
        guard xcconfig?.hasPrefix("/") != true, !(onlyTesting + skipTesting).contains(where: { $0.hasPrefix("@/") }) else {
            throw ValidationError("For a remote operation, use paths relative to the current directory for -xcconfig and @test files.")
        }
        _ = try requestedDestination()
        guard let app = HostApp.executable() else {
            throw ValidationError("Remote builds need the xcode-runner inside XcodeHomeRunner.app, at Contents/Helpers/xcode-runner.")
        }
        let arguments = DashboardCommand.run([action.rawValue] + hostArguments, outputDirectory: Self.url(outputDirectory ?? "XcodeRunnerOutput"),
                                             repositoryEnvironment: repositoryEnvironment, includePaths: includePath)
        try HostApp.replaceProcess(with: [app.path(percentEncoded: false)] + arguments)
    }

    /// The options that a runner takes: the options excluding those that name this Mac's folders.
    private var hostArguments: [String] {
        var arguments: [String] = []
        func add(_ name: String, _ value: String?) {
            guard let value else { return }
            // ArgumentParser reads an empty string as a separate argument; --option= has no value.
            if value.isEmpty { arguments += ["--\(name)", ""] }
            else { arguments.append("--\(name)=\(value)") }
        }
        add("workspace", workspace)
        add("project", project)
        add("package", package)
        add("scheme", scheme)
        add("xcconfig", xcconfig)
        for filter in onlyTesting { add("only-testing", filter) }
        for filter in skipTesting { add("skip-testing", filter) }
        add("destination", destinations.first)
        add("developer-directory", developerDirectory)
        if cacheDiagnostics { arguments.append("--cache-diagnostics") }
        if let mapSourceDirectory {
            arguments.append(mapSourceDirectory ? "--map-source-directory" : "--no-map-source-directory")
        }
        for mapping in prefixMappings { add("prefix-mapping", mapping) }
        add("simulator-runtime", simulatorRuntime)
        add("simulator-device-type", simulatorDeviceType)
        if freshSimulator { arguments.append("--fresh-simulator") }
        for setting in settings { add("setting", setting) }
        for value in environment { add("environment", value) }
        add("test-source-root-variable", testSourceRootVariable)
        if !xcodeArguments.isEmpty { arguments += ["--"] + xcodeArguments }
        return arguments
    }

    private static func writeError(_ line: String) {
        try? FileHandle.standardError.write(contentsOf: Data((line + "\n").utf8))
    }

    private func requestedDestination() throws -> XcodeBuildDestination {
        guard let simulatorRuntime, let simulatorDeviceType else {
            if simulatorRuntime != nil || simulatorDeviceType != nil {
                throw ValidationError("Specify both --simulator-runtime and --simulator-device-type.")
            }
            if freshSimulator {
                throw ValidationError("Specify --simulator-runtime and --simulator-device-type with --fresh-simulator.")
            }
            return .specifier(destinations.first ?? "platform=macOS")
        }
        guard destinations.isEmpty else {
            throw ValidationError("Specify either --destination or the Simulator options, not both.")
        }
        var configuration = SimulatorConfiguration(runtimeIdentifier: simulatorRuntime, deviceTypeIdentifier: simulatorDeviceType)
        configuration.reusesDevice = !freshSimulator
        return .managedSimulator(configuration)
    }

    private static func checkoutRoot(for source: XcodeBuildSource, in workspace: URL) async throws -> URL? {
        // The build may use a checkout below GITHUB_WORKSPACE or a separate worktree.
        let workspacePath = workspace.resolvingSymlinksInPath().pathComponents
        var directory = source.workingDirectory
        let isInWorkspace = directory.resolvingSymlinksInPath().pathComponents.starts(with: workspacePath)
        // A workflow can copy sources into its workspace without Git metadata.
        var checkout = isInWorkspace ? workspace : nil
        while true {
            let result = try? await Subprocess.run(
                .path("/usr/bin/git"),
                arguments: ["-C", directory.path(percentEncoded: false),
                            "rev-parse", "--show-toplevel", "--show-superproject-working-tree"],
                output: .string(limit: 8192), error: .discarded
            )
            try Task.checkCancellation()
            guard let result, result.terminationStatus.isSuccess else { break }
            let paths = result.standardOutput.split(separator: "\n")
            guard let path = paths.first, path.hasPrefix("/") else { break }
            let root = URL(filePath: String(path))
            let rootPath = root.resolvingSymlinksInPath().pathComponents
            if isInWorkspace, !rootPath.starts(with: workspacePath) { break }
            checkout = root
            guard paths.count == 2, paths[1].hasPrefix("/") else { break }
            let parent = URL(filePath: String(paths[1]))
            let parentPath = parent.resolvingSymlinksInPath().pathComponents
            guard rootPath.starts(with: parentPath), parentPath.count < rootPath.count else { break }
            if isInWorkspace, !parentPath.starts(with: workspacePath) { break }
            directory = parent
        }
        return checkout
    }

    private static func url(_ path: String) -> URL {
        URL(filePath: path, relativeTo: URL.currentDirectory()).standardizedFileURL
    }

    private static func assignments(_ values: [String]) throws -> [String: String] {
        var result: [String: String] = [:]
        for value in values {
            let pieces = value.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pieces.count == 2, !pieces[0].isEmpty else {
                throw ValidationError("Expected NAME=VALUE: " + value)
            }
            result[String(pieces[0])] = String(pieces[1])
        }
        return result
    }
}
