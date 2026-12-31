import CryptoKit
import Foundation
import XcodeRunnerHostProtocol

/// A checkout opts in independently of other worktrees. Xcode keeps its compiler
/// objects across checkouts of the same repository, separate from runner jobs.
package struct LocalCompilationCache: Codable, Sendable {
    package let root: URL
    package var repository: String?
    package var created: Set<String> = []
    package struct Addition: Codable, Equatable, Sendable {
        package let text: String
        package let configuration: String?

        package let isBaseReference: Bool
        package let fileID: String?
        package let basePath: String?

        package init(_ text: String, configuration: String? = nil, baseReference: Bool = false, fileID: String? = nil, basePath: String? = nil) {
            self.basePath = basePath
            self.isBaseReference = baseReference
            self.fileID = fileID
            self.text = text
            self.configuration = configuration
        }
    }
    package var additions: [String: [Addition]] = [:]

    private let checkoutID: UInt64

    private static func checkoutID(_ root: URL) throws -> UInt64 {
        let values = try FileManager.default.attributesOfItem(atPath: root.path)
        guard let number = values[.systemFileNumber] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
        return number.uint64Value
    }

    package func isCurrentCheckout() throws -> Bool {
        try Self.checkoutID(root) == checkoutID
    }

    package func hasLocalConfiguration() throws -> Bool {
        guard let setting = additions[Self.filename]?.first else { return false }
        do { return try Data(contentsOf: configuration) == Data(setting.text.utf8) }
        catch CocoaError.fileReadNoSuchFile { return false }
    }

    package init(root: URL, repository: String?) throws {
        self.checkoutID = try Self.checkoutID(root)
        self.root = root
        self.repository = repository
    }

    package static let changed = Notification.Name("lynnpd.xcodehomerunner.local-cache-changed")
    package static let filename = "HomeCloud.local.xcconfig"
    package var configuration: URL { root.appending(component: Self.filename) }

    private static func identifier(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    package struct Locations: Sendable {
        package let installation: HostInstallation

        package init(installation: HostInstallation = .init()) { self.installation = installation }

        package var registrations: URL {
            installation.homeDirectory.appending(path: "Library/Application Support/XcodeHomeRunner/LocalCaches")
        }

        package func registration(_ root: URL) -> URL {
            registrations.appending(component: LocalCompilationCache.identifier(root.path) + ".json")
        }

        package func load(_ root: URL) throws -> LocalCompilationCache? {
            do {
                let record = try JSONDecoder().decode(LocalCompilationCache.self, from: Data(contentsOf: registration(root)))
                guard record.root == root else { throw HostSettingsError("The cache registration belongs to a different checkout.") }
                return try record.isCurrentCheckout() ? record : nil
            } catch CocoaError.fileReadNoSuchFile { return nil }
        }

        // Xcode applies its custom location after evaluating project xcconfigs.
        // A command-line CAS_PATH would override it and warm a different store.
        package var customCache: URL? {
            guard let path = UserDefaults(suiteName: "com.apple.dt.Xcode")?.string(forKey: "IDECustomCompilationCacheLocation"),
                  (path as NSString).isAbsolutePath else { return nil }
            return URL(filePath: path, directoryHint: .isDirectory)
        }

        package func directory(_ record: LocalCompilationCache) -> URL {
            customCache ?? defaultDirectory(record)
        }

        package func defaultDirectory(_ record: LocalCompilationCache) -> URL {
            let name = LocalCompilationCache.identifier(record.repository?.lowercased() ?? record.root.path)
            return installation.homeDirectory.appending(path: "Library/Caches/lynnpd.xcodehomerunner/CompilationCache/" + name)
        }

        package func metrics(_ record: LocalCompilationCache) -> URL {
            let identity = "\(record.root.path)/\(record.checkoutID)/\(record.repository?.lowercased() ?? "")"
            return registrations.appending(component: LocalCompilationCache.identifier(identity) + ".usage")
        }

        package func connection(_ record: LocalCompilationCache) -> URL {
            metrics(record).deletingPathExtension().appendingPathExtension("xcconfig")
        }

        package static let serviceSetting = "XCODE_RUNNER_REMOTE_IDE = "

        package func batchConfiguration(_ record: LocalCompilationCache) -> URL {
            metrics(record).deletingPathExtension().appendingPathExtension("batch.xcconfig")
        }

        private static let batchPrefix = "XCODE_RUNNER_BATCH_IDE = -driver-batch-count "

        package func saveBatch(_ count: Int?, for record: LocalCompilationCache) throws {
            let url = batchConfiguration(record)
            guard try batch(record) != count else { return }
            if let count {
                try (Self.batchPrefix + String(count) + "\n").write(to: url, atomically: true, encoding: .utf8)
            } else {
                try FileManager.default.removeItem(at: url)
            }
        }

        package func batch(_ record: LocalCompilationCache) throws -> Int? {
            do {
                let text = try String(contentsOf: batchConfiguration(record), encoding: .utf8)
                guard text.hasPrefix(Self.batchPrefix),
                      let count = Int(text.dropFirst(Self.batchPrefix.count).trimmingCharacters(in: .whitespacesAndNewlines)) else {
                    throw HostSettingsError("Invalid local compiler batch setting.")
                }
                return count
            } catch CocoaError.fileReadNoSuchFile { return nil }
        }

        package func socket(_ record: LocalCompilationCache) throws -> String? {
            do {
                let contents = try String(contentsOf: connection(record), encoding: .utf8)
                guard contents.hasPrefix(Self.serviceSetting) else { throw HostSettingsError("Invalid compiler connection settings.") }
                return String(contents.dropFirst(Self.serviceSetting.count).prefix(while: { !$0.isNewline }))
            } catch CocoaError.fileReadNoSuchFile { return nil }
        }
    }

    package struct Status: Codable, Sendable {
        package let coordinator: String?
        package let error: String?
        package let lookups: CompilationCacheUsage?

        package init(coordinator: String?, error: String?, lookups: CompilationCacheUsage?) {
            self.coordinator = coordinator
            self.error = error
            self.lookups = lookups
        }
    }
}
