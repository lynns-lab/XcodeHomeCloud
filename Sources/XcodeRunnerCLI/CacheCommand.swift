import AppKit
import ArgumentParser
import CompilerCacheKit
import Foundation
import RunnerBuildKit
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

struct Cache: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Reuse HomeCloud compiler results in Xcode and local builds.",
        subcommands: [Enable.self, Disable.self, Status.self, Warm.self])
    static let locations = LocalCompilationCache.Locations()

    struct Enable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Configure this checkout's Xcode projects and local CLI builds.")

        mutating func run() async throws {
            let checkout = try await Checkout.containing(.currentDirectory())
            var project = try CacheProject(checkout)
            let record = try await project.enable()
            print("Enabled compilation caching for \(checkout.root.path).")
            if record.repository != nil, let executable = HostApp.executable() {
                do { try await Cache.startApp(executable, for: record) }
                catch { throw ValidationError("Local cache enabled. Could not start XcodeHomeRunner: \(error.localizedDescription)") }
            }
            try await Cache.showStatus(record)
        }
    }

    struct Disable: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Remove the cache settings added to this checkout. Keep compiled results.")

        mutating func run() async throws {
            let checkout = try await Checkout.containing(.currentDirectory())
            var project = try CacheProject(checkout)
            try await project.disable()
            print("Disabled compilation caching for \(checkout.root.path).")
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show the connection, local cache size and hit counts.")

        mutating func run() async throws {
            let checkout = try await Checkout.containing(.currentDirectory())
            if let record = try Cache.registration(checkout, locations: locations) {
                try await Cache.showStatus(record)
            } else {
                print("Repository    \(checkout.githubRepository ?? checkout.name)")
                if try locations.load(checkout.root) != nil {
                    throw HostSettingsError("""
                        The remote or local settings changed. If you edited \(LocalCompilationCache.filename), move it aside first.
                        Run 'xcode-runner cache enable' to refresh the settings or 'xcode-runner cache disable' to remove them.
                        """)
                }
                try CacheProject.checkForUnregisteredSettings(in: checkout)
                print("Status        Disabled")
            }
        }
    }

    struct Warm: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Warm the local compiler cache in fresh DerivedData with a build for testing.")
        @OptionGroup var options: BuildOptions

        mutating func run() async throws {
            options.local = true
            try await options.run(.buildForTesting, warmCache: true)
        }
    }

    @MainActor private static func startApp(_ executable: URL, for record: LocalCompilationCache) async throws {
        let app = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        if !NSWorkspace.shared.runningApplications.contains(where: { $0.bundleURL == app }) {
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = false
            _ = try await NSWorkspace.shared.openApplication(at: app, configuration: configuration)
        }
        let deadline = ContinuousClock.now + .seconds(5)
        while try locations.socket(record) == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
    }

    static func enabled(for directory: URL, locations: LocalCompilationCache.Locations = locations) async throws -> LocalCompilationCache? {
        guard FileManager.default.fileExists(atPath: locations.registrations.path),
              let checkout = try? await Checkout.containing(directory) else { return nil }
        return try registration(checkout, locations: locations)
    }

    private static func registration(_ checkout: Checkout, locations: LocalCompilationCache.Locations) throws -> LocalCompilationCache? {
        guard let record = try locations.load(checkout.root),
              record.repository?.lowercased() == checkout.githubRepository?.lowercased(),
              try record.hasLocalConfiguration() else { return nil }
        return record
    }

    static func compilationCache(for record: LocalCompilationCache, locations: LocalCompilationCache.Locations = locations) throws -> CompilationCache {
        let directory = locations.directory(record)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var cache = CompilationCache(directory: directory)
        cache.usesLocalPlugin = true
        cache.serviceSocket = try locations.socket(record)
        cache.localBatchSetting = try locations.batch(record).map(GitHubBuildCache.swiftBatchSetting)
        return cache
    }

    // An -xcconfig can itself import the generated settings. Xcode applies
    // that file last, so select the same values through its CLI macros too.
    static func configureOverrides(in request: inout XcodeBuildRequest, cache: CompilationCache?, record: LocalCompilationCache, mapsSources: Bool?) {
        func setting(_ key: String) -> String? {
            // XcodeRunner appends settings in sorted order after raw arguments.
            if let name = request.buildSettings.keys.filter({ $0.trimmingCharacters(in: .whitespaces) == key }).max() {
                return request.buildSettings[name]?.trimmingCharacters(in: .whitespaces)
            }
            for argument in request.arguments.reversed() {
                guard let separator = argument.firstIndex(of: "="),
                      argument[..<separator].trimmingCharacters(in: .whitespaces) == key else { continue }
                return argument[argument.index(after: separator)...].trimmingCharacters(in: .whitespaces)
            }
            return nil
        }

        var options: [String] = []
        if let value = setting(CompilationCache.enableSetting) {
            options.append("XCODE_RUNNER_CACHING=" + value)
        }
        if cache != nil || mapsSources == false { options.append("XCODE_RUNNER_MAPPING_MODE=CLI") }
        // Only mirror unconditional assignments. Conditional settings belong
        // to the supplied xcconfig, where Xcode evaluates the SDK and architecture.
        let path = setting("COMPILATION_CACHE_CAS_PATH")
        let service = setting("COMPILATION_CACHE_REMOTE_SERVICE_PATH")
        let enabled = setting("COMPILATION_CACHE_ENABLE_PLUGIN")
        let pluginPath = setting("COMPILATION_CACHE_PLUGIN_PATH")
        if cache != nil || path != nil || service != nil || enabled != nil || pluginPath != nil {
            let directory = path ?? (cache?.directory ?? locations.directory(record)).path(percentEncoded: false)
            let usingPlugin = cache?.usesLocalPlugin == true || pluginPath?.isEmpty == false || service?.isEmpty == false
            let plugin = enabled ?? (usingPlugin ? "YES" : "NO")
            let socket = service ?? cache?.serviceSocket ?? ""
            options += ["XCODE_RUNNER_CACHE_MODE=CLI", "XCODE_RUNNER_CAS_CLI=" + directory,
                        "XCODE_RUNNER_PLUGIN_CLI=" + plugin, "XCODE_RUNNER_REMOTE_CLI=" + socket]
            if cache?.usesLocalPlugin != true {
                options += ["COMPILATION_CACHE_ENABLE_PLUGIN=" + plugin, "COMPILATION_CACHE_REMOTE_SERVICE_PATH=" + socket]
            }
        }
        request.arguments.insert(contentsOf: options, at: 0)
    }

    static func save(_ usage: CompilationCacheUsage, for record: LocalCompilationCache) throws {
        try JSONEncoder().encode(usage).write(to: locations.metrics(record), options: .atomic)
    }

    private static func showStatus(_ record: LocalCompilationCache) async throws {
        print("Repository    \(record.repository ?? record.root.lastPathComponent)")
        print("Status        Enabled")
        if let socket = try locations.socket(record) {
            do {
                let response = try await CompilerService.localStatus(at: socket)
                let status = try JSONDecoder().decode(LocalCompilationCache.Status.self, from: response)
                if let name = status.coordinator { print("Coordinator   \(name) (Connected)") }
                else { print("Coordinator   Offline. \(status.error ?? "")") }
                print("Remote hits   \(status.lookups?.summary ?? "Not measured")")
            } catch { print("Coordinator   Offline. \(error.localizedDescription)") }
        } else if record.repository == nil {
            print("Coordinator   Local only. No GitHub repository was found.")
        } else {
            print("Coordinator   Offline. Open XcodeHomeRunner on this Mac to share results.")
        }
        let bytes = try allocatedBytes(at: locations.directory(record).appending(component: "plugin"))
        let scope = locations.customCache == nil ? "" : " (Xcode custom location, all projects)"
        print("Local cache   \(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))\(scope)")
        var usage: CompilationCacheUsage?
        do { usage = try JSONDecoder().decode(CompilationCacheUsage.self, from: Data(contentsOf: locations.metrics(record))) }
        catch CocoaError.fileReadNoSuchFile {}
        print("Last CLI run  \(usage?.summary ?? "Not measured")")
    }

    private static func allocatedBytes(at directory: URL) throws -> Int64 {
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .totalFileAllocatedSizeKey]
        let entries: [URL]
        do { entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys)) }
        catch CocoaError.fileReadNoSuchFile { return 0 }
        return try entries.reduce(0) { total, url in
            let values = try url.resourceValues(forKeys: keys)
            return total + (values.isDirectory == true ? try allocatedBytes(at: url) : Int64(values.totalFileAllocatedSize ?? 0))
        }
    }
}
