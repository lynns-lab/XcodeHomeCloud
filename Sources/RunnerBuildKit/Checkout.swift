import CryptoKit
import Foundation
import Subprocess

/// Why this Mac could not run a paired Mac's build or test, as the paired Mac shows it.
package struct RemoteOperationFailure: LocalizedError {
    package let message: String

    package init(_ message: String) { self.message = message }

    package var errorDescription: String? { message }
}

/// A Git checkout on this Mac whose files a runner builds.
package struct Checkout: Equatable, Sendable {
    /// The checkout's top folder.
    package let root: URL
    /// The directory inside the checkout that the command ran in, or an empty string for `root`.
    package let directory: String
    /// Identifies the local Git repository. Its worktrees share a workspace allocation key on the runner.
    package let repository: String
    /// The repository's folder name.
    package let name: String
    /// The GitHub name used to look up the compilation cache on the runner.
    package let githubRepository: String?

    private static func githubRepository(at root: URL) async throws -> String? {
        if let origin = try await githubRepository(forRemote: "origin", at: root) { return origin }
        let remotes = try? await Self.git(["remote"], in: root)
        try Task.checkCancellation()
        var repositories: [String: String] = [:]
        for remote in (remotes ?? "").split(separator: "\n") where remote != "origin" {
            guard let name = try await githubRepository(forRemote: String(remote), at: root) else { continue }
            repositories[name.lowercased()] = name
        }
        return repositories.count == 1 ? repositories.values.first : nil
    }

    private static func githubRepository(forRemote remote: String, at root: URL) async throws -> String? {
        let expanded = try? await git(["remote", "get-url", "--", remote], in: root)
        try Task.checkCancellation()
        if let name = expanded.flatMap(Self.githubRepository(from:)) { return name }
        // Git may rewrite a GitHub URL into an SSH alias for the account on this Mac.
        let configured = try? await git(["config", "--get-all", "remote.\(remote).url"], in: root)
        try Task.checkCancellation()
        return configured?.split(separator: "\n").first.flatMap { githubRepository(from: String($0)) }
    }

    package static func validRepository(_ name: String) -> Bool {
        guard name.wholeMatch(of: #/[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/#) != nil else { return false }
        return !name.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }

    package static func githubRepository(from remote: String) -> String? {
        let remote = remote.trimmingCharacters(in: .whitespacesAndNewlines)
        let path: String
        if let url = URLComponents(string: remote), let host = url.host?.lowercased() {
            let scheme = url.scheme?.lowercased() ?? ""
            let sshSchemes = ["ssh", "git+ssh", "ssh+git"]
            guard (host == "github.com" && (["https", "http", "git"] + sshSchemes).contains(scheme))
                || (host == "ssh.github.com" && sshSchemes.contains(scheme)) else { return nil }
            path = url.path
        } else {
            let parts = remote.split(separator: ":", maxSplits: 1)
            guard parts.count == 2,
                  parts[0].lowercased() == "git@github.com" || parts[0].lowercased() == "github.com" else { return nil }
            path = String(parts[1])
        }
        var name = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if name.hasSuffix(".git") { name.removeLast(4) }
        return validRepository(name) ? name : nil
    }

    /// Finds the checkout that contains `directory`.
    package static func containing(_ directory: URL) async throws -> Checkout {
        let lines = try await git(
            ["rev-parse", "--show-toplevel", "--show-prefix", "--path-format=absolute", "--git-common-dir"], in: directory
        ).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count >= 3, lines[0].hasPrefix("/"), lines[2].hasPrefix("/") else {
            throw RemoteOperationFailure("Git did not name the checkout that contains \(directory.path(percentEncoded: false)).")
        }
        let root = URL(filePath: lines[0])
        let common = URL(filePath: lines[2])
        // A worktree's folder is named after its branch or task. The folder that holds the repository is not.
        let name = common.lastPathComponent == ".git" ? common.deletingLastPathComponent().lastPathComponent : root.lastPathComponent
        var prefix = lines[1]
        while prefix.hasSuffix("/") { prefix.removeLast() }
        return Checkout(
            root: root, directory: prefix,
            repository: SHA256.hash(data: Data(common.path(percentEncoded: false).utf8)).map { String(format: "%02x", $0) }.joined(),
            name: name, githubRepository: try await githubRepository(at: root)
        )
    }

    /// The files that Git tracks or would add, together with any paths explicitly selected for transfer.
    /// The result includes files from nested repositories and is relative to `root`.
    package func files(including paths: [String] = [], excludingResultsIn destination: URL? = nil) async throws -> [String] {
        let files = try await Self.files(in: root, under: "")
        guard !paths.isEmpty else { return files }
        let selections = try includedItems(paths, excludingResultsIn: destination)
        var additionalFiles = Set<String>()
        for selection in selections {
            try Self.addIncludedFiles(at: selection.url, path: selection.path, type: selection.type, to: &additionalFiles)
        }
        let additional = additionalFiles.subtracting(files)
        return files + newArchiveEntries(additional, alongside: files)
    }

    private func newArchiveEntries(_ additional: Set<String>, alongside files: [String]) -> [String] {
        guard !additional.isEmpty else { return [] }
        let prefixes = Set(additional.flatMap(Self.pathPrefixes))
        let foldedPrefixes = Set(prefixes.map { $0.lowercased() })
        let gitPrefixes = Set(files.lazy.flatMap(Self.pathPrefixes).filter { foldedPrefixes.contains($0.lowercased()) })

        // Git can still list the old spelling after a case-only rename. Attach new files to the same
        // archive directories as the Git files so a case-sensitive runner sees them together.
        func canonicalPath(_ path: String) -> String? {
            try? root.appending(path: path).resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
        }
        var aliases: [String: String] = [:]
        for prefix in gitPrefixes.subtracting(prefixes).sorted() {
            if let canonical = canonicalPath(prefix), aliases[canonical] == nil {
                aliases[canonical] = prefix
            }
        }
        guard !aliases.isEmpty else { return additional.sorted() }
        return additional.sorted().compactMap { path in
            for prefix in Self.pathPrefixes(path) {
                guard !gitPrefixes.contains(prefix), let canonical = canonicalPath(prefix),
                      let existing = aliases[canonical] else { continue }
                if prefix == path { return nil }
                return existing + path.dropFirst(prefix.count)
            }
            return path
        }
    }

    private static func pathPrefixes(_ path: String) -> [String] {
        var prefix = path[...]
        var prefixes = [path]
        while let slash = prefix.lastIndex(of: "/") {
            prefix = prefix[..<slash]
            prefixes.append(String(prefix))
        }
        return prefixes
    }

    /// Check the requested paths without listing their descendants. A retry can wait for a runner, so the
    /// transfer resolves the paths again when it assembles the archive.
    package func validateIncludedPaths(_ paths: [String], excludingResultsIn destination: URL) throws {
        _ = try includedItems(paths, excludingResultsIn: destination)
    }

    private func includedItems(
        _ paths: [String], excludingResultsIn destination: URL?
    ) throws -> [(url: URL, path: String, type: FileAttributeType?)] {
        guard !paths.isEmpty else { return [] }
        let base = root.resolvingSymlinksInPath().standardizedFileURL
        let workingDirectory = base.appending(path: directory, directoryHint: .isDirectory)
        let baseComponents = base.pathComponents
        let output = destination.map { Self.resolvedLocation($0).pathComponents }
        return try paths.map { path in
            do {
                let item = try Self.includedItem(path, in: workingDirectory, rootComponents: baseComponents)
                let type = try Self.fileType(at: item)
                let resolved = Self.resolvedLocation(item).pathComponents
                guard resolved.starts(with: baseComponents) else {
                    throw RemoteOperationFailure("--include-path resolves outside the checkout: \(path)")
                }
                let entry: [String]
                if type == .typeSymbolicLink {
                    let name = try item.resourceValues(forKeys: [.nameKey]).name ?? item.lastPathComponent
                    entry = item.deletingLastPathComponent().resolvingSymlinksInPath().pathComponents + [name]
                } else {
                    entry = resolved
                }
                if let output, output.starts(with: baseComponents),
                   entry.starts(with: output) || output.starts(with: entry) {
                    throw RemoteOperationFailure("--include-path overlaps --output-directory: \(path). Choose a separate directory for results.")
                }
                return (item, entry.dropFirst(baseComponents.count).joined(separator: "/"), type)
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
                throw RemoteOperationFailure("--include-path does not exist: \(path). Generate or correct the path on the paired Mac and retry.")
            }
        }
    }

    private static func includedItem(_ path: String, in workingDirectory: URL, rootComponents: [String]) throws -> URL {
        let outside = RemoteOperationFailure("--include-path requires a relative path to a file or directory inside the checkout: \(path)")
        guard !path.isEmpty, !path.hasPrefix("/") else { throw outside }
        let components = path.split(separator: "/").map(String.init)
        var item = workingDirectory
        for (index, component) in components.enumerated() {
            switch component {
            case ".":
                continue
            case "..":
                guard item.pathComponents.count > rootComponents.count else { throw outside }
                item.deleteLastPathComponent()
            default:
                guard !isGitMetadata(component) else {
                    throw RemoteOperationFailure("--include-path cannot include Git metadata: \(path)")
                }
                item.append(component: component)
                if index < components.count - 1 {
                    let type = try fileType(at: item)
                    if type == .typeSymbolicLink {
                        throw RemoteOperationFailure("Use the file's real path with --include-path instead of a symlinked parent: \(path)")
                    }
                    guard type == .typeDirectory else {
                        throw RemoteOperationFailure("--include-path uses a file as a directory: \(path)")
                    }
                }
            }
        }
        guard item.pathComponents.count > rootComponents.count else { throw outside }
        return item
    }

    private static func isGitMetadata(_ name: String) -> Bool {
        name.lowercased() == ".git"
    }

    private static func fileType(at item: URL) throws -> FileAttributeType? {
        // A trailing slash in the filesystem path would make the lookup follow a directory symlink.
        try FileManager.default.attributesOfItem(atPath: item.path)[.type] as? FileAttributeType
    }

    private static func addIncludedFiles(
        at item: URL, path: String, type: FileAttributeType?, to files: inout Set<String>
    ) throws {
        if type == .typeDirectory {
            let children = try FileManager.default.contentsOfDirectory(atPath: item.path).filter { !isGitMetadata($0) }
            if !children.isEmpty {
                // Let tar create parents with writable permissions as it does for Git's file list.
                for name in children {
                    let child = item.appending(component: name)
                    try addIncludedFiles(at: child, path: path + "/" + name, type: fileType(at: child), to: &files)
                }
                return
            }
        }
        files.insert(path)
    }

    /// A client results folder may not exist yet, even when a parent is a symlink.
    private static func resolvedLocation(_ url: URL) -> URL {
        var ancestor = url.standardizedFileURL
        var missing: [String] = []
        while ancestor.pathComponents.count > 1, !FileManager.default.fileExists(atPath: ancestor.path(percentEncoded: false)) {
            missing.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        return missing.reversed().reduce(ancestor.resolvingSymlinksInPath()) { $0.appending(component: $1) }
    }

    package static func files(in repository: URL, under prefix: String, selecting paths: [String] = []) async throws -> [String] {
        var arguments = ["--literal-pathspecs", "ls-files", "-t", "-z", "--cached", "--others", "--exclude-standard"]
        if !paths.isEmpty { arguments += ["--"] + paths }
        let listed = try await git(arguments, in: repository)
        var files: [String] = []
        var seen: Set<String> = []
        var resultFolders: [String: Bool] = [:]
        // CLI and client jobs may have used different working directories and output paths.
        func isResult(_ path: String) -> Bool {
            guard path.utf8.count >= 36 else { return false }
            for component in path.split(separator: "/") where component.utf8.count >= 36 {
                let folder = String(path[..<component.endIndex])
                if component.hasPrefix(".results-"), UUID(uuidString: String(component.dropFirst(".results-".count))) != nil {
                    let staging = repository.appending(path: folder)
                    if ["results.tar", "payload"].contains(where: {
                        FileManager.default.fileExists(atPath: staging.appending(component: $0).path)
                    }) { return true }
                }
                let id = component.hasSuffix(".noindex") ? component.dropLast(".noindex".count) : component
                guard UUID(uuidString: String(id)) != nil else { continue }
                if resultFolders[folder] == nil {
                    let url = repository.appending(path: folder)
                    resultFolders[folder] = ["workflow.log", "xcodebuild.log"].contains {
                        FileManager.default.fileExists(atPath: url.appending(component: $0).path)
                    }
                }
                if resultFolders[folder] == true { return true }
            }
            return false
        }
        func typeIfPresent(_ item: URL) throws -> FileAttributeType? {
            do { return try fileType(at: item) }
            catch CocoaError.fileReadNoSuchFile { return nil }
        }

        // Git still lists indexed descendants after a directory becomes a file or symlink.
        // Send the replacement itself and never enumerate those old paths through the link.
        var directories: [String: Bool] = ["": true]
        func isDirectory(_ path: String) throws -> Bool {
            if let known = directories[path] { return known }
            let present = try isDirectory((path as NSString).deletingLastPathComponent)
                && typeIfPresent(repository.appending(path: path)) == .typeDirectory
            directories[path] = present
            return present
        }

        for entry in listed.split(separator: "\0") {
            // Git lists a repository that it does not track with a trailing slash.
            var path = String(entry.dropFirst(2))
            if entry.hasPrefix("? ") {
                // Git appends a slash to untracked repositories. Otherwise a UUID-named leaf can be a link.
                let candidate = (path as NSString).deletingLastPathComponent
                if isResult(path.hasSuffix("/") ? path : candidate) { continue }
            }
            while path.hasSuffix("/") { path.removeLast() }
            // An unmerged file is listed once for each version.
            guard seen.insert(path).inserted else { continue }
            let url = repository.appending(path: path)
            // A link is sent as a link, and a file deleted from the working tree is not sent.
            guard try isDirectory((path as NSString).deletingLastPathComponent),
                  let type = try typeIfPresent(url) else { continue }
            if type == .typeDirectory {
                // A submodule that is not checked out is an empty folder.
                guard try typeIfPresent(url.appending(path: ".git")) != nil else { continue }
                files += try await Self.files(in: url, under: prefix + path + "/")
            } else {
                files.append(prefix + path)
            }
        }
        return files
    }

    package func requireBuildSource(_ source: URL) async throws {
        let file = switch source.pathExtension {
        case "xcworkspace": source.lastPathComponent + "/contents.xcworkspacedata"
        case "xcodeproj": source.lastPathComponent + "/project.pbxproj"
        default: source.lastPathComponent
        }
        let path = directory.isEmpty ? file : directory + "/" + file
        let listed = try await Self.files(in: root, under: "", selecting: [path])
        guard listed.contains(path) else {
            throw RemoteOperationFailure("The checkout does not include \(file). If Git ignores it, run xcode-runner with --include-path from Terminal.")
        }
    }

    package static func git(_ arguments: [String], in directory: URL) async throws -> String {
        let result = try await Subprocess.run(
            .name("git"), arguments: .init(["-C", directory.path(percentEncoded: false)] + arguments),
            output: .string(limit: 1 << 28), error: .string(limit: 4096)
        )
        guard result.terminationStatus.isSuccess else {
            let reason = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            throw RemoteOperationFailure(reason.isEmpty ? "Git could not read \(directory.path(percentEncoded: false))." : reason)
        }
        return result.standardOutput
    }
}
