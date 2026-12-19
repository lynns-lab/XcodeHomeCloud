import ABIBridge
import Darwin
import Foundation
import MachO.dyld.utils
import NeoSimulatorNative

package struct XcodeInstallationInspector {
    package init() {}

    @concurrent
    package func selectedDeveloperDirectory(selection: String?) async throws -> URL? {
        let url: URL
        if let selection, !selection.isEmpty {
            url = URL(filePath: selection)
        } else if selection == "", let inherited = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !inherited.isEmpty {
            // An empty job override clears the runner's DEVELOPER_DIR. libxcselect would still see
            // the runner's environment, which concurrent jobs share and must not mutate.
            let link = URL(filePath: "/var/db/xcode_select_link")
            url = FileManager.default.fileExists(atPath: link.path) ? link : URL(filePath: "/Applications/Xcode.app")
        } else {
            guard let selected = try await NativeXcodeSelection.read() else { return nil }
            url = selected
        }
        let selected = url.standardizedFileURL.resolvingSymlinksInPath()
        if selected.pathExtension.lowercased() == "app" {
            return selected.appending(path: "Contents/Developer").resolvingSymlinksInPath()
        }
        return selected
    }

    // A partial Xcode installation can still have its version plist and executable permissions.
    static func hasTool(_ name: String, in developerDirectory: URL) -> Bool {
        let tool = developerDirectory.appending(path: "usr/bin").appending(component: name)
        let path = tool.path(percentEncoded: false)
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              FileManager.default.isExecutableFile(atPath: path) else { return false }
        var executable = false
        let status = macho_best_slice(path) { header, _, _ in executable = header.pointee.filetype == MH_EXECUTE }
        if status == 0 { return executable }

        // Xcode ships simctl as a shell wrapper around the framework's executable.
        guard status == EFTYPE, let handle = try? FileHandle(forReadingFrom: tool) else { return false }
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: Int(PATH_MAX)), data.starts(with: "#!".utf8),
              let end = data.firstIndex(of: 0x0a),
              let interpreter = String(decoding: data[..<end].dropFirst(2), as: UTF8.self)
                .split(whereSeparator: \.isWhitespace).first else { return false }
        return FileManager.default.isExecutableFile(atPath: String(interpreter))
    }

    @concurrent
    package func version(in developerDirectory: URL) async throws -> String? {
        guard Self.hasTool("xcodebuild", in: developerDirectory) else { return nil }
        struct Metadata: Decodable {
            let CFBundleShortVersionString: String
        }
        let file = developerDirectory.deletingLastPathComponent().appending(path: "version.plist")
        let data = try Data(contentsOf: file)
        return try PropertyListDecoder().decode(Metadata.self, from: data).CFBundleShortVersionString
    }
}

private enum NativeXcodeSelection {
    private static let binding = Task {
        try await NativeFrameworks.load("/usr/lib/libxcselect.dylib")
        return try await ABIRuntime.shared.resolve(.c(.function("xcselect_get_developer_dir_path",
            as: ((UnsafeMutablePointer<CChar>, Int, UnsafeMutablePointer<Bool>, UnsafeMutablePointer<Bool>,
                  UnsafeMutablePointer<Bool>) -> Bool).self)),
            in: .installName("/usr/lib/libxcselect.dylib"), loading: .loadedOnly)
    }

    @concurrent
    static func read() async throws -> URL? {
        try Task.checkCancellation()
        let read = try await binding.value
        try Task.checkCancellation()
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        var sources = [Bool](repeating: false, count: 3)
        let found = try buffer.withUnsafeMutableBufferPointer { path in
            try sources.withUnsafeMutableBufferPointer { sources in
                let source = sources.baseAddress!
                return try unsafe read.unsafeInvoke(path.baseAddress!, path.count, source, source + 1, source + 2)
            }
        }
        guard found else { return nil }
        let path = buffer.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}
