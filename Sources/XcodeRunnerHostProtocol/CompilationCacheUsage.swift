import Foundation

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
    package var path: String { directory.path(percentEncoded: false) }

    package init?() {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                    attributes: [.posixPermissions: 0o700])
            let tool = directory.appending(component: "xcodebuild")
            try Self.script.write(to: tool, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
            try FileManager.default.linkItem(at: tool, to: directory.appending(component: "xcrun"))
            try FileManager.default.linkItem(at: tool, to: directory.appending(component: "cli-xcodebuild"))
        } catch {
            NSLog("Could not prepare GitHub build measurements: %@", error.localizedDescription)
            return nil
        }
    }

    deinit {
        do { try FileManager.default.removeItem(at: directory) }
        catch { NSLog("Could not remove the GitHub build measurement directory: %@", error.localizedDescription) }
    }

    package func configure(_ environment: inout [String: String], cache: URL?, socket: URL?) {
        let search = environment["PATH"] ?? ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"
        environment["PATH"] = path + ":" + search
        environment[Self.binVariable] = path
        guard let cache, environment["XCODE_XCCONFIG_FILE"] == nil else { return }

        // The environment xcconfig outranks even command-line assignments. Inherit
        // explicit settings, including NO. Only the wrapper can tell whether a
        // command selected a custom CAS and must stay off the manager's socket.
        let config = directory.appending(component: "Defaults.xcconfig")
        let defaults = """
        COMPILATION_CACHE_ENABLE_CACHING = $(inherited:default=YES)
        """
        if let socket { environment["XCODE_RUNNER_CACHE_SOCKET"] = socket.path(percentEncoded: false) }
        do {
            try defaults.write(to: config, atomically: true, encoding: .utf8)
            environment["XCODE_RUNNER_JOB_CAS"] = cache.path(percentEncoded: false)
            environment["XCODE_XCCONFIG_FILE"] = config.path(percentEncoded: false)
        } catch {
            NSLog("Could not configure the GitHub compilation cache: %@", error.localizedDescription)
        }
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
    #!/bin/bash
    dir=${0%/*}
    name=${0##*/}
    # The CLI selects Xcode via DEVELOPER_DIR, even if PATH names another Xcode.
    if [[ $name == cli-xcodebuild ]]; then
        tool=/usr/bin/xcodebuild
    else
        search=:$PATH:
        search=${search//":$dir:"/:}
        search=${search#:}
        tool=$(PATH=${search%:} type -P "$name")
        if [[ -z $tool || $tool == "$0" ]]; then tool=/usr/bin/$name; fi
    fi
    if [[ $name == xcrun ]]; then
        skip=false
        for arg in "$@"; do
            if $skip; then skip=false; continue; fi
            case "$arg" in
                --sdk|-sdk|--toolchain|-toolchain) skip=true ;;
                --find|-find|-f) exec "$tool" "$@" ;;
                -*) ;;
                xcodebuild) break ;;
                *) exec "$tool" "$@" ;;
            esac
        done
        [[ $arg == xcodebuild ]] || exec "$tool" "$@"
    fi
    prev=
    bundle=
    quiet=false
    customCache=false
    customPlugin=
    for arg in "$@"; do
        if [[ $prev == -resultBundlePath ]]; then bundle=$arg; fi
        case "$arg" in
            -version|-help|-list|-showBuildSettings|-showBuildSettingsForIndex|-showdestinations|-showTestPlans|-showsdks|\
            -export*|-import*|-resolvePackageDependencies|-create-xcframework|-download*|-checkFirstLaunchStatus|-runFirstLaunch|-license)
                exec "$tool" "$@" ;;
            -quiet|-json) quiet=true ;;
            COMPILATION_CACHE_CAS_PATH=*) customCache=true ;;
            # A configuration file can redirect the CAS, including through nested
            # includes. Let it opt in to the plugin for that directory itself.
            -xcconfig) customPlugin=yes ;;
            COMPILATION_CACHE_ENABLE_PLUGIN=*|COMPILATION_CACHE_REMOTE_SERVICE_PATH=*|COMPILATION_CACHE_PLUGIN_PATH=*)
                customPlugin=yes ;;
        esac
        prev=$arg
    done
    # Xcode supplies its own CAS path even when the project leaves it unset.
    # A workflow's custom configuration or explicit CAS selection takes priority.
    if ! $customCache && [[ $XCODE_XCCONFIG_FILE == "$dir/Defaults.xcconfig" && -n $XCODE_RUNNER_JOB_CAS ]]; then
        set -- "$@" "COMPILATION_CACHE_CAS_PATH=$XCODE_RUNNER_JOB_CAS"
        if [[ -n $XCODE_RUNNER_CACHE_SOCKET && -z $customPlugin ]]; then
            set -- "$@" COMPILATION_CACHE_ENABLE_PLUGIN=YES "COMPILATION_CACHE_REMOTE_SERVICE_PATH=$XCODE_RUNNER_CACHE_SOCKET"
        fi
    fi
    if $quiet && [[ -n $bundle && -e $bundle ]]; then exec "$tool" "$@"; fi
    scratch=$(/usr/bin/mktemp -d "$dir/build.XXXXXXXX") || exec "$tool" "$@"
    trap '/bin/rm -rf "$scratch"' EXIT
    # Keep the PID of the build itself. Waiting on a foreground pipeline would
    # defer a signal sent only to this script until xcodebuild had already exited.
    /usr/bin/mkfifo "$scratch/output" || exec "$tool" "$@"
    if ! $quiet; then
        {
            /usr/bin/tee /dev/fd/3 < "$scratch/output" |
                LC_ALL=C /usr/bin/grep -aE '^note: [0-9]+ hits? / [0-9]+ cacheable tasks? \([0-9]+%\)$' >> "$dir/notes"
        } 3>&1 &
    elif [[ -z $bundle ]]; then
        bundle=$scratch/Build.xcresult
        set -- "$@" -resultBundlePath "$bundle"
        /usr/bin/sed '1{/^Writing result bundle at path:$/ {N;N;d;};}' < "$scratch/output" &
    else
        /bin/cat < "$scratch/output" &
    fi
    reader=$!
    "$tool" "$@" <&0 > "$scratch/output" &
    pid=$!
    cancelled=false
    trap 'cancelled=true; kill -TERM "$pid" 2>/dev/null' TERM INT HUP
    wait "$pid"
    status=$?
    if $cancelled; then wait "$pid"; fi
    trap - TERM INT HUP
    wait "$reader"
    if $quiet && [[ -d $bundle ]] && ! $cancelled; then
        /usr/bin/xcrun xcresulttool get log --type build --path "$bundle" |
            /usr/bin/sed -nE 's/^[[:space:]]*"emittedOutput" : "(note: [0-9]+ hits? \/ [0-9]+ cacheable tasks? \([0-9]+%\))\\n",?$/\1/p' >> "$dir/notes"
    fi
    exit "$status"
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
