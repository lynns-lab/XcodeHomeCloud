import Foundation

extension URL {
    func compilerCanonicalURL() throws -> URL {
        // resolvingSymlinksInPath removes /private, unlike compiler filesystem paths.
        guard let path = try resourceValues(forKeys: [.canonicalPathKey]).canonicalPath else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSURLErrorKey: self])
        }
        return URL(filePath: path)
    }

    /// The spellings under which compilers and Xcode name this location.
    ///
    /// Xcode passes a path through a symbolic link as the project spells it,
    /// and compilers resolve the paths they find themselves. Links are resolved
    /// through the deepest existing ancestor, because a build can create the rest.
    var compilerVisiblePaths: [String] {
        var given = path(percentEncoded: false)
        // Clang ignores a mapping whose source ends in a slash.
        while given.count > 1, given.hasSuffix("/") { given.removeLast() }
        var existing = self
        var missing: [String] = []
        var physical = existing.physicalPath
        while physical == nil, existing.pathComponents.count > 1 {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
            physical = existing.physicalPath
        }
        guard let physical else { return [given] }
        // xcodebuild receives its locations with a link in the last component unresolved.
        let canonical = (try? existing.compilerCanonicalURL().path(percentEncoded: false)) ?? physical
        // Xcode passes paths under /private/tmp and /private/var without /private.
        let resolved = [canonical, physical].flatMap { [$0, ($0 as NSString).standardizingPath] }.map { spelling in
            missing.reduce(URL(filePath: spelling)) { $0.appending(path: $1) }.path(percentEncoded: false)
        }
        return resolved.reduce(into: [given]) { spellings, spelling in
            if !spellings.contains(spelling) { spellings.append(spelling) }
        }
    }

    /// The path with every symbolic link resolved, or nil when the location does not exist.
    private var physicalPath: String? {
        // canonicalPathKey leaves a symbolic link in the last component unresolved.
        guard let resolved = realpath(path(percentEncoded: false), nil) else { return nil }
        defer { free(resolved) }
        return String(cString: resolved)
    }
}

/// Shares compiler outputs while keeping each job's build database isolated.
public struct CompilationCache: Sendable {
    package static let enableSetting = "COMPILATION_CACHE_ENABLE_CACHING"
    static let enableSwiftSetting = "SWIFT_ENABLE_COMPILE_CACHE"
    static let disabledSettings = [enableSetting: "NO", enableSwiftSetting: "NO", "CLANG_ENABLE_COMPILE_CACHE": "NO"]

    /// The shared CAS directory. A run creates it when it is missing.
    public var directory: URL
    /// Whether checkouts at different paths share entries.
    ///
    /// When true, the compiler sees the source directory under a fixed
    /// placeholder. `#filePath`, `__FILE__`, test failure locations, debug
    /// information, and coverage data then name that placeholder instead of
    /// files on disk, so leave this false for tests and tools that open source
    /// files through those paths. When false, jobs share entries for a checkout
    /// at the same path.
    public var mapsSourceDirectory = false
    /// Extra locations, such as a SwiftPM checkout directory outside the workspace.
    public var prefixMappings: [PrefixMapping] = []
    public var enablesDiagnosticRemarks = false
    /// The repository's checkout root, independent of which project or package the job builds.
    package var repositoryRoot: URL?
    package var keepsPackageSourcePaths = false
    package var serviceSocket: String?
    package var usesLocalPlugin = false
    package var localBatchSetting: String?
    let parentDirectory: URL?

    /// Uses the supplied directory without creating missing ancestors.
    public init(directory: URL) {
        self.directory = directory
        self.parentDirectory = nil
    }

    package init(directory: URL, namespace: String) {
        self.directory = directory.appending(path: namespace, directoryHint: .isDirectory)
        self.parentDirectory = directory
    }

    /// A source prefix and its stable compiler-visible replacement.
    ///
    /// The source may name its location through symbolic links.
    public struct PrefixMapping: Sendable {
        public var source: URL
        public var replacement: String

        public init(source: URL, replacement: String) {
            self.source = source
            self.replacement = replacement
        }
    }

    mutating func addDefaultMapping(source: URL, replacement: String) {
        let spellings = source.compilerVisiblePaths
        guard !prefixMappings.contains(where: { mapping in
            mapping.source.compilerVisiblePaths.contains(where: spellings.contains)
        }) else { return }
        prefixMappings.append(PrefixMapping(source: source, replacement: replacement))
    }

    private var baseSettings: [String: String] {
        var settings = [
            Self.enableSetting: "YES",
            "COMPILATION_CACHE_CAS_PATH": directory.path(percentEncoded: false),
            "SWIFT_ENABLE_PREFIX_MAPPING": "YES",
            "CLANG_ENABLE_PREFIX_MAPPING": "YES",
        ]
        if usesLocalPlugin || serviceSocket != nil { settings["COMPILATION_CACHE_ENABLE_PLUGIN"] = "YES" }
        if let serviceSocket {
            settings["COMPILATION_CACHE_REMOTE_SERVICE_PATH"] = serviceSocket
        }
        return settings
    }

    func buildSettings(sourceDirectory: URL, derivedDataDirectory: URL, packagesDirectory: URL) -> [String: String] {
        var mappings = prefixMappings
        // Clang's CAS dependency scanner can reject a prefix mapped to itself. Leave
        // the enclosing directory unmapped when it would rewrite package sources.
        if !keepsPackageSourcePaths || !Self.mapsPackages(in: derivedDataDirectory, packages: packagesDirectory) {
            mappings.append(PrefixMapping(source: derivedDataDirectory, replacement: "/^xcodeRunnerDerivedData"))
        }
        var settings = baseSettings
        settings["COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS"] = enablesDiagnosticRemarks ? "YES" : "NO"
        if mapsSourceDirectory {
            // Xcode reserves /^workspace for a package's generated workspace.
            mappings.append(PrefixMapping(source: sourceDirectory, replacement: "/^xcodeRunnerSource"))
            // Project mapping replaces each project's own directory with /^src.
            settings["SWIFT_ENABLE_PROJECT_PREFIX_MAPPING"] = "YES"
            settings["CLANG_ENABLE_PROJECT_PREFIX_MAPPING"] = "YES"
        }
        guard !mappings.isEmpty else { return settings }
        let values = "$(inherited) " + mappings.flatMap { mapping in
            mapping.source.compilerVisiblePaths.map { Self.quotedListElement($0 + "=" + mapping.replacement) }
        }.joined(separator: " ")
        settings["SWIFT_OTHER_PREFIX_MAPPINGS"] = values
        settings["CLANG_OTHER_PREFIX_MAPPINGS"] = values
        return settings
    }

    /// The IDE chooses its DerivedData directory at build time. Match the
    /// repository and package roots used by hosted command-line builds.
    package func localConfiguration(repository: URL, connection: URL, batch: URL) -> String {
        let mappings = repository.compilerVisiblePaths.map { $0 + "=/^xcodeRunnerRepository" } + [
            "$(DERIVED_DATA_DIR)/SourcePackages=/^xcodeRunnerPackages",
            "$(DERIVED_DATA_DIR)=/^xcodeRunnerDerivedData",
        ]
        var values = baseSettings
        values[Self.enableSetting] = "$(XCODE_RUNNER_CACHING:default=YES)"
        values["XCODE_RUNNER_CAS_IDE"] = values.removeValue(forKey: "COMPILATION_CACHE_CAS_PATH")
        let mode = "$(XCODE_RUNNER_CACHE_MODE:default=IDE)"
        values["COMPILATION_CACHE_CAS_PATH"] = "$(XCODE_RUNNER_CAS_\(mode))"
        values["COMPILATION_CACHE_REMOTE_SERVICE_PATH"] = "$(XCODE_RUNNER_REMOTE_\(mode))"
        values["XCODE_RUNNER_PLUGIN_IDE"] = "YES"
        values["COMPILATION_CACHE_ENABLE_PLUGIN"] = "$(XCODE_RUNNER_PLUGIN_\(mode))"
        // An explicit -xcconfig can include this file and outrank command-line
        // assignments. Select the mappings through a separate CLI-only setting.
        values["XCODE_RUNNER_PREFIXES_IDE"] = mappings.map(Self.quotedListElement).joined(separator: " ")
        for compiler in ["SWIFT", "CLANG"] {
            values[compiler + "_OTHER_PREFIX_MAPPINGS"] = "$(inherited) $(XCODE_RUNNER_PREFIXES_$(XCODE_RUNNER_MAPPING_MODE:default=IDE))"
        }
        values["OTHER_SWIFT_FLAGS"] = "$(XCODE_RUNNER_BATCH_$(XCODE_RUNNER_MAPPING_MODE:default=IDE)) $(inherited)"
        var lines = values.map { "\($0.key) = \($0.value)" }.sorted()
        lines.append("#include? \"\(connection.path(percentEncoded: false))\"")
        lines.append("#include? \"\(batch.path(percentEncoded: false))\"")
        return lines.joined(separator: "\n") + "\n"
    }

    private static func mapsPackages(in derivedData: URL, packages: URL) -> Bool {
        let paths = packages.compilerVisiblePaths
        return derivedData.compilerVisiblePaths.contains { root in
            paths.contains { $0 == root || $0.hasPrefix(root + "/") }
        }
    }

    private static func quotedListElement(_ value: String) -> String {
        "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"") + "\""
    }
}
