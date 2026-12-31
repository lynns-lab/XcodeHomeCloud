@testable import CompilerCacheKit
import ComputeKit
import Dispatch
import DistributionKit
import Foundation
import RunnerBuildKit
import SecretsManagerKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp
@testable import XcodeRunnerCLI

extension HostPairingTests {
    @Test func localCachePreservesExistingProjectSettingsAndUserEdits() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root, githubRepository: .init(id: 1, fullName: "owner/Project"))
        let checkout = try await Checkout.containing(directory.appending(path: "App"))
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        let modern = directory.appending(path: "App/App.xcodeproj/project.xcproj")
        let legacy = directory.appending(path: "Legacy.xcodeproj/project.pbxproj")
        let settings = directory.appending(path: "App/Debug.xcconfig")
        let original = """
        { "configurations": [
            { "name": "Debug", "file": "Debug.xcconfig" },
            { "name": "Release" }, // Xcode preserves trailing commas.
        ], "files": /* Products */ [{ "path": "Debug.xcconfig" }], "targets": [] }
        """
        let pbx = """
        // !$*UTF8*$!
        { objects = {
            A = { isa = PBXProject; mainGroup = B; buildConfigurationList = C; };
            B = { isa = PBXGroup; children = (); sourceTree = "<group>"; };
            C = { isa = XCConfigurationList; buildConfigurations = (D, E); };
            D /* Debug */ = { isa = XCBuildConfiguration; name = Debug; };
            E = { isa = XCBuildConfiguration; name = Release; };
        }; rootObject = A; }
        """
        for (file, text) in [(modern, original), (legacy, pbx), (settings, "SETTING = value")] {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        let ignore = directory.appending(path: ".gitignore")
        try "ignored\n*.xcconfig".write(to: ignore, atomically: true, encoding: .utf8)
        var project = try CacheProject(checkout, locations: locations)
        let first = try await project.enable()
        let local = try #require(try await Cache.enabled(for: directory, locations: locations))
        #expect(local.repository == "owner/project")
        let files = try await checkout.files()
        #expect(!files.contains(LocalCompilationCache.filename))
        #expect(files.contains("HomeCloud.xcconfig"))
        #expect(try String(contentsOf: modern, encoding: .utf8).components(separatedBy: "\"files\"").count == 2)
        #expect(try String(contentsOf: local.configuration, encoding: .utf8).contains("$(DERIVED_DATA_DIR)/SourcePackages=/^xcodeRunnerPackages"))
        #expect(try String(contentsOf: modern, encoding: .utf8).components(separatedBy: "../HomeCloud.xcconfig").count == 3)
        #expect(try String(contentsOf: legacy, encoding: .utf8).components(separatedBy: "baseConfigurationReference =").count == 3)
        // Git can restore only the tracked files, leaving the local configuration.
        try "ignored\n*.xcconfig".write(to: ignore, atomically: true, encoding: .utf8)
        try original.write(to: modern, atomically: true, encoding: .utf8)
        var again = try CacheProject(checkout, locations: locations)
        let second = try await again.enable()
        #expect(first.additions == second.additions)
        let vendor = directory.appending(path: "App/HomeCloud.xcconfig")
        try "VENDOR = YES\n".write(to: vendor, atomically: true, encoding: .utf8)
        try "#include \"App/HomeCloud.xcconfig\"\n".write(to: directory.appending(component: "Extra.xcconfig"), atomically: true, encoding: .utf8)
        let changed = try String(contentsOf: settings, encoding: .utf8)
        #expect(changed == "SETTING = value\n#include? \"../HomeCloud.local.xcconfig\"\n")
        try (changed.replacingOccurrences(of: "value", with: "changed") + "SECOND = later\n").write(to: settings, atomically: true, encoding: .utf8)
        var disable = try CacheProject(checkout, locations: locations)
        try await disable.disable()
        #expect(try String(contentsOf: settings, encoding: .utf8) == "SETTING = changed\nSECOND = later\n")
        #expect(try String(contentsOf: modern, encoding: .utf8) == original)
        #expect(try String(contentsOf: legacy, encoding: .utf8) == pbx)
        #expect(try String(contentsOf: ignore, encoding: .utf8) == "ignored\n*.xcconfig")
        #expect(!FileManager.default.fileExists(atPath: first.configuration.path))
        #expect(!FileManager.default.fileExists(atPath: directory.appending(component: "HomeCloud.xcconfig").path))
        #expect(FileManager.default.fileExists(atPath: vendor.path))
        #expect(try locations.load(checkout.root) == nil)
    }

    @Test func disablingPreservesLongerPathsAndCommentedIncludes() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root)
        let checkout = try await Checkout.containing(directory)
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        let file = directory.appending(path: "App.xcodeproj/project.xcproj")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = """
        {"configurations": [{"name":"Debug","file":"Debug.xcconfig"},{"name":"Release"}],
         "files":[{"path":"Debug.xcconfig"},{"path":"HomeCloud.xcconfig"}]}
        """
        try text.write(to: file, atomically: true, encoding: .utf8)
        let ignore = directory.appending(component: ".gitignore")
        let config = directory.appending(component: "Debug.xcconfig")
        let paths = "Subproject/HomeCloud.local.xcconfig\n.build/\n"
        let lines = "// #include? \"HomeCloud.local.xcconfig\"\nSETTING = value\n"
        try paths.write(to: ignore, atomically: true, encoding: .utf8)
        try lines.write(to: config, atomically: true, encoding: .utf8)
        var project = try CacheProject(checkout, locations: locations)
        _ = try await project.enable()
        #expect(try String(contentsOf: file, encoding: .utf8).components(separatedBy: "HomeCloud.xcconfig").count == 3)
        var disable = try CacheProject(checkout, locations: locations)
        try await disable.disable()
        #expect(try String(contentsOf: file, encoding: .utf8) == text)
        #expect(try String(contentsOf: ignore, encoding: .utf8) == paths)
        #expect(try String(contentsOf: config, encoding: .utf8) == lines)
    }

    @Test func aDuplicatedConfigurationKeepsItsSharedBaseFile() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root)
        let checkout = try await Checkout.containing(directory)
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        let file = directory.appending(path: "App.xcodeproj/project.xcproj")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try #"{"configurations":[{"name":"Debug"}],"files":[]}"#.write(to: file, atomically: true, encoding: .utf8)
        let ignore = directory.appending(component: ".gitignore")
        let rules = "!/HomeCloud.xcconfig\n*.xcconfig\n/HomeCloud.local.xcconfig\n!/HomeCloud.local.xcconfig\n"
        try rules.write(to: ignore, atomically: true, encoding: .utf8)
        var project = try CacheProject(checkout, locations: locations)
        let record = try await project.enable()
        let files = try await checkout.files()
        #expect(files.contains("HomeCloud.xcconfig"))
        #expect(!files.contains(LocalCompilationCache.filename))
        let source = try String(contentsOf: file, encoding: .utf8)
        let duplicate = source.replacingOccurrences(of: #""name":"Debug"}"#, with: #""name":"Debug"},{"file":"HomeCloud.xcconfig","name":"Copy"}"#)
        try duplicate.write(to: file, atomically: true, encoding: .utf8)
        var disable = try CacheProject(checkout, locations: locations)
        try await disable.disable()
        #expect(try await checkout.files().contains("HomeCloud.xcconfig"))
        #expect(!FileManager.default.fileExists(atPath: record.configuration.path))
        #expect(try String(contentsOf: file, encoding: .utf8).components(separatedBy: "HomeCloud.xcconfig").count == 3)
    }

    @Test func disableOnlyRemovesTheReferenceAddedToRelease() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root)
        let checkout = try await Checkout.containing(directory)
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        let projectFile = directory.appending(path: "App.xcodeproj/project.xcproj")
        try FileManager.default.createDirectory(at: projectFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        let text = """
        {"configurations": [{ "file": "HomeCloud.xcconfig","name":"Debug"},{"name":"Release"}],
         "files":[{"path":"HomeCloud.xcconfig"}]}
        """
        try text.write(to: projectFile, atomically: true, encoding: .utf8)
        let shared = directory.appending(component: "HomeCloud.xcconfig")
        let base = "// Generated by xcode-runner cache enable\n#include? \"HomeCloud.local.xcconfig\"\n"
        try base.write(to: shared, atomically: true, encoding: .utf8)
        var project = try CacheProject(checkout, locations: locations)
        let record = try await project.enable()
        let formatted = """
        {"configurations": [{ "file": "HomeCloud.xcconfig","name":"Debug"},{"name":"Release", "file" : "HomeCloud.xcconfig" /* selection */ // generated, keep this last
         , "settings": {}}],
         "files":[{"path":"HomeCloud.xcconfig"}]}
        """
        try formatted.write(to: projectFile, atomically: true, encoding: .utf8)
        var disable = try CacheProject(checkout, locations: locations)
        try await disable.disable()
        let restoredText = try String(contentsOf: projectFile, encoding: .utf8)
        #expect(restoredText.contains("/* selection */ // generated, keep this last"))
        #expect(restoredText.contains(#"{ "file": "HomeCloud.xcconfig","name":"Debug"}"#))
        #expect(restoredText.components(separatedBy: "HomeCloud.xcconfig").count == 3)
        #expect(try String(contentsOf: shared, encoding: .utf8) == base)
        var second = try CacheProject(checkout, locations: locations)
        _ = try await second.enable()
        try text.write(to: projectFile, atomically: true, encoding: .utf8)
        var restored = try CacheProject(checkout, locations: locations)
        try await restored.disable()
        #expect(!FileManager.default.fileExists(atPath: record.configuration.path))
        #expect(try locations.load(checkout.root) == nil)
    }

    @Test func legacyProjectKeepsCopiedReferencesToAnExistingBase() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let checkout = try await Checkout.containing(makeCheckout(at: root))
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        let project = checkout.root.appending(path: "App.xcodeproj/project.pbxproj")
        try FileManager.default.createDirectory(at: project.deletingLastPathComponent(), withIntermediateDirectories: true)
        let base = checkout.root.appending(component: "HomeCloud.xcconfig")
        try "// Generated by xcode-runner cache enable\n#include? \"HomeCloud.local.xcconfig\"\n".write(to: base, atomically: true, encoding: .utf8)
        try """
        { objects = {
            A = { isa = PBXProject; mainGroup = B; buildConfigurationList = C; };
            B = { isa = PBXGroup; children = (); sourceTree = "<group>"; };
            X = { isa = PBXFileReference; path = Sources//Example.swift; };
            Y = { isa = PBXShellScriptBuildPhase; shellScript = "echo \\
        'ok'"; };
            Z = { isa = PBXShellScriptBuildPhase; shellScript = 'echo {'; };
            C = { isa = XCConfigurationList; buildConfigurations = (App-Debug /* Debug */); };
            App-Debug = { isa = XCBuildConfiguration; name = Debug; };
        }; rootObject = A; }
        """.write(to: project, atomically: true, encoding: .utf8)
        var enable = try CacheProject(checkout, locations: locations)
        let record = try await enable.enable()
        let reference = try #require(record.additions.values.joined().compactMap(\.fileID).first)
        let copy = "E /* Copy */ = {\n\t\t\tbaseConfigurationReference = \(reference) /* HomeCloud.xcconfig */; isa = XCBuildConfiguration; name = Copy; };"
        let edited = try String(contentsOf: project, encoding: .utf8)
            .replacingOccurrences(of: "baseConfigurationReference =", with: "'baseConfigurationReference' =")
            .replacingOccurrences(of: "/* HomeCloud.xcconfig */;", with: "/* HomeCloud.xcconfig */ /* Keep this note */;")
            .replacingOccurrences(of: "(App-Debug /* Debug */); };\n", with: "(App-Debug /* Debug */, E /* Copy */); }; " + copy + " ")
        try edited.write(to: project, atomically: true, encoding: .utf8)
        var disable = try CacheProject(checkout, locations: locations)
        try await disable.disable()
        let restored = try String(contentsOf: project, encoding: .utf8)
        #expect(restored.contains(copy))
        #expect(restored.contains("/* Keep this note */"))
        #expect(restored.contains("\(reference) /* HomeCloud.xcconfig */ = {isa = PBXFileReference;"))
        #expect(restored.components(separatedBy: "baseConfigurationReference").count == 2)
    }

    @Test func disablingKeepsARequiredIncludeAndReportsAMovedCheckout() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root)
        let checkout = try await Checkout.containing(directory)
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        let file = directory.appending(path: "App.xcodeproj/project.xcproj")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let original = #"{"configurations":[{"name":"Debug"}]}"#
        try original.write(to: file, atomically: true, encoding: .utf8)
        var project = try CacheProject(checkout, locations: locations)
        let record = try await project.enable()
        let moved = root.appending(component: "Renamed")
        try FileManager.default.moveItem(at: directory, to: moved)
        var missing = try await CacheProject(Checkout.containing(moved), locations: locations)
        await #expect(throws: HostSettingsError.self) { try await missing.disable() }
        try FileManager.default.moveItem(at: moved, to: directory)
        try await git("config", "--local", "submodule.recurse", "true", in: directory)
        try await git("config", "--local", "color.grep", "always", in: directory)
        try "#include \"../HomeCloud.xcconfig\"\n".write(to: directory.appending(path: "App/Extra.xcconfig"), atomically: true, encoding: .utf8)
        let base = directory.appending(component: "HomeCloud.xcconfig")
        let generated = try String(contentsOf: base, encoding: .utf8)
        try generated.replacingOccurrences(of: "#include?", with: "#include").write(to: base, atomically: true, encoding: .utf8)
        var modified = try CacheProject(checkout, locations: locations)
        await #expect(throws: HostSettingsError.self) { try await modified.disable() }
        #expect(FileManager.default.fileExists(atPath: record.configuration.path))
        try generated.write(to: base, atomically: true, encoding: .utf8)
        var disable = try CacheProject(checkout, locations: locations)
        try await disable.disable()
        #expect(try String(contentsOf: file, encoding: .utf8) == original)
        #expect(FileManager.default.fileExists(atPath: directory.appending(component: "HomeCloud.xcconfig").path))
        #expect(!FileManager.default.fileExists(atPath: record.configuration.path))
    }

    @Test func localCacheRejectsConflictingFilesBeforeEditing() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root)
        let checkout = try await Checkout.containing(directory)
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        let config = directory.appending(component: LocalCompilationCache.filename)
        try Data("personal".utf8).write(to: config)
        var project = try CacheProject(checkout, locations: locations)
        await #expect(throws: HostSettingsError.self) { try await project.enable() }
        #expect(try String(contentsOf: config, encoding: .utf8) == "personal")
        #expect(try String(contentsOf: directory.appending(path: ".gitignore"), encoding: .utf8) == "ignored\n")
        #expect(try locations.load(checkout.root) == nil)
    }

    @Test func localCacheConnectionFollowsTheAppAndCheckout() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root, githubRepository: .init(id: 1, fullName: "owner/Project"))
        let checkout = try await Checkout.containing(directory)
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        var project = try CacheProject(checkout, locations: locations)
        let record = try await project.enable()
        try locations.saveBatch(7, for: record)
        let services = LocalCompilerServices(locations: locations)
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        services.start(client)
        defer { services.stop() }
        try await waitUntil { try locations.socket(record) != nil }
        let cache = try Cache.compilationCache(for: record, locations: locations)
        let socket = try #require(cache.serviceSocket)
        let data = try await CompilerService.localStatus(at: socket)
        let status = try JSONDecoder().decode(LocalCompilationCache.Status.self, from: data)
        #expect(status.coordinator == nil && status.error != nil)
        services.stop()
        #expect(try locations.socket(record) == nil)
        let offline = try Cache.compilationCache(for: record, locations: locations)
        #expect(offline.usesLocalPlugin)
        #expect(offline.localBatchSetting == GitHubBuildCache.swiftBatchSetting(7))
        services.start(client)
        try await waitUntil { try locations.socket(record) != nil }
        try await git("remote", "set-url", "origin", "https://github.com/owner/Other.git", in: directory)
        try await waitUntil { try locations.socket(record) == nil }
        try await git("remote", "set-url", "origin", "https://github.com/owner/Project.git", in: directory)
        try await waitUntil { try locations.socket(record) != nil }
        var disable = try CacheProject(checkout, locations: locations)
        try await disable.disable()
        await services.synchronize()
        #expect(try locations.socket(record) == nil)
    }

    @Test func localCacheDoesNotFollowAReplacementCheckout() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root, githubRepository: .init(id: 1, fullName: "owner/Project"))
        let checkout = try await Checkout.containing(directory)
        let locations = LocalCompilationCache.Locations(installation: HostInstallation(homeDirectory: root))
        var project = try CacheProject(checkout, locations: locations)
        let record = try await project.enable()
        try FileManager.default.removeItem(at: locations.registration(checkout.root))
        var recover = try CacheProject(checkout, locations: locations)
        _ = try await recover.enable()
        #expect(try await Cache.enabled(for: directory, locations: locations) != nil)
        try await git("remote", "set-url", "origin", "https://github.com/owner/Other.git", in: directory)
        #expect(try await Cache.enabled(for: directory, locations: locations) == nil)
        var other = record
        other.repository = "owner/Other"
        #expect(locations.metrics(record) != locations.metrics(other))
        try (LocalCompilationCache.Locations.serviceSetting + "/tmp/old\n").write(to: locations.connection(record), atomically: true, encoding: .utf8)
        #expect(try Cache.compilationCache(for: other, locations: locations).serviceSocket == nil)
        try await git("remote", "set-url", "origin", "https://github.com/owner/project.git", in: directory)
        try FileManager.default.removeItem(at: record.configuration)
        #expect(try await Cache.enabled(for: directory, locations: locations) == nil)
        try FileManager.default.moveItem(at: directory, to: root.appending(component: "Original"))
        _ = try await makeCheckout(at: root)
        #expect(try locations.load(checkout.root) == nil)
    }

    @Test func localCompilerDiscardsRepliesFromAnEarlierPairing() async throws {
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let first = UUID()
        let current = Mutex(first)
        let connection = LocalCompilerConnection(destination: { current.withLock { $0 } }) {
            let old = current.withLock { $0 == first }
            return .init(coordinator: old ? "A" : "B", batchCount: nil) { _ in
                if old {
                    started.continuation.finish()
                    for await _ in resume.stream {}
                }
                return Data([old ? 1 : 2])
            }
        }
        let message = CacheMessage(.read(.init(.action, hashing: Data([1]))))
        async let pending = connection.handle(message)
        for await _ in started.stream {}
        current.withLock { $0 = UUID() }
        #expect(await connection.handle(message) == Data([2]))
        resume.continuation.finish()
        let previous = await pending
        #expect(previous == nil)
        let status = try JSONDecoder().decode(LocalCompilationCache.Status.self, from: await connection.status())
        #expect(status.lookups == CompilationCacheUsage(hits: 1, cacheableTasks: 1))
    }

    @Test func aLateFailureDoesNotDiscardARefreshedCompilerConnection() async throws {
        let started = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let opens = Mutex(0)
        let connection = LocalCompilerConnection(destination: { nil }) {
            let first = opens.withLock { $0 += 1; return $0 == 1 }
            return .init(coordinator: "Mac", batchCount: nil) { _ in
                if first {
                    started.continuation.finish()
                    for await _ in resume.stream {}
                    throw HostLinkError.timedOut
                }
                return Data([2])
            }
        }
        let message = CacheMessage(.read(.init(.action, hashing: Data([1]))))
        async let pending = connection.handle(message)
        for await _ in started.stream {}
        _ = try await connection.status()
        resume.continuation.finish()
        let earlier = await pending
        #expect(earlier == nil)
        #expect(await connection.handle(message) == Data([2]))
        #expect(opens.withLock { $0 } == 2)
    }

    @Test func cacheWarmKeepsBuildOptionsAndLocalStatus() async throws {
        let parsed = try BuildOptions.commandArguments(["cache", "warm", "-workspace", "App.xcworkspace",
                                                       "-scheme", "App", "-destination", "generic/platform=iOS Simulator",
                                                       "-configuration", "Debug", "CODE_SIGNING_ALLOWED=NO"])
        let command = try #require(try RunnerCommand.parseAsRoot(parsed) as? Cache.Warm)
        var request = XcodeBuildRequest(source: .package(.currentDirectory()), scheme: "App",
                                        destination: .specifier("platform=macOS"), outputDirectory: .temporaryDirectory)
        request.buildSettings = ["COMPILATION_CACHE_REMOTE_SERVICE_PATH ": " /tmp/other"]
        let record = try LocalCompilationCache(root: .temporaryDirectory, repository: nil)
        Cache.configureOverrides(in: &request, cache: nil, record: record, mapsSources: nil)
        #expect(request.arguments.contains("XCODE_RUNNER_PLUGIN_CLI=YES"))
        #expect(request.arguments.contains("XCODE_RUNNER_REMOTE_CLI=/tmp/other"))
        request.arguments = []
        request.buildSettings = ["COMPILATION_CACHE_CAS_PATH": "/tmp/first", "COMPILATION_CACHE_CAS_PATH ": "/tmp/last"]
        Cache.configureOverrides(in: &request, cache: nil, record: record, mapsSources: nil)
        #expect(request.arguments.contains("XCODE_RUNNER_CAS_CLI=/tmp/last"))
        request.arguments = ["COMPILATION_CACHE_REMOTE_SERVICE_PATH[sdk=iphoneos*]=/tmp/other"]
        request.buildSettings = [:]
        Cache.configureOverrides(in: &request, cache: nil, record: record, mapsSources: nil)
        #expect(request.arguments.count == 1)
        request.arguments = ["COMPILATION_CACHE_REMOTE_SERVICE_PATH=", "COMPILATION_CACHE_PLUGIN_PATH=", "COMPILATION_CACHE_ENABLE_CACHING=NO"]
        Cache.configureOverrides(in: &request, cache: CompilationCache(directory: .temporaryDirectory), record: record, mapsSources: nil)
        #expect(request.arguments.contains("XCODE_RUNNER_PLUGIN_CLI=NO"))
        #expect(request.arguments.contains("XCODE_RUNNER_CACHING=NO"))
        #expect(command.options.workspace == "App.xcworkspace")
        #expect(command.options.destinations == ["generic/platform=iOS Simulator"])
        #expect(command.options.additionalArguments == ["-configuration", "Debug", "CODE_SIGNING_ALLOWED=NO"])
        let key = CacheKey(.action, hashing: Data([1]))
        let connection = LocalCompilerConnection(destination: { nil }) {
            .init(coordinator: "Coordinator", batchCount: 2) { $0 == key ? Data([1]) : nil }
        }
        let service = try await CompilerService.start(root: .temporaryDirectory, status: {
            try await connection.status()
        }) { await connection.handle($0) }
        #expect(await connection.handle(.init(.read(key))) == Data([1]))
        #expect(await connection.handle(.init(.read(.init(.action, hashing: Data([2]))))) == nil)
        #expect(await connection.handle(.init(.read(.init(.object, hashing: Data([3]))))) == nil)
        #expect(try await CompilerService.warmCache(at: service.socket.path) == nil)
        let data = try await CompilerService.localStatus(at: service.socket.path)
        let status = try JSONDecoder().decode(LocalCompilationCache.Status.self, from: data)
        #expect(status.lookups == CompilationCacheUsage(hits: 1, cacheableTasks: 2))
        #expect(status.coordinator == "Coordinator")
    }

    @Test func aRunnerRelaysOneCompilerStreamWithoutChangingScope() async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: false)
        let other = CompilerScope(repository: 4, owner: 2, isPublic: false)
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            guard case .compilerCache(.read(scope, let a, nil)) = first else { throw HostLinkError.unexpectedReply }
            try await reply(.compilerCache(.data(CompilerPayload(a.digest))))
            guard case .compilerCache(.read(scope, let b, nil)) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(.compilerCache(.data(CompilerPayload(b.digest))))
        }
        defer { server.task.cancel() }
        let cache = SharedCompilerCache(coordinator: pairing)
        let first = CacheKey(.action, hashing: Data([1]))
        let second = CacheKey(.object, hashing: Data([2]))
        let replies = Mutex<[Data]>([])
        let requests = Mutex<[HostLinkRequest]>([.compilerCache(.read(scope, second)), .compilerCache(.read(other, first))])
        await #expect(throws: HostLinkError.rejected) {
            try await cache.serveClient(.read(scope, first), at: server.endpoint, authorized: { true }, reply: { response in
                guard case .compilerCache(.data(let result?)) = response else { throw HostLinkError.unexpectedReply }
                replies.withLock { $0.append(result.bytes) }
            }, next: {
                try requests.withLock { remaining in
                    guard !remaining.isEmpty else { throw HostLinkError.unexpectedReply }
                    return remaining.removeFirst()
                }
            })
        }
        #expect(replies.withLock { $0 } == [first.digest, second.digest])
    }

    @Test func concurrentCompilerLookupsReceiveTheirOwnReplies() async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: false)
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            // Withhold the first reply until both keys have arrived on this connection.
            guard case .compilerCache(.read(_, let a, nil)) = first,
                  case .compilerCache(.read(_, let b, nil)) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(.compilerCache(.data(CompilerPayload(a.digest))))
            try await reply(.compilerCache(.data(CompilerPayload(b.digest))))
        }
        defer { server.task.cancel() }
        let reader = CompilerReader(coordinator: pairing, at: server.endpoint, scope: scope)
        let action = CacheKey(.action, hashing: Data([1]))
        let object = CacheKey(.object, hashing: Data([2]))
        async let first = reader.read(action)
        async let second = reader.read(object)
        let values = try await (first, second)
        #expect(values.0 == action.digest)
        #expect(values.1 == object.digest)
    }

    @Test func publicWarmUpConfirmsObjectsWithoutDownloadingThemAgain() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try HostInstallation(homeDirectory: root).initializeStorage(at: root.appending(path: "Jobs"))
        let store = CompilerStore(storage: storage) { _ in CacheVolume(available: 30_000_000_000, total: 100_000_000_000) }
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: true)
        var object = CompilerObject()
        object.blob.data = Data("compiled".utf8)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        try await store.commit([key: bytes], expecting: [key], in: scope)

        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let transfers = Mutex<[Int]>([])
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            var request = first
            while case .compilerCache(.read(scope, let key, let hasObject)) = request {
                let result = try await store.readForRunner(key, in: scope, hasObject: hasObject)
                switch result {
                case .data(let data): transfers.withLock { $0.append(data?.bytes.count ?? 0) }
                case .objectPresent: break
                default: throw HostLinkError.unexpectedReply
                }
                try await reply(.compilerCache(result))
                request = try await next()
            }
        }
        defer { server.task.cancel() }
        let reader = CompilerReader(coordinator: pairing, at: server.endpoint, scope: scope)
        let warm = store.publicReader(in: scope, from: pairing.id, canContribute: true) { key, copy in
            try await reader.read(key, localObject: copy)
        }
        #expect(try await warm(key) == bytes)
        #expect(try await warm(key) == bytes)
        // Another output survives on this runner only. The warm-up must rebuild it.
        object.blob.data = Data("evicted".utf8)
        let previous = try object.serializedData()
        let evicted = CacheKey(.object, hashing: previous)
        let seed = store.publicReader(in: scope, from: pairing.id) { _, _ in previous }
        #expect(try await seed(evicted) == previous)
        #expect(try await warm(evicted) == nil)
        #expect(transfers.withLock { $0 } == [bytes.count, 0])
    }

    @Test func aLateCompilerReplyDoesNotDisconnectTheNextLookup() async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: false)
        let sent = AsyncStream<CacheKey>.makeStream()
        let responses = AsyncStream<Data>.makeStream()
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            defer { sent.continuation.finish() }
            var request = first
            var values = responses.stream.makeAsyncIterator()
            while case .compilerCache(.read(_, let key, nil)) = request {
                sent.continuation.yield(key)
                guard let data = await values.next() else { return }
                try await reply(.compilerCache(.data(CompilerPayload(data))))
                request = try await next()
            }
        }
        defer {
            responses.continuation.finish()
            server.task.cancel()
        }
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            var keys = sent.stream.makeAsyncIterator()
            let reader = CompilerReader(coordinator: pairing, at: server.endpoint, scope: scope)
            let first = CacheKey(.action, hashing: Data([1]))
            let second = CacheKey(.action, hashing: Data([2]))
            let third = CacheKey(.action, hashing: Data([3]))
            // A fast reply must not hide the following slowdown.
            responses.continuation.yield(Data([0]))
            #expect(try await reader.read(first) == Data([0]))
            try #require(await keys.next() == first)

            let active = Task { try await reader.read(first) }
            try #require(await keys.next() == first)
            clock.advance(by: .seconds(1))
            let waiting = Task { try await reader.read(second) }
            try await clock.waitForTimer(after: CompilerStore.coordinatorTimeout)
            clock.advance(by: .seconds(2))
            responses.continuation.yield(Data([1]))
            #expect(try await active.value == Data([1]))
            try #require(await keys.next() == second)

            // The first reply took most of a lookup budget. Leave further requests
            // in the queue so the coordinator won't have to serve them after expiry.
            let queued = Task { try await reader.read(CacheKey(.object, hashing: Data([4]))) }
            try await clock.waitForTimer(after: CompilerStore.coordinatorTimeout)
            clock.advance(by: .seconds(2))
            #expect(try await waiting.value == nil)
            clock.advance(by: .seconds(3))
            #expect(try await queued.value == nil)
            let following = Task { try await reader.read(third) }
            responses.continuation.yield(Data([2]))
            try #require(await keys.next() == third)
            responses.continuation.yield(Data([3]))
            #expect(try await following.value == Data([3]))
        }
    }

    @Test func aStalledCompilerConnectionKeepsTheRestOfTheJob() async throws {
        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 4, count: 32))
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: true)
        let hit = CacheKey(.action, hashing: Data([1]))
        let slow = CacheKey(.object, hashing: Data([2]))
        let queued = CacheKey(.object, hashing: Data([3]))
        let nextKey = CacheKey(.action, hashing: Data([4]))
        let sent = AsyncStream<CacheKey>.makeStream()
        let server = try await listener(key: pairing.coordinatorKey, identity: pairing.id.uuidString) { first, reply, next in
            guard case .compilerCache(.read(scope, let key, nil)) = first else { throw HostLinkError.unexpectedReply }
            if key == slow {
                sent.continuation.yield(key)
                // Read the next request but hold both replies until the client closes this stream.
                guard case .compilerCache(.read(scope, let second, nil)) = try await next() else { throw HostLinkError.unexpectedReply }
                sent.continuation.yield(second)
                _ = try await next()
            } else {
                try await reply(.compilerCache(.data(CompilerPayload(key.digest))))
            }
        }
        defer { server.task.cancel() }
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            var keys = sent.stream.makeAsyncIterator()
            let reader = CompilerReader(coordinator: pairing, at: server.endpoint, scope: scope)
            let submitted = Mutex<[CacheKey: Data]>([:])
            let job = CompilerSession(read: { try await reader.read($0) }) { offer in
                submitted.withLock { $0 = offer.entries.mapValues(\.data) }
            }
            #expect(await job.handle(.read(hit)) == hit.digest)
            var result = CompilerActionResult()
            result.primary.embedded = Data("output".utf8)
            var action = CompilerActionValue()
            action.entries = ["value": try result.serializedData()]
            let bytes = try action.serializedData()
            let staged = CacheKey(.action, hashing: Data("inputs".utf8))
            _ = await job.handle(.stage(staged, bytes))
            let first = Task { await job.handle(.read(slow)) }
            try #require(await keys.next() == slow)
            try await clock.waitForTimer(after: HostLink.requestTimeout)
            clock.advance(by: HostLink.requestTimeout - .seconds(1))
            #expect(await first.value == nil)
            let second = Task { await job.handle(.read(queued)) }
            try #require(await keys.next() == queued)
            clock.advance(by: .seconds(1))
            #expect(await second.value == queued.digest)
            #expect(await job.handle(.read(nextKey)) == nextKey.digest)
            #expect(await job.acceptsWrites)
            await job.finish()
            #expect(submitted.withLock { $0 } == [staged: bytes])
        }
    }

    @Test(arguments: [false, true])
    func aBlockedTeardownPreservesRefusalsAndLookupDeadlines(refused: Bool) async throws {
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: false)
        let clock = ManualClock()
        let (closing, started) = AsyncStream<Void>.makeStream()
        let (pending, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        try await HostLink.$clock.withValue(clock) {
            let reader = CompilerReader(scope: scope) { serve in
                do {
                    try await serve(.init(send: { _ in }, receive: {
                        if refused { return .refused("Compiler cache unavailable.") }
                        throw HostLinkError.timedOut
                    }))
                } catch {
                    started.finish()
                    for await _ in pending {}
                    throw error
                }
            }
            let job = CompilerSession(read: { try await reader.read($0) }, submit: { _ in })
            let read = Task { await job.handle(.read(CacheKey(.action, hashing: Data([1])))) }
            for await _ in closing {}
            if !refused {
                try await clock.waitForTimer(after: CompilerStore.coordinatorTimeout)
                clock.advance(by: CompilerStore.coordinatorTimeout)
            }
            #expect(await read.value == nil)
            #expect(await job.available == !refused)
            #expect(await job.acceptsWrites == !refused)
            await job.finish()
        }
    }

    @Test func cacheNotesCountOnlyCompleteXcodeSummaries() {
        var notes = CompilationCacheNotes()
        notes.append(Data("Cache hit\nremark: replay cache miss\nnote: 0 hits / 0 cacheable tasks (0%)\n".utf8))
        #expect(notes.finish() == nil)
        notes.append(Data("note: 0 hits / 8 cacheable tasks (0%)\r\n".utf8))
        #expect(notes.finish() == .init(hits: 0, cacheableTasks: 8))
        notes.append(Data("note: 1 hit / 1 cache".utf8))
        notes.append(Data("able task (100%)".utf8))
        #expect(notes.finish() == .init(hits: 1, cacheableTasks: 9))
    }

    @Test func compactWorkflowOutputKeepsTheFailedStepInALargeMatrix() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let successes = (1...20).map { WorkflowSummary.Job(name: "Build \($0)", status: "success") }
        let failure = WorkflowSummary.Job(name: "Test", status: "failure", step: "Run tests", logLine: 50, message: "Test failed")
        let allowed = WorkflowSummary.Job(name: "Experiment", status: "failure", allowedFailure: true)
        var jobs = successes + [failure, allowed]
        jobs[0].compilationCache = .init(hits: 1, cacheableTasks: 1)
        jobs[19].compilationCache = .init(hits: 0, cacheableTasks: 9)
        let full = WorkflowSummary(status: "failed", runner: "Runner", jobs: jobs)
        try JSONEncoder().encode(full).write(to: folder.appending(path: "summary.json"))
        let json = try WorkflowSummary.report(in: folder, format: .json, exitCode: 1)
        let report = try JSONDecoder().decode(WorkflowSummary.self, from: json)
        let result = try await ResultFolderView.contents(of: folder, failed: true)
        #expect(result.issues.isEmpty)
        let displayed = try #require(result.workflow?.jobs)
        try #require(displayed.count == 22)
        #expect(displayed[20].step == "Run tests")
        #expect(displayed[20].message == "Test failed")
        #expect(displayed.suffix(2).map { ResultFolderView.jobStatus($0).title } == ["Failed", "Allowed failure"])
        #expect(ResultFolderView.jobStatus(displayed[0]).title == "Succeeded")
        #expect(ResultFolderView.jobStatus(.init(name: "Lint", status: "incomplete")).title == "Incomplete")
        let skipped = WorkflowSummary(status: "skipped", runner: "Runner", jobs: [.init(name: "Test", status: "skipped")])
        try JSONEncoder().encode(skipped).write(to: folder.appending(path: "summary.json"))
        let workflow = try #require(try await ResultFolderView.contents(of: folder, failed: false).workflow)
        #expect(workflow.status == "skipped")
        #expect(workflow.jobs.map { ResultFolderView.jobStatus($0).title } == ["Skipped"])
        #expect(report.compilationCache == .init(hits: 1, cacheableTasks: 10))
        #expect(report.jobCount == 22)
        #expect(report.jobs.count == 12)
        #expect(report.jobs.first?.step == "Run tests")
        #expect(report.jobs.first?.logLine == 50)
    }

    @Test(arguments: [("passed", false), ("passed", true), ("skipped", false)])
    func remoteWorkflowProgressLeavesStdoutAsJSON(workflowStatus: String, connectionClosesAfterResults: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let directory = root.appending(path: "Checkout")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await git("init", "--quiet", "-b", "main", in: directory)
        try await git("commit", "--quiet", "--allow-empty", "-m", "Initial", in: directory)
        try await git("remote", "add", "origin", "https://github.com/owner/project.git", in: directory)
        try Data("jobs: {test: {runs-on: macOS, steps: []}}\n".utf8).write(to: directory.appending(path: "ci.yml"))
        let checkout = try await Checkout.containing(directory)

        let job = root.appending(path: "Job")
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: false)
        let skipped = workflowStatus == "skipped"
        let summary = WorkflowSummary(status: workflowStatus, runner: "Runner",
                                      jobs: [.init(name: "Test", status: skipped ? "skipped" : "success")])
        try JSONEncoder().encode(summary).write(to: job.appending(path: "summary.json"))
        let archive = root.appending(path: "results.tar")
        try await runFixtureTool("/usr/bin/tar", ["-cf", archive.path, "-C", root.path, "Job"])
        let results = try Data(contentsOf: archive)

        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        let mac = PairedMac(pairing: pairing, hostID: UUID())
        let expectedMode = Mutex(WorkflowOutput.json)
        let activities = RunActivityCounter()
        let acknowledgedResults = DispatchSemaphore(value: 0)
        let hold = Mutex<UUID?>(nil)
        let (server, endpoint) = try await listener(key: pairing.symmetricKey, identity: pairing.id.uuidString) { request, reply, next in
            if case .operation(.monitorSubmission(_, let token)) = request {
                hold.withLock { $0 = token }
                try await reply(.completed)
                while case .operation(.keepalive) = try await next() {}
                throw HostLinkError.unexpectedReply
            }
            guard case .operation(.workflow(let operation, dispatch: true)) = request, operation.workflow?.output == expectedMode.withLock({ $0 }) else {
                throw HostLinkError.unexpectedReply
            }
            if operation.workflow?.output == .json { #expect(activities.active == 1) }
            let token = try #require(hold.withLock { $0 })
            #expect(operation.submissionHold == token)
            try await reply(.operation(.dispatching()))
            try await reply(.operation(.accepted(checkoutDirectory: "/Checkout", outputDirectory: "/Output", runner: "Runner")))
            upload: while true {
                switch try await next() {
                case .operation(.files): continue
                case .operation(.filesEnd): break upload
                default: throw HostLinkError.unexpectedReply
                }
            }
            try await reply(.operation(.output(Data(), startedOn: "Runner")))
            try await reply(.operation(.output(Data("Workflow log line\n".utf8))))
            try await reply(.operation(.exited(0, workflowSkipped: skipped)))
            try await reply(.operation(.results(results)))
            try await reply(.operation(.finished()))
            if connectionClosesAfterResults { throw CancellationError() }
            guard case .operation(.received) = try await next() else { throw HostLinkError.unexpectedReply }
            acknowledgedResults.signal()
        }
        defer { server.cancel() }

        let output = Output()
        let progress = Output()
        let status = try await RemoteOperationClient.run(
            ["workflow", "ci.yml", "push", "main", "json"], in: checkout, host: mac, outputDirectory: root.appending(path: "Output"),
            endpoint: { _ in
                #expect(activities.active == 1)
                return endpoint
            }, beginActivity: activities.begin, resultStage: { _ in
                #expect(activities.active == 1)
            }, received: { folders in
                #expect(activities.active == 1)
                #expect(folders.count == 1)
            }, progress: { progress.append(Data("\($0)\n".utf8)) }, output: {
                // A blocked stdout must not delay the runner's acknowledgement and release of the slot.
                if !connectionClosesAfterResults {
                    #expect(acknowledgedResults.wait(timeout: .now() + 5) == .success)
                }
                output.append($0)
            }
        )
        #expect(status == 0)
        #expect(activities.started == 1 && activities.active == 0)
        #expect(progress.text.contains("Running on Runner\n"))
        let report = try JSONDecoder().decode(WorkflowSummary.self, from: Data(output.text.utf8))
        #expect(report.status == workflowStatus)
        #expect(report.jobs.map(\.name) == ["Test"])
        if !connectionClosesAfterResults {
            expectedMode.withLock { $0 = .concise }
            let plan = RunPlan(action: .workflow, source: directory.appending(path: "ci.yml"), event: "push")
            let client = try pairedClient(host: mac)
            let center = NotificationRecorder()
            let notifications = try center.install(on: client)
            await notifications.select(.all)
            let run = client.clientJobs.submit(plan, to: mac, installation: .init(homeDirectory: root), endpoint: { _ in endpoint })
            #expect(run.projectName == nil)
            #expect(client.runMenu.inProgress.first?.title == "Workflow · ci.yml")
            await run.task?.value
            #expect(run.exitCode == 0)
            #expect(center.posted.map(\.id) == [run.id])
            #expect(center.posted.first?.body == (skipped ? "Skipped." : "Succeeded."))
            let pending = RunBrowser.Item.pending(run)
            #expect(pending.row.status == (skipped ? "Skipped" : "Success"))
            #expect(RunBrowser.Filter.succeeded.includes(pending) == !skipped)
            #expect(!RunBrowser.Filter.failed.includes(pending))
            #expect(client.runMenu.icon == .idle && !run.isUnopenedFailure)
            #expect(run.output.contains("Workflow \(workflowStatus) on Runner"))
        }
    }

    @Test(arguments: [true, false])
    func aClientRunsAJobRestrictedToSameRepositoryPullRequests(listed: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let listing = AsyncStream<Void>.makeStream()
        defer { listing.continuation.finish() }
        let transport = GitHubTestTransport([
            .init(path: "/user/installations", body: #"{"message":"Offline"}"#, status: 503),
            .init(path: "/user/installations", body: #"{"installations":[{"id":10}]}"#),
            .init(path: "/user/installations/10/repositories", body: listed
                ? #"{"repositories":[{"id":101,"full_name":"Owner/Project","owner":{"id":42},"private":false}]}"#
                : #"{"repositories":[]}"#, beforeReply: { for await _ in listing.stream {} })
        ])
        let client = await transport.client
        let credentials = MemorySecretStore()
        try credentials.write(JSONEncoder().encode(GitHubCredentials(
            clientID: "app", account: GitHubAccount(id: 1, login: "Developer"), accessToken: "token",
            refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
        )))
        // The saved selection still names the compiler cache when the app loses access.
        let saved = GitHubRepository(id: 202, fullName: "Owner/Project")
        let dispatchClock = ManualClock()
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root, githubRepository: saved, github: { installation in
            GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
                               client: client, authentication: GitHubAuthentication(clientID: "app", client: client, store: credentials))
        })
        defer { await closeAuditLogs(host) }
        host.hostState = .needsAttention
        host.github.storageIsReady = false
        await host.github.restore()
        #expect(host.github.errorMessage != nil)
        let invocation = WorkflowInvocation(file: "ci.yml", event: "pull_request", repository: saved.fullName,
                                            sha: "a", ref: "feature", base: "main", definition: "", localWorkflows: [:], routingLabels: [])
        let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
        let pending = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .workflow(invocation),
                                      submission: submission, githubRepository: saved.fullName)
        let checkout = try await Checkout.containing(directory)
        try await HostLink.$clock.withValue(dispatchClock) {
            let hold = RemoteOperationClient.SubmissionHold()
            defer { hold.close() }
            try #require(hold.canRetryDispatch(for: RemoteOperation.keepaliveTimeout))
            // Discovery uses some of the budget. Reading local Git and workflow files does not.
            if !listed { dispatchClock.advance(by: .seconds(45)) }
            _ = try await hold.connect(submission.id, to: shown, at: endpoint)
            let prepared = await hold.preparingWorkflow {
                dispatchClock.advance(by: RemoteOperation.keepaliveTimeout)
                return invocation
            }
            #expect(host.github.isRestoringRepositories)
            let result = await #expect(throws: HostAvailability.self) {
                try await RemoteOperationClient.run(.workflow(prepared), in: checkout, on: shown, at: endpoint,
                                                    outputDirectory: root.appending(path: "Output"), automatic: true,
                                                    submission: submission, hold: hold, output: { _ in })
            }
            switch result {
            case .retryDispatch? where listed:
                let runs = await host.operations.history.report().runs
                #expect(runs.map(\.id.submission) == [submission.id] && runs.first?.state == .queued)
            case .unavailable(let reason)? where !listed && reason.contains("workflow engine"):
                // Routing has started without IDs. The fixture installs its engine below.
                break
            default: Issue.record("Optional repository IDs should use only the first half of the client's retry window.")
            }
        }
        guard host.github.isBusy else {
            Issue.record("A paired workflow should trigger recovery while it can still wait for repository IDs.")
            return
        }
        listing.continuation.finish()
        try await waitForObservation { !host.github.isBusy }
        #expect(!host.github.isRestoringRepositories)
        host.github.storageIsReady = true
        #expect(try host.preparingEnvironment(pending).workflow?.repositoryContext?.id == (listed ? 101 : nil))
        host.hostState = .running
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, checkJobs: 1))
        try await git("switch", "-c", "feature", in: directory)
        try Data("""
        name: CI
        on: pull_request
        jobs:
          check:
            if: >-
              github.repository == 'owner/project' &&
              github.repository_id == '101' && github.repository_owner_id == '42' &&
              (github.event_name != 'pull_request' ||
               github.event.pull_request.head.repo.full_name == github.repository)
            runs-on: [self-hosted, xcode-runnerkit-checks]
            steps:
              - run: echo verified
        """.utf8).write(to: directory.appending(path: "ci.yml"))

        let engine = host.installation.hostRoot.appending(path: "WorkflowEngine/act-0.2.98-xrk9/xrk-act")
        try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Verify what the workflow helper actually passes to the engine in both planning and execution.
        try Data("""
        #!/usr/bin/python3
        import json
        import os
        from pathlib import Path
        import sys
        event = json.loads(Path(sys.argv[sys.argv.index('--eventpath') + 1]).read_text())
        repository = {'full_name': 'owner/project', 'name': 'project', 'owner': {'login': 'owner'}}
        listed = \(listed ? "True" : "False")
        if listed:
            repository.update(id=101, private=False)
            repository['owner']['id'] = 42
        assert event['repository'] == dict(repository, default_branch='main'), event
        assert 'GITHUB_REPOSITORY_ID=' + ('101' if listed else '') in sys.argv
        assert 'GITHUB_REPOSITORY_OWNER_ID=' + ('42' if listed else '') in sys.argv
        if 'XCODE_RUNNER_PLAN' not in os.environ:
            assert 'XCODE_RUNNER_CLIENT_CACHE_NAMESPACE=' + ('101' if listed else '202') in sys.argv
        pull_request = event['pull_request']
        for side, branch in [('head', 'feature'), ('base', 'main')]:
            assert pull_request[side].get('repo') == repository, pull_request
            assert pull_request[side].get('label') == 'owner:' + branch, pull_request
        print(json.dumps({'jobID': 'check', 'job': 'Same repository', 'jobResult': 'success' if listed else 'skipped'}))
        """.utf8).write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)

        let output = Output()
        let status = try await RemoteOperationClient.run(
            ["workflow", "ci.yml", "pull_request", "main", "json"], in: checkout, host: shown,
            outputDirectory: root.appending(path: "Output"), endpoint: { _ in endpoint }, output: { output.append($0) }
        )
        #expect(status == 0)
        let report = try JSONDecoder().decode(WorkflowSummary.self, from: Data(output.text.utf8))
        #expect(report.jobs.first?.id == "check")
        #expect(report.status == (listed ? "passed" : "skipped"))
        if listed {
            #expect(report.message == nil)
        } else {
            #expect(report.message?.contains("github.repository_id") == true)
            #expect(report.message?.contains("github.repository_owner_id") == true)
        }
        await host.management.shutDown()
    }

    @Test func workflowDisablesVersionChecksAndOmitsOnlyDockerStartupWarnings() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        let xcode = try #require(try await RunnerEnvironment.selectedXcode(selection: nil, includeRuntimes: false))
        try await host.saveJobOptions(.init([.environment: [.init(name: "DEVELOPER_DIR", value: xcode.developerDirectory)]],
                                            swiftBatching: .fixed(12)))
        // A job default overrides the runner's unreadable fallback.
        try Data("invalid".utf8).write(to: host.installation.hostRoot.appending(path: "developer-directory"))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await git("remote", "add", "origin", "https://github.com/owner/project.git", in: directory)
        try Data("""
        on: push
        jobs:
          check:
            runs-on: self-hosted
            steps:
              - uses: docker://alpine
        """.utf8).write(to: directory.appending(path: "ci.yml"))

        let engine = host.installation.hostRoot.appending(path: "WorkflowEngine/act-0.2.98-xrk9/xrk-act")
        try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        let warning = "Couldn't get a valid docker connection: DOCKER_HOST was not set, couldn't be found "
            + "in the usual locations, and the container daemon socket ('-') is invalid"
        try Data("""
        #!/usr/bin/python3
        import json, os, sys
        assert os.environ.get('ACT_DISABLE_VERSION_CHECK') == '1'
        print(json.dumps({'level': 'warning', 'msg': "\(warning)"}))
        print("level=warning msg= ⚠ You are using Apple M-series chip and you have not specified container architecture, "
              "you might encounter issues while running act. If so, try running it with '--container-architecture linux/amd64'. ⚠ \\n")
        if 'XCODE_RUNNER_PLAN' in os.environ:
            sys.exit(0)
        assert not any(arg.startswith('XCODE_XCCONFIG_FILE=') for arg in sys.argv)
        config = os.environ['XCODE_XCCONFIG_FILE']
        assert open(config).read() == 'OTHER_SWIFT_FLAGS = -driver-batch-count 12 $(inherited)'
        print(json.dumps({'level': 'warning', 'msg': 'Another warning'}))
        print(json.dumps({'level': 'info', 'msg': 'Start server on http://127.0.0.1:1234'}))
        print(json.dumps({'job': 'check', 'raw_output': True, 'msg': "\(warning)"}))
        print(json.dumps({'job': 'check', 'step': 'docker://alpine', 'stepResult': 'failure', 'msg': 'Failure'}))
        print(json.dumps({'job': 'check', 'level': 'error', 'msg': 'failed to connect to the docker API'}))
        print(json.dumps({'job': 'check', 'jobResult': 'failure', 'msg': 'Job failed'}))
        sys.exit(1)
        """.utf8).write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)

        let checkout = try await Checkout.containing(directory)
        let output = Output()
        let transcript = """
        Another warning
        Start server on http://127.0.0.1:1234
        [check] \(warning)
        [check] Failure
        [check] failed to connect to the docker API
        [check] Job failed
        """
        let status = try await RemoteOperationClient.run(
            ["workflow", "ci.yml", "push", "main", "verbose"], in: checkout, host: shown,
            outputDirectory: root.appending(path: "Output"), endpoint: { _ in endpoint }, received: { folders in
                let folder = try #require(folders.first)
                let log = try String(contentsOf: folder.appending(path: "workflow.log"), encoding: .utf8)
                #expect(log == transcript + "\n")
                let data = try Data(contentsOf: folder.appending(path: "summary.json"))
                let summary = try JSONDecoder().decode(WorkflowSummary.self, from: data)
                #expect(summary.jobs.first?.logLine == 4)
            }, output: { output.append($0) }
        )
        #expect(status == 1)
        #expect(output.text.hasPrefix(transcript))
        await host.management.shutDown()
    }

    @Test func clientWorkflowNamesFollowTheReservedSlot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 1)
        try await git("remote", "add", "origin", "https://github.com/owner/project.git", in: directory)
        try Data("""
        on: [pull_request, push]
        jobs:
          check:
            runs-on: [self-hosted, xcode-runnerkit-checks]
            steps:
              - run: |
                  set -u
                  echo "$RUNNER_NAME"
        """.utf8).write(to: directory.appending(path: "ci.yml"))

        let name = "client-xcode-runnerkit-checks-slot-0"
        let registration = try host.installation.runnersRoot().appending(path: "legacy")
        try FileManager.default.createDirectory(at: registration, withIntermediateDirectories: true)
        try JSONEncoder().encode(["agentName": name.uppercased()]).write(to: registration.appending(path: ".runner"))

        let engine = host.installation.hostRoot.appending(path: "WorkflowEngine/act-0.2.98-xrk9/xrk-act")
        try FileManager.default.createDirectory(at: engine.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("""
        #!/usr/bin/python3
        import json
        import os
        key = 'XCODE_RUNNER_WORKFLOW_RUNNER_NAME'
        if 'XCODE_RUNNER_PLAN' in os.environ:
            assert key not in os.environ
            with open(__file__ + '.plans', 'a') as log:
                log.write('plan')
        else:
            os.fstat(int(os.environ['XCODE_RUNNER_WORKFLOW_SLOT_FD']))
            for note in ['note: 0 hits / 3 cacheable tasks (0%)', 'note: 2 hits / 2 cacheable tasks (100%)']:
                print(json.dumps({'jobID': 'check', 'job': os.environ[key], 'raw_output': True, 'msg': note}))
            print(json.dumps({'jobID': 'check', 'job': os.environ[key], 'jobResult': 'success'}))
        """.utf8).write(to: engine)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: engine.path)

        let checkout = try await Checkout.containing(directory)
        do {
            let hold = RemoteOperationClient.SubmissionHold()
            defer { hold.close() }
            let submission = RemoteOperation.Submission(id: UUID(), requestedAt: Date())
            let token = try await hold.connect(submission.id, to: shown, at: endpoint)
            let workflow = try await checkout.workflow(file: "ci.yml", event: "push", base: "main")
            let pending = RemoteOperation(repository: "Project", name: "Project", directory: "", command: .workflow(workflow),
                                          submission: submission, submissionHold: token)
            host.operations.storage = nil
            host.hostState = .waitingForStorage
            guard case .dispatchInProgress = try await admission(pending, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
            let plans = engine.appendingPathExtension("plans")
            let initial = try Data(contentsOf: plans)
            host.hostState = .preparingStorage
            guard case .dispatchInProgress = try await admission(pending, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
            #expect(try Data(contentsOf: plans) == initial)
            host.hostState = .needsAttention
            guard case .unavailable = try await admission(pending, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
            #expect(try Data(contentsOf: plans) == initial)
            host.operations.storage = storage
            host.hostState = .running
            host.setWorkloadPaused(true, workload: .checks)
            guard case .busy = try await admission(pending, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
            let pausedPlans = try Data(contentsOf: plans)
            guard case .busy = try await admission(pending, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
            #expect(try Data(contentsOf: plans) == pausedPlans)
            host.setWorkloadPaused(false, workload: .checks)
            guard case .accepted = try await admission(pending, on: shown, at: endpoint) else { throw HostLinkError.unexpectedReply }
            #expect(try Data(contentsOf: plans).count > pausedPlans.count)
        }
        @Sendable func run(_ event: String) async throws -> String {
            let output = Output()
            let status = try await RemoteOperationClient.run(
                ["workflow", "ci.yml", event, "main", "json"], in: checkout, host: shown,
                outputDirectory: root.appending(path: "Output"), endpoint: { _ in endpoint }, output: { output.append($0) }
            )
            try #require(status == 0)
            let report = try JSONDecoder().decode(WorkflowSummary.self, from: Data(output.text.utf8))
            #expect(report.runner == shown.name)
            #expect(report.jobs.first?.compilationCache == .init(hits: 2, cacheableTasks: 5))
            #expect(await host.operations.history.report().runs.first?.compilationCache == report.compilationCache)
            return try #require(report.jobs.first).name
        }

        // Without a separate checks pool, the workflow uses the main pool's slot.
        #expect(try await run("pull_request") == "client-xcode-runnerkit-simulator-slot-0")
        try await host.pool.configureHosted(.init(maximumConcurrentJobs: 1, checkJobs: 2))
        let checks = RunnerWorkload.checks.pool(in: host.pool)
        let occupied = try #require(try await checks.reserveAvailableSlot())
        try await occupied.withDescriptor { _ in
            let concurrentName = try await run("push")
            #expect(concurrentName == "client-xcode-runnerkit-checks-slot-1")
        }
        #expect(try await run("push") == name + "-1")
        #expect(try await run("pull_request") == name + "-1")
        await host.management.shutDown()
    }

    @Test func workflowPreservesColonsInFlowCollections() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let workflows = root.appending(path: ".github/workflows")
        try FileManager.default.createDirectory(at: workflows, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", "-b", "main", in: root)
        try await git("commit", "--quiet", "--allow-empty", "-m", "Initial", in: root)
        try await git("remote", "add", "origin", "https://github.com/owner/project.git", in: root)
        let caller = """
        on: [push, workflow_dispatch]
        env: {URL: https://example.com}
        jobs:
          check:
            uses: ./.github/workflows/shared.yml
            with: {image: ghcr.io/owner/app:1.2}
          database:
            if: github.event_name == 'push'
            runs-on: ubuntu-latest
            services: {db: {image: postgres:16}}
            steps:
              - uses: actions/checkout@v4
                with: {persist-credentials: false}
        """
        let shared = """
        on:
          workflow_call:
            inputs:
              image: {"type":"string", "required" :true}
        jobs:
          test:
            runs-on: ${{ matrix.a }}
            env: {URL: "https://example.com"}
            strategy:
              matrix:
                a: [refs/heads/main, x:y]
                include:
                  - a: '{image: postgres:16}'
                  - a: "[x:y]"
                  - a: |-
                      {URL: https://example.com}
            steps:
              - run: echo "$URL"
              - {run: echo 'tag':latest}
        """
        try Data(caller.utf8).write(to: workflows.appending(path: "ci.yml"))
        try Data(shared.utf8).write(to: workflows.appending(path: "shared.yml"))
        let checkout = try await Checkout.containing(root)
        let workflow = try await checkout.workflow(file: ".github/workflows/ci.yml", event: "workflow_dispatch")
        #expect(workflow.definition == caller)
        #expect(workflow.localWorkflows == ["shared.yml": shared])
        let labels = ["refs/heads/main", "x:y", "{image: postgres:16}", "[x:y]", "{URL: https://example.com}"]
        #expect(workflow.routingLabels.contains(.init(axes: [labels], deferred: false)))

        let query = caller.replacingOccurrences(of: "https://example.com", with: "https://example.com?q=1")
        try Data(query.utf8).write(to: workflows.appending(path: "ci.yml"))
        let error = await #expect(throws: RemoteOperationFailure.self) {
            try await checkout.workflow(file: ".github/workflows/ci.yml", event: "workflow_dispatch")
        }
        #expect(error?.message.contains("ci.yml") == true)
        #expect(error?.message.contains("in quotes") == true)

        try Data("on: [push,, workflow_dispatch]".utf8).write(to: workflows.appending(path: "ci.yml"))
        let malformed = await #expect(throws: RemoteOperationFailure.self) {
            try await checkout.workflow(file: ".github/workflows/ci.yml", event: "workflow_dispatch")
        }
        #expect(malformed?.message.contains("in quotes") == false)
    }

    @Test func workflowUsesTheClientRefAndRepositoryFromASubdirectory() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let directory = root.appending(path: "Sources")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", "-b", "feature", in: root)
        try await git("commit", "--quiet", "--allow-empty", "-m", "Initial", in: root)
        try await git("remote", "add", "origin", "git@github.com:owner/project.git", in: root)
        let workflows = root.appending(path: ".github/workflows")
        try FileManager.default.createDirectory(at: workflows, withIntermediateDirectories: true)
        let shared = "jobs: {test: {runs-on: [macOS, xcode-runnerkit-checks], steps: []}}"
        try Data(shared.utf8).write(to: workflows.appending(path: "shared.yml"))
        try Data().write(to: workflows.appending(path: "unrelated.yml"))
        let caller = #"""
        env:
          RELEASE_DATE: 2026-11-21
          PATH_SUFFIX: :/opt/bin
          LIMIT: !!float .inf
        jobs: {test: {uses: "\x2e/.github/workflows/shared.yml"}}
        """#
        try Data(caller.utf8).write(to: root.appending(path: "ci.yml"))
        let checkout = try await Checkout.containing(directory)
        let result = directory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: result, withIntermediateDirectories: false)
        try Data().write(to: result.appending(path: "workflow.log"))
        try Data(shared.utf8).write(to: result.appending(path: "ci.yml"))
        await #expect(throws: RemoteOperationFailure.self) {
            try await checkout.workflow(file: result.lastPathComponent + "/ci.yml", event: "push")
        }
        let workflow = try await checkout.workflow(file: "../ci.yml", event: "push")
        #expect(workflow.file == "ci.yml")
        #expect(workflow.repository == "owner/project")
        #expect(workflow.ref == "refs/heads/feature")
        #expect(workflow.localWorkflows == ["shared.yml": shared])
        #expect(workflow.minimumWorkload == .checks)
        try Data("""
        jobs:
          build: {runs-on: xcode-runnerkit-checks, steps: []}
          recovery:
            needs: build
            if: ${{ !(true && success()) }}
            runs-on: ${{ vars.RECOVERY }}
            steps: []
          mainOnly:
            needs: build
            if: (github.ref == 'refs/heads/main' && (success()))
            runs-on: xcode-runnerkit-simulator
            steps: []
          other:
            needs: build
            if: failure()
            strategy:
              matrix:
                runner: [xcode-runnerkit-checks]
                runtime: [macOS]
            runs-on: ['${{ matrix.runner }}', '${{ matrix.runtime }}']
            steps: []
        """.utf8).write(to: workflows.appending(path: "shared.yml"))
        var recovery = try await checkout.workflow(file: "../ci.yml", event: "push")
        recovery.planningVariables = ["RECOVERY": "xcode-runnerkit-simulator"]
        #expect(recovery.minimumWorkload == .simulator)
        recovery.planningVariables = ["RECOVERY": "xcode-runnerkit-checks"]
        #expect(recovery.minimumWorkload == .checks)
        let expanded = try #require(recovery.localWorkflows["shared.yml"])
            .replacingOccurrences(of: "runtime: [macOS]", with: "runtime: [macOS, ios-simulator-18.0]")
        try Data(expanded.utf8).write(to: workflows.appending(path: "shared.yml"))
        var simulator = try await checkout.workflow(file: "../ci.yml", event: "push")
        simulator.planningVariables = recovery.planningVariables
        #expect(simulator.minimumWorkload == .simulator)
        try Data("""
        jobs:
          filtered:
            strategy:
              matrix:
                runner: [xcode-runnerkit-checks, xcode-runnerkit-public]
                exclude:
                  - runner: xcode-runnerkit-public
            runs-on: ${{ matrix.runner }}
            steps: []
        """.utf8).write(to: workflows.appending(path: "shared.yml"))
        _ = try await checkout.workflow(file: "../ci.yml", event: "push")
        try Data("shared.yml\n".utf8).write(to: root.appending(path: ".gitignore"))
        await #expect(throws: RemoteOperationFailure.self) {
            try await checkout.workflow(file: "../ci.yml", event: "push")
        }
    }

    @Test(arguments: [false, true])
    func aClientRunsABuildOfItsCheckoutOnARunner(knownRepository: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let repository = GitHubRepository(id: 101, fullName: "Owner/Project", isPrivate: false)
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root,
            githubRepository: knownRepository ? repository : nil)
        defer { await closeAuditLogs(host) }
        try await host.saveJobOptions(.init(swiftBatching: .fixed(9)))
        host.hostState = .running
        try await host.pool.configure(maximumConcurrentJobs: 3)
        await host.refreshPoolStatus()
        guard case .macs(let inventory) = try await HostLink.send(.macs(.listRunners), to: endpoint,
            key: shown.pairing.symmetricKey, identity: shown.id.uuidString) else {
            Issue.record("The coordinator did not return its runners.")
            return
        }
        #expect(inventory.macs.isEmpty)
        #expect(inventory.runnerMacs == [
            RunnerMacStatus(name: shown.name, slots: RunnerSlots(state: .available, available: 3, limit: 3, active: 0, waiting: 0, workloads: [
                .init(id: RunnerWorkload.simulator.rawValue, limit: 3, active: 0, waiting: 0, admission: .accepting,
                      sharedWorkloads: Dictionary(uniqueKeysWithValues: RunnerWorkload.allCases.map { ($0.rawValue, .accepting) })),
            ])),
        ])
        let checkout = try await Checkout.containing(directory.appending(path: "App/Empty"))
        #expect(checkout.directory == "App/Empty")
        #expect(checkout.name == "Project")
        let outputDirectory = root.appending(path: "Output")

        let received = Output()
        let status = try await RemoteOperationClient.run(
            .xcode(.init(.build, arguments: ["--scheme=App", "--", "-quiet"])), in: checkout, on: shown, at: endpoint,
            outputDirectory: outputDirectory
        ) { received.append($0) }
        let lines = received.text.split(separator: "\n").map(String.init)

        #expect(status == 3)
        #expect(await host.operations.history.report().runs.first?.startedAt != nil)
        // The working tree is sent as it is, without what Git ignores.
        #expect(lines.contains("files: ../changed ../committed ../link ../untracked "))
        #expect(lines.contains("link: committed"))
        // The runner's folders are shown as this Mac's.
        let local = checkout.root.path(percentEncoded: false)
        #expect(lines.contains("directory: \(local)/App/Empty"))
        #expect(lines.contains("Log: \(outputDirectory.path(percentEncoded: false))/Job/xcodebuild.log"))
        #expect(lines.contains("arguments: build --output-directory=\(outputDirectory.path(percentEncoded: false)) --scheme=App -- -quiet"))
        #expect(lines.contains("checkout root: \(local)"))
        if let inherited = ProcessInfo.processInfo.environment["XCODE_XCCONFIG_FILE"] {
            #expect(lines.contains("xcconfig: \(inherited)"))
        } else {
            #expect(lines.contains("OTHER_SWIFT_FLAGS = -driver-batch-count 9 $(inherited)"))
        }
        if knownRepository {
            #expect(lines.contains("cache namespace: 101"))
        } else {
            #expect(lines.contains { $0.hasPrefix("cache namespace: remote-") })
        }
        #expect(try String(contentsOf: outputDirectory.appending(path: "Job/xcodebuild.log"), encoding: .utf8) == "the log of \(local)/App/Empty\n")
        #expect(try String(contentsOf: outputDirectory.appending(path: "Job/Results.xcresult/Info.plist"), encoding: .utf8) == "the results\n")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outputDirectory.path(percentEncoded: false)).sorted() == ["Job"])
        // The runner keeps the compiler cache and nothing else.
        try await waitUntil { remoteFolders(in: storage).isEmpty }

        await host.management.shutDown()
    }

    @Test(arguments: [("https://github.com/Owner/Project.git", "Owner/Project"),
                      ("ssh://git@github.com/owner/project", "owner/project"),
                      ("git+ssh://git@github.com/owner/project.git", "owner/project"),
                      ("ssh+git://git@ssh.github.com:443/owner/project.git", "owner/project"),
                      ("https://example.com/owner/project", nil),
                      ("https://github.com/parent/owner/project", nil)] as [(String, String?)])
    func cacheRepositoryComesFromGitHubOrigin(_ origin: String, expected: String?) {
        #expect(Checkout.githubRepository(from: origin) == expected)
    }

    @Test func aClientKeepsResultsWhenRunnerCleanupFails() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        // A freely chosen storage path can end with the same components as a mounted job disk.
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        _ = try installation.initializeStorage(at: root.appending(path: "Library/XcodeRunnerKit.noindex/JobVolume/Jobs"))
        let (host, storage, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        let build = storage.buildDirectory.appending(path: "Remote")
        let files = FileManager.default
        defer {
            for name in (try? files.contentsOfDirectory(atPath: build.path)) ?? [] {
                chflags(build.appending(path: "\(name)/Job/CleanupBlocked").path, 0)
            }
            await closeAuditLogs(host)
            try? files.removeItem(at: root)
        }
        let externalWork = root.appending(path: "External Work")
        try files.moveItem(at: storage.workDirectory, to: externalWork)
        try files.createSymbolicLink(at: storage.workDirectory, withDestinationURL: externalWork)
        try Data().write(to: directory.appending(path: "block-cleanup"))
        let checkout = try await Checkout.containing(directory)
        let output = root.appending(path: "Output")
        let warnings = Output()

        let status = try await RemoteOperationClient.run(
            .xcode(.init(.build)), in: checkout, on: shown, at: endpoint, outputDirectory: output,
            warning: { warnings.append(Data($0.utf8)) }
        ) { _ in }
        #expect(status == 3)
        #expect(warnings.text.contains("could not remove"))
        #expect(try String(contentsOf: output.appending(path: "Job/xcodebuild.log"), encoding: .utf8).hasPrefix("the log of "))
        #expect(try String(contentsOf: output.appending(path: "Job/Results.xcresult/Info.plist"), encoding: .utf8) == "the results\n")
        let names = try files.contentsOfDirectory(atPath: build.path)
        let leftover = build.appending(path: try #require(names.first))
        let blocker = leftover.appending(path: "Job/CleanupBlocked")
        try #require(files.fileExists(atPath: blocker.path))
        await host.management.shutDown()

        let restarted = managedMac(at: root)
        defer { await closeAuditLogs(restarted) }
        restarted.storageDidBecomeAvailable(storage)
        await restarted.operations.recoverLeftovers()
        #expect(files.fileExists(atPath: blocker.path))
        try #require(chflags(blocker.path, 0) == 0)

        let moved = root.appending(path: "MovedRemote")
        try files.moveItem(at: build, to: moved)
        try files.createSymbolicLink(at: build, withDestinationURL: moved)
        await restarted.operations.recoverLeftovers()
        #expect(files.fileExists(atPath: moved.appending(path: "\(leftover.lastPathComponent)/Job/CleanupBlocked").path))
        try files.removeItem(at: build)
        try files.moveItem(at: moved, to: build)

        // A local build can also create a UUID directory at this output destination.
        let unrelated = build.appending(path: UUID().uuidString)
        try files.createDirectory(at: unrelated, withIntermediateDirectories: false)
        try Data().write(to: unrelated.appending(path: "xcodebuild.log"))
        await restarted.operations.recoverLeftovers()
        #expect(!files.fileExists(atPath: leftover.path))
        #expect(files.fileExists(atPath: unrelated.appending(path: "xcodebuild.log").path))
        #expect(files.fileExists(atPath: output.appending(path: "Job/Results.xcresult/Info.plist").path))
    }
}
