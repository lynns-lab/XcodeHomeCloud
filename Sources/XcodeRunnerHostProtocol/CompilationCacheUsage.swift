import CryptoKit
import Foundation
import XcodeRunnerKit

/// Xcode's compilation cache totals. Only tasks that Xcode counts as cacheable contribute to the denominator.
package struct CompilationCacheUsage: Codable, Equatable, Sendable {
    package let hits: Int
    package let cacheableTasks: Int

    package var percent: String {
        (Double(hits) / Double(cacheableTasks)).formatted(.percent.precision(.fractionLength(0)))
    }

    package var summary: String { "\(percent) (\(hits)/\(cacheableTasks))" }

    package init?(hits: Int, cacheableTasks: Int) {
        guard cacheableTasks > 0, hits >= 0, hits <= cacheableTasks else { return nil }
        self.hits = hits
        self.cacheableTasks = cacheableTasks
    }

    package static func total(_ values: [Self]) -> Self? {
        var hits = 0
        var tasks = 0
        for value in values {
            guard value.hits >= 0, value.hits <= value.cacheableTasks, tasks <= Int.max - value.cacheableTasks else { return nil }
            tasks += value.cacheableTasks
            hits += value.hits
        }
        return Self(hits: hits, cacheableTasks: tasks)
    }
}

/// Reads complete Xcode summaries even when the subprocess splits one across buffers.
/// Individual compiler remarks and "Cache hit" lines describe the same tasks and must not be counted again.
package struct CompilationCacheNotes {
    private let timestamps: Bool

    package init(githubTimestamps: Bool = false) {
        timestamps = githubTimestamps
    }
    private var partial = Data()
    private var observations: [CompilationCacheUsage] = []

    package mutating func append(_ data: Data) {
        var remaining = data[...]
        while !remaining.isEmpty {
            let end = remaining.firstIndex(of: 10) ?? remaining.endIndex
            // Keep only a short prefix of long build commands. A summary contains just three numbers.
            partial.append(remaining[..<end].prefix(128 - partial.count))
            if end == remaining.endIndex { return }
            finishLine()
            remaining = remaining[remaining.index(after: end)...]
        }
    }

    package mutating func finish() -> CompilationCacheUsage? {
        finishLine()
        return CompilationCacheUsage.total(observations)
    }

    private mutating func finishLine() {
        defer { partial.removeAll(keepingCapacity: true) }
        guard partial.count < 128 else { return }
        var body = partial[...]
        if timestamps {
            guard let separator = body.firstIndex(of: 32), body[..<separator].last == 90 else { return }
            body = body[body.index(after: separator)...]
        }
        guard body.starts(with: "note: ".utf8) else { return }
        let line = String(decoding: body, as: UTF8.self)
        guard let match = line.wholeMatch(of: /note: ([0-9]+) hits? \/ ([0-9]+) cacheable tasks? \([0-9]+%\)\r?/),
              let hits = Int(match.1), let tasks = Int(match.2),
              let usage = CompilationCacheUsage(hits: hits, cacheableTasks: tasks) else { return }
        observations.append(usage)
    }
}

/// Lives for one GitHub listener. Concurrent builds append only complete Xcode notes.
/// The host reads them after the listener exits, before removing the job directory.
package final class GitHubBuildCache: Sendable {
    package static let binVariable = "XCODE_RUNNER_JOB_BIN"
    private let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
    package let path: String

    package init?(runnerDirectory: URL? = nil) {
        // Xcode includes PATH in linker task signatures. Reuse the native listener's
        // tool path, but never its measurements, configuration or temporary files.
        let tools = runnerDirectory.map { root in
            // The runner volume can be removable or have a colon in its name.
            let id = SHA256.hash(data: Data(root.path(percentEncoded: false).utf8)).map { String(format: "%02x", $0) }.joined()
            return URL.temporaryDirectory.appending(component: "xcode-runner-tools-\(id)")
        } ?? directory
        path = tools.path(percentEncoded: false)
        let files = FileManager.default
        do {
            try files.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            if runnerDirectory != nil {
                // Nothing left by a previous job should be on the next job's PATH.
                do { try files.removeItem(at: tools) } catch CocoaError.fileNoSuchFile { }
                try files.createDirectory(at: tools, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let tool = tools.appending(component: "xcodebuild")
            try Self.script.write(to: tool, atomically: true, encoding: .utf8)
            try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
            try files.linkItem(at: tool, to: tools.appending(component: "xcrun"))
            try files.linkItem(at: tool, to: tools.appending(component: "cli-xcodebuild"))
        } catch {
            NSLog("Could not prepare GitHub build measurements: %@", error.localizedDescription)
            return nil
        }
    }

    deinit {
        do { try FileManager.default.removeItem(at: directory) }
        catch { NSLog("Could not remove the GitHub build measurement directory: %@", error.localizedDescription) }
    }

    // Keep the driver's parallelism on each Mac. Only the grouping of Swift inputs needs to match.
    package static func swiftBatchSetting(_ count: Int) -> String {
        "OTHER_SWIFT_FLAGS = -driver-batch-count \(count) $(inherited)"
    }

    private static let pluginSettings = [
        "COMPILATION_CACHE_ENABLE_PLUGIN", "COMPILATION_CACHE_REMOTE_SERVICE_PATH", "COMPILATION_CACHE_PLUGIN_PATH"
    ]

    /// As in the xcodebuild wrapper, custom configurations may select their own CAS or plugin.
    package static func managesCache(for request: XcodeBuildRequest, environment: [String: String]) -> Bool {
        let config = request.environment["XCODE_XCCONFIG_FILE"] ?? environment["XCODE_XCCONFIG_FILE"]
        if let config, !config.isEmpty, config != environment["XCODE_RUNNER_JOB_MEASUREMENTS"].map({ $0 + "/Defaults.xcconfig" }) {
            return false
        }
        return !request.arguments.contains("-xcconfig") && !overridesCacheLocation(request)
    }

    package static func overridesCacheLocation(_ request: XcodeBuildRequest) -> Bool {
        func overridesCache(_ name: String) -> Bool {
            let key = name.prefix { $0 != "[" }.trimmingCharacters(in: .whitespaces)
            return key == "COMPILATION_CACHE_CAS_PATH" || pluginSettings.contains(key)
        }
        if request.buildSettings.keys.contains(where: overridesCache) { return true }
        return request.arguments.contains { argument in
            guard let separator = argument.firstIndex(of: "=") else { return false }
            return overridesCache(String(argument[..<separator]))
        }
    }

    package func configure(_ environment: inout [String: String], cache: URL?, socket: URL?, swiftBatchCount: Int? = nil) {
        let search = environment["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        environment["PATH"] = path + ":" + search
        environment[Self.binVariable] = path
        environment["XCODE_RUNNER_JOB_MEASUREMENTS"] = directory.path(percentEncoded: false)
        guard environment["XCODE_XCCONFIG_FILE"] == nil, cache != nil || swiftBatchCount != nil else { return }

        // The environment xcconfig outranks even command-line assignments. Inherit
        // explicit settings, including NO. Only the wrapper can tell whether a
        // command selected a custom CAS and must stay off the coordinator's socket.
        let config = directory.appending(component: "Defaults.xcconfig")
        var defaults: [String] = []
        if cache != nil { defaults.append("COMPILATION_CACHE_ENABLE_CACHING = $(inherited:default=YES)") }
        if let swiftBatchCount { defaults.append(Self.swiftBatchSetting(swiftBatchCount)) }
        do {
            try defaults.joined(separator: "\n").write(to: config, atomically: true, encoding: .utf8)
            if let cache {
                environment["XCODE_RUNNER_JOB_CAS"] = cache.path(percentEncoded: false)
                environment["XCODE_RUNNER_CACHE_SOCKET"] = socket?.path(percentEncoded: false)
            }
            environment["XCODE_XCCONFIG_FILE"] = config.path(percentEncoded: false)
        } catch {
            NSLog("Could not configure the GitHub compilation cache: %@", error.localizedDescription)
        }
    }

    package var usedManagedCache: Bool {
        FileManager.default.fileExists(atPath: directory.appending(component: "used").path)
    }

    package func usage() -> CompilationCacheUsage? {
        do {
            return try CompilationCacheNotes.read(directory.appending(component: "notes"))
        } catch CocoaError.fileReadNoSuchFile {
            return nil
        } catch {
            NSLog("Could not read GitHub build measurements: %@", error.localizedDescription)
            return nil
        }
    }

    // Use a synchronous pipeline so that even the last build has finished reporting
    // when the listener exits. Keep stdout, stderr and xcodebuild's status separate.
    private static let script = #"""
    #!/bin/bash -p
    # Ignore exported SHELLOPTS and startup files while forwarding the build.
    xhr_bin=${0%/*}
    xhr_dir=$XCODE_RUNNER_JOB_MEASUREMENTS
    xhr_name=${0##*/}
    # The CLI selects Xcode via DEVELOPER_DIR, even if PATH names another Xcode.
    if [[ $xhr_name == cli-xcodebuild ]]; then
        xhr_tool=/usr/bin/xcodebuild
    else
        xhr_search=:$PATH:
        xhr_search=${xhr_search//":$xhr_bin:"/:}
        xhr_search=${xhr_search#:}
        xhr_tool=$(PATH=${xhr_search%:} type -P "$xhr_name")
        if [[ -z $xhr_tool || $xhr_tool == "$0" ]]; then xhr_tool=/usr/bin/$xhr_name; fi
    fi
    if [[ -z $xhr_dir ]]; then exec "$xhr_tool" "$@"; fi
    if [[ $xhr_name == xcrun ]]; then
        xhr_skip=false
        for xhr_arg in "$@"; do
            if $xhr_skip; then xhr_skip=false; continue; fi
            case "$xhr_arg" in
                --sdk|-sdk|--toolchain|-toolchain) xhr_skip=true ;;
                --find|-find|-f) exec "$xhr_tool" "$@" ;;
                -*) ;;
                xcodebuild) break ;;
                *) exec "$xhr_tool" "$@" ;;
            esac
        done
        [[ $xhr_arg == xcodebuild ]] || exec "$xhr_tool" "$@"
    fi
    xhr_prev=
    xhr_bundle=
    xhr_quiet=false
    xhr_customCache=false
    xhr_customPlugin=
    for xhr_arg in "$@"; do
        if [[ $xhr_prev == -resultBundlePath ]]; then xhr_bundle=$xhr_arg; fi
        case "$xhr_arg" in
            -version|-help|-list|-showBuildSettings|-showBuildSettingsForIndex|-showdestinations|-showTestPlans|-showsdks|\
            -export*|-import*|-resolvePackageDependencies|-create-xcframework|-download*|-checkFirstLaunchStatus|-runFirstLaunch|-license)
                exec "$xhr_tool" "$@" ;;
            -quiet|-json) xhr_quiet=true ;;
            # A configuration file can redirect the CAS, including through nested
            # includes. Let it opt in to the plugin for that directory itself.
            -xcconfig) xhr_customCache=true ;;
            *=*)
                xhr_key=${xhr_arg%%=*}
                case "${xhr_key//[[:blank:]]/}" in
                    COMPILATION_CACHE_CAS_PATH) xhr_customCache=true ;;
                    \#(pluginSettings.joined(separator: "|")))
                        xhr_customPlugin=yes ;;
                esac ;;
        esac
        xhr_prev=$xhr_arg
    done
    # Xcode supplies its own CAS path even when the project leaves it unset.
    # A workflow's custom configuration or explicit CAS selection takes priority.
    xhr_managed=false
    if ! $xhr_customCache && [[ $XCODE_XCCONFIG_FILE == "$xhr_dir/Defaults.xcconfig" && -n $XCODE_RUNNER_JOB_CAS ]]; then
        xhr_managed=true
        set -- "$@" "COMPILATION_CACHE_CAS_PATH=$XCODE_RUNNER_JOB_CAS"
        if [[ -n $XCODE_RUNNER_CACHE_SOCKET && -z $xhr_customPlugin ]]; then
            set -- "$@" COMPILATION_CACHE_ENABLE_PLUGIN=YES "COMPILATION_CACHE_REMOTE_SERVICE_PATH=$XCODE_RUNNER_CACHE_SOCKET"
        fi
    fi
    if $xhr_quiet && [[ -n $xhr_bundle && -e $xhr_bundle ]]; then exec "$xhr_tool" "$@"; fi
    xhr_scratch=$(/usr/bin/mktemp -d "$xhr_dir/build.XXXXXXXX") || exec "$xhr_tool" "$@"
    trap '/bin/rm -rf "$xhr_scratch"' EXIT
    # Keep the PID of the build itself. Waiting on a foreground pipeline would
    # defer a signal sent only to this script until xcodebuild had already exited.
    /usr/bin/mkfifo "$xhr_scratch/output" || exec "$xhr_tool" "$@"
    xhr_collect() {
        if LC_ALL=C /usr/bin/grep -aE '^note: [0-9]+ hits? / [1-9][0-9]* cacheable tasks? \([0-9]+%\)$' >> "$xhr_dir/notes" && $xhr_managed; then
            : > "$xhr_dir/used"
        fi
    }
    if ! $xhr_quiet; then
        {
            /usr/bin/tee /dev/fd/3 < "$xhr_scratch/output" | xhr_collect
        } 3>&1 &
    elif [[ -z $xhr_bundle ]]; then
        xhr_bundle=$xhr_scratch/Build.xcresult
        set -- "$@" -resultBundlePath "$xhr_bundle"
        /usr/bin/sed '1{/^Writing result bundle at path:$/ {N;N;d;};}' < "$xhr_scratch/output" &
    else
        /bin/cat < "$xhr_scratch/output" &
    fi
    xhr_reader=$!
    "$xhr_tool" "$@" <&0 > "$xhr_scratch/output" &
    xhr_pid=$!
    xhr_cancelled=false
    trap 'xhr_cancelled=true; kill -TERM "$xhr_pid" 2>/dev/null' TERM INT HUP
    wait "$xhr_pid"
    xhr_status=$?
    if $xhr_cancelled; then wait "$xhr_pid"; fi
    trap - TERM INT HUP
    wait "$xhr_reader"
    if $xhr_quiet && [[ -d $xhr_bundle ]] && ! $xhr_cancelled; then
        /usr/bin/xcrun xcresulttool get log --type build --path "$xhr_bundle" |
            /usr/bin/sed -nE 's/^[[:space:]]*"emittedOutput" : "(note: [0-9]+ hits? \/ [0-9]+ cacheable tasks? \([0-9]+%\))\\n",?$/\1/p' | xhr_collect
    fi
    exit "$xhr_status"
    """#
}

extension CompilationCacheNotes {
    package static func read(_ file: URL, githubTimestamps: Bool = false) throws -> CompilationCacheUsage? {
        let input = try FileHandle(forReadingFrom: file)
        defer { try? input.close() }
        var notes = Self(githubTimestamps: githubTimestamps)
        while let bytes = try input.read(upToCount: 65536) { notes.append(bytes) }
        return notes.finish()
    }
}
