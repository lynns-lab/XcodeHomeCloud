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
    static let enableSetting = "COMPILATION_CACHE_ENABLE_CACHING"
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

    func buildSettings(sourceDirectory: URL, derivedDataDirectory: URL, packagesDirectory: URL) -> [String: String] {
        var mappings = prefixMappings
        // Clang's CAS dependency scanner can reject a prefix mapped to itself. Leave
        // the enclosing directory unmapped when it would rewrite package sources.
        if !keepsPackageSourcePaths || !Self.mapsPackages(in: derivedDataDirectory, packages: packagesDirectory) {
            mappings.append(PrefixMapping(source: derivedDataDirectory, replacement: "/^xcodeRunnerDerivedData"))
        }
        var settings = [
            Self.enableSetting: "YES",
            "COMPILATION_CACHE_CAS_PATH": directory.path(percentEncoded: false),
            "COMPILATION_CACHE_ENABLE_DIAGNOSTIC_REMARKS": enablesDiagnosticRemarks ? "YES" : "NO",
            "SWIFT_ENABLE_PREFIX_MAPPING": "YES",
            "CLANG_ENABLE_PREFIX_MAPPING": "YES",
        ]
        if let serviceSocket {
            settings["COMPILATION_CACHE_ENABLE_PLUGIN"] = "YES"
            settings["COMPILATION_CACHE_REMOTE_SERVICE_PATH"] = serviceSocket
        }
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
