import CryptoKit
import Darwin
import Foundation
import Network
import SecretsManagerKit
import Subprocess
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// A Git checkout on this Mac whose files a host builds.
struct Checkout: Equatable, Sendable {
    /// The checkout's top folder.
    let root: URL
    /// The directory inside the checkout that the command ran in, or an empty string for `root`.
    let directory: String
    /// Identifies the local Git repository. Its worktrees share a workspace allocation key on the host.
    let repository: String
    /// The repository's folder name.
    let name: String
    /// The GitHub name used to look up the compilation cache on the host.
    let githubRepository: String?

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

    static func githubRepository(from remote: String) -> String? {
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
        return PackageFetch.validRepository(name) ? name : nil
    }

    /// Finds the checkout that contains `directory`.
    static func containing(_ directory: URL) async throws -> Checkout {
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
    func files(including paths: [String] = [], excludingResultsIn destination: URL? = nil) async throws -> [String] {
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
    func validateIncludedPaths(_ paths: [String], excludingResultsIn destination: URL) throws {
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
                throw RemoteOperationFailure("--include-path does not exist: \(path). Generate or correct the path on the dashboard and retry.")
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

    /// A dashboard results folder may not exist yet, even when a parent is a symlink.
    private static func resolvedLocation(_ url: URL) -> URL {
        var ancestor = url.standardizedFileURL
        var missing: [String] = []
        while ancestor.pathComponents.count > 1, !FileManager.default.fileExists(atPath: ancestor.path(percentEncoded: false)) {
            missing.append(ancestor.lastPathComponent)
            ancestor.deleteLastPathComponent()
        }
        return missing.reversed().reduce(ancestor.resolvingSymlinksInPath()) { $0.appending(component: $1) }
    }

    private static func files(in repository: URL, under prefix: String, selecting paths: [String] = []) async throws -> [String] {
        var arguments = ["--literal-pathspecs", "ls-files", "-t", "-z", "--cached", "--others", "--exclude-standard"]
        if !paths.isEmpty { arguments += ["--"] + paths }
        let listed = try await git(arguments, in: repository)
        var files: [String] = []
        var seen: Set<String> = []
        var resultFolders: [String: Bool] = [:]
        // CLI and dashboard jobs may have used different working directories and output paths.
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
                guard UUID(uuidString: String(component)) != nil else { continue }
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
            guard let type = try? FileManager.default.attributesOfItem(atPath: url.path(percentEncoded: false))[.type]
                    as? FileAttributeType else { continue }
            if type == .typeDirectory {
                // A submodule that is not checked out is an empty folder.
                guard FileManager.default.fileExists(atPath: url.appending(path: ".git").path(percentEncoded: false)) else { continue }
                files += try await Self.files(in: url, under: prefix + path + "/")
            } else {
                files.append(prefix + path)
            }
        }
        return files
    }

    /// Workflow conditions use the dashboard's repository and ref even though the host receives only files.
    func workflow(file: String, event: String, base: String = "") async throws -> WorkflowInvocation {
        let url = URL(filePath: file, relativeTo: root.appending(path: directory, directoryHint: .isDirectory))
            .standardizedFileURL.resolvingSymlinksInPath()
        let prefix = root.resolvingSymlinksInPath().path(percentEncoded: false) + "/"
        guard url.path(percentEncoded: false).hasPrefix(prefix), FileManager.default.fileExists(atPath: url.path) else {
            throw RemoteOperationFailure("Choose a workflow file in this checkout.")
        }
        let origin = try await Self.git(["remote", "get-url", "origin"], in: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // HTTPS, ssh:// URLs and Git's scp-style user@host:owner/repo all name the same repository.
        let path: String
        if let url = URLComponents(string: origin), url.host != nil {
            path = url.path
        } else {
            path = origin.components(separatedBy: ":").last ?? origin
        }
        let parts = path.split(separator: "/").suffix(2)
        guard parts.count == 2 else { throw RemoteOperationFailure("The origin remote must name an owner and repository.") }
        var repository = parts.joined(separator: "/")
        if repository.hasSuffix(".git") { repository.removeLast(4) }
        let sha = try await Self.git(["rev-parse", "HEAD"], in: root).trimmingCharacters(in: .whitespacesAndNewlines)
        var ref = try await Self.git(["rev-parse", "--symbolic-full-name", "HEAD"], in: root)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if ref == "HEAD" {
            let tags = try await Self.git(["tag", "--points-at", "HEAD"], in: root).split(separator: "\n")
            ref = tags.count == 1 ? "refs/tags/" + tags[0] : sha
        }
        var base = base
        if base.isEmpty, let remote = try? await Self.git(["symbolic-ref", "--short", "refs/remotes/origin/HEAD"], in: root) {
            base = String(remote.trimmingCharacters(in: .whitespacesAndNewlines).dropFirst("origin/".count))
        }
        if base.isEmpty && event.hasPrefix("pull_request") {
            throw RemoteOperationFailure("Specify the pull request target with --base when origin has no default branch.")
        }
        let file = String(url.path(percentEncoded: false).dropFirst(prefix.count))
        let allowed = try await Self.files(in: root, under: "", selecting: [file, ".github/workflows"])
        guard allowed.contains(file) else { throw RemoteOperationFailure("The selected workflow is excluded from the checkout.") }
        let definition = try String(contentsOf: url, encoding: .utf8)
        // Reusable workflow references are literal job.uses strings. Ship only their transitive definitions.
        let references = try await Subprocess.run(.path("/usr/bin/ruby"), arguments: .init(["-ryaml", "-rjson", "-e", #"""
            root, entry = ARGV
            allowed = JSON.parse(STDIN.read)
            # Actions treats plain job IDs and paths as strings, including Ruby/YAML 1.1 scalars.
            loader = Psych::ClassLoader::Restricted.new([], [])
            class WorkflowStrings < Psych::Visitors::ToRuby
              def visit_Psych_Nodes_Scalar(node)
                register(node, node.value)
              end
            end
            # Planning assumes success. A positive success() operand can only disable a
            # job later. Keep a reservation if it is negated, compared or passed to a function.
            def may_recover(condition)
              text = condition.to_s.strip.sub(/\A\$\{\{/, "").sub(/\}\}\z/, "").gsub(/'(?:[^']|'')*'/, "literal")
              return true if text.match?(/\b(?:failure|cancelled)\s*\(/i)
              return false unless text.gsub!(/\bsuccess\s*\(\s*\)/i, "@")
              groups = [+""]
              (text + ")").each_char do |char|
                if char == "("
                  groups.push(+"")
                elsif char == ")"
                  group = groups.pop
                  operands = group.split(/&&|\|\|/).map(&:strip)
                  return true if operands.any? { |term| term.include?("@") && term != "@" }
                  return false if groups.empty?
                  groups.last << (operands.include?("@") ? "@" : "value")
                else
                  groups.last << char
                end
              end
              true
            end
            queue, seen, definitions, runs_on = [[entry, false]], {}, {}, []
            direct_labels = []
            role = /\Axcode-runnerkit-(simulator|macos|checks)\z/i
            until queue.empty?
              file, inherited_defer = queue.pop
              next if seen[[file, inherited_defer]]
              seen[[file, inherited_defer]] = true
              text = File.read(File.join(root, file))
              definitions[File.basename(file)] = text unless file == entry
              workflow = WorkflowStrings.new(Psych::ScalarScanner.new(loader), loader).accept(Psych.parse(text))
              (workflow.fetch("jobs", {}) || {}).each_value do |job|
                routing = [job["if"], job["runs-on"], job.dig("strategy", "matrix")]
                outcome_dependent = job.key?("needs") && routing.any? { |field| may_recover(field) }
                deferred = inherited_defer || outcome_dependent || routing.to_s.match?(/\bneeds\b/i)
                unless job.key?("uses")
                  labels = job["runs-on"]
                  labels = labels["labels"] if labels.is_a?(Hash)
                  labels = Array(labels).map(&:to_s)
                  direct_labels.concat(labels)
                  # act defers jobs whose routing depends on unavailable step outputs. Reserve enough capacity
                  # for those jobs, and keep ordinary unlabelled workflows on the legacy Simulator queue.
                  matrix = job.dig("strategy", "matrix")
                  # Capacity is the maximum across all possible labels. Keep the axes
                  # separate so planning does not expand the matrix's Cartesian product.
                  axes = labels.map do |label|
                    axis = label.match(/\A\$\{\{\s*matrix\s*(?:\.([\w-]+)|\[\s*'([\w-]+)'\s*\])\s*\}\}\z/i)
                    next [label] unless axis && matrix.is_a?(Hash)
                    key = axis[1] || axis[2]
                    includes = Array(matrix["include"])
                    next [label] unless includes.all? { |row| row.is_a?(Hash) }
                    values = Array(matrix[key]) + includes.map { |row| row[key] }.compact
                    values.empty? ? [label] : values.map(&:to_s).uniq
                  end
                  explicit = axes.any? { |values| values.all? { |value| role.match?(value) } }
                  runs_on << {axes: axes, deferred: deferred} if deferred || !explicit
                end
                path = job["uses"].to_s.delete_prefix("./")
                next unless job["uses"].to_s.start_with?("./.github/workflows/")
                raise "Unavailable local workflow: #{path}" unless allowed.include?(path) &&
                  File.realpath(File.join(root, path)).start_with?(File.realpath(root) + "/")
                queue << [path, deferred]
              end
            end
            print JSON.generate({definitions: definitions, labels: runs_on, directLabels: direct_labels.uniq})
            """#, root.path, file]),
            input: .string(String(decoding: try JSONEncoder().encode(allowed), as: UTF8.self)),
            output: .string(limit: 1 << 24), error: .string(limit: 4096))
        guard references.terminationStatus.isSuccess else { throw RemoteOperationFailure(references.standardError) }
        struct Workflows: Decodable {
            let definitions: [String: String]
            let labels: [WorkflowInvocation.Routing]
            let directLabels: [String]
        }
        let workflows = try JSONDecoder().decode(Workflows.self, from: Data(references.standardOutput.utf8))
        // Only the workflow engine evaluates which matrix entries survive exclusions.
        guard !workflows.directLabels.contains(where: { $0.lowercased() == PublicRunnerStatus.label }) else {
            throw RemoteOperationFailure("Use GitHub Actions to dispatch jobs with the public VM label.")
        }
        let localWorkflows = workflows.definitions
        return WorkflowInvocation(
            file: file, event: event, repository: repository,
            sha: sha, ref: ref, base: base, definition: definition, localWorkflows: localWorkflows, routingLabels: workflows.labels
        )
    }

    func requireBuildSource(_ source: URL) async throws {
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

    private static func git(_ arguments: [String], in directory: URL) async throws -> String {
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

/// Shows a host's folders in an operation's output as the matching folders on this Mac, so that the paths in
/// compiler messages and the paths of the log and result bundle open here.
struct PathRewriter: Sendable {
    private let replacements: [(host: Data, local: Data)]
    /// The end of the output so far, when it is not a whole line. A path can arrive in two pieces.
    private var pending = Data()

    init(_ replacements: [(host: String, local: String)]) {
        // A folder is named with and without a slash at its end, and both name the matching folder.
        func folder(_ path: String) -> String {
            var path = path
            while path.count > 1, path.hasSuffix("/") { path.removeLast() }
            return path
        }
        self.replacements = replacements.flatMap { replacement in
            let host = folder(replacement.host)
            let local = folder(replacement.local)
            // Xcode and xcode-runner name folders under /private/tmp and /private/var without /private.
            let spellings = host.hasPrefix("/private/") ? [host, String(host.dropFirst("/private".count))] : [host]
            // Xcode shows the commands that it runs with their spaces escaped.
            let escaped = spellings.filter { $0.contains(" ") }.map {
                ($0.replacing(" ", with: "\\ "), local.replacing(" ", with: "\\ "))
            }
            return (spellings.map { ($0, local) } + escaped).map { (Data($0.0.utf8), Data($0.1.utf8)) }
        }
    }

    /// The whole lines of the output so far that were not returned yet.
    mutating func rewrite(_ output: Data) -> Data {
        pending.append(output)
        guard let end = pending.lastIndex(of: UInt8(ascii: "\n")) else { return Data() }
        let lines = Data(pending[...end])
        pending = Data(pending[pending.index(after: end)...])
        return replace(in: lines)
    }

    /// The output after the last whole line.
    mutating func finish() -> Data {
        defer { pending = Data() }
        return replace(in: pending)
    }

    private func replace(in output: Data) -> Data {
        replacements.reduce(output) { output, replacement in
            var result = Data()
            var start = output.startIndex
            while let range = output.range(of: replacement.host, in: start..<output.endIndex) {
                result.append(output[start..<range.lowerBound])
                result.append(replacement.local)
                start = range.upperBound
            }
            result.append(output[start...])
            return result
        }
    }
}

/// Reports one stage at a time while a dashboard waits for its job to start.
final class RemoteOperationProgress: Sendable {
    enum Stage: Equatable {
        case connecting(String)
        case selectingRunner
        case waitingForSlot
        case transferring(String)
        case waitingForStart(String)

        var message: String {
            switch self {
            case .connecting(let host): "Connecting to \(host)"
            case .selectingRunner: "Looking for an eligible runner"
            case .waitingForSlot: "Waiting for an eligible slot"
            case .transferring(let runner): "Transferring checkout to \(runner)"
            case .waitingForStart(let runner): "Checkout sent. Waiting for \(runner) to start"
            }
        }
    }

    private let currentStage = Mutex<(stage: Stage, startedAt: ContinuousClock.Instant)?>(nil)
    private let write: @Sendable (String) -> Void

    enum ResultStage: Sendable { case receiving, unpacking }
    let resultStage: @MainActor @Sendable (ResultStage) -> Void

    init(resultStage: @escaping @MainActor @Sendable (RemoteOperationProgress.ResultStage) -> Void = { _ in }, write: @escaping @Sendable (String) -> Void) {
        self.resultStage = resultStage
        self.write = write
    }

    func show(_ stage: Stage) {
        currentStage.withLock { current in
            guard current?.stage != stage else { return }
            // Keep counting the same wait while the host checks each retry for a free slot.
            if current?.stage == .waitingForSlot, stage == .selectingRunner { return }
            current = (stage, .now)
            write(stage.message)
        }
    }

    func finish(_ message: String? = nil) {
        currentStage.withLock { current in
            current = nil
            if let message { write(message) }
        }
    }

    func reportElapsedTime() async {
        let interval = Duration.seconds(5)
        while (try? await Task.sleep(for: interval)) != nil {
            let isWaiting = currentStage.withLock { current in
                guard let current else { return false }
                let elapsed = current.startedAt.duration(to: .now)
                if elapsed >= interval { write("\(current.stage.message) (\(elapsed.components.seconds)s elapsed)") }
                return true
            }
            if !isWaiting { return }
        }
    }
}

/// Keeps the CLI's job output independent of the stderr reader.
private final class RemoteOperationTerminalOutput: Sendable {
    private let queue = DispatchQueue(label: "xcode-runner.progress")
    private let writes = DispatchGroup()
    private let available = DispatchSemaphore(value: 8)
    private let stopped = Atomic(false)
    // This process serves one CLI invocation. With a handler, a closed progress pipe returns a
    // write error. Executing a subprocess resets the caught signal to its default disposition.
    private let previousPipeHandler = signal(SIGPIPE) { _ in }

    func writeProgress(_ message: String) {
        guard available.wait(timeout: .now()) == .success else { return }
        queue.async(group: writes) {
            defer { self.available.signal() }
            guard !self.stopped.load(ordering: .relaxed) else { return }
            let stderr = FileHandle.standardError
            let line = Data("\(message)\n".utf8)
            guard Self.hasRoomForProgress(line.count, on: stderr.fileDescriptor) else { return }
            try? stderr.write(contentsOf: line)
        }
    }

    private static func hasRoomForProgress(_ length: Int, on descriptor: Int32) -> Bool {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return false }
        guard info.st_mode & S_IFMT == S_IFIFO else { return true }

        // Leave room in the pipe for a text command's final diagnostic.
        // Do not change the flags of the descriptor shared with the shell.
        let events = kqueue()
        guard events >= 0 else { return false }
        defer { close(events) }
        var interest = kevent(ident: UInt(descriptor), filter: Int16(EVFILT_WRITE), flags: UInt16(EV_ADD | EV_ONESHOT),
                              fflags: 0, data: 0, udata: nil)
        var event = kevent()
        var now = timespec()
        return kevent(events, &interest, 1, &event, 1, &now) == 1 &&
            event.flags & UInt16(EV_EOF | EV_ERROR) == 0 && event.data >= length + 4_096
    }

    func writeError(_ message: String) {
        // The diagnostic is the result of a failed text command. Give it the pipe directly
        // and discard progress that has yet to be written.
        stopped.store(true, ordering: .relaxed)
        try? FileHandle.standardError.write(contentsOf: Data("Error: \(message)\n".utf8))
    }

    func writeStdout(_ data: Data) throws {
        do {
            try FileHandle.standardOutput.write(contentsOf: data)
        } catch {
            // Use the original SIGPIPE disposition when the result reader closes its pipe.
            if let underlying = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError,
               underlying.domain == NSPOSIXErrorDomain, underlying.code == Int(EPIPE) {
                signal(SIGPIPE, previousPipeHandler)
                raise(SIGPIPE)
            }
            throw error
        }
    }

    func finish() {
        // Give pending lines time to reach a reader without holding up the result.
        _ = writes.wait(timeout: .now() + .milliseconds(100))
    }
}

/// Runs a build or test of a checkout on a host that this Mac shows.
enum RemoteOperationClient {
    /// A submitter holds its place across discovery, checkout preparation and retries. A manager
    /// holds one connection per worker while it routes the same submission.
    @MainActor final class SubmissionHold {
        private var connection: Task<Void, Never>?
        private var ready: AsyncStream<Void>?
        private let renewals: (stream: AsyncStream<Void>, continuation: AsyncStream<Void>.Continuation)?
        private(set) var token: UUID?
        private var monitored: Bool { token != nil }
        private var failure: (any Error)?
        private var pendingAdmission: AsyncStream<any Error>.Continuation?
        private var retryDeadline: ContinuousClock.Instant?
        private var retryExpiry: Task<Void, Never>?

        /// A working hold tolerates a brief interruption on the separate dispatch connection.
        /// Release the hold if the dispatch connection cannot recover within the retry window.
        func canRetryDispatch(for timeout: Duration) -> Bool {
            guard monitored, failure == nil else { return false }
            let now = ContinuousClock.now
            let deadline = retryDeadline ?? now.advanced(by: timeout)
            guard now < deadline else { expireDispatchRetry(); return false }
            retryDeadline = deadline
            if retryExpiry == nil {
                retryExpiry = Task {
                    do { try await Task.sleep(until: deadline) } catch { return }
                    guard !Task.isCancelled else { return }
                    expireDispatchRetry()
                }
            }
            return true
        }

        /// Let the manager finish an acknowledged attempt. Only its admission result resets the retry deadline.
        func didStartDispatch() {
            retryExpiry?.cancel()
            retryExpiry = nil
        }

        func didReachDispatch() {
            didStartDispatch()
            retryDeadline = nil
        }

        private func expireDispatchRetry() {
            fail(RemoteOperationFailure("Could not reach a runner to continue waiting for an execution slot."))
            close()
        }

        init(relayKeepalives: Bool = false) {
            renewals = relayKeepalives ? AsyncStream.makeStream(bufferingPolicy: .bufferingNewest(1)) : nil
        }

        func connect(_ id: UUID, to host: PairedMac, at endpoint: NWEndpoint) async throws -> UUID? {
            try check()
            if connection == nil {
                let (stream, signal) = AsyncStream<Void>.makeStream()
                ready = stream
                connection = Task {
                    defer {
                        didReachDispatch()
                        signal.finish()
                        connection = nil
                        ready = nil
                    }
                    do {
                        let acknowledge: @MainActor @Sendable (UUID) -> Void = { token in
                            self.token = token
                            signal.finish()
                        }
                        do { try await monitor(id, on: host, at: endpoint, ready: acknowledge) }
                        catch let error as HostLinkError where !monitored && error.isConnectionFailure {
                            // No waiter has been requested yet. Retry a failed handshake once.
                            try await Task.sleep(for: .seconds(1))
                            try await monitor(id, on: host, at: endpoint, ready: acknowledge)
                        }
                    } catch {
                        if !Task.isCancelled { fail(error) }
                    }
                }
            }
            if let ready { for await _ in ready {} }
            try check()
            return token
        }

        private func monitor(_ id: UUID, on host: PairedMac, at endpoint: NWEndpoint,
                             ready: @escaping @MainActor @Sendable (UUID) -> Void) async throws {
            let pulses = renewals?.stream
            let token = UUID()
            try await HostLink.exchange(with: endpoint, key: host.pairing.symmetricKey, identity: host.id.uuidString,
                                        forOperation: true) { link in
                try await HostLink.within(HostLink.requestTimeout) {
                    try await link.send(.operation(.monitorSubmission(id, hold: token)))
                    let answer = try await link.receive()
                    guard case .completed = answer else { throw unexpected(answer) }
                }
                await ready(token)
                let _: Void = try await withKeepalive(to: link, pulses: pulses) {
                    throw unexpected(try await link.receive())
                }
            }
        }

        func renew() { renewals?.continuation.yield() }

        private func fail(_ error: any Error) {
            failure = error
            pendingAdmission?.yield(error)
        }

        /// Loss of the hold is terminal while a manager is still looking for a runner. Once
        /// acceptance is received, the operation has its own connection and liveness checks.
        func receiveAdmission(from link: HostLink.Exchange) async throws -> HostLinkReply {
            try check()
            let failures = AsyncStream<any Error>.makeStream(bufferingPolicy: .bufferingNewest(1))
            pendingAdmission = failures.continuation
            defer { pendingAdmission = nil }
            return try await withThrowingTaskGroup(of: HostLinkReply.self) { group in
                group.addTask { try await link.receive() }
                group.addTask {
                    for await error in failures.stream { throw error }
                    throw CancellationError()
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        }

        func check() throws {
            try Task.checkCancellation()
            if let failure { throw failure }
        }

        func close() {
            didReachDispatch()
            connection?.cancel()
        }
    }

    /// Finds the service that a host advertises for its pairing with this Mac.
    ///
    /// Throws `HostLinkError.incompatible` when the host runs a version of the app whose messages this Mac does not
    /// read.
    static func find(_ host: PairedMac) async throws -> NWEndpoint {
        guard !host.pairing.needsPairing else { throw HostLinkError.rejected }
        let identifier = host.id.uuidString
        let browser = NetworkBrowser(for: .bonjour(HostLink.managementService, includeTxtRecord: true))
        let found: (endpoint: NWEndpoint, version: Int)
        do {
            found = try await HostLink.within(HostLink.requestTimeout) {
                try await browser.run { services in
                    guard let service = services.first(where: { $0.txtRecord[HostLink.pairingKeyName] == identifier }) else {
                        return .continue
                    }
                    // A Mac that advertises no version runs one from before messages carried a version.
                    return .finish((service.nwEndpoint, service.txtRecord[HostLink.versionKeyName].flatMap { Int($0) } ?? 0))
                }
            }
        } catch HostLinkError.timedOut {
            throw HostLinkError.unreachable("\(host.name) was not found on the local network.")
        }
        if let mismatch = VersionMismatch(theirs: found.version, own: HostLink.version) { throw HostLinkError.incompatible(mismatch) }
        return found.endpoint
    }

    /// Only failures before acceptance can be tried on another Mac. The transport may report
    /// a disconnection independently of the task that streams the checkout and results.
    static func exchange<T: Sendable>(
        _ request: RemoteOperationRequest, with host: PairedMac, at endpoint: NWEndpoint, version: Int = HostLink.version,
        hold: SubmissionHold? = nil, progress: RemoteOperationProgress? = nil,
        body: @escaping @Sendable (HostLinkReply, HostLink.Exchange) async throws -> T
    ) async throws -> T {
        let accepted = Mutex(false)
        do {
            return try await HostLink.exchange(with: endpoint, key: host.pairing.symmetricKey, identity: host.id.uuidString,
                                               version: version, forOperation: true) { link in
                var response = try await HostLink.within(HostLink.requestTimeout) {
                    try await link.send(.operation(request))
                    return try await link.receive()
                }
                // The host has answered and may now contact several workers, each with its own deadline.
                if request.dispatches, case .operation(.dispatching) = response {
                    await hold?.didStartDispatch()
                    progress?.show(.selectingRunner)
                    if let hold { response = try await hold.receiveAdmission(from: link) }
                    else { response = try await link.receive() }
                }
                if case .operation(.dispatchInProgress) = response {
                    throw HostAvailability.retryDispatch("The previous dispatch attempt is still in progress.")
                }
                await hold?.didReachDispatch()
                switch response {
                case .operation(.needsRuntimeDownload): throw HostAvailability.needsRuntimeDownload
                case .operation(.busy): throw HostAvailability.busy
                case .operation(.unavailable(let reason)): throw HostAvailability.unavailable(reason)
                case .operation(.accepted): break
                default: throw unexpected(response)
                }
                accepted.withLock { $0 = true }
                return try await body(response, link)
            }
        } catch {
            try Task.checkCancellation()
            if case .start = request { throw error }
            if accepted.withLock({ $0 }) || error is HostAvailability { throw error }
            if let linkError = error as? HostLinkError, linkError.isConnectionFailure {
                throw HostAvailability.retryDispatch(linkError.localizedDescription)
            }
            throw HostAvailability.unavailable(error.localizedDescription)
        }
    }

    static func withKeepalive<Result: Sendable>(
        to link: HostLink.Exchange, pulses: AsyncStream<Void>? = nil,
        _ body: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        return try await withThrowingTaskGroup(of: Result.self) { group in
            group.addTask { try await body() }
            group.addTask {
                if let pulses {
                    for await _ in pulses { try await link.send(.operation(.keepalive)) }
                    throw CancellationError()
                }
                while true {
                    try await Task.sleep(for: RemoteOperation.keepaliveInterval)
                    try await link.send(.operation(.keepalive))
                }
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Sends the checkout's files to the host and runs the command there. The log and result bundle are copied
    /// into a folder that the host names, inside `outputDirectory`, and the log names this Mac's folders as the
    /// output does.
    ///
    /// Cancelling the task ends the connection, and the host then stops the command.
    ///
    /// - Parameters:
    ///   - command: The build or workflow to run in the checkout.
    ///   - version: The version of this Mac's messages.
    ///   - output: Takes the command's output as it arrives, with the host's folders shown as this Mac's.
    /// - Returns: The command's exit status.
    static func run(
        _ command: RemoteOperation.Command, in checkout: Checkout, on host: PairedMac, at endpoint: NWEndpoint,
        outputDirectory: URL, automatic: Bool = false, submission: RemoteOperation.Submission? = nil, allowRuntimeDownload: Bool = false, version: Int = HostLink.version,
        hold: SubmissionHold? = nil, progress: RemoteOperationProgress? = nil, includePaths: [String] = [],
        repositoryEnvironment: RepositoryEnvironmentSelection? = nil,
        warning: @escaping @Sendable (String) -> Void = { _ in },
        received: @escaping @Sendable ([URL]) throws -> Void = { _ in },
        output: @escaping @Sendable (Data) throws -> Void
    ) async throws -> Int32 {
        try await hold?.check()
        let operation = RemoteOperation(
            repository: checkout.repository, name: checkout.name, directory: checkout.directory, command: command,
            submission: submission,
            submissionHold: await hold?.token,
            githubRepository: checkout.githubRepository, repositoryEnvironment: repositoryEnvironment
        )
        let workflow = operation.workflow
        let request: RemoteOperationRequest
        if workflow != nil { request = .workflow(operation, dispatch: true) }
        else if automatic { request = .dispatch(operation, allowRuntimeDownload: allowRuntimeDownload) }
        else { request = .start(operation) }
        let completedTransfer = Mutex<ReceivedResults?>(nil)
        let results: ReceivedResults
        do {
            results = try await exchange(request, with: host, at: endpoint, version: version, hold: hold, progress: progress) { accepted, exchange in
                guard case .operation(.accepted(let hostCheckout, let hostOutput, let runner)) = accepted else {
                    throw unexpected(accepted)
                }
                let received = try await withKeepalive(to: exchange) {
                    let received = try await receiveResults(
                        afterSending: checkout, to: exchange, hostCheckout: hostCheckout, hostOutput: hostOutput, runner: runner,
                        workflow: workflow, outputDirectory: outputDirectory, includePaths: includePaths, hold: hold,
                        progress: progress, output: output
                    )
                    completedTransfer.withLock { $0 = received }
                    return received
                }
                try? await HostLink.within(HostLink.requestTimeout) {
                    try await exchange.send(.operation(.received))
                }
                return received
            }
        } catch {
            // The runner can close the connection as we acknowledge a result that is already on disk.
            guard let received = completedTransfer.withLock({ $0 }) else { throw error }
            results = received
        }
        do {
            try Task.checkCancellation()
        } catch {
            if let folder = results.archiveFolder {
                do { try FileManager.default.removeItem(at: folder) }
                catch { warning("Could not remove the staged results in \(folder.path): \(error.localizedDescription)") }
            }
            throw error
        }
        if let cleanupWarning = results.cleanupWarning { warning(cleanupWarning) }
        var folders: [URL] = []
        if let folder = results.archiveFolder {
            folders = try await unpackResults(in: folder, into: outputDirectory, rewriter: results.rewriter, workflow: workflow != nil)
        }
        do { try received(folders) }
        catch { warning("Could not index local results for the dashboard. \(error.localizedDescription)") }
        if let workflow {
            guard let folder = folders.first, folders.count == 1 else {
                throw RemoteOperationFailure("No workflow results were received. " + String(decoding: results.diagnostic, as: UTF8.self))
            }
            try output(WorkflowSummary.report(in: folder, format: workflow.output, exitCode: results.status))
        }
        return results.status
    }

    private struct ReceivedResults: Sendable {
        let status: Int32
        let archiveFolder: URL?
        let rewriter: PathRewriter
        let diagnostic: Data
        let cleanupWarning: String?
    }

    private static func receiveResults(
        afterSending checkout: Checkout, to exchange: HostLink.Exchange, hostCheckout: String, hostOutput: String, runner: String,
        workflow: WorkflowInvocation?, outputDirectory: URL, includePaths: [String], hold: SubmissionHold?, progress: RemoteOperationProgress?,
        output: @Sendable (Data) throws -> Void
    ) async throws -> ReceivedResults {
        progress?.show(.transferring(runner))
        try await send(checkout.files(including: includePaths, excludingResultsIn: outputDirectory),
                       of: checkout, workflow: workflow, through: exchange)
        progress?.show(.waitingForStart(runner))
        var rewriter = PathRewriter([
            (hostCheckout, checkout.root.path(percentEncoded: false)), (hostOutput, outputDirectory.path(percentEncoded: false)),
        ])
        var status: Int32?
        var diagnostic = Data()
        // The results are unpacked beside their place, and appear there once they are whole.
        var results: (folder: URL, handle: FileHandle?)?
        var waitingHold = hold
        do {
            while true {
                let reply = try await exchange.receive()
                if let hold = waitingHold {
                    // An operation event confirms the host has finished sending acceptance and releasing competing waiters.
                    await hold.close()
                    waitingHold = nil
                }
                switch reply {
                case .operation(.output(_, let runner?)) where progress != nil:
                    progress?.finish("Running on \(runner)")
                case .operation(.output(let data, _)):
                    let bytes = rewriter.rewrite(data)
                    if workflow?.output == .json {
                        diagnostic = (diagnostic + bytes).suffix(2048)
                    } else { try output(bytes) }
                case .operation(.exited(let code, _, _)):
                    await progress?.resultStage(.receiving)
                    let remaining = rewriter.finish()
                    if workflow?.output == .json { diagnostic = (diagnostic + remaining).suffix(2048) }
                    else { try output(remaining) }
                    status = code
                case .operation(.results(let data)):
                    if results == nil {
                        let folder = outputDirectory.appending(path: ".results-\(UUID().uuidString)")
                        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        let archive = folder.appending(path: resultsArchiveName)
                        results = (folder, nil)
                        guard FileManager.default.createFile(atPath: archive.path(percentEncoded: false), contents: nil) else {
                            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: archive])
                        }
                        results?.handle = try FileHandle(forWritingTo: archive)
                    }
                    try results?.handle?.write(contentsOf: data)
                case .operation(.finished(let cleanupWarning)):
                    guard let status else { throw HostLinkError.unexpectedReply }
                    try results?.handle?.close()
                    await progress?.resultStage(.unpacking)
                    return ReceivedResults(status: status, archiveFolder: results?.folder, rewriter: rewriter, diagnostic: diagnostic,
                                           cleanupWarning: cleanupWarning)
                case let reply:
                    throw unexpected(reply)
                }
            }
        } catch {
            // An archive that did not arrive whole has nothing to unpack.
            if let results { try? FileManager.default.removeItem(at: results.folder) }
            throw error
        }
    }

    @MainActor static func pairedHost(installation: HostInstallation) throws -> PairedMac? {
        let dashboard = PairedMacs(
            store: KeychainSecretStore.dashboardHost(hostRoot: installation.hostRoot), name: HostPane.macName,
            role: .dashboard, browses: false
        )
        if let message = dashboard.legacyHostMessage ?? dashboard.message { throw RemoteOperationFailure(message) }
        return dashboard.dashboardHost
    }

    /// Runs an `xcode-runner` command on a host for the command line: the checkout is the one that contains the
    /// current directory, and the output goes to standard output.
    ///
    /// - Parameter command: The command and its options.
    /// - Returns: The process's exit status, which is the command's unless this Mac or the host could not run it.
    @MainActor static func run(
        _ command: [String], installation: HostInstallation, outputDirectory: URL, includePaths: [String] = [],
        repositoryEnvironment: String? = nil
    ) async -> Int32 {
        let terminal = RemoteOperationTerminalOutput()
        defer { terminal.finish() }
        do {
            guard let host = try pairedHost(installation: installation) else {
                throw RemoteOperationFailure("Pair a host in XcodeHomeRunner to run this checkout, or pass --local.")
            }
            let checkout = try await Checkout.containing(.currentDirectory())
            let id = HostRun.ID(dashboard: host.id, submission: UUID())
            let file = LocalRun.file(for: id, in: installation)
            return try await run(
                command, in: checkout, host: host, outputDirectory: outputDirectory, includePaths: includePaths,
                repositoryEnvironment: repositoryEnvironment.map(RepositoryEnvironmentSelection.init(commandLine:)), endpoint: find,
                submissionID: id.submission, received: { folders in
                    try LocalRun(folders: folders, plan: nil).save(to: file)
                    DistributedNotificationCenter.default().postNotificationName(
                        LocalRun.indexed, object: nil, userInfo: nil, deliverImmediately: true
                    )
                },
                progress: terminal.writeProgress, output: terminal.writeStdout
            )
        } catch {
            // The shell's status for a command that an interrupt ended.
            if Task.isCancelled { return 130 }
            if command.first == "workflow", command.last == "json" {
                let message = String(error.localizedDescription.suffix(2048))
                if let data = try? JSONEncoder().encode(["status": "error", "message": message]) {
                    try? terminal.writeStdout(data + Data([10]))
                }
            } else {
                terminal.writeError(error.localizedDescription)
            }
            return EXIT_FAILURE
        }
    }

    static func run(
        _ command: [String], in checkout: Checkout, host: PairedMac, outputDirectory: URL, includePaths: [String] = [],
        repositoryEnvironment: RepositoryEnvironmentSelection? = nil,
        endpoint: @Sendable (PairedMac) async throws -> NWEndpoint, dispatchRetryTimeout: Duration = RemoteOperation.keepaliveTimeout,
        submissionID: UUID = UUID(),
        resultStage: @escaping @MainActor @Sendable (RemoteOperationProgress.ResultStage) -> Void = { _ in },
        received: @escaping @Sendable ([URL]) throws -> Void = { _ in },
        progress: @escaping @Sendable (String) -> Void = { _ in },
        output: @escaping @Sendable (Data) throws -> Void
    ) async throws -> Int32 {
        if let repositoryEnvironment, repositoryEnvironment.name.lowercased() != checkout.githubRepository?.lowercased() {
            throw RemoteOperationFailure("The requested repository environment must match this checkout’s GitHub remote.")
        }
        try checkout.validateIncludedPaths(includePaths, excludingResultsIn: outputDirectory)
        let reporter = RemoteOperationProgress(resultStage: resultStage, write: progress)
        reporter.show(.connecting(host.name))
        return try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask { await reporter.reportElapsedTime() }
            defer { group.cancelAll() }
            return try await run(command, in: checkout, host: host, outputDirectory: outputDirectory, endpoint: endpoint,
                                 dispatchRetryTimeout: dispatchRetryTimeout, reporter: reporter, includePaths: includePaths,
                                 repositoryEnvironment: repositoryEnvironment, submissionID: submissionID, received: received, output: output)
        }
    }

    @MainActor private static func run(
        _ command: [String], in checkout: Checkout, host: PairedMac, outputDirectory: URL,
        endpoint: @Sendable (PairedMac) async throws -> NWEndpoint,
        dispatchRetryTimeout: Duration,
        reporter: RemoteOperationProgress,
        includePaths: [String],
        repositoryEnvironment: RepositoryEnvironmentSelection?,
        submissionID: UUID,
        received: @escaping @Sendable ([URL]) throws -> Void,
        output: @escaping @Sendable (Data) throws -> Void
    ) async throws -> Int32 {
        let submission = RemoteOperation.Submission(id: submissionID, requestedAt: Date())
        let hold = SubmissionHold()
        defer { hold.close() }
        var allowRuntimeDownload = false
        while true {
            try hold.check()
            let address: NWEndpoint
            do { address = try await endpoint(host) }
            catch {
                let linkError = (error as? NWError).map(HostLinkError.init) ?? error as? HostLinkError
                guard let linkError, linkError.isConnectionFailure else { throw error }
                try hold.check()
                guard hold.canRetryDispatch(for: dispatchRetryTimeout) else { throw linkError }
                try await Task.sleep(for: .seconds(1))
                continue
            }
            _ = try await hold.connect(submission.id, to: host, at: address)
            let invocation: RemoteOperation.Command
            if command.first == "workflow" {
                guard command.count == 5, let mode = WorkflowOutput(rawValue: command[4]) else {
                    throw RemoteOperationFailure("Expected the workflow file, event and base branch.")
                }
                var workflow = try await checkout.workflow(file: command[1], event: command[2], base: command[3])
                workflow.output = mode
                invocation = .workflow(workflow)
            } else {
                guard let name = command.first, let action = XcodeBuildAction(rawValue: name) else {
                    throw RemoteOperationFailure("Expected an Xcode action or a workflow.")
                }
                invocation = .xcode(XcodeInvocation(action, arguments: Array(command.dropFirst())))
            }
            do {
                return try await run(invocation, in: checkout, on: host, at: address, outputDirectory: outputDirectory,
                                     automatic: true, submission: submission,
                                     allowRuntimeDownload: allowRuntimeDownload, hold: hold, progress: reporter, includePaths: includePaths,
                                     repositoryEnvironment: repositoryEnvironment, warning: { reporter.finish("Warning: \($0)") }, received: received, output: output)
            } catch HostAvailability.needsRuntimeDownload where !allowRuntimeDownload {
                allowRuntimeDownload = true
            } catch HostAvailability.busy {
                allowRuntimeDownload = false
                reporter.show(.waitingForSlot)
                try await Task.sleep(for: .seconds(1))
            } catch HostAvailability.retryDispatch(let reason) {
                try hold.check()
                guard hold.canRetryDispatch(for: dispatchRetryTimeout) else {
                    throw RemoteOperationFailure("\(host.name): \(reason)")
                }
                try await Task.sleep(for: .seconds(1))
            } catch HostAvailability.unavailable(let reason) {
                throw RemoteOperationFailure("\(host.name): \(reason)")
            }
        }
    }

    /// Sends the files as a tar archive, which keeps links and executable files as they are.
    private static func send(_ files: [String], of checkout: Checkout, workflow: WorkflowInvocation?, through exchange: HostLink.Exchange) async throws {
        let list = FileManager.default.temporaryDirectory.appending(path: "xcode-runner-files-\(UUID().uuidString)")
        try Data(files.joined(separator: "\0").utf8).write(to: list)
        defer { try? FileManager.default.removeItem(at: list) }
        var arguments = ["-cf", "-", "--no-mac-metadata", "--no-xattrs", "-n", "--null"]
        let temporary = URL.temporaryDirectory.appending(path: "xcode-workflow-git-" + UUID().uuidString)
        defer { if workflow != nil { try? FileManager.default.removeItem(at: temporary) } }
        if let workflow {
            guard let script = Bundle.module.url(forResource: "run-workflow", withExtension: "py") else {
                throw RemoteOperationFailure("The workflow helper is missing.")
            }
            try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: false)
            let snapshot = try await Subprocess.run(.path("/usr/bin/python3"), arguments: .init([
                script.path, "snapshot-git", checkout.root.path, temporary.path, workflow.sha, workflow.ref, workflow.repository
            ]), output: .discarded, error: .string(limit: 4096))
            guard snapshot.terminationStatus.isSuccess else { throw RemoteOperationFailure(snapshot.standardError) }
        }
        arguments += ["-C", checkout.root.path(percentEncoded: false), "-T", list.path(percentEncoded: false)]
        // bsdtar accepts a single -T list. Import the shallow repository's members from their own archive.
        if workflow != nil { arguments.append("@" + temporary.appending(path: "metadata.tar").path) }
        let archive = try await Subprocess.run(
            .path("/usr/bin/tar"), arguments: .init(arguments),
            input: .none, output: .sequence, error: .discarded
        ) { execution in
            for try await buffer in execution.standardOutput {
                try await exchange.send(.operation(.files(buffer.withUnsafeBytes { Data($0) })))
            }
        }
        guard archive.terminationStatus.isSuccess else {
            throw RemoteOperationFailure("Could not archive the files of \(checkout.root.path(percentEncoded: false)).")
        }
        try await exchange.send(.operation(.filesEnd))
    }

    private static let resultsArchiveName = "results.tar"

    /// Unpacks the archive in `folder`, shows the host's folders in each log as this Mac's, and moves the
    /// operation's folder into `directory`.
    private static func unpackResults(in folder: URL, into directory: URL, rewriter: PathRewriter, workflow: Bool) async throws -> [URL] {
        let archive = folder.appending(path: resultsArchiveName)
        // Only this directory receives archive entries. The archive and the rewritten log belong to the receiver.
        let payload = folder.appending(path: "payload")
        try FileManager.default.createDirectory(at: payload, withIntermediateDirectories: false)
        let jobs: [URL]
        var logs: [URL] = []
        do {
            try await extractResults(from: archive, into: payload)
            jobs = try FileManager.default.contentsOfDirectory(atPath: payload.path(percentEncoded: false)).map {
                payload.appending(component: $0, directoryHint: .notDirectory)
            }
            for job in jobs {
                try RemoteOperation.requireResultType(.typeDirectory, at: job)
                for name in try FileManager.default.contentsOfDirectory(atPath: job.path(percentEncoded: false)) {
                    let item = job.appending(component: name, directoryHint: .notDirectory)
                    if name.hasSuffix(".xcresult") || (workflow && name == "artifacts") {
                        try RemoteOperation.requireResultType(.typeDirectory, at: item)
                        try validateResultDirectory(at: item)
                    } else if workflow && name == "summary.json" {
                        try RemoteOperation.requireResultType(.typeRegular, at: item)
                    } else if name == "xcodebuild.log" || (workflow && name == "workflow.log") {
                        try RemoteOperation.requireResultType(.typeRegular, at: item)
                        logs.append(item)
                    } else {
                        throw RemoteOperationFailure("Unexpected file in the build results: \(name).")
                    }
                }
            }
        } catch {
            let reason = "\(error.localizedDescription) The received archive is at \(archive.path(percentEncoded: false))."
            do { try FileManager.default.removeItem(at: payload) }
            catch let cleanup {
                throw RemoteOperationFailure("\(reason) Could not remove \(payload.path): \(cleanup.localizedDescription)")
            }
            throw RemoteOperationFailure(reason)
        }
        try FileManager.default.removeItem(at: archive)
        for log in logs {
            try rewrite(log, with: rewriter, temporaryFile: folder.appending(path: "rewritten.log"))
        }
        for job in jobs {
            try FileManager.default.moveItem(at: job, to: directory.appending(component: job.lastPathComponent))
        }
        try FileManager.default.removeItem(at: folder)
        return jobs.map { directory.appending(component: $0.lastPathComponent) }
    }

    private static func extractResults(from archive: URL, into payload: URL) async throws {
        let unpacking = try await Subprocess.run(
            .path("/usr/bin/tar"),
            arguments: ["-xf", archive.path(percentEncoded: false), "--no-mac-metadata", "--no-xattrs", "-C", payload.path(percentEncoded: false)],
            output: .discarded, error: .string(limit: 4096)
        )
        guard unpacking.terminationStatus.isSuccess else {
            throw RemoteOperationFailure(
                "Could not unpack the log and result bundle: \(unpacking.standardError)"
            )
        }
    }

    private static func rewrite(_ log: URL, with rewriter: PathRewriter, temporaryFile rewritten: URL) throws {
        var rewriter = rewriter
        guard FileManager.default.createFile(atPath: rewritten.path(percentEncoded: false), contents: nil) else {
            throw CocoaError(.fileWriteUnknown, userInfo: [NSURLErrorKey: rewritten])
        }
        let reading = try FileHandle(forReadingFrom: log)
        let writing = try FileHandle(forWritingTo: rewritten)
        while let piece = try reading.read(upToCount: 1 << 20), !piece.isEmpty {
            try writing.write(contentsOf: rewriter.rewrite(piece))
        }
        try writing.write(contentsOf: rewriter.finish())
        try reading.close()
        try writing.close()
        _ = try FileManager.default.replaceItemAt(log, withItemAt: rewritten)
    }

    private static func validateResultDirectory(at bundle: URL) throws {
        var directories = [bundle]
        while let directory = directories.popLast() {
            for name in try FileManager.default.contentsOfDirectory(atPath: directory.path(percentEncoded: false)) {
                let item = directory.appending(component: name, directoryHint: .notDirectory)
                let attributes = try FileManager.default.attributesOfItem(atPath: item.path(percentEncoded: false))
                switch attributes[.type] as? FileAttributeType {
                case .typeDirectory: directories.append(item)
                case .typeRegular: break
                default: throw RemoteOperationFailure("Unexpected file type in the result bundle: \(name).")
                }
            }
        }
    }

    private static func unexpected(_ reply: HostLinkReply) -> HostLinkError {
        if case .refused(let message) = reply { return .refused(message) }
        return .unexpectedReply
    }
}

/// The terminal gets a bounded result. The complete list of jobs and the transcript live beside the artifacts.
struct WorkflowSummary: Codable {
    struct Job: Codable {
        var id: String?
        let name: String
        let status: String
        var allowedFailure: Bool?
        var step: String?
        var logLine: Int?
        var message: String?
        var compilationCache: CompilationCacheUsage?
    }
    let status: String
    let runner: String
    var jobs: [Job]
    var message: String?
    var jobCount: Int?
    var log: String?
    var summary: String?
    var artifacts: String?
    var compilationCache: CompilationCacheUsage?

    var cacheTotal: CompilationCacheUsage? {
        compilationCache ?? CompilationCacheUsage.total(jobs.compactMap(\.compilationCache))
    }

    static func report(in folder: URL, format: WorkflowOutput, exitCode: Int32) throws -> Data {
        let file = folder.appending(path: "summary.json")
        let log = folder.appending(path: "workflow.log")
        guard FileManager.default.fileExists(atPath: file.path) else {
            throw RemoteOperationFailure("Workflow exited with status \(exitCode) before writing its summary. Log: \(log.path)")
        }
        var report = try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
        let count = report.jobs.count
        report.jobCount = count
        report.compilationCache = report.cacheTotal
        let failures = report.jobs.filter { $0.status == "failure" }
        report.jobs = Array((failures + report.jobs.filter { $0.status != "failure" }).prefix(12))
        report.summary = file.path
        report.log = log.path
        let artifacts = folder.appending(path: "artifacts")
        if FileManager.default.fileExists(atPath: artifacts.path) { report.artifacts = artifacts.path }
        if format == .json {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
            return try encoder.encode(report) + Data([10])
        }
        var lines = ["Workflow \(report.status) on \(report.runner) (\(count) jobs)."]
        if let cache = report.compilationCache { lines.append("Compilation cache: " + cache.summary) }
        if let message = report.message { lines.append(message) }
        for job in report.jobs {
            let status = job.allowedFailure == true ? "allowed failure" : job.status
            lines.append("\(job.name): \(status)" + (job.step.map { " — " + $0 } ?? ""))
            if let cache = job.compilationCache { lines.append("Compilation cache for \(job.name): " + cache.summary) }
            if let message = job.message { lines.append(message) }
            if let line = job.logLine { lines.append("Details: " + log.path + ":\(line)") }
        }
        if count > report.jobs.count { lines.append("All jobs: " + file.path) }
        lines.append("Log: " + log.path)
        if let artifacts = report.artifacts { lines.append("Artifacts: " + artifacts) }
        return Data((lines.joined(separator: "\n") + "\n").utf8)
    }
}
