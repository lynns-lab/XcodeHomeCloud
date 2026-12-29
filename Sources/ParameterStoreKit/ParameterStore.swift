import Foundation
import XcodeRunnerHostProtocol

/// Shared xcodebuild defaults. The current pairing determines which snapshot applies.
package struct ParameterStore: Sendable {
    private let file: URL

    package init(hostRoot: URL) {
        file = hostRoot.appending(path: "JobDefaults/options.json")
    }

    /// The CLI reads the effective values for each job, including jobs taken directly from GitHub.
    package struct Snapshot: Codable, Sendable {
        private enum CodingKeys: String, CodingKey {
            case local, inherited
            case coordinator = "manager"
        }
        fileprivate var local = HostJobOptions()
        fileprivate var coordinator: UUID?
        fileprivate var inherited = HostJobOptions()
        package func options(managedBy owner: UUID?) -> HostJobOptions {
            guard let owner else { return local }
            return owner == coordinator ? inherited : HostJobOptions()
        }

        package var hasEnabledEntries: Bool {
            [local, inherited].contains { $0.buildSettings.contains(where: \.isEnabled) || $0.environment.contains(where: \.isEnabled) }
        }
    }

    package func read() throws -> Snapshot {
        do {
            return try JSONDecoder().decode(Snapshot.self, from: Data(contentsOf: file))
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return Snapshot()
        }
    }

    private func save(_ snapshot: Snapshot) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(snapshot).write(to: file, options: .atomic)
    }

    @discardableResult
    package func update(_ edits: HostJobOptions.Edits, release: SwiftBuildRelease? = nil,
                        validate: (HostJobOptions) throws -> Void = { _ in }) throws -> HostJobOptions {
        var snapshot = try read()
        snapshot.coordinator = nil
        snapshot.inherited = HostJobOptions()
        switch edits.swiftBuild {
        case .runnerDefault:
            snapshot.local.swiftBuild = nil
            snapshot.local.swiftBuildSource = nil
        case .github(let source, _):
            guard let release else { throw HostSettingsError("Download Swift Build before selecting it.") }
            snapshot.local.swiftBuild = release
            snapshot.local.swiftBuildSource = source
        case nil: break
        }
        switch edits.swiftBatching {
        case .automatic: snapshot.local.swiftBatchCount = nil
        case .fixed(let count):
            guard count > 0 else { throw HostSettingsError("Enter a Swift batch count greater than zero.") }
            snapshot.local.swiftBatchCount = count
        case nil: break
        }
        for (kind, entries) in edits.entries {
            snapshot.local[kind] = entries
            _ = try snapshot.local.values(for: kind)
        }
        try validate(snapshot.local)
        try save(snapshot)
        return snapshot.local
    }

    package func inherit(_ options: HostJobOptions, from coordinator: UUID) throws {
        var snapshot = try read()
        snapshot.coordinator = coordinator
        snapshot.inherited = options
        try save(snapshot)
    }
}
