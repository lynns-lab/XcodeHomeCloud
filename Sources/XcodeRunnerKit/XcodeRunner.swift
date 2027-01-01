import CryptoKit
import Darwin
import Foundation
import Subprocess

/// Runs native Xcode operations with per-operation logs and result bundles.
public struct XcodeRunner: Sendable {
    public var developerDirectory: URL?
    /// A custom build service executable, overriding inherited service selection.
    ///
    /// The path is passed directly to each xcodebuild child process. It does not
    /// require a launchd environment setting or restarting the calling process.
    public var buildServiceExecutableURL: URL?
    package var packageWorkspacesDirectory: URL?
    package var remoteOperationLease: Int32?
    package var validateHostedStorage: (@Sendable () throws -> Void)?
    package var prepareHostedCompilationCache: (@Sendable () async throws -> (handle: FileHandle, finish: @Sendable () -> Void)?)?
    package var prepareDevelopmentSigning: (@Sendable () async throws -> DevelopmentSigningSession)?
    package var removesImplicitDerivedData = false
    /// Collect cache summaries before masking. Do not persist or display these bytes.
    package var observeCacheWarmup: (@Sendable (Data) -> Void)?
    public var executionPool: HostExecutionPool?
    /// A shared Simulator pool. When nil, runs use executionPool.simulatorPool,
    /// or SimulatorPool.defaultDirectory when no execution pool is configured.
    public var simulatorPool: SimulatorPool?
    private let executableURL: URL
    private var simulatorExecutableURL = URL(filePath: "/usr/bin/xcrun")

    public init(developerDirectory: URL? = nil) {
        self.developerDirectory = developerDirectory
        self.executableURL = URL(filePath: "/usr/bin/xcodebuild")
    }

    package init(executableURL: URL, developerDirectory: URL? = nil, simulatorExecutableURL: URL = URL(filePath: "/usr/bin/xcrun")) {
        self.executableURL = executableURL
        self.developerDirectory = developerDirectory
        self.simulatorExecutableURL = simulatorExecutableURL
    }

    /// Runs an operation and waits for execution and cleanup.
    ///
    /// Throws XcodeBuildFailure for every unsuccessful operation, including
    /// cancellation, failures before xcodebuild starts, and cleanup failures.
    /// Cancellation terminates the operation's process group. Failures retain
    /// the job's artifact locations once its directory exists, including
    /// incomplete output. Waiting operations start in arrival order when an
    /// executionPool is configured.
    /// Missing managed Simulator runtimes are downloaded before device creation.
    /// If compilation fails because the Metal Toolchain is missing, downloads
    /// it and retries once, preserving both attempts in the job directory.
    /// Download progress is delivered to onOutput using the selected Xcode.
    /// If Xcode's build service crashes while replaying cached Swift diagnostics,
    /// retries once with compilation caching disabled for that operation.
    public func run(
        _ action: XcodeBuildAction,
        request: XcodeBuildRequest,
        onOutput: (@Sendable (Data) throws -> Void)? = nil
    ) async throws -> XcodeBuildResult {
        try await run(action, request: request, requestedAt: Date(), onOutput: onOutput)
    }

    package func run(
        _ action: XcodeBuildAction, request: XcodeBuildRequest, requestedAt: Date,
        onOutput: (@Sendable (Data) throws -> Void)? = nil
    ) async throws -> XcodeBuildResult {
        guard let executionPool else {
            return try await runManaged(action, request: request, onOutput: onOutput).get()
        }
        let slot = await executionPool.slotOutcome(requestedAt: requestedAt) { context in
            var request = request
            if let context { request.environment = context.adding(to: request.environment) }
            return await runManaged(action, request: request, onOutput: onOutput)
        }
        let outcome: XcodeBuildOutcome
        switch slot.value {
        case .success(let operation): outcome = operation
        case .failure(let error): outcome = .failure(wrapping: error)
        }
        return try outcome.addingCleanupErrors(slot.cleanupErrors).get()
    }

    private func runManaged(
        _ action: XcodeBuildAction,
        request: XcodeBuildRequest,
        onOutput: (@Sendable (Data) throws -> Void)?
    ) async -> XcodeBuildOutcome {
        let configuration: SimulatorConfiguration
        switch request.destination {
        case .specifier(let destination):
            return await runUnrestricted(action, request: request, destination: destination, onOutput: onOutput)
        case .managedSimulator(let managed):
            configuration = managed
        }
        let tool: SimulatorTool
        let selectedXcode: URL
        do {
            try Task.checkCancellation()
            selectedXcode = try await SimulatorTool.selectedDeveloperDirectory(
                developerDirectory ?? (request.environment["DEVELOPER_DIR"] ?? ProcessInfo.processInfo.environment["DEVELOPER_DIR"])
                    .map { URL(filePath: $0) }
            )
            var componentEnvironment = request.environment
            componentEnvironment["DEVELOPER_DIR"] = selectedXcode.path(percentEncoded: false)
            tool = SimulatorTool(
                executableURL: simulatorExecutableURL, developerDirectory: selectedXcode,
                componentTool: XcodeComponentTool(executableURL: executableURL, environment: componentEnvironment, maskedValues: Array(request.secretEnvironment.values)),
                componentOutput: onOutput
            )
            try await tool.prepareRuntime(configuration.runtimeIdentifier)
        } catch {
            return .failure(wrapping: error)
        }
        var selectedRequest = request
        selectedRequest.environment["DEVELOPER_DIR"] = selectedXcode.path(percentEncoded: false)
        let simulatorRequest = selectedRequest
        var pool = simulatorPool ?? executionPool?.simulatorPool ?? SimulatorPool()
        if let executionPool { pool.executionPool = executionPool }
        return await pool.withSimulator(action: action, configuration: configuration, developerDirectory: selectedXcode, tool: tool) { identifier, leaseDescriptor in
            await runOnSimulator(
                action, request: simulatorRequest, identifier: identifier,
                inheritedLeaseDescriptor: leaseDescriptor, onOutput: onOutput
            )
        }
    }

    private func runOnSimulator(
        _ action: XcodeBuildAction, request: XcodeBuildRequest, identifier: String,
        inheritedLeaseDescriptor: Int32? = nil,
        onOutput: (@Sendable (Data) throws -> Void)?
    ) async -> XcodeBuildOutcome {
        var simulatorRequest = request
        if !request.arguments.contains("-parallel-testing-enabled") {
            simulatorRequest.arguments = ["-parallel-testing-enabled", "NO"] + request.arguments
        }
        // The UDID alone selects the device, whatever platform its runtime belongs to.
        return await runUnrestricted(
            action, request: simulatorRequest, destination: "id=" + identifier, simulatorIdentifier: identifier,
            inheritedLeaseDescriptor: inheritedLeaseDescriptor, onOutput: onOutput
        )
    }

    private func runUnrestricted(
        _ action: XcodeBuildAction,
        request: XcodeBuildRequest,
        destination: String,
        simulatorIdentifier: String? = nil,
        inheritedLeaseDescriptor: Int32? = nil,
        onOutput: (@Sendable (Data) throws -> Void)?
    ) async -> XcodeBuildOutcome {
        let directory = request.outputDirectory.appending(path: UUID().uuidString + ".noindex", directoryHint: .isDirectory)
        let derived = request.derivedDataDirectory ?? directory.appending(path: "DerivedData", directoryHint: .isDirectory)
        let logURL = directory.appending(path: "xcodebuild.log")
        let bundleURL = directory.appending(path: "Results.xcresult")
        do {
            try Task.checkCancellation()
            // The disk may have changed while this request waited for a slot or a Simulator.
            try validateHostedStorage?()
            try Self.createDirectory(request.outputDirectory, ifMissing: true)
            try Self.createDirectory(directory, ifMissing: false)
        } catch {
            return .failure(wrapping: error)
        }

        var status = XcodeBuildResult.Status.executionFailed
        var executionError: (any Error)?
        var cleanupErrors: [any Error] = []
        var log: FileHandle?
        var packageWorkspace: PackageWorkspace?
        var finishSigning: (@Sendable () async throws -> Void)?
        var temporaryConfiguration: URL?
        do {
            try Data().write(to: logURL)
            let handle = try FileHandle(forWritingTo: logURL)
            log = handle
            @Sendable func writeOutput(_ data: Data) throws {
                try handle.write(contentsOf: data)
                try onOutput?(data)
            }
            func preserveResultBundle(as name: String) throws {
                if FileManager.default.fileExists(atPath: bundleURL.path(percentEncoded: false)) {
                    try FileManager.default.moveItem(at: bundleURL, to: directory.appending(path: name))
                }
            }

            var environment = request.environment
            if let developerDirectory {
                environment["DEVELOPER_DIR"] = developerDirectory.path(percentEncoded: false)
            }
            if let buildServiceExecutableURL {
                environment["SWBBUILDSERVICE_PATH"] = buildServiceExecutableURL.path(percentEncoded: false)
            }
            if let packageWorkspacesDirectory, request.derivedDataDirectory == nil, !request.arguments.contains(where: {
                $0 == "-clonedSourcePackagesDirPath" || $0.hasPrefix("-clonedSourcePackagesDirPath=")
                    || $0 == "-derivedDataPath" || $0.hasPrefix("-derivedDataPath=")
            }), let pins = try? Data(contentsOf: request.source.resolvedVersionsFile),
               let graph = try? JSONDecoder().decode(PackageWorkspace.Pins.self, from: pins) {
                // Git alternates and origin URLs can point into the original package workspace.
                var generation = pins
                generation.append(0)
                generation.append(contentsOf: packageWorkspacesDirectory.path(percentEncoded: false).utf8)
                let key = SHA256.hash(data: generation).map { String(format: "%02x", $0) }.joined()
                if graph.pins.allSatisfy({ $0.state.revision != nil }) {
                    packageWorkspace = try PackageWorkspace.acquire(in: packageWorkspacesDirectory, key: key, pins: graph)
                } else {
                    PackageWorkspace.removeIdleGenerations(in: packageWorkspacesDirectory, keeping: key)
                }
            }
            if let packageWorkspace {
                try Self.createDirectory(derived, ifMissing: true)
                try FileManager.default.createSymbolicLink(at: derived.appending(path: "SourcePackages"), withDestinationURL: packageWorkspace.directory)
            }
            let packageArguments = packageWorkspace.map { ["-clonedSourcePackagesDirPath", $0.directory.path(percentEncoded: false)] } ?? []
            var cacheSettings: [String: String] = [:]
            var commandSource = request.source
            var commandDerivedData = derived
            if var cache = request.compilationCache {
                if let parent = cache.parentDirectory {
                    try Self.createDirectory(parent, ifMissing: true)
                }
                try Self.createDirectory(cache.directory, ifMissing: true)
                if packageWorkspace == nil {
                    try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: request.derivedDataDirectory != nil)
                }
                commandSource = try request.source.canonicalized()
                commandDerivedData = try derived.compilerCanonicalURL()
                let packages = packageWorkspace?.directory
                    ?? Self.clonedSourcePackagesDirectory(in: request.arguments, from: commandSource.workingDirectory)
                    ?? commandDerivedData.appending(path: "SourcePackages")
                if let repository = cache.repositoryRoot {
                    cache.addDefaultMapping(source: repository, replacement: "/^xcodeRunnerRepository")
                    cache.addDefaultMapping(source: packages, replacement: "/^xcodeRunnerPackages")
                } else if let packageWorkspace, !cache.keepsPackageSourcePaths {
                    cache.prefixMappings.append(.init(source: packageWorkspace.directory, replacement: "/^xcodeRunnerDerivedData/SourcePackages"))
                }
                cacheSettings = cache.buildSettings(
                    sourceDirectory: commandSource.workingDirectory, derivedDataDirectory: commandDerivedData, packagesDirectory: packages
                )
            }
            // Among command-line assignments, xcodebuild uses the last one.
            func assignments(_ settings: [String: String]) -> [String] {
                settings.sorted { $0.key < $1.key }.map { "\($0.key)=\($0.value)" }
            }
            let projectArguments = [action.rawValue] + commandSource.arguments + [
                "-scheme", request.scheme,
                "-destination", destination,
                "-derivedDataPath", commandDerivedData.path(percentEncoded: false),
            ]
            let buildArguments = packageArguments + assignments(cacheSettings) + request.arguments + assignments(request.buildSettings)
            var arguments = projectArguments + ["-resultBundlePath", bundleURL.path(percentEncoded: false)] + buildArguments
            let swiftCacheOverride = arguments.reversed().lazy.compactMap { argument -> String? in
                let assignment = argument.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
                guard assignment.count == 2,
                      assignment[0].trimmingCharacters(in: .whitespaces) == CompilationCache.enableSwiftSetting else { return nil }
                return assignment[1].trimmingCharacters(in: .whitespaces)
            }.first
            let configurationVariable = "XCODE_XCCONFIG_FILE"
            var buildEnvironment = environment.merging(request.secretEnvironment) { _, secret in secret }
            let configurationOverride = buildEnvironment[configurationVariable] ?? ProcessInfo.processInfo.environment[configurationVariable]
            let hasConfigurationOverride = arguments.contains { $0 == "-xcconfig" || $0.hasPrefix("-xcconfig=") } || configurationOverride?.isEmpty == false
            // Both -xcconfig and XCODE_XCCONFIG_FILE take precedence over command-line settings.
            // Keep the original file and signing settings in effect across cache retries.
            var overrides: [String] = []
            func applyOverrides(_ settings: [String]) throws -> Bool {
                var configuration = ""
                if let configurationOverride, !configurationOverride.isEmpty {
                    let workingDirectory = URL(filePath: commandSource.workingDirectory.path(percentEncoded: false), directoryHint: .isDirectory)
                    let expanded = (configurationOverride as NSString).expandingTildeInPath
                    let original = URL(filePath: expanded, relativeTo: workingDirectory).path(percentEncoded: false)
                    guard !original.contains(where: { $0 == "\"" || $0.isNewline }) else { return false }
                    configuration = "#include? \"\(original)\"\n"
                }
                overrides += settings
                configuration += overrides.joined(separator: "\n") + "\n"
                let file = directory.appending(path: "XcodeRunnerOverrides.xcconfig")
                try configuration.write(to: file, atomically: true, encoding: .utf8)
                temporaryConfiguration = file
                buildEnvironment[configurationVariable] = file.path(percentEncoded: false)
                return true
            }
            // A target can enable Swift caching even when the global default is NO.
            let canReplayCachedDiagnostics = hasConfigurationOverride || swiftCacheOverride != "NO"

            var options = PlatformOptions()
            options.createSession = true
            // SIGINT can stop the group leader while background children ignore it.
            options.teardownSequence = [
                .send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero),
            ]
            let cacheLease = try await prepareHostedCompilationCache?()
            defer { cacheLease?.finish() }
            let leases = [remoteOperationLease, inheritedLeaseDescriptor, cacheLease?.handle.fileDescriptor,
                          packageWorkspace?.lock.fileDescriptor, packageWorkspace?.generation.fileDescriptor].compactMap { $0 }
            if !leases.isEmpty {
                // An xcodebuild that outlives its parent still owns its job, Simulator, and package folder leases.
                options.preSpawnProcessConfigurator = { _, fileActions in
                    for descriptor in leases {
                        let error = posix_spawn_file_actions_addinherit_np(&fileActions, descriptor)
                        guard error == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(error)) }
                    }
                }
            }
            if let prepareDevelopmentSigning {
                // Xcode resolves project, target and xcconfig settings for one
                // destination at a time. Keep the settings dump out of job logs.
                let settingsArguments = projectArguments + buildArguments
                let destinations = RunnerWorkload.forwardedDestinations(in: settingsArguments)
                // Test repetition flags print progress before Xcode's JSON.
                var optionsOnly: [String] = []
                var optionsIterator = settingsArguments.makeIterator()
                while let argument = optionsIterator.next() {
                    switch argument {
                    case "-destination", "-test-iterations", "-test-repetition-relaunch-enabled": _ = optionsIterator.next()
                    case "-json", "-retry-tests-on-failure", "-run-tests-until-failure": continue
                    default:
                        if !argument.hasPrefix("-destination=") { optionsOnly.append(argument) }
                    }
                }
                for mac in destinations where RunnerWorkload.mayTargetMac(mac) {
                    let query = optionsOnly + ["-destination", mac, "-showBuildSettings", "-json"]
                    let result = try await Subprocess.run(
                        .path(.init(executableURL.path(percentEncoded: false))),
                        arguments: .init(query),
                        environment: .inherit.updating(Dictionary(uniqueKeysWithValues: buildEnvironment.map { (Environment.Key(stringLiteral: $0.key), Optional($0.value)) })),
                        workingDirectory: .init(commandSource.workingDirectory.path(percentEncoded: false)),
                        platformOptions: options, input: .none, output: .bytes(limit: .max), error: .discarded
                    )
                    try Task.checkCancellation()
                    // A failed settings query cannot authorize a key. Let the build
                    // run so that it can report its original diagnostics.
                    guard result.terminationStatus.isSuccess,
                          let requirements = request.developmentSigningRequirements(in: Data(result.standardOutput)) else {
                        try writeOutput(Data("XcodeRunner: Could not resolve signing settings. Continuing without the development identity.\n".utf8))
                        continue
                    }
                    if requirements.pinned {
                        try writeOutput(Data("XcodeRunner: A Mac test target selects a specific certificate. Set CODE_SIGN_IDENTITY to Apple Development to follow automatic renewal.\n".utf8))
                    }
                    if requirements.required {
                        let signing = try await prepareDevelopmentSigning()
                        finishSigning = signing.finish
                        if let profiles = signing.profiles {
                            arguments += assignments(profiles.targetSettings)
                            let selection = assignments(DevelopmentProfileSelection.settings)
                            if hasConfigurationOverride {
                                guard try applyOverrides(selection) else {
                                    try writeOutput(Data("XcodeRunner: Cannot apply development profiles because the XCODE_XCCONFIG_FILE path cannot be included.\n".utf8))
                                    throw CocoaError(.fileReadInvalidFileName)
                                }
                            } else {
                                arguments += selection
                            }
                        }
                        break
                    }
                }
            }
            let masks = Array(request.secretEnvironment.values)
            var retriedWithoutCaching = false
            var downloadedMetalToolchain = false
            while true {
                try Task.checkCancellation()
                let execution = try await Subprocess.run(
                    .path(.init(executableURL.path(percentEncoded: false))),
                    arguments: .init(arguments),
                    environment: .inherit.updating(Dictionary(uniqueKeysWithValues: buildEnvironment.map { (Environment.Key(stringLiteral: $0.key), Optional($0.value)) })),
                    workingDirectory: .init(commandSource.workingDirectory.path(percentEncoded: false)),
                    platformOptions: options,
                    input: .none,
                    output: .sequence,
                    error: .combinedWithOutput
                ) { execution in
                    var diagnostics = BuildDiagnostics()
                    var mask = SecretMask(masks)
                    for try await buffer in execution.standardOutput {
                        let data = buffer.withUnsafeBytes { Data($0) }
                        observeCacheWarmup?(data)
                        let safe = mask.consume(data)
                        if !safe.isEmpty { try writeOutput(safe) }
                        diagnostics.consume(data)
                    }
                    let last = mask.consume(Data(), finishing: true)
                    if !last.isEmpty { try writeOutput(last) }
                    return diagnostics
                }
                switch execution.terminationStatus {
                case .exited(let code): status = .exited(code)
                case .signaled(let signal): status = .terminated(signal)
                }
                if Task.isCancelled { status = .cancelled }
                if retriedWithoutCaching {
                    let outcome = switch execution.terminationStatus {
                    case .exited(let code): "exited with status \(code)"
                    case .signaled(let signal): "terminated with signal \(signal)"
                    }
                    try writeOutput(Data("\nXcodeRunner: Uncached xcodebuild \(outcome).\n".utf8))
                }
                guard case .exited(let code) = status, code != 0, action != .testWithoutBuilding else { break }
                let diagnostics = execution.closureResult
                if observeCacheWarmup == nil && canReplayCachedDiagnostics && !retriedWithoutCaching && diagnostics.cachedDiagnosticsCrash {
                    let uncachedSettings = assignments(CompilationCache.disabledSettings)
                    if hasConfigurationOverride, try !applyOverrides(uncachedSettings) {
                        try writeOutput(Data("\nXcodeRunner: Cannot retry with compilation caching disabled because the XCODE_XCCONFIG_FILE path cannot be included.\n".utf8))
                        break
                    }
                    try preserveResultBundle(as: "Results-before-cache-retry.xcresult")
                    try writeOutput(Data("\nXcodeRunner: Retrying with compilation caching disabled after the Swift cached diagnostics crash.\n".utf8))
                    arguments += uncachedSettings
                    retriedWithoutCaching = true
                } else if diagnostics.needsMetalToolchain && !downloadedMetalToolchain {
                    let components = XcodeComponentTool(executableURL: executableURL, environment: environment, maskedValues: masks)
                    try await components.download(arguments: ["-downloadComponent", "MetalToolchain"], onOutput: writeOutput)
                    try preserveResultBundle(as: "Results-before-component-download.xcresult")
                    downloadedMetalToolchain = true
                } else {
                    break
                }
            }
        } catch {
            status = Task.isCancelled ? .cancelled : .executionFailed
            executionError = error
        }

        do { try await finishSigning?() } catch { cleanupErrors.append(error) }
        if let temporaryConfiguration {
            do { try FileManager.default.removeItem(at: temporaryConfiguration) }
            catch { cleanupErrors.append(error) }
        }
        if status == .exited(0) {
            do { try await packageWorkspace?.complete() } catch { cleanupErrors.append(error) }
        }
        if removesImplicitDerivedData && request.derivedDataDirectory == nil {
            do { try removeBuildDirectory(derived) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            catch { cleanupErrors.append(error) }
        }
        do { try packageWorkspace?.lock.close() } catch { cleanupErrors.append(error) }
        do { try packageWorkspace?.generation.close() } catch { cleanupErrors.append(error) }
        do { try log?.close() } catch { cleanupErrors.append(error) }
        let result = XcodeBuildResult(
            status: status,
            jobDirectory: directory,
            derivedDataDirectory: derived,
            logURL: logURL,
            resultBundleURL: bundleURL,
            simulatorIdentifier: simulatorIdentifier
        )
        guard result.succeeded else {
            return .failure(XcodeBuildFailure(result: result, underlyingError: executionError, cleanupErrors: cleanupErrors))
        }
        return XcodeBuildOutcome.success(result).addingCleanupErrors(cleanupErrors)
    }

    /// Creates a user-only directory without creating missing ancestors.
    ///
    private static func clonedSourcePackagesDirectory(in arguments: [String], from directory: URL) -> URL? {
        let option = "-clonedSourcePackagesDirPath"
        let base = URL(filePath: directory.path(percentEncoded: false), directoryHint: .isDirectory)
        for index in arguments.indices.reversed() {
            let argument = arguments[index]
            if argument == option, let value = arguments.dropFirst(index + 1).first {
                return URL(filePath: value, relativeTo: base).absoluteURL
            }
            if argument.hasPrefix(option + "=") {
                return URL(filePath: String(argument.dropFirst(option.count + 1)), relativeTo: base).absoluteURL
            }
        }
        return nil
    }

    /// Running at execution time, after any wait for a pool slot, this fails the
    /// operation when a removable volume holding the parent has gone, instead of
    /// recreating its folders on the startup volume.
    fileprivate static func createDirectory(_ url: URL, ifMissing: Bool) throws {
        guard mkdir(url.path(percentEncoded: false), 0o700) != 0 else { return }
        let code = errno
        if ifMissing && code == EEXIST { return }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(code), userInfo: [NSURLErrorKey: url])
    }
}

private struct BuildDiagnostics {
    private static let missingMetal = Data("cannot execute tool 'metal' due to missing Metal Toolchain".utf8)
    private static let optionalAbort = Data("bad_optional_access was thrown in -fno-exceptions mode".utf8)
    private static let serviceCrash = Data("error: unexpected service error: The Xcode build system has crashed.".utf8)
    private static let overlap = max(missingMetal.count, optionalAbort.count, serviceCrash.count) - 1

    private(set) var needsMetalToolchain = false
    private var sawOptionalAbort = false
    private var sawServiceCrash = false
    private var tail = Data()

    // The abort and service error can be far apart in a parallel build. Neither alone
    // identifies the Swift cached diagnostics crash reported in swiftlang/swift#92545.
    var cachedDiagnosticsCrash: Bool { sawOptionalAbort && sawServiceCrash }

    mutating func consume(_ data: Data) {
        tail.append(data)
        needsMetalToolchain = needsMetalToolchain || tail.range(of: Self.missingMetal) != nil
        sawOptionalAbort = sawOptionalAbort || tail.range(of: Self.optionalAbort) != nil
        sawServiceCrash = sawServiceCrash || tail.range(of: Self.serviceCrash) != nil
        tail = Data(tail.suffix(Self.overlap))
    }
}

/// The first successful operation populates the seed in its final location. Its Git object
/// directories remain at those paths for as long as any cloned working copy can reference them.
private struct PackageWorkspace {
    let directory: URL
    let lock: FileHandle
    let generation: FileHandle

    struct Pins: Decodable {
        struct Pin: Decodable {
            let identity: String
            let state: State
            struct State: Decodable { let revision: String? }
        }
        let pins: [Pin]
    }

    let seed: URL
    let dirty: URL
    let pins: Pins

    func complete() async throws {
        // A build phase can edit a dependency. Keep only clean working copies at the submitted pins.
        // Unsupported checkout layouts stay disposable; the build's own result is already known.
        guard !FileManager.default.fileExists(atPath: directory.appending(path: "registry/downloads").path),
              await hasCleanCheckouts(), try discardExpandedArtifacts() else { return }
        // Each successful job can publish its working copy. The first link wins, and that
        // directory stays read-only at the path recorded in Git alternates and origin URLs.
        if symlink(directory.lastPathComponent, seed.path) != 0, errno != EEXIST {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: seed])
        }
        try FileManager.default.removeItem(at: dirty)
    }

    private func hasCleanCheckouts() async -> Bool {
        let checkouts = directory.appending(path: "checkouts")
        let entries: [URL]
        do { entries = try FileManager.default.contentsOfDirectory(at: checkouts, includingPropertiesForKeys: nil) }
        catch let error as CocoaError where error.code == .fileReadNoSuchFile { return pins.pins.allSatisfy { $0.state.revision == nil } }
        catch { return false }
        for checkout in entries {
            guard let revision = pins.pins.first(where: { $0.identity.lowercased() == checkout.lastPathComponent.lowercased() })?.state.revision else { return false }
            let result = try? await Subprocess.run(.path("/usr/bin/git"),
                arguments: ["--no-optional-locks", "-C", checkout.path, "status", "--porcelain=v2", "--branch",
                            "--ignored", "--untracked-files=normal", "--ignore-submodules=none"],
                output: .string(limit: 8192), error: .discarded)
            guard let result, result.terminationStatus.isSuccess else { return false }
            // git status omits tracked files marked assume-unchanged or skip-worktree.
            let limit = 4 * 1024 * 1024
            let index = try? await Subprocess.run(.path("/usr/bin/git"),
                arguments: ["-C", checkout.path, "ls-files", "-v", "-z"], output: .bytes(limit: limit), error: .discarded)
            guard let index, index.terminationStatus.isSuccess, index.standardOutput.count < limit,
                  index.standardOutput.split(separator: 0).allSatisfy({ $0.first == UInt8(ascii: "H") }) else { return false }
            let lines = result.standardOutput.split(separator: "\n")
            if !lines.contains("# branch.oid " + revision) || lines.contains(where: { !$0.hasPrefix("# ") }) { return false }
        }
        return true
    }

    static func acquire(in project: URL, key: String, pins: Pins) throws -> Self {
        let manager = FileManager.default
        try XcodeRunner.createDirectory(project.deletingLastPathComponent(), ifMissing: true)
        try XcodeRunner.createDirectory(project, ifMissing: true)
        let descriptor = open(project.appending(path: key + ".lock").path, O_RDONLY | O_CREAT | O_SHLOCK | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let generation = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        let root = project.appending(path: key)
        try XcodeRunner.createDirectory(root, ifMissing: true)
        // Retirement is best-effort. Busy or undeletable old generations can be retried after this build.
        removeIdleGenerations(in: project, keeping: key)
        let seed = root.appending(path: "Seed")
        var index = 0
        while true {
            let name = String(index)
            index += 1
            guard let lock = try lock(in: root, name: name) else { continue }
            let frozen: String?
            do { frozen = try manager.destinationOfSymbolicLink(atPath: seed.path) }
            catch let error as CocoaError where error.code == .fileReadNoSuchFile { frozen = nil }
            if frozen == name {
                try lock.close()
                continue
            }
            let destination = root.appending(path: name)
            let dirty = root.appending(path: name + ".in-use")
            // The kernel lock outlives a killed parent if xcodebuild is still running. When it
            // becomes available, an uncleared marker means even a half-written Git checkout is disposable.
            if manager.fileExists(atPath: dirty.path), manager.fileExists(atPath: destination.path) {
                try removeBuildDirectory(destination)
            }
            try Data().write(to: dirty)
            if !manager.fileExists(atPath: destination.path) {
                if let frozen {
                    let source = root.appending(path: frozen)
                    try manager.copyItem(at: source, to: destination)
                } else {
                    try XcodeRunner.createDirectory(destination, ifMissing: false)
                }
            }
            return Self(directory: destination, lock: lock, generation: generation, seed: seed, dirty: dirty, pins: pins)
        }
    }

    /// Reuse Git working copies only. Xcode restores downloaded binaries from its artifact cache
    /// and checks their published checksums. Expanded XCFrameworks are writable build inputs.
    private func discardExpandedArtifacts() throws -> Bool {
        let files = FileManager.default
        let state = directory.appending(path: "workspace-state.json")
        for kind in ["artifacts", "prebuilts"] {
            let expanded = directory.appending(path: kind)
            if files.fileExists(atPath: expanded.path) { try removeBuildDirectory(expanded) }
        }
        guard files.fileExists(atPath: state.path) else { return true }
        guard var record = try? JSONSerialization.jsonObject(with: Data(contentsOf: state)) as? [String: Any],
              var object = record["object"] as? [String: Any] else { return false }
        var changed = false
        for kind in ["artifacts", "prebuilts"] {
            if let list = object[kind] {
                guard let entries = list as? [Any] else { return false }
                if !entries.isEmpty { object[kind] = []; changed = true }
            }
        }
        if changed {
            record["object"] = object
            try JSONSerialization.data(withJSONObject: record, options: .sortedKeys).write(to: state, options: .atomic)
        }
        return true
    }

    static func removeIdleGenerations(in project: URL, keeping current: String) {
        let files = FileManager.default
        guard let names = try? files.contentsOfDirectory(atPath: project.path) else { return }
        for name in names {
            let key = name.hasSuffix(".retired") ? String(name.dropLast(".retired".count)) : name
            guard key != current, key.count == 64, key.allSatisfy(\.isHexDigit),
                  let lease = try? lock(in: project, name: key) else { continue }
            defer { try? lease.close() }
            // Retire the directory as a unit. Later jobs can retry removing a retired directory.
            let directory = project.appending(path: key)
            let retired = project.appending(path: key + ".retired")
            do {
                if files.fileExists(atPath: retired.path) { try removeBuildDirectory(retired) }
                if files.fileExists(atPath: directory.path) {
                    try files.moveItem(at: directory, to: retired)
                    try removeBuildDirectory(retired)
                }
            } catch { continue }
        }
    }

    private static func lock(in root: URL, name: String) throws -> FileHandle? {
        let url = root.appending(path: name + ".lock")
        let descriptor = open(url.path, O_RDWR | O_CREAT | O_EXLOCK | O_NONBLOCK | O_CLOEXEC, 0o600)
        if descriptor >= 0 { return FileHandle(fileDescriptor: descriptor, closeOnDealloc: true) }
        if errno == EWOULDBLOCK { return nil }
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno), userInfo: [NSURLErrorKey: url])
    }
}

private func removeBuildDirectory(_ url: URL) throws {
    let files = FileManager.default
    do { try files.removeItem(at: url); return }
    catch let error as CocoaError where error.code == .fileWriteNoPermission {
        // Read-only directories from a dependency archive need owner write/search permissions
        // for unlinking their children. lstat keeps symbolic links outside this cleanup.
        func unlockDirectories(_ directory: URL) throws {
            var info = stat()
            guard lstat(directory.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard info.st_mode & S_IFMT == S_IFDIR else { return }
            guard chmod(directory.path, info.st_mode | S_IRWXU) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            for child in try files.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try unlockDirectories(child)
            }
        }
        try unlockDirectories(url)
        try files.removeItem(at: url)
    }
}

package struct DevelopmentSigningSession: Sendable {
    let profiles: DevelopmentProfileSelection?
    package let finish: @Sendable () async throws -> Void

    package init(profiles: DevelopmentProfileSelection?, finish: @escaping @Sendable () async throws -> Void) {
        self.profiles = profiles
        self.finish = finish
    }
}

/// App Store Connect issues manual profiles. Let Xcode expand these settings for
/// each target, including embedded extensions missing from -showBuildSettings.
package struct DevelopmentProfileSelection: Codable, Equatable, Sendable {
    package let team: String
    package let specifiers: [String: String]

    package init(team: String, specifiers: [String: String]) {
        self.team = team
        self.specifiers = specifiers
    }

    static var settings: [String: String] {
        let target = "$(PLATFORM_NAME)_$(DEVELOPMENT_TEAM)_$(PRODUCT_BUNDLE_IDENTIFIER)"
        return [
            "CODE_SIGN_STYLE": "$(XCH_SIGN_STYLE_\(target):default=$(inherited))",
            "PROVISIONING_PROFILE_SPECIFIER": "$(XCH_PROFILE_\(target):default=$(inherited))",
        ]
    }

    var targetSettings: [String: String] {
        var settings: [String: String] = [:]
        for (bundle, specifier) in specifiers {
            let key = "macosx_\(team)_\(bundle)"
            settings["XCH_SIGN_STYLE_\(key)"] = "Manual"
            settings["XCH_PROFILE_\(key)"] = specifier
        }
        return settings
    }
}

/// The job only needs to compare explicit selectors. Keep the certificate
/// holder's name out of workflow environments and build logs.
package struct DevelopmentSigningIdentity: Codable, Equatable, Sendable {
    private let selectors: Set<Data>
    private let team: Data?
    private let managedTargets: Set<Data>?

    package init(name: String, selector: String?, team: String?, managedBundles: [String]? = nil) {
        selectors = Set([name, selector].compactMap { $0 }.map(Self.digest))
        self.team = team.map(Self.digest)
        managedTargets = managedBundles.map { bundles in
            Set(bundles.compactMap { bundle in team.map { Self.target($0, bundle) } })
        }
    }

    private static func digest(_ selector: String) -> Data {
        Data(SHA256.hash(data: Data(selector.lowercased().utf8)))
    }

    private static func target(_ team: String, _ bundle: String) -> Data {
        Data(SHA256.hash(data: Data("\(team)_\(bundle)".utf8)))
    }

    func selection(_ selector: String, team requested: String?, bundle: String?) -> (required: Bool, pinned: Bool) {
        if let managedTargets {
            guard let requested, let bundle, managedTargets.contains(Self.target(requested, bundle)) else { return (false, false) }
        } else if let requested, !requested.isEmpty, let team, Self.digest(requested) != team { return (false, false) }
        switch selector.lowercased() {
        case "apple development", "mac developer", "iphone developer": return (true, false)
        default:
            let matches = selectors.contains(Self.digest(selector))
            let fingerprint = selector.count == 40 && selector.allSatisfy(\.isHexDigit)
            return (matches, managedTargets != nil && (matches || fingerprint || selector.lowercased().hasPrefix("apple development:")))
        }
    }
}

extension XcodeBuildRequest {
    func developmentSigningRequirements(in data: Data) -> (required: Bool, pinned: Bool)? {
        struct Target: Decodable {
            struct Settings: Decodable {
                let PLATFORM_NAME: String?
                let CODE_SIGNING_ALLOWED: String?
                let CODE_SIGN_IDENTITY: String?
                let DEVELOPMENT_TEAM: String?
                let PRODUCT_BUNDLE_IDENTIFIER: String?
            }
            let buildSettings: Settings
        }
        // Some xcodebuild versions also prefix successful JSON with notes.
        guard let start = data.firstIndex(of: UInt8(ascii: "[")),
              let settings = try? JSONDecoder().decode([Target].self, from: data[start...]) else { return nil }
        // An explicitly cleared setting is absent in Xcode's JSON. Only
        // an enabled Mac target with a signing identity needs this key.
        var result = (required: false, pinned: false)
        for target in settings {
            let values = target.buildSettings
            guard values.PLATFORM_NAME == "macosx",
                  let allowed = values.CODE_SIGNING_ALLOWED, (allowed as NSString).boolValue,
                  let identity = values.CODE_SIGN_IDENTITY, let developmentIdentity else { continue }
            let selection = developmentIdentity.selection(identity.trimmingCharacters(in: .whitespaces),
                                                          team: values.DEVELOPMENT_TEAM, bundle: values.PRODUCT_BUNDLE_IDENTIFIER)
            result.required = result.required || selection.required
            result.pinned = result.pinned || selection.pinned
        }
        return result
    }
}
