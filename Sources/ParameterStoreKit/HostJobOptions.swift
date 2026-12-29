import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerKit

/// Defaults for xcodebuild jobs on the coordinator and its runners.
package struct HostJobOptions: Codable, Equatable, Sendable {
    package struct Entry: Codable, Equatable, Identifiable, Sendable {
        package let id: UUID
        package var isEnabled: Bool
        package var name: String
        package var value: String

        package init(name: String = "", value: String = "", isEnabled: Bool = true) {
            self.id = UUID()
            self.name = name
            self.value = value
            self.isEnabled = isEnabled
        }
    }

    package enum Kind: String, Codable, Sendable { case buildSettings, environment }

    package enum SwiftBatching: Codable, Equatable, Sendable {
        case automatic
        case fixed(Int)
    }

    package struct SwiftBuildSource: Codable, Equatable, Sendable {
        package let repository: String
        package let asset: String

        package init(repository: String, asset: String) {
            self.repository = repository
            self.asset = asset
        }
    }

    package enum SwiftBuild: Codable, Equatable, Sendable {
        case runnerDefault
        case github(source: SwiftBuildSource, tag: String?)
    }

    package struct Edits: Codable, Equatable, Sendable {
        package var entries: [Kind: [Entry]]
        package var swiftBatching: SwiftBatching?
        package var swiftBuild: SwiftBuild?

        package init(_ entries: [Kind: [Entry]] = [:], swiftBatching: SwiftBatching? = nil, swiftBuild: SwiftBuild? = nil) {
            self.entries = entries
            self.swiftBatching = swiftBatching
            self.swiftBuild = swiftBuild
        }

        package var isEmpty: Bool { entries.isEmpty && swiftBatching == nil && swiftBuild == nil }
    }

    package var swiftBatchCount: Int?
    package var swiftBuild: SwiftBuildRelease?
    /// Only the coordinator resolves releases. Workers need just the pinned version and digest.
    package var swiftBuildSource: SwiftBuildSource?

    package var buildSettings: [Entry] = []
    package var environment: [Entry] = []
    package init() {}

    package subscript(kind: Kind) -> [Entry] {
        get {
            switch kind {
            case .buildSettings: buildSettings
            case .environment: environment
            }
        }
        set {
            switch kind {
            case .buildSettings: buildSettings = newValue
            case .environment: environment = newValue
            }
        }
    }

    package var enabledEntries: Self {
        var result = Self()
        result.swiftBatchCount = swiftBatchCount
        result.swiftBuild = swiftBuild
        result.buildSettings = buildSettings.filter(\.isEnabled)
        result.environment = environment.filter(\.isEnabled)
        return result
    }
}

extension HostJobOptions {
    package func values(for kind: Kind) throws -> [String: String] {
        var result: [String: String] = [:]
        for entry in self[kind] where entry.isEnabled {
            let name = kind == .buildSettings ? entry.name.trimmingCharacters(in: .whitespacesAndNewlines) : entry.name
            guard !name.isEmpty, !name.contains("="), !name.utf8.contains(0),
                  !entry.value.utf8.contains(0) else {
                throw HostSettingsError("Enter a name for each enabled row. Names cannot contain =, and names and values cannot contain a null character.")
            }
            if kind == .buildSettings, name.hasPrefix("-") {
                throw HostSettingsError("A build setting name cannot begin with a dash.")
            }
            guard result.updateValue(entry.value, forKey: name) == nil else {
                throw HostSettingsError("Enable only one row named \(name) in the same table.")
            }
        }
        return result
    }

    package func apply(to request: inout XcodeBuildRequest) throws {
        let defaults = try values(for: .buildSettings).sorted { $0.key < $1.key }
        request.arguments.insert(contentsOf: defaults.map { "\($0.key)=\($0.value)" }, at: 0)
        request.environment = try values(for: .environment).merging(request.environment) { _, job in job }
    }
}
