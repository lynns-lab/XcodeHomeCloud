import Foundation
import RunnerBuildKit
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// Plan the checkout edits before writing. Remember only the inserted text,
/// so later user edits survive disabling the cache.
struct CacheProject {
    let checkout: Checkout
    let locations: LocalCompilationCache.Locations
    private var record: LocalCompilationCache
    private var changes: [URL: Change] = [:]

    private struct Change {
        let original: Data?
        var updated: Data?
    }

    init(_ checkout: Checkout, locations: LocalCompilationCache.Locations = .init()) throws {
        self.checkout = checkout
        self.locations = locations
        record = try locations.load(checkout.root) ?? LocalCompilationCache(root: checkout.root, repository: checkout.githubRepository)
    }

    private func projects() async throws -> [URL] {
        let files = try await Checkout.git(["ls-files", "-z", "--cached", "--others", "--exclude-standard", "--",
                                            "*.xcodeproj/project.pbxproj", "*.xcodeproj/project.xcproj"], in: checkout.root)
        return Set(files.split(separator: "\0")).sorted().map { checkout.root.appending(path: String($0)) }
    }

    private func ignored(_ path: String) async throws -> Bool {
        try await gitMatches(["check-ignore", "--quiet", "--no-index", "--", path]) != nil
    }

    private func gitMatches(_ arguments: [String]) async throws -> String? {
        let result = try await Subprocess.run(.name("git"),
            arguments: .init(["-C", checkout.root.path] + arguments),
            output: .string(limit: 1 << 28), error: .string(limit: 4096))
        switch result.terminationStatus {
        case .exited(0): return result.standardOutput
        case .exited(1): return nil
        default: throw HostSettingsError(result.standardError)
        }
    }

    private func includesBaseConfiguration() async throws -> Bool {
        guard let paths = try await gitMatches(["grep", "--no-recurse-submodules", "--no-color", "--untracked",
                                                "--no-exclude-standard", "-lz", "-F", "HomeCloud.xcconfig", "--", "*.xcconfig", ":!HomeCloud.xcconfig",
                                                ":!HomeCloud.local.xcconfig"]) else { return false }
        let base = checkout.root.appending(component: "HomeCloud.xcconfig").resolvingSymlinksInPath()
        let include = #/^\s*#\s*include\??\s*"((?:[^"]*/)?HomeCloud\.xcconfig)"/#
        for path in paths.split(separator: "\0") {
            let file = checkout.root.appending(path: String(path))
            guard let data = try Self.read(file) else { continue }
            for line in String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline) {
                guard let match = line.prefixMatch(of: include) else { continue }
                // Xcode expands build settings using the active project and scheme.
                if match.1.contains("$(") || match.1.contains("${") { return true }
                let target = URL(filePath: String(match.1), relativeTo: file.deletingLastPathComponent())
                if target.standardizedFileURL.resolvingSymlinksInPath().path == base.path { return true }
            }
        }
        return false
    }

    mutating func enable() async throws -> LocalCompilationCache {
        try reconcile()
        let root = checkout.root
        let tracked = try await Checkout.git(["ls-files", "--cached", "--", LocalCompilationCache.filename], in: root)
        guard tracked.isEmpty else {
            throw HostSettingsError("Untrack \(LocalCompilationCache.filename) before enabling the cache.")
        }
        record.repository = checkout.githubRepository
        for project in try await projects() { try configure(project) }
        let ignore = root.appending(component: ".gitignore")
        if record.created.contains("HomeCloud.xcconfig"), try await ignored("HomeCloud.xcconfig") {
            try append("!/HomeCloud.xcconfig", to: ignore)
        }
        if try await !ignored(LocalCompilationCache.filename) {
            try append("/" + LocalCompilationCache.filename, to: ignore)
        }
        // Xcode applies its current custom path on top of this default.
        let settings = CompilationCache(directory: locations.defaultDirectory(record))
            .localConfiguration(repository: root, connection: locations.connection(record), batch: locations.batchConfiguration(record))
        try generate(settings, at: record.configuration)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try FileManager.default.createDirectory(at: locations.registrations, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try commit(registration: encoder.encode(record))
        return record
    }

    /// Includes and ignore rules are complete lines. A commented-out include
    /// or the suffix of a longer path belongs to the user.
    private func insertion(_ edit: LocalCompilationCache.Addition, in source: String, path: String,
                           legacy: LegacyLayout) throws -> Range<String.Index>? {
        guard !source.isEmpty else { return nil }
        let addition = edit.text
        if let name = edit.configuration {
            if path.hasSuffix(".pbxproj"), let reference = edit.fileID {
                guard let start = legacy.openings[name] else { return nil }
                if let exact = source.range(of: addition, options: .anchored, range: start..<source.endIndex) { return exact }
                // Xcode can move the assignment within its configuration.
                guard let field = legacy.assignments[name], field.reference == reference else { return nil }
                return field.range
            }
            let project = try Project(source)
            guard let index = project.configurations.firstIndex(where: { $0.name == name }) else { return nil }
            let layout = Self.layout(source)
            guard index < layout.configurations.count else { throw HostSettingsError("Cannot locate configuration \(name) in \(path).") }
            let start = layout.configurations[index]
            if let exact = source.range(of: addition, options: .anchored, range: start..<source.endIndex) { return exact }
            guard let file = project.configurations[index].file, file == edit.basePath else { return nil }
            return layout.assignments[index]
        }
        if path.hasSuffix(".xcproj"), edit.isBaseReference, let file = edit.basePath {
            if let exact = source.range(of: addition) { return exact }
            let project = try Project(source)
            let items = Self.layout(source).fileItems
            guard let index = project.files?.firstIndex(where: { $0.path == file }), index < items.count else { return nil }
            return items[index]
        }
        guard path == ".gitignore" || path.hasSuffix(".xcconfig") else { return source.range(of: addition) }
        var end = source.endIndex
        while let range = source.range(of: addition, options: .backwards, range: source.startIndex..<end) {
            if addition.first?.isNewline == true || range.lowerBound == source.startIndex ||
                source[source.index(before: range.lowerBound)].isNewline {
                return range
            }
            end = range.lowerBound
        }
        return nil
    }

    // A branch switch can replace only some of the files. Count each
    // surviving insertion once, even when configurations share a base.
    private mutating func reconcile(disabling: Bool = false, keepingBase: Bool = false) throws {
        for (path, additions) in record.additions {
            var remaining = try contents(checkout.root.appending(path: path)) ?? ""
            let legacy = path.hasSuffix(".pbxproj") ? Self.legacyLayout(Set(additions.compactMap(\.configuration)), in: remaining) : LegacyLayout()
            // Apply assignments from the end of the original file so all
            // earlier object offsets remain valid. Remove references last.
            var ordered = Array(additions.indices.reversed())
            if !legacy.openings.isEmpty {
                func offset(_ edit: LocalCompilationCache.Addition) -> String.Index {
                    edit.configuration.flatMap { legacy.openings[$0] } ?? remaining.startIndex
                }
                ordered.sort { offset(additions[$0]) > offset(additions[$1]) }
            }
            let kept = try ordered.filter { index in
                let addition = additions[index]
                if keepingBase && addition.isBaseReference { return true }
                guard let range = try insertion(addition, in: remaining, path: path, legacy: legacy) else {
                    if disabling, !remaining.isEmpty, addition.text.hasPrefix(Self.generatedHeader) {
                        throw HostSettingsError("HomeCloud settings changed in \(path). Restore the generated settings and retry.")
                    }
                    return false
                }
                let text = addition.text
                if path.hasSuffix(".xcproj"), remaining[range].last != "," {
                    // A moved property or file reference can have comments
                    // between its value and the comma. Preserve that trivia.
                    var tail = remaining[range.upperBound...].drop(while: { $0.isWhitespace })
                    while let comment = tail.prefixMatch(of: #/\/\/[^\r\n]*|\/\*(?:[^*]|\*(?!\/))*\*\//#) {
                        tail = tail[comment.range.upperBound...].drop(while: { $0.isWhitespace })
                    }
                    if tail.first == "," { remaining.remove(at: tail.startIndex) }
                }
                if path.hasSuffix(".pbxproj"), addition.configuration != nil, remaining[range] != text {
                    let comments = remaining[range].matches(of: #/\/\*(?:[^*]|\*(?!\/))*\*\//#)
                        .map(\.output).filter { $0 != "/* HomeCloud.xcconfig */" }
                    remaining.replaceSubrange(range, with: comments.joined(separator: " "))
                    return true
                }
                // A separator we added at the old end of the file may now
                // also separate the user's previous line from a new one.
                if text.first?.isNewline == true, text.last?.isNewline == true,
                   range.upperBound != remaining.endIndex, range.lowerBound != remaining.startIndex {
                    remaining.removeSubrange(remaining.index(after: range.lowerBound)..<range.upperBound)
                } else {
                    remaining.removeSubrange(range)
                }

                return true
            }
            if disabling, !kept.isEmpty {
                let url = checkout.root.appending(path: path)
                changes[url]?.updated = remaining.isEmpty && record.created.contains(path) ? nil : Data(remaining.utf8)
            }
            record.additions[path] = kept.isEmpty ? nil : kept.sorted().map { additions[$0] }
            if kept.isEmpty { record.created.remove(path) }
        }
    }

    static func checkForUnregisteredSettings(in checkout: Checkout) throws {
        let url = checkout.root.appending(component: LocalCompilationCache.filename)
        if let data = try read(url), data.starts(with: generatedHeader.utf8) {
            throw HostSettingsError("Xcode can still use \(url.path), but the matching cache registration is missing. If you moved this checkout, move it back and run 'xcode-runner cache disable' there. Otherwise review the generated settings before removing them.")
        }
    }

    mutating func disable() async throws {
        if record.additions.isEmpty {
            try Self.checkForUnregisteredSettings(in: checkout)
            return
        }
        // Xcode copies the base reference when a developer duplicates a
        // configuration. Remove our assignments first. Keep the file and
        // its reference if another configuration still needs them.
        let saved = record
        try reconcile(disabling: true)
        if saved.created.contains("HomeCloud.xcconfig") || saved.additions.values.joined().contains(where: \.isBaseReference) {
            var keepReferences = false
            let references = saved.additions.values.joined().compactMap(\.fileID)
            for file in try await projects() {
                guard let text = try contents(file) else { continue }
                if text.contains("HomeCloud.xcconfig") || references.contains(where: text.contains) {
                    keepReferences = true
                    break
                }
            }
            // Check the original generated settings before preserving a base
            // file. A developer may have made its local include mandatory.
            let needsBase = saved.created.contains("HomeCloud.xcconfig") && !keepReferences
            let included = needsBase ? try await includesBaseConfiguration() : false
            if keepReferences || included {
                changes.removeAll()
                record = saved
                record.additions.removeValue(forKey: "HomeCloud.xcconfig")
                record.additions[".gitignore"]?.removeAll(where: \.isBaseReference)
                try reconcile(disabling: true, keepingBase: keepReferences)
            }
        }
        for (url, change) in changes where change.original != change.updated {
            guard let data = change.updated else { continue }
            switch url.pathExtension {
            case "xcproj": _ = try Project(String(decoding: data, as: UTF8.self))
            case "pbxproj": _ = try PropertyListSerialization.propertyList(from: data, format: nil)
            default: break
            }
        }
        try commit(registration: nil)
    }

    private func relativePath(_ url: URL) throws -> String {
        let root = checkout.root.resolvingSymlinksInPath().pathComponents
        // Resolve the parent independently. Foundation normalizes /private/var
        // only for existing paths and the config file may not exist yet.
        let parent = url.deletingLastPathComponent()
        let components = parent.standardizedFileURL.pathComponents + [url.lastPathComponent]
        guard components.starts(with: root), components.count > root.count,
              parent.resolvingSymlinksInPath().pathComponents == parent.standardizedFileURL.pathComponents,
              (try? url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true else {
            throw HostSettingsError("Cannot edit a link or a file outside this checkout: \(url.path)")
        }
        return components.dropFirst(root.count).joined(separator: "/")
    }

    private static func read(_ url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) }
        catch CocoaError.fileReadNoSuchFile { return nil }
    }

    private mutating func contents(_ url: URL) throws -> String? {
        if changes[url] == nil {
            _ = try relativePath(url)
            let data = try Self.read(url)
            changes[url] = Change(original: data, updated: data)
        }
        guard let data = changes[url]?.updated else { return nil }
        guard let text = String(data: data, encoding: .utf8) else {
            throw HostSettingsError("Cannot edit non-UTF-8 file \(url.path).")
        }
        return text
    }

    private mutating func insert(_ addition: String, in url: URL, at index: String.Index, configuration: String? = nil,
                                 baseReference: Bool = false, basePath: String? = nil) throws {
        var source = try contents(url) ?? ""
        source.insert(contentsOf: addition, at: index)
        let path = try relativePath(url)
        if changes[url]?.original == nil { record.created.insert(path) }
        changes[url]?.updated = Data(source.utf8)
        record.additions[path, default: []].append(.init(addition, configuration: configuration, baseReference: baseReference, basePath: basePath))
    }

    private mutating func append(_ line: String, to url: URL) throws {
        let source = try contents(url) ?? ""
        guard url.lastPathComponent == ".gitignore" || !source.split(whereSeparator: \.isNewline).contains(where: { $0.trimmingCharacters(in: .whitespaces) == line }) else { return }
        let newline = source.contains("\r\n") ? "\r\n" : "\n"
        try insert((source.isEmpty || source.last?.isNewline == true ? "" : newline) + line + newline,
                   in: url, at: source.endIndex, baseReference: line == "!/HomeCloud.xcconfig")
    }

    private static let generatedHeader = "// Generated by xcode-runner cache enable\n"

    private mutating func generate(_ body: String, at url: URL) throws {
        let generated = Self.generatedHeader + body
        let path = try relativePath(url)
        if let existing = try contents(url) {
            if existing == generated && url != record.configuration { return }
            guard existing == generated || record.additions[path] == [.init(existing)] else {
                throw HostSettingsError("Refusing to replace \(url.path). Move the existing file and retry.")
            }
        }
        record.created.insert(path)
        changes[url]?.updated = Data(generated.utf8)
        record.additions[path] = [.init(generated)]
    }

    private mutating func commit(registration: Data?) throws {
        let registrationURL = locations.registration(checkout.root)
        changes[registrationURL] = Change(original: try Self.read(registrationURL), updated: registration)
        var applied: [(URL, Change)] = []
        func write(_ data: Data?, to url: URL) throws {
            if let data { try data.write(to: url, options: .atomic) }
            else { try FileManager.default.removeItem(at: url) }
        }
        do {
            let checkoutFiles = changes.keys.filter { $0 != registrationURL }.sorted { $0.path < $1.path }
            for url in checkoutFiles + [registrationURL] {
                guard let change = changes[url], change.updated != change.original else { continue }
                guard try Self.read(url) == change.original else {
                    throw HostSettingsError("\(url.path) changed while configuring the cache. Retry the command.")
                }
                try write(change.updated, to: url)
                applied.append((url, change))
            }
        } catch {
            var failures: [String] = []
            for (url, change) in applied.reversed() {
                do {
                    guard try Self.read(url) == change.updated else { throw HostSettingsError("File changed during rollback.") }
                    try write(change.original, to: url)
                } catch { failures.append("\(url.path): \(error.localizedDescription)") }
            }
            if failures.isEmpty { throw error }
            throw HostSettingsError("\(error.localizedDescription) Could not restore \(failures.joined(separator: ", "))")
        }
        DistributedNotificationCenter.default().postNotificationName(LocalCompilationCache.changed, object: nil, userInfo: nil,
                                                                      deliverImmediately: true)
    }

    private mutating func include(in url: URL) throws {
        guard try contents(url) != nil else { throw HostSettingsError("Missing configuration file: \(url.path)") }
        let path = try relativePath(url)
        let prefix = String(repeating: "../", count: path.split(separator: "/").count - 1)
        try append("#include? \"\(prefix)\(LocalCompilationCache.filename)\"", to: url)
    }

    private mutating func baseConfiguration(for folder: URL) throws -> String {
        let base = checkout.root.appending(component: "HomeCloud.xcconfig")
        try generate("#include? \"\(LocalCompilationCache.filename)\"\n", at: base)
        let levels = folder.pathComponents.count - checkout.root.pathComponents.count
        return String(repeating: "../", count: levels) + base.lastPathComponent
    }

    private struct Project: Decodable {
        struct Configuration: Decodable { let name: String; let file: String? }
        struct File: Decodable { let path: String? }
        let files: [File]?
        let configurations: [Configuration]

        init(_ source: String) throws {
            let decoder = JSONDecoder()
            decoder.allowsJSON5 = true
            self = try decoder.decode(Self.self, from: Data(source.utf8))
        }
    }

    private mutating func configure(_ project: URL) throws {
        guard let source = try contents(project) else { return }
        let folder = project.deletingLastPathComponent().deletingLastPathComponent()
        if project.pathExtension == "xcproj" {
            let decoded = try Project(source)
            let structure = Self.layout(source)
            guard structure.configurations.count == decoded.configurations.count else {
                throw HostSettingsError("Cannot locate the configurations in \(project.path).")
            }
            for (configuration, index) in zip(decoded.configurations, structure.configurations).reversed() {
                if let file = configuration.file {
                    try include(in: folder.appending(path: file).standardizedFileURL)
                } else {
                    let path = try baseConfiguration(for: folder)
                    try insert(" \"file\": \"\(path)\",", in: project, at: index, configuration: configuration.name, basePath: path)
                }
            }
            if decoded.configurations.contains(where: { $0.file == nil }), let edited = try contents(project) {
                let path = try baseConfiguration(for: folder)
                guard decoded.files?.contains(where: { $0.path == path }) != true else { return }
                let entry = " { \"path\": \"\(path)\" },"
                let layout = Self.layout(edited)
                if let files = layout.files { try insert(entry, in: project, at: files, baseReference: true, basePath: path) }
                else if let start = layout.root { try insert(" \"files\": [\(entry) ],", in: project, at: start, baseReference: true, basePath: path) }
            }
        } else {
            try configureLegacy(project, in: folder, source: source)
        }
    }

    /// Locate top-level configurations without reserializing Xcode's JSON5.
    private struct Layout {
        var root: String.Index?
        var files: String.Index?
        var configurations: [String.Index] = []
        var assignments: [Int: Range<String.Index>] = [:]
        var fileItems: [Range<String.Index>] = []
    }

    private static func layout(_ source: String) -> Layout {
        let tokens = #/\/\/[^\r\n]*|\/\*(?:[^*]|\*(?!\/))*\*\/|"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'|[a-zA-Z]+|[\{\}\[\]:,]/#
        var layout = Layout()
        var depth = 0
        var selected = ""
        var field: String.Index?
        var item: String.Index?
        for match in source.matches(of: tokens) {
            let token = match.output
            if token.hasPrefix("/") { continue }
            let key = token.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
            if depth == 1, token != "[", token != ":" { selected = key }
            if selected == "configurations", depth == 3 {
                if let start = field, token != ":" {
                    layout.assignments[layout.configurations.count - 1] = start..<match.range.upperBound
                    field = nil
                } else if key == "file", source[match.range.upperBound...].drop(while: { $0.isWhitespace }).first == ":" {
                    field = match.range.lowerBound
                }
            }
            if selected == "files", depth == 2, token == "{" { item = match.range.lowerBound }
            if selected == "files", depth == 3, token == "}", let start = item {
                layout.fileItems.append(start..<match.range.upperBound)
                item = nil
            }
            if token == "{" || token == "[" {
                if depth == 0 { layout.root = match.range.upperBound }
                if depth == 1, selected == "files", token == "[" { layout.files = match.range.upperBound }
                if depth == 2, selected == "configurations", token == "{" { layout.configurations.append(match.range.upperBound) }
                depth += 1
            } else if token == "}" || token == "]" {
                depth -= 1
                if depth == 1 { selected = "" }
            }
        }
        return layout
    }

    private struct LegacyLayout {
        var objects: String.Index?
        var openings: [String: String.Index] = [:]
        var children: [String: String.Index] = [:]
        var assignments: [String: (reference: String, range: Range<String.Index>)] = [:]
    }

    // Scan the objects dictionary once. A configuration ID can also appear
    // in lists, comments, script bodies and nested build settings.
    private static func legacyLayout(_ keys: Set<String>, in text: String) -> LegacyLayout {
        var layout = LegacyLayout()
        guard !keys.isEmpty else { return layout }
        let tokens = #/\/\/[^\r\n]*|\/\*(?:[^*]|\*(?!\/))*\*\/|"(?:\\[\s\S]|[^"\\])*"|'(?:\\[\s\S]|[^'\\])*'|[^\s\{\}\(\),;="']+|\S/#
        var depth = 0
        var inObjects = false
        var object: String?
        var previous: Substring = ""
        var start = text.startIndex
        var field: String.Index?
        var equals = false
        for token in text.matches(of: tokens) {
            let value = token.output
            if value.hasPrefix("/*") || value.hasPrefix("//") { continue }
            if value == "{" {
                if equals, depth == 1, previous == "objects" {
                    layout.objects = token.range.upperBound
                    inObjects = true
                } else if inObjects, equals, depth == 2, keys.contains(String(previous)) {
                    object = String(previous)
                    layout.openings[String(previous)] = token.range.upperBound
                }
                depth += 1
            } else if value == "}" {
                depth -= 1
                if depth == 2 { object = nil; field = nil }
                if depth == 1 { inObjects = false }
            } else if let object, depth == 3 {
                if value == "=", previous == "baseConfigurationReference" {
                    field = start
                } else if value == ";", let begin = field {
                    layout.assignments[object] = (String(previous), begin..<token.range.upperBound)
                    field = nil
                } else if equals, previous == "children", value == "(" {
                    layout.children[object] = token.range.upperBound
                }
            }
            equals = value == "="
            if !equals {
                previous = value.hasPrefix("\"") || value.hasPrefix("'") ? value.dropFirst().dropLast() : value
                start = token.range.lowerBound
            }
        }
        return layout
    }

    private mutating func configureLegacy(_ project: URL, in folder: URL, source: String) throws {
        typealias Object = [String: Any]
        let malformed = HostSettingsError("Cannot resolve the project configurations in \(project.path).")
        guard let plist = try PropertyListSerialization.propertyList(from: Data(source.utf8), format: nil) as? Object,
              let objects = plist["objects"] as? [String: Object], let root = plist["rootObject"] as? String,
              let projectObject = objects[root], let group = projectObject["mainGroup"] as? String,
              let list = projectObject["buildConfigurationList"] as? String,
              let configurations = objects[list]?["buildConfigurations"] as? [String] else { throw malformed }

        func location(_ id: String, visited: Set<String> = []) throws -> URL {
            guard let object = objects[id], !visited.contains(id) else { throw malformed }
            let base: URL
            switch object["sourceTree"] as? String {
            case "SOURCE_ROOT": base = folder
            case "<group>", nil:
                if id == group { base = folder }
                else {
                    guard let parent = objects.first(where: { ($0.value["children"] as? [String])?.contains(id) == true }) else {
                        throw malformed
                    }
                    base = try location(parent.key, visited: visited.union([id]))
                }
            default: throw HostSettingsError("Cannot edit a configuration outside the project: \(id)")
            }
            guard let path = object["path"] as? String else { return base }
            return base.appending(path: path).standardizedFileURL
        }

        var missing: [String] = []
        for id in configurations {
            guard let config = objects[id], config["isa"] as? String == "XCBuildConfiguration" else { throw malformed }
            if let file = config["baseConfigurationReference"] as? String {
                try include(in: location(file))
            } else if let anchor = config["baseConfigurationReferenceAnchor"] as? String,
                      let path = config["baseConfigurationReferenceRelativePath"] as? String {
                try include(in: location(anchor).appending(path: path).standardizedFileURL)
            } else {
                missing.append(id)
            }
        }
        guard !missing.isEmpty else { return }
        let path = try baseConfiguration(for: folder)
        let reference = UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(24)
        // Keep the original formatting and object IDs. Insert only a file
        // reference and the missing project-level base configurations.
        let layout = Self.legacyLayout(Set(missing + [group]), in: source)
        guard let objectsStart = layout.objects, let children = layout.children[group] else { throw malformed }
        typealias Addition = LocalCompilationCache.Addition
        var edits: [(String.Index, Addition)] = [
            (objectsStart, Addition("\n\t\t\(reference) /* HomeCloud.xcconfig */ = {isa = PBXFileReference; lastKnownFileType = text.xcconfig; path = \"\(path)\"; sourceTree = SOURCE_ROOT; };",
                                    baseReference: true, fileID: String(reference))),
            (children, Addition("\n\t\t\t\t\(reference) /* HomeCloud.xcconfig */,", baseReference: true)),
        ]
        for id in missing {
            guard let index = layout.openings[id] else { throw malformed }
            edits.append((index, Addition("\n\t\t\tbaseConfigurationReference = \(reference) /* HomeCloud.xcconfig */;",
                                          configuration: id, fileID: String(reference))))
        }
        var updated = source
        let projectPath = try relativePath(project)
        for (index, addition) in edits.sorted(by: { $0.0 > $1.0 }) {
            updated.insert(contentsOf: addition.text, at: index)
            record.additions[projectPath, default: []].append(addition)
        }
        changes[project]?.updated = Data(updated.utf8)
    }
}
