import Darwin
import Foundation
import Testing
@testable import XcodeRunnerKit

@Suite(.timeLimit(.minutes(1)))
struct XcodeRunnerKitTests {
    @Test func runnerStartsWaitingOperationsInArrivalOrder() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = try await Self.pool(at: root, maximumConcurrentJobs: 1)
        let executable = try script("touch \"$STARTED_PATH\"; while [ ! -e \"$RELEASE_PATH\" ]; do sleep 0.02; done", at: root)
        var configuredRunner = XcodeRunner(executableURL: executable)
        configuredRunner.executionPool = pool
        let runner = configuredRunner
        var configuredFirst = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root.appending(path: "first-output"))
        configuredFirst.environment = [
            "STARTED_PATH": root.appending(path: "first-started").path,
            "RELEASE_PATH": root.appending(path: "first-release").path,
        ]
        let first = configuredFirst
        var configuredSecond = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root.appending(path: "second-output"))
        configuredSecond.environment = [
            "STARTED_PATH": root.appending(path: "second-started").path,
            "RELEASE_PATH": root.appending(path: "second-release").path,
        ]
        let second = configuredSecond
        try await withThrowingTaskGroup(of: Void.self) { group in
            defer { group.cancelAll() }
            group.addTask {
                try await pool.withSlot {
                    try Data().write(to: root.appending(path: "blocker-started"))
                    while !FileManager.default.fileExists(atPath: root.appending(path: "blocker-release").path) {
                        try await Task.sleep(for: .milliseconds(20))
                    }
                }
            }
            try await waitForFile(root.appending(path: "blocker-started"))
            group.addTask { _ = try await runner.run(.build, request: first) }
            try await waitForWaitingCount(1, in: pool)
            group.addTask { _ = try await runner.run(.build, request: second) }
            try await waitForWaitingCount(2, in: pool)
            try Data().write(to: root.appending(path: "blocker-release"))
            try await waitForFile(root.appending(path: "first-started"))
            #expect(!FileManager.default.fileExists(atPath: root.appending(path: "second-started").path))
            try Data().write(to: root.appending(path: "first-release"))
            try await waitForFile(root.appending(path: "second-started"))
            try Data().write(to: root.appending(path: "second-release"))
            try await group.waitForAll()
        }
        // A process that another test starts holds a copy of a released slot's lock until it runs its program.
        try await waitUntil { try await pool.status()?.activeJobCount == 0 }
        #expect(try await pool.status()?.waitingJobCount == 0)
    }

    @Test func concurrentBuildsReuseIndependentPackageCheckouts() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data(#"{"version":3,"pins":[]}"#.utf8).write(to: root.appending(path: "Package.resolved"))
        let executable = try script(#"""
        while [ "$#" -gt 0 ] && [ "$1" != "-clonedSourcePackagesDirPath" ]; do
            if [ "$1" = "-derivedDataPath" ]; then derived="$2"; fi
            shift
        done
        if [ "$#" -eq 0 ]; then echo unpinned; exit; fi
        cd "$2" || exit 3
        [ "$derived/SourcePackages" -ef "$PWD" ] || exit 4
        [ ! -e artifacts/binary/data ] || exit 5
        mkdir -p artifacts/binary
        echo edited > artifacts/binary/data
        chmod 555 artifacts/binary
        echo '{"object":{"artifacts":[{"path":"binary"}],"prebuilts":[]}}' > workspace-state.json
        if [ -f revision ]; then cat revision; fi
        printf '%s' "$REVISION" > revision
        if [ -n "$HOLD" ]; then
            touch "$HOLD/started"
            while [ ! -e "$HOLD/release" ]; do sleep 0.02; done
        fi
        """#, at: root)
        func build(_ revision: String, hold: Bool = false, workspaces: String = "Packages") async throws -> String {
            var runner = XcodeRunner(executableURL: executable)
            runner.packageWorkspacesDirectory = root.appending(path: workspaces)
            var request = XcodeBuildRequest(source: .package(root), scheme: "App", outputDirectory: root)
            request.environment = ["REVISION": revision, "HOLD": hold ? root.path : ""]
            let result = try await runner.run(.build, request: request)
            return try String(contentsOf: result.logURL, encoding: .utf8)
        }
        _ = try await build("original")
        async let first = build("first change", hold: true)
        try await waitForFile(root.appending(path: "started"))
        let second = try await build("parallel change")
        try Data().write(to: root.appending(path: "release"))
        let firstValue = try await first
        #expect(firstValue == "original")
        #expect(second == "original")
        try FileManager.default.createDirectory(at: root.appending(path: "Example.xcworkspace"), withIntermediateDirectories: false)
        try await waitForReleasedLocks(in: root.appending(path: "Packages"))
        #expect(try await build("next change") == "first change")
        try Data(#"{"pins":[],"version":3,"originHash":"new"}"#.utf8).write(to: root.appending(path: "Package.resolved"))
        #expect(try await build("changed pins").isEmpty)
        try await waitForReleasedLocks(in: root.appending(path: "Packages"))
        try FileManager.default.moveItem(at: root.appending(path: "Packages"), to: root.appending(path: "Moved"))
        #expect(try await build("moved", workspaces: "Moved").isEmpty)
        try FileManager.default.removeItem(at: root.appending(path: "Package.resolved"))
        #expect(try await build("unpinned") == "unpinned\n")
    }

    @Test func editedDependenciesStayOutOfLaterBuilds() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let git = Process()
        git.executableURL = URL(filePath: "/bin/sh")
        git.arguments = ["-ec", #"""
        git init -q package
        cd package
        echo pinned > value
        git add value
        git -c user.name=Test -c user.email=test@example.com -c commit.gpgsign=false commit -qm Pin
        git rev-parse HEAD > ../revision
        """#]
        git.currentDirectoryURL = root
        try git.run()
        git.waitUntilExit()
        try #require(git.terminationStatus == 0)
        let sha = try String(contentsOf: root.appending(path: "revision"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)
        let lockfile = root.appending(path: "Package.resolved")
        try Data(#"{"pins":[{"identity":"package","state":{"revision":"\#(sha)"}}],"version":3}"#.utf8).write(to: lockfile)
        let executable = try script(#"""
        while [ "$1" != "-clonedSourcePackagesDirPath" ]; do shift || exit 2; done
        checkout="$2/checkouts/package"
        if [ ! -d "$checkout" ]; then mkdir -p "$2/checkouts"; git clone -q "$PWD/package" "$checkout"; fi
        cat "$checkout/value"
        if [ "$EDIT" = YES ]; then
            git -C "$checkout" update-index --skip-worktree value
            echo changed > "$checkout/value"
        fi
        """#, at: root)
        var runner = XcodeRunner(executableURL: executable)
        runner.packageWorkspacesDirectory = root.appending(path: "workspaces")
        var request = XcodeBuildRequest(source: .package(root), scheme: "App", outputDirectory: root)
        request.environment["EDIT"] = "YES"
        _ = try await runner.run(.build, request: request)
        request.environment["EDIT"] = "NO"
        let result = try await runner.run(.build, request: request)
        #expect(try String(contentsOf: result.logURL, encoding: .utf8) == "pinned\n")
    }

    @Test(arguments: [false, true])
    func preservingPackagePathsThroughALink(nested: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let derived = root.appending(path: "Build")
        let packages = nested ? derived.appending(path: "Packages") : root.appending(path: "BuildPackages")
        try FileManager.default.createDirectory(at: packages, withIntermediateDirectories: true)
        let link = root.appending(path: "Link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: packages)
        let executable = try script("printf '%s\\n' \"$@\"", at: root)
        var request = XcodeBuildRequest(source: .package(root), scheme: "App", outputDirectory: root)
        request.derivedDataDirectory = derived
        request.arguments = ["-clonedSourcePackagesDirPath", "Link/Checkouts"]
        var cache = CompilationCache(directory: root.appending(path: "CAS"))
        cache.keepsPackageSourcePaths = true
        request.compilationCache = cache
        let result = try await XcodeRunner(executableURL: executable).run(.build, request: request)
        let log = try String(contentsOf: result.logURL, encoding: .utf8)
        for compiler in ["CLANG", "SWIFT"] {
            let mappings = log.split(separator: "\n").first { $0.hasPrefix("\(compiler)_OTHER_PREFIX_MAPPINGS=") }
            #expect((mappings?.contains("/^xcodeRunnerDerivedData") == true) == !nested)
            #expect(mappings?.contains("Checkouts=") != true)
        }
    }

    @Test func capturesOutputAndPreservesArgumentsWithSpaces() async throws {
        let root = URL.temporaryDirectory.appending(path: "Runner tests " + UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try script("printf '%s\\n' \"$@\"; printf 'stderr marker\\n' >&2; printf '%s\\n' \"$TEST_VALUE\"", at: root)
        var request = XcodeBuildRequest(
            source: .package(root), scheme: "Scheme with spaces", outputDirectory: root.appending(path: "output")
        )
        request.environment["TEST_VALUE"] = "environment value"
        request.compilationCache = CompilationCache(directory: root.appending(path: "CAS"))
        request.arguments = ["SWIFT_ENABLE_PREFIX_MAPPING=from job arguments"]
        request.buildSettings["SWIFT_ENABLE_PREFIX_MAPPING"] = "from explicit settings"
        let result = try await XcodeRunner(executableURL: executable).run(.build, request: request)
        let log = try String(contentsOf: result.logURL, encoding: .utf8)
        #expect(result.succeeded)
        #expect(log.contains("Scheme with spaces\n"))
        #expect(log.contains(root.path(percentEncoded: false)))
        #expect(result.logURL.deletingLastPathComponent().pathExtension == "noindex")
        #expect(log.contains("stderr marker"))
        #expect(log.contains("environment value"))
        #expect(log.split(separator: "\n").filter { $0.hasPrefix("SWIFT_ENABLE_PREFIX_MAPPING=") }
            == ["SWIFT_ENABLE_PREFIX_MAPPING=YES", "SWIFT_ENABLE_PREFIX_MAPPING=from job arguments", "SWIFT_ENABLE_PREFIX_MAPPING=from explicit settings"])
    }

    enum SigningConfiguration: CaseIterable {
        case project, argument, environment, managedEnvironment, mixed, noIdentity, otherTeam, unavailable, byName, simulatorID
        case pinned, rotated, otherApp, missingBundle, missingTeam
    }

    @Test(arguments: SigningConfiguration.allCases)
    func developmentSigningUsesXcodesResolvedOverrides(_ configuration: SigningConfiguration) async throws {
        let root = URL.temporaryDirectory.appending(path: "Signing " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try script(#"""
        case " $* " in
            *" -showBuildSettings "*)
                case " $* " in
                    *" -destination platform=macOS -showBuildSettings "*|*" -destination name=My Mac -showBuildSettings "*) platform=macosx ;;
                    *" -destination id=fixture -showBuildSettings "*) platform=iphonesimulator ;;
                    *) exit 2 ;;
                esac
                case " $* " in *" -destination "*" -destination "*) exit 2 ;; esac
                case " $* " in *" -retry-tests-on-failure "*|*" -test-iterations "*) exit 2 ;; esac
                [ "$RESOLVED" != "unavailable" ] || exit 1
                echo 'Loading build settings'
                printf '[{"buildSettings":{"PLATFORM_NAME":"%s","PRIVATE_VALUE":"hidden",%s}}]' "$platform" "$RESOLVED"
                exit 0 ;;
        esac
        case " $* " in *" -test-iterations 3 -retry-tests-on-failure "*) ;; *) exit 2 ;; esac
        printf '%s\n' "$@"
        case "$XCODE_XCCONFIG_FILE" in
            */XcodeRunnerOverrides.xcconfig)
                echo "effective configuration"
                cat "$XCODE_XCCONFIG_FILE" ;;
        esac
        if [ -f signing ]; then echo signed; else echo unsigned; fi
        """#, at: root)
        var request = XcodeBuildRequest(source: .workspace(root.appending(path: "App.xcworkspace")), scheme: "App",
                                        outputDirectory: root)
        let enabled = [.argument, .mixed, .managedEnvironment, .byName, .pinned].contains(configuration)
        request.developmentIdentity = DevelopmentSigningIdentity(name: "Apple Development: Fixture", selector: String(repeating: "A", count: 40),
                                                                team: "TEAM", managedBundles: ["app.test"])
        request.environment["RESOLVED"] = enabled || configuration == .simulatorID
            ? #""CODE_SIGNING_ALLOWED":"YES","CODE_SIGN_IDENTITY":"Apple Development","DEVELOPMENT_TEAM":"TEAM","PRODUCT_BUNDLE_IDENTIFIER":"app.test""#
            : #""CODE_SIGNING_ALLOWED":"NO","CODE_SIGN_IDENTITY":"Apple Development""#
        switch configuration {
        case .project: break
        case .pinned, .rotated:
            let selector = String(repeating: configuration == .pinned ? "A" : "B", count: 40)
            request.environment["RESOLVED"] = #""CODE_SIGNING_ALLOWED":"YES","CODE_SIGN_IDENTITY":"\#(selector)","DEVELOPMENT_TEAM":"TEAM","PRODUCT_BUNDLE_IDENTIFIER":"app.test""#
        case .byName: request.destination = .specifier("name=My Mac")
        case .simulatorID: request.destination = .specifier("id=fixture")
        case .unavailable: request.environment["RESOLVED"] = "unavailable"
        case .noIdentity:
            request.arguments = ["CODE_SIGN_IDENTITY="]
            request.environment["RESOLVED"] = #""CODE_SIGNING_ALLOWED":"YES""#
        case .otherTeam:
            request.environment["RESOLVED"] = #""CODE_SIGNING_ALLOWED":"YES","CODE_SIGN_IDENTITY":"Apple Development","DEVELOPMENT_TEAM":"OTHER","PRODUCT_BUNDLE_IDENTIFIER":"app.test""#
        case .missingBundle:
            request.environment["RESOLVED"] = #""CODE_SIGNING_ALLOWED":"YES","CODE_SIGN_IDENTITY":"Apple Development","DEVELOPMENT_TEAM":"TEAM""#
        case .missingTeam:
            request.environment["RESOLVED"] = #""CODE_SIGNING_ALLOWED":"YES","CODE_SIGN_IDENTITY":"Apple Development","DEVELOPMENT_TEAM":"","PRODUCT_BUNDLE_IDENTIFIER":"app.test""#
        case .otherApp:
            request.environment["RESOLVED"] = #""CODE_SIGNING_ALLOWED":"YES","CODE_SIGN_IDENTITY":"Apple Development","DEVELOPMENT_TEAM":"TEAM","PRODUCT_BUNDLE_IDENTIFIER":"app.unrelated""#
        case .argument:
            request.buildSettings["CODE_SIGNING_ALLOWED"] = "NO"
            request.arguments = ["-xcconfig", "Development.xcconfig"]
        case .environment:
            request.buildSettings["CODE_SIGNING_ALLOWED"] = "YES"
            request.environment["XCODE_XCCONFIG_FILE"] = "Unsigned.xcconfig"
        case .managedEnvironment:
            request.environment["XCODE_XCCONFIG_FILE"] = "Local settings.xcconfig"
            try "CODE_SIGN_STYLE=Automatic\n".write(to: root.appending(path: "Local settings.xcconfig"), atomically: true, encoding: .utf8)
        case .mixed:
            request.buildSettings["CODE_SIGNING_ALLOWED"] = "NO"
            request.destination = .specifier("platform=iOS Simulator")
            request.arguments = ["-destination", "platform=macOS", "-xcconfig", "Development.xcconfig"]
        }
        var runner = XcodeRunner(executableURL: executable)
        request.arguments += ["-test-iterations", "3", "-retry-tests-on-failure"]
        let marker = root.appending(path: "signing")
        let profile = UUID().uuidString.lowercased()
        let selection = DevelopmentProfileSelection(team: "TEAM", specifiers: ["app.test": profile, "app.test.login-extension": profile])
        runner.prepareDevelopmentSigning = {
            try Data().write(to: marker)
            return DevelopmentSigningSession(profiles: enabled && configuration != .argument ? selection : nil) {
                try FileManager.default.removeItem(at: marker)
            }
        }
        let result = try await runner.run(.test, request: request)
        let log = try String(contentsOf: result.logURL, encoding: .utf8)
        #expect(log.split(separator: "\n").last == (enabled ? "signed" : "unsigned"))
        #expect(!log.contains("PRIVATE_VALUE"))
        #expect(log.contains("Set CODE_SIGN_IDENTITY to Apple Development") == (configuration == .pinned || configuration == .rotated))
        if enabled && configuration != .argument {
            if configuration == .mixed || configuration == .managedEnvironment {
                #expect(log.contains("effective configuration\n"))
                #expect(!FileManager.default.fileExists(atPath: result.jobDirectory.appending(path: "XcodeRunnerOverrides.xcconfig").path))
            }
            if configuration == .managedEnvironment { #expect(log.contains("/Local settings.xcconfig\"")) }
            #expect(log.contains("XCH_PROFILE_macosx_TEAM_app.test.login-extension=\(profile)"))
            #expect(log.contains("XCH_SIGN_STYLE_macosx_TEAM_app.test=Manual"))
            #expect(log.contains("PROVISIONING_PROFILE_SPECIFIER=$(XCH_PROFILE_$(PLATFORM_NAME)_$(DEVELOPMENT_TEAM)_$(PRODUCT_BUNDLE_IDENTIFIER):default=$(inherited))"))
        } else {
            #expect(!log.contains("XCH_PROFILE"))
        }
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test(arguments: [false, true])
    func explicitBuildServiceOverridesEnvironmentWhenConfigured(_ isConfigured: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: "Build service " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try script("printf '%s\\n' \"$SWBBUILDSERVICE_PATH\" \"$XCBBUILDSERVICE_PATH\"", at: root)
        var request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root)
        request.environment = [
            "SWBBUILDSERVICE_PATH": "/existing/service",
            "XCBBUILDSERVICE_PATH": "/existing/legacy-service",
        ]
        var runner = XcodeRunner(executableURL: executable)
        let customService = root.appending(path: "Custom service.bundle/SWBBuildServiceBundle")
        if isConfigured { runner.buildServiceExecutableURL = customService }

        let result = try await runner.run(.build, request: request)
        let log = try String(contentsOf: result.logURL, encoding: .utf8)
        let expectedService = isConfigured ? customService.path(percentEncoded: false) : "/existing/service"
        #expect(log == expectedService + "\n/existing/legacy-service\n")
    }

    enum CachedBuildOutcome: String, CaseIterable, Sendable {
        case recovered, externalConfiguration, retryFailed, cacheDisabledByArgument, cacheDisabledBySetting, testWithoutBuilding
        case otherServiceCrash, otherCompilerFailure, warmingCache

        var retries: Bool { self == .recovered || self == .externalConfiguration || self == .retryFailed }
    }

    @Test(arguments: CachedBuildOutcome.allCases)
    func recoversOnlyFromCachedDiagnosticsCrashes(_ outcome: CachedBuildOutcome) async throws {
        let root = URL.temporaryDirectory.appending(path: "Cache recovery " + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try script(#"""
        set -eu
        action="$1"
        cache=project
        swift_cache=project
        clang_cache=project
        while [ "$#" -gt 0 ]; do
            case "$1" in
                -resultBundlePath) shift; bundle="$1" ;;
                COMPILATION_CACHE_ENABLE_CACHING=*) cache="${1#*=}" ;;
                SWIFT_ENABLE_COMPILE_CACHE=*) swift_cache="${1#*=}" ;;
                CLANG_ENABLE_COMPILE_CACHE=*) clang_cache="${1#*=}" ;;
            esac
            shift
        done
        mkdir "$bundle"
        echo "$action cache=$cache"
        if [ "$cache" = NO ] && [ "$OUTCOME" = externalConfiguration ]; then
            original=$(sed -n 's/^#include? "\(.*\)"$/\1/p' "$XCODE_XCCONFIG_FILE")
            [ "$original" -ef "$BUILD_CONFIGURATION" ]
            grep -Fx 'SWIFT_ENABLE_COMPILE_CACHE=NO' "$XCODE_XCCONFIG_FILE" >/dev/null
        fi
        if [ "$cache" = NO ] && { [ "$OUTCOME" = recovered ] || [ "$OUTCOME" = externalConfiguration ]; }; then
            [ "$swift_cache" = NO ] && [ "$clang_cache" = NO ] || exit 66
            echo '** TEST SUCCEEDED **'
            exit 0
        fi
        if [ "$OUTCOME" != otherServiceCrash ]; then
            printf '%s\n' 'bad_optional_access was thrown in -fno-exceptions mode' >&2
        fi
        echo 'SwiftCompile normal arm64'
        if [ "$OUTCOME" != otherCompilerFailure ]; then
            echo 'error: unexpected service error: The Xcode build system has crashed. Build again to continue.'
        fi
        if [ "$swift_cache" = NO ] && [ "$OUTCOME" = retryFailed ]; then exit 70; fi
        exit 65
        """#, at: root)
        var request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root.appending(path: "output"))
        if outcome != .externalConfiguration {
            request.compilationCache = CompilationCache(directory: root.appending(path: "CAS"))
        }
        request.environment = ["OUTCOME": outcome.rawValue, "XCODE_XCCONFIG_FILE": ""]
        if outcome == .cacheDisabledByArgument {
            request.arguments = ["SWIFT_ENABLE_COMPILE_CACHE=YES", "SWIFT_ENABLE_COMPILE_CACHE = NO"]
        }
        if outcome == .cacheDisabledBySetting {
            request.arguments = ["SWIFT_ENABLE_COMPILE_CACHE=YES"]
            request.buildSettings["SWIFT_ENABLE_COMPILE_CACHE"] = "NO"
        }
        if outcome == .retryFailed {
            request.buildSettings["COMPILATION_CACHE_ENABLE_CACHING"] = "NO"
        }
        if outcome == .recovered {
            request.arguments = ["SWIFT_ENABLE_COMPILE_CACHE=NO", "SWIFT_ENABLE_COMPILE_CACHE = YES"]
            request.buildSettings["CLANG_ENABLE_COMPILE_CACHE"] = "YES"
        }
        if outcome == .externalConfiguration {
            let configuration = root.appending(path: "Local settings.xcconfig")
            try "SWIFT_ENABLE_COMPILE_CACHE = YES\n".write(to: configuration, atomically: true, encoding: .utf8)
            request.environment["XCODE_XCCONFIG_FILE"] = configuration.lastPathComponent
            request.environment["BUILD_CONFIGURATION"] = configuration.path(percentEncoded: false)
        }
        let action: XcodeBuildAction = switch outcome {
        case .testWithoutBuilding: .testWithoutBuilding
        case .warmingCache: .buildForTesting
        case .retryFailed: .build
        default: .test
        }
        let streamed = root.appending(path: "streamed")
        try Data().write(to: streamed)
        let handle = try FileHandle(forWritingTo: streamed)
        defer { try? handle.close() }

        let result: XcodeBuildResult
        do {
            var runner = XcodeRunner(executableURL: executable)
            if outcome == .warmingCache { runner.observeCacheWarmup = { _ in } }
            result = try await runner.run(action, request: request) {
                try handle.write(contentsOf: $0)
            }
        } catch let failure as XcodeBuildFailure {
            result = try #require(failure.result)
        }
        let expectedExit: Int32 = switch outcome {
        case .recovered, .externalConfiguration: 0
        case .retryFailed: 70
        default: 65
        }
        #expect(result.status == .exited(expectedExit))
        let log = try String(contentsOf: result.logURL, encoding: .utf8)
        #expect(log == (try String(contentsOf: streamed, encoding: .utf8)))
        let attempts = log.split(separator: "\n").filter { $0.hasPrefix("\(action.rawValue) cache=") }
        let firstCache: String = switch outcome {
        case .retryFailed: "NO"
        case .externalConfiguration: "project"
        default: "YES"
        }
        let expectedAttempts = ["\(action.rawValue) cache=\(firstCache)"]
            + (outcome.retries ? ["\(action.rawValue) cache=NO"] : [])
        #expect(attempts.map(String.init) == expectedAttempts)
        let firstBundle = result.jobDirectory.appending(path: "Results-before-cache-retry.xcresult")
        #expect(FileManager.default.fileExists(atPath: firstBundle.path) == outcome.retries)
        if outcome.retries {
            let firstCrash = try #require(log.range(of: "The Xcode build system has crashed."))
            let reason = try #require(log.range(of: "Retrying with compilation caching disabled"))
            _ = try #require(log.range(of: "\(action.rawValue) cache=NO", range: reason.upperBound..<log.endIndex))
            #expect(firstCrash.upperBound < reason.lowerBound)
            #expect(log.contains("Uncached xcodebuild exited with status \(expectedExit)."))
        }
    }

    @Test func nonzeroExitRetainsStatusAndDiagnostics() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = try script("""
        set -eu
        while [ "$1" != "-derivedDataPath" ]; do shift; done
        mkdir -p "$2/SourcePackages/artifacts/sdk"
        touch "$2/SourcePackages/artifacts/sdk/binary"
        chmod 555 "$2/SourcePackages/artifacts/sdk"
        echo 'build failure' >&2
        exit 7
        """, at: root)
        let request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root)
        var runner = XcodeRunner(executableURL: executable)
        runner.removesImplicitDerivedData = true
        do {
            _ = try await runner.run(.test, request: request)
            Issue.record("A failing tool returned successfully.")
        } catch let error as XcodeBuildFailure {
            let result = try #require(error.result)
            #expect(result.status == .exited(7))
            #expect(!FileManager.default.fileExists(atPath: result.derivedDataDirectory.path))
            #expect(error.underlyingError == nil)
            #expect(error.cleanupErrors.isEmpty)
            #expect(try String(contentsOf: result.logURL, encoding: .utf8).contains("build failure"))
        }
    }

    @Test func missingExecutablePreservesTheUnderlyingError() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        defer { try? FileManager.default.removeItem(at: root) }
        let request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root)
        do {
            _ = try await XcodeRunner(executableURL: root.appending(path: "missing")).run(.build, request: request)
            Issue.record("A missing executable returned successfully.")
        } catch let error as XcodeBuildFailure {
            let result = try #require(error.result)
            #expect(result.status == .executionFailed)
            #expect(error.underlyingError != nil)
            #expect(FileManager.default.fileExists(atPath: result.logURL.path(percentEncoded: false)))
        }
    }

    @Test(arguments: [false, true])
    func missingParentFailsWithoutCreatingFolders(cacheOnly: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        // A storage folder on an unmounted volume looks like a missing parent.
        let unavailable = root.appending(path: "Unmounted volume")
        let marker = root.appending(path: "unexpected-payload")
        let executable = try script("touch \(marker.path)", at: root)
        var request = XcodeBuildRequest(
            source: .package(root), scheme: "Probe",
            outputDirectory: cacheOnly ? root.appending(path: "output") : unavailable.appending(path: "Build")
        )
        if cacheOnly { request.compilationCache = CompilationCache(directory: unavailable.appending(path: "CompilationCache")) }
        do {
            _ = try await XcodeRunner(executableURL: executable).run(.build, request: request)
            Issue.record("A missing storage folder returned successfully.")
        } catch let failure as XcodeBuildFailure {
            #expect(failure.underlyingError != nil)
        }
        #expect(!FileManager.default.fileExists(atPath: unavailable.path))
        #expect(!FileManager.default.fileExists(atPath: marker.path))
    }

    @Test func cancellationTerminatesTheProcessGroup() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let marker = root.appending(path: "ready")
        let executable = try script("sleep 120 &\nchild=$!\nprintf '%s %s\\n' \"$$\" \"$child\" > \"$READY_PATH.tmp\"\nmv \"$READY_PATH.tmp\" \"$READY_PATH\"\nwait \"$child\"", at: root)
        var request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root)
        request.environment["READY_PATH"] = marker.path(percentEncoded: false)
        var runner = XcodeRunner(executableURL: executable)
        runner.executionPool = try await Self.pool(at: root, maximumConcurrentJobs: 1)
        let configuredRunner = runner
        let task = Task { try await configuredRunner.run(.test, request: request) }
        defer { task.cancel() }
        try await waitForFile(marker)
        let pids = try String(contentsOf: marker, encoding: .utf8).split(whereSeparator: \.isWhitespace).compactMap { Int32($0) }
        #expect(pids.count == 2)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancellation returned successfully.")
        } catch let error as XcodeBuildFailure {
            #expect(error.result?.status == .cancelled)
        }
        let pool = try #require(configuredRunner.executionPool)
        try await pool.withSlot {}
        // A surviving process keeps this wait running until the suite time limit fails the test.
        for pid in pids {
            try await waitUntil { kill(pid, 0) == -1 }
        }
    }

    @Test func poolAcquisitionFailureDoesNotExecutePayload() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let blocked = root.appending(path: "pool")
        try Data().write(to: blocked)
        let marker = root.appending(path: "unexpected-payload")
        let pool = HostExecutionPool(directory: blocked)
        do {
            try await pool.withSlot { try Data().write(to: marker) }
            Issue.record("A pool I/O failure bypassed the limit.")
        } catch {
            #expect(!FileManager.default.fileExists(atPath: marker.path))
        }
    }

    @Test(arguments: [Int32(0), Int32(7)])
    func simulatorIsDeletedAfterSuccessOrFailure(exitCode: Int32) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identifier = UUID().uuidString
        let simulator = root.appending(path: "simctl")
        let deleted = root.appending(path: "deleted")
        let booted = root.appending(path: "booted")
        let selectedXcode = root.appending(path: "selected-xcode")
        try """
            #!/bin/sh
            case "$2" in
            create) touch \(root.appending(path: "created").path); echo \(identifier); printf '%s' "$DEVELOPER_DIR" > \(selectedXcode.path);;
            list)
                if [ -e \(root.appending(path: "created").path) ]; then
                    echo '{"devices":{"runtime":[{"udid":"\(identifier)","name":"fixture","isAvailable":true}]}}'
                else echo '{"devices":{}}'; fi;;
            bootstatus)
                [ "$3" = "\(identifier)" ] && [ "$4" = "-b" ] || exit 9
                touch \(booted.path);;
            delete) printf '%s' "$3" > \(deleted.path); rm \(root.appending(path: "created").path);;
            esac
            """.write(to: simulator, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: simulator.path)
        let executable = try script("[ -e \(booted.path) ] || exit 9; printf '%s\\n' \"$@\"; exit \(exitCode)", at: root)
        var runner = XcodeRunner(executableURL: executable, simulatorExecutableURL: simulator)
        runner.simulatorPool = SimulatorPool(directory: root.appending(path: "Simulators"))
        runner.executionPool = try await Self.pool(at: root, maximumConcurrentJobs: 1)
        var request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root.appending(path: "output"))
        request.destination = .managedSimulator(Self.freshSimulator)
        request.arguments = ["-parallel-testing-enabled", "NO"]
        request.environment["DEVELOPER_DIR"] = root.appending(path: "SelectedXcode").path
        let result: XcodeBuildResult
        do { result = try await runner.run(.test, request: request) }
        catch let failure as XcodeBuildFailure { result = try #require(failure.result) }
        #expect(result.status == .exited(exitCode))
        #expect(result.simulatorIdentifier == identifier)
        #expect(try String(contentsOf: deleted, encoding: .utf8) == identifier)
        let log = try String(contentsOf: result.logURL, encoding: .utf8)
        #expect(log.contains("-destination\nid=\(identifier)\n"))
        #expect(log.components(separatedBy: "-parallel-testing-enabled").count == 2)
        #expect(try String(contentsOf: selectedXcode, encoding: .utf8) == request.environment["DEVELOPER_DIR"])
    }

    @Test func simulatorBootFailureSkipsPayloadAndDeletesTheOwnedDevice() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identifier = UUID().uuidString
        let simulator = root.appending(path: "simctl")
        let deleted = root.appending(path: "deleted")
        let started = root.appending(path: "unexpected-payload")
        try """
            #!/bin/sh
            case "$2" in
            create) touch \(root.appending(path: "created").path); echo \(identifier);;
            list)
                if [ -e \(root.appending(path: "created").path) ]; then
                    echo '{"devices":{"runtime":[{"udid":"\(identifier)","name":"fixture","isAvailable":true}]}}'
                else echo '{"devices":{}}'; fi;;
            bootstatus) echo boot-failed >&2; exit 9;;
            delete) printf '%s' "$3" > \(deleted.path); rm \(root.appending(path: "created").path);;
            esac
            """.write(to: simulator, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: simulator.path)
        let executable = try script("touch \(started.path)", at: root)
        var runner = XcodeRunner(executableURL: executable, simulatorExecutableURL: simulator)
        runner.simulatorPool = SimulatorPool(directory: root.appending(path: "Simulators"))
        var request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root.appending(path: "output"))
        request.destination = .managedSimulator(Self.freshSimulator)
        do {
            _ = try await runner.run(.testWithoutBuilding, request: request)
            Issue.record("Simulator boot failure returned successfully.")
        } catch let failure as XcodeBuildFailure {
            #expect(failure.result == nil)
            let error = try #require(failure.underlyingError)
            #expect((error as NSError).domain == "XcodeRunnerKit.simctl")
            #expect(error.localizedDescription.contains("boot-failed"))
            #expect(failure.cleanupErrors.isEmpty)
        }
        #expect(!FileManager.default.fileExists(atPath: started.path))
        #expect(try String(contentsOf: deleted, encoding: .utf8) == identifier)
    }

    @Test func simulatorCleanupFailurePreservesBuildFailure() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identifier = UUID().uuidString
        let simulator = root.appending(path: "simctl")
        try """
            #!/bin/sh
            case "$2" in
            create) touch \(root.appending(path: "created").path); echo \(identifier);;
            list)
                if [ -e \(root.appending(path: "created").path) ]; then
                    echo '{"devices":{"runtime":[{"udid":"\(identifier)","name":"fixture","isAvailable":true}]}}'
                else echo '{"devices":{}}'; fi;;
            delete) echo deletion-failed >&2; exit 9;;
            esac
            """.write(to: simulator, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: simulator.path)
        let executable = try script("exit 7", at: root)
        var runner = XcodeRunner(executableURL: executable, simulatorExecutableURL: simulator)
        runner.simulatorPool = SimulatorPool(directory: root.appending(path: "Simulators"))
        var request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root)
        request.destination = .managedSimulator(Self.freshSimulator)
        do {
            _ = try await runner.run(.test, request: request)
            Issue.record("Cleanup failure returned successfully.")
        } catch let failure as XcodeBuildFailure {
            #expect(failure.result?.status == .exited(7))
            #expect(failure.result?.simulatorIdentifier == identifier)
            #expect(failure.cleanupErrors.count == 1)
            let cleanup = try #require(failure.cleanupErrors.first as? SimulatorCleanupFailure)
            #expect(cleanup.simulatorIdentifier == identifier)
            #expect(cleanup.underlyingError.localizedDescription.contains("deletion-failed"))
        }
    }

    @Test func cancellationDuringCreationStillDeletesTheOwnedDevice() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identifier = UUID().uuidString
        let ready = root.appending(path: "creating")
        let deleted = root.appending(path: "deleted")
        let simulator = root.appending(path: "simctl")
        try """
            #!/bin/sh
            case "$2" in
            create) touch \(ready.path); sleep 1; touch \(root.appending(path: "created").path); echo \(identifier);;
            list)
                if [ -e \(root.appending(path: "created").path) ]; then
                    echo '{"devices":{"runtime":[{"udid":"\(identifier)","name":"fixture","isAvailable":true}]}}'
                else echo '{"devices":{}}'; fi;;
            delete) touch \(deleted.path); rm \(root.appending(path: "created").path);;
            esac
            """.write(to: simulator, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: simulator.path)
        var runner = XcodeRunner(executableURL: root.appending(path: "must-not-start"), simulatorExecutableURL: simulator)
        runner.simulatorPool = SimulatorPool(directory: root.appending(path: "Simulators"))
        let configuredRunner = runner
        var request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root.appending(path: "output"))
        request.destination = .managedSimulator(Self.freshSimulator)
        let configured = request
        let task = Task { try await configuredRunner.run(.test, request: configured) }
        defer { task.cancel() }
        try await waitForFile(ready)
        task.cancel()
        do {
            _ = try await task.value
            Issue.record("Cancelled Simulator creation returned successfully.")
        } catch let failure as XcodeBuildFailure {
            #expect(failure.result == nil)
            #expect(failure.underlyingError is CancellationError)
        }
        #expect(FileManager.default.fileExists(atPath: deleted.path))
        #expect(!FileManager.default.fileExists(atPath: request.outputDirectory.path))
    }

    @Test(arguments: [Int32(0), Int32(7)])
    func cancellationDuringDeletionPreservesDiagnostics(exitCode: Int32) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let identifier = UUID().uuidString
        let ready = root.appending(path: "deleting")
        let finish = root.appending(path: "finish")
        let deleted = root.appending(path: "deleted")
        let simulator = root.appending(path: "simctl")
        try """
            #!/bin/sh
            case "$2" in
            create) touch \(root.appending(path: "created").path); echo \(identifier);;
            list)
                if [ -e \(root.appending(path: "created").path) ]; then
                    echo '{"devices":{"runtime":[{"udid":"\(identifier)","name":"fixture","isAvailable":true}]}}'
                else echo '{"devices":{}}'; fi;;
            delete)
                touch \(ready.path)
                while [ ! -e \(finish.path) ]; do sleep 0.02; done
                touch \(deleted.path)
                rm \(root.appending(path: "created").path);;
            esac
            """.write(to: simulator, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: simulator.path)
        let executable = try script("printf 'completed payload\\n'; exit \(exitCode)", at: root)
        var runner = XcodeRunner(executableURL: executable, simulatorExecutableURL: simulator)
        runner.simulatorPool = SimulatorPool(directory: root.appending(path: "Simulators"))
        runner.executionPool = try await Self.pool(at: root, maximumConcurrentJobs: 1)
        var request = XcodeBuildRequest(source: .package(root), scheme: "Probe", outputDirectory: root.appending(path: "output"))
        request.destination = .managedSimulator(Self.freshSimulator)
        let configuredRunner = runner
        let configuredRequest = request
        let task = Task { try await configuredRunner.run(.test, request: configuredRequest) }
        defer {
            task.cancel()
            try? Data().write(to: finish)
        }
        try await waitForFile(ready)
        task.cancel()
        try Data().write(to: finish)
        do {
            _ = try await task.value
            Issue.record("Cancellation during Simulator deletion returned successfully.")
        } catch let failure as XcodeBuildFailure {
            let result = try #require(failure.result)
            #expect(result.status == (exitCode == 0 ? .cancelled : .exited(exitCode)))
            #expect(result.simulatorIdentifier == identifier)
            #expect(try String(contentsOf: result.logURL, encoding: .utf8).contains("completed payload"))
        }
        #expect(FileManager.default.fileExists(atPath: deleted.path))
        let pool = try #require(configuredRunner.executionPool)
        try await pool.withSlot {}
    }

    private static var freshSimulator: SimulatorConfiguration {
        var configuration = SimulatorConfiguration(runtimeIdentifier: "runtime", deviceTypeIdentifier: "device")
        configuration.reusesDevice = false
        return configuration
    }

    private static func pool(at root: URL, maximumConcurrentJobs: Int) async throws -> HostExecutionPool {
        let pool = HostExecutionPool(directory: root.appending(path: "pool"))
        try await pool.configure(maximumConcurrentJobs: maximumConcurrentJobs)
        return pool
    }

    private func script(_ body: String, at root: URL) throws -> URL {
        let url = root.appending(path: "tool")
        try ("#!/bin/sh\n" + body + "\n").write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path(percentEncoded: false))
        return url
    }

    private func waitForFile(_ url: URL) async throws {
        try await waitUntil { FileManager.default.fileExists(atPath: url.path) }
    }

    private func waitForWaitingCount(_ count: Int, in pool: HostExecutionPool) async throws {
        try await waitUntil { try await pool.status()?.waitingJobCount == count }
    }

    /// A process that another test starts holds a copy of each lock that a finished build released until it runs
    /// its program. A build that finds its checkout locked takes another one.
    private func waitForReleasedLocks(in directory: URL) async throws {
        try await waitUntil {
            let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []
            return files.filter { $0.pathExtension == "lock" }.allSatisfy { lock in
                let descriptor = open(lock.path, O_RDONLY | O_EXLOCK | O_NONBLOCK | O_CLOEXEC | O_CLOFORK)
                guard descriptor >= 0 else { return false }
                close(descriptor)
                return true
            }
        }
    }
}
