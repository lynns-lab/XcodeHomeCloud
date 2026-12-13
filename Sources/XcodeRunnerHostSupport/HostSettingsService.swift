import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerKit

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

package enum HostSettingValue: Codable, Sendable, Equatable {
    case null, bool(Bool), integer(Int), string(String), array([HostSettingValue]), retention(HostExecutionPool.SimulatorRetention)

    package init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() { self = .null }
        else if let result = try? value.decode(Bool.self) { self = .bool(result) }
        else if let result = try? value.decode(Int.self) { self = .integer(result) }
        else if let result = try? value.decode(String.self) { self = .string(result) }
        else if let result = try? value.decode([HostSettingValue].self) { self = .array(result) }
        else { self = .retention(try value.decode(HostExecutionPool.SimulatorRetention.self)) }
    }

    package func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .integer(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .retention(let value): try container.encode(value)
        }
    }
}

package enum HostSettingsScope: String, Codable, Sendable, CaseIterable {
    case pool, buildService, xcode, storage, githubRepositories, runnerLabels, paused
}

package struct HostSettingChoice: Codable, Sendable {
    package let value: HostSettingValue
    package let label: String
}

package struct HostSetting: Codable, Sendable {
    package let key: String
    package let scope: HostSettingsScope
    package let type: String
    package var value: HostSettingValue?
    package var activeValue: HostSettingValue?
    package let defaultValue: HostSettingValue
    package let constraints: [String: HostSettingValue]
    package var choices: [HostSettingChoice]
    package let appliesAt: String
    package var editable: Bool = true
    package var unavailableReason: String?
    package var readError: String?
}

package struct HostSettingsSnapshot: Codable, Sendable {
    package let settings: [HostSetting]
}

package struct HostSettingsUpdateResult: Codable, Sendable {
    package let scope: HostSettingsScope
    package let state: String
    package let settings: [HostSetting]
    package let errors: [String]
}

package enum HostSettingsUpdate: Decodable, Sendable {
    case pool(HostExecutionPool.ConfigurationUpdate)
    case buildService(path: String?)
    /// - Parameter developerDirectory: An Xcode's `Contents/Developer` directory, or `nil` for the system selection.
    case xcode(developerDirectory: String?)
    case storage(directory: String)
    case githubRepositories(selectedRepositoryIDs: [Int])
    /// The labels that this Mac's runners get beside the ones that GitHub sets.
    case runnerLabels(labels: [String])
    /// Whether this Mac takes no new jobs.
    case paused(Bool)

    package var scope: HostSettingsScope {
        switch self {
        case .pool: .pool
        case .buildService: .buildService
        case .xcode: .xcode
        case .storage: .storage
        case .githubRepositories: .githubRepositories
        case .runnerLabels: .runnerLabels
        case .paused: .paused
        }
    }

    private enum CodingKeys: String, CodingKey {
        case scope, path, developerDirectory, directory, selectedRepositoryIDs
        case labels, paused
    }
    private struct AnyKey: CodingKey {
        let stringValue: String
        var intValue: Int? { nil }
        init?(stringValue: String) { self.stringValue = stringValue }
        init?(intValue: Int) { return nil }
    }

    package init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let scope = try container.decode(HostSettingsScope.self, forKey: .scope)
        let fields: Set<String>
        switch scope {
        case .pool:
            let update = try HostExecutionPool.ConfigurationUpdate(from: decoder)
            let pool = try decoder.container(keyedBy: HostExecutionPool.ConfigurationUpdate.CodingKeys.self)
            fields = Set(HostExecutionPool.ConfigurationUpdate.CodingKeys.allCases.filter { $0 != .expected }.map(\.rawValue) + ["scope"])
            for key in pool.allKeys {
                if try pool.decodeNil(forKey: key) { throw HostSettingsError("\(key.rawValue) cannot be null.") }
            }
            if pool.contains(.simulatorRetention) {
                let nested = try pool.superDecoder(forKey: .simulatorRetention).container(keyedBy: AnyKey.self)
                let allowed = update.simulatorRetention == .forever ? Set(["mode"]) : Set(["mode", "minutes"])
                if let unknown = nested.allKeys.first(where: { !allowed.contains($0.stringValue) }) {
                    throw HostSettingsError("Unknown simulatorRetention field: \(unknown.stringValue)")
                }
            }
            self = .pool(update)
        case .buildService:
            fields = ["scope", "path"]
            guard container.contains(.path) else { throw HostSettingsError("Specify path, or null to clear the build service override.") }
            let path = try container.decodeIfPresent(String.self, forKey: .path)
            self = .buildService(path: path)
        case .xcode:
            fields = ["scope", "developerDirectory"]
            guard container.contains(.developerDirectory) else {
                throw HostSettingsError("Specify developerDirectory, or null to use the system's selected Xcode.")
            }
            self = .xcode(developerDirectory: try container.decodeIfPresent(String.self, forKey: .developerDirectory))
        case .storage:
            fields = ["scope", "directory"]
            let directory = try container.decode(String.self, forKey: .directory)
            self = .storage(directory: directory)
        case .githubRepositories:
            fields = ["scope", "selectedRepositoryIDs"]
            let ids = try container.decode([Int].self, forKey: .selectedRepositoryIDs)
            self = .githubRepositories(selectedRepositoryIDs: ids)
        case .runnerLabels:
            fields = ["scope", "labels"]
            self = .runnerLabels(labels: try container.decode([String].self, forKey: .labels))
        case .paused:
            fields = ["scope", "paused"]
            self = .paused(try container.decode(Bool.self, forKey: .paused))
        }
        let allKeys = try decoder.container(keyedBy: AnyKey.self).allKeys.map(\.stringValue)
        if let unknown = allKeys.first(where: { !fields.contains($0) }) {
            throw HostSettingsError("Unknown field for \(scope.rawValue): \(unknown)")
        }
        try validate()
    }

    private static func requireAbsolutePath(_ value: String) throws {
        guard value.hasPrefix("/") else { throw HostSettingsError("Enter an absolute filesystem path.") }
    }

    func validate() throws {
        switch self {
        case .pool(let update):
            if let count = update.vmCount, !HostExecutionPool.Configuration.supportedVMCounts.contains(count) {
                throw HostSettingsError("Choose zero, one or two public VMs.")
            }
            guard !update.isEmpty else { throw HostSettingsError("Specify a pool setting to update.") }
            if [update.maximumConcurrentJobs, update.macOSJobs, update.checkJobs].compactMap({ $0 }).contains(where: { $0 < 0 }) {
                throw HostSettingsError("Job limits must be zero or greater.")
            }
            if case .idleTimeout(let minutes) = update.simulatorRetention, minutes <= 0 {
                throw HostSettingsError("Simulator idle timeout minutes must be positive.")
            }
        case .buildService(let path): if let path { try Self.requireAbsolutePath(path) }
        case .xcode(let developerDirectory): if let developerDirectory { try Self.requireAbsolutePath(developerDirectory) }
        case .storage(let directory): try Self.requireAbsolutePath(directory)
        case .githubRepositories(let ids):
            guard ids.allSatisfy({ $0 > 0 }), Set(ids).count == ids.count else {
                throw HostSettingsError("Repository IDs must be distinct positive integers.")
            }
        // The running host checks the labels as its window does, and takes any pause.
        case .runnerLabels, .paused: break
        }
    }
}

package struct HostSettingsService: Sendable {
    package let installation: HostInstallation
    package let pool: HostExecutionPool
    /// Lists the Xcode apps on this Mac.
    package let installedXcodes: @Sendable () -> [InstalledXcode]
    /// Asks the running host for what only it knows or applies: the GitHub repositories, the runner labels, and a
    /// pause.
    private let hostRequest: @Sendable (HostSettingsBridgeRequest) async throws -> HostSettingsBridgeResponse

    package init(
        installation: HostInstallation = .init(),
        installedXcodes: @escaping @Sendable () -> [InstalledXcode] = InstalledXcode.installed,
        hostRequest: @escaping @Sendable (HostSettingsBridgeRequest) async throws -> HostSettingsBridgeResponse = HostSettingsBridge().request
    ) {
        self.installation = installation
        self.pool = HostExecutionPool(directory: installation.poolDirectory)
        self.installedXcodes = installedXcodes
        self.hostRequest = hostRequest
    }

    package func getSettings(scope: HostSettingsScope? = nil) async -> HostSettingsSnapshot {
        var settings: [HostSetting] = []
        if scope == nil || scope == .pool { settings += await poolSettings() }
        if scope == nil || scope == .buildService { settings.append(buildServiceSetting()) }
        if scope == nil || scope == .xcode { settings.append(xcodeSetting()) }
        if scope == nil || scope == .storage { settings.append(storageSetting()) }
        // The running host applies these three, so they can be edited only while it answers.
        let hostSettings: [HostSettingsScope] = [.githubRepositories, .runnerLabels, .paused]
        if scope.map(hostSettings.contains) ?? true {
            let repositories = await savedRepositories()
            var unavailableReason: String?
            if case .failure(let error) = repositories { unavailableReason = error.localizedDescription }
            if scope == nil || scope == .githubRepositories { settings.append(repositorySetting(repositories)) }
            for var item in [runnerLabelsSetting(), pausedSetting()] where scope == nil || scope == item.scope {
                item.editable = unavailableReason == nil
                item.unavailableReason = unavailableReason
                settings.append(item)
            }
        }
        return HostSettingsSnapshot(settings: settings)
    }

    package func update(_ update: HostSettingsUpdate) async throws -> HostSettingsUpdateResult {
        try update.validate()
        var errors: [String] = []
        switch update {
        case .pool(let changes) where changes.vmCount != nil:
            if case .cleanupFailed(let error) = try await hostRequest(.updateRunnerLimits(changes, root: installation.hostRoot)) { errors.append(error) }
        case .pool(let changes):
            do { try await pool.configureHosted(changes) }
            catch let failure as HostExecutionPool.ConfigurationCleanupFailure { errors.append(failure.localizedDescription) }
        case .buildService(let path):
            try installation.saveBuildServiceExecutableURL(path.map { URL(filePath: $0) })
        case .xcode(let developerDirectory):
            try installation.saveDeveloperDirectory(developerDirectory.map { URL(filePath: $0) })
        case .storage(let directory):
            _ = try await installation.requestStorageDirectory(URL(filePath: directory))
        case .githubRepositories(let ids):
            switch try await hostRequest(.selectRepositoriesWithPrivateRunners(ids)) {
            case .repositories(let saved, let synchronizationError):
                if let synchronizationError { errors.append(synchronizationError) }
                return HostSettingsUpdateResult(
                    scope: update.scope, state: errors.isEmpty ? "saved" : "savedWithErrors",
                    settings: [Self.repositorySetting(saved, editable: true)], errors: errors
                )
            case .rejectedSelection(_, let reason): throw HostSettingsError(reason)
            case .saved, .cleanupFailed, .vmCapacity: throw HostSettingsError("The host did not return the saved repository selection.")
            }
        case .runnerLabels(let labels):
            _ = try await hostRequest(.updateRunnerLabels(labels))
        case .paused(let isPaused):
            _ = try await hostRequest(.setPaused(isPaused))
        }
        let snapshot = await getSettings(scope: update.scope)
        errors += snapshot.settings.compactMap(\.readError)
        return HostSettingsUpdateResult(scope: update.scope, state: errors.isEmpty ? "saved" : "savedWithErrors", settings: snapshot.settings, errors: errors)
    }

    private func poolSettings() async -> [HostSetting] {
        func count(_ key: String, defaultValue: Int = 0) -> HostSetting {
            HostSetting(
                key: key, scope: .pool, type: "integer", defaultValue: .integer(defaultValue),
                constraints: ["minimum": .integer(0)], choices: [], appliesAt: "nextSlotAcquisition"
            )
        }
        var maximum = count("maximumConcurrentJobs", defaultValue: HostInstallation.defaultMaximumConcurrentJobs)
        var macOS = count("macOSJobs")
        var checks = count("checkJobs")
        let capacity: Int?
        do {
            if case .vmCapacity(let count) = try await hostRequest(.getVMCapacity(root: installation.hostRoot)) { capacity = count }
            else { capacity = nil }
        } catch { capacity = nil }
        var vms = HostSetting(key: "vmCount", scope: .pool, type: "integer", defaultValue: .integer(0),
                              constraints: ["minimum": .integer(0), "maximum": .integer(capacity ?? 0)], choices: [], appliesAt: "nextSlotAcquisition")
        if capacity == nil || capacity == 0 {
            vms.editable = false
            vms.unavailableReason = capacity == nil ? "Start or update XcodeHomeRunner." : "Prepare a verified VM image on this Mac."
        }
        let defaultTimeout = HostSettingValue.retention(.idleTimeout(minutes: 20))
        var retention = HostSetting(
            key: "simulatorRetention", scope: .pool, type: "object", defaultValue: defaultTimeout,
            constraints: ["minutesMinimum": .integer(1)], choices: [], appliesAt: "nextSimulatorLeaseOrMaintenance"
        )
        var timeout = defaultTimeout
        do {
            let configuration = try pool.configuration()
            macOS.value = configuration.map { .integer($0.macOSJobs ?? 0) } ?? .null
            vms.value = configuration.map { .integer($0.vmCount ?? 0) } ?? .null
            if capacity == 0, (configuration?.vmCount ?? 0) > 0 {
                vms.editable = true
                vms.unavailableReason = nil
            }
            checks.value = configuration.map { .integer($0.checkJobs ?? 0) } ?? .null
            maximum.value = configuration.map { .integer($0.maximumConcurrentJobs) } ?? .null
            retention.value = configuration.map { .retention($0.simulatorRetention) } ?? .null
            if let configuration, case .idleTimeout = configuration.simulatorRetention {
                timeout = .retention(configuration.simulatorRetention)
            }
        } catch {
            maximum.readError = error.localizedDescription
            macOS.readError = error.localizedDescription
            vms.readError = error.localizedDescription
            checks.readError = error.localizedDescription
            retention.readError = error.localizedDescription
        }
        retention.choices = [
            .init(value: .retention(.forever), label: "Keep idle Simulators indefinitely"),
            .init(value: timeout, label: "Delete after idle minutes"),
        ]
        return [maximum, macOS, checks, vms, retention]
    }

    private func buildServiceSetting() -> HostSetting {
        var item = HostSetting(
            key: "path", scope: .buildService, type: "stringOrNull", defaultValue: .null,
            constraints: ["absolutePath": .bool(true)], choices: [], appliesAt: "nextCLIInvocation"
        )
        do { item.value = try installation.buildServiceExecutableURL().map { .string($0.path(percentEncoded: false)) } ?? .null }
        catch { item.readError = error.localizedDescription }
        return item
    }

    private func xcodeSetting() -> HostSetting {
        var item = HostSetting(
            key: "developerDirectory", scope: .xcode, type: "stringOrNull", defaultValue: .null,
            constraints: ["absolutePath": .bool(true)],
            choices: installedXcodes().map {
                .init(value: .string($0.developerDirectory.path(percentEncoded: false)), label: $0.name)
            },
            appliesAt: "nextCLIInvocation"
        )
        do { item.value = try installation.developerDirectory().map { .string($0.path(percentEncoded: false)) } ?? .null }
        catch { item.readError = error.localizedDescription }
        return item
    }

    private func storageSetting() -> HostSetting {
        var item = HostSetting(
            key: "directory", scope: .storage, type: "string", defaultValue: .string(installation.hostRoot.appending(path: "Storage").path(percentEncoded: false)),
            constraints: ["absolutePath": .bool(true), "existingDirectory": .bool(true)], choices: [], appliesAt: "nextHostLaunchAfterMigration"
        )
        do {
            let active = try installation.storage()?.directory
            item.activeValue = active.map { .string($0.path(percentEncoded: false)) } ?? .null
            item.value = try (installation.requestedStorageDirectory() ?? active).map { .string($0.path(percentEncoded: false)) } ?? .null
        } catch { item.readError = error.localizedDescription }
        return item
    }

    private func runnerLabelsSetting() -> HostSetting {
        var item = HostSetting(
            key: "labels", scope: .runnerLabels, type: "stringArray", defaultValue: .array([]),
            constraints: ["uniqueItems": .bool(true)], choices: [], appliesAt: "runnerSynchronization"
        )
        do { item.value = .array(try installation.runnerLabels().map { .string($0) }) }
        catch { item.readError = error.localizedDescription }
        return item
    }

    private func pausedSetting() -> HostSetting {
        var item = HostSetting(
            key: "paused", scope: .paused, type: "boolean", defaultValue: .bool(false), constraints: [:], choices: [],
            appliesAt: "afterRunningJobs"
        )
        item.value = .bool(installation.isPaused())
        return item
    }

    /// Asks the running host for its repository selection, which fails only when the host does not answer.
    private func savedRepositories() async -> Result<HostGitHubRepositorySettings, any Error> {
        do {
            guard case .repositories(let settings, _) = try await hostRequest(.getRepositories) else {
                throw HostSettingsError("The host did not return repository settings.")
            }
            return .success(settings)
        } catch {
            return .failure(error)
        }
    }

    private func repositorySetting(_ answered: Result<HostGitHubRepositorySettings, any Error>) -> HostSetting {
        do {
            return Self.repositorySetting(try answered.get(), editable: true)
        } catch {
            var item = Self.repositorySetting(.init(selectedRepositoryIDs: [], choices: []), editable: false)
            item.unavailableReason = error.localizedDescription
            struct Saved: Decodable { let repositories: [GitHubRepository] }
            do {
                let repositories: [GitHubRepository]
                do { repositories = try JSONDecoder().decode(Saved.self, from: Data(contentsOf: installation.hostRoot.appending(path: "github-host.json"))).repositories }
                catch let failure as CocoaError where failure.code == .fileReadNoSuchFile { repositories = [] }
                item.value = .array(repositories.map { .integer($0.id) })
                item.choices = repositories.map { .init(value: .integer($0.id), label: $0.fullName) }
            } catch { item.value = nil; item.readError = error.localizedDescription }
            return item
        }
    }

    private static func repositorySetting(_ settings: HostGitHubRepositorySettings, editable: Bool) -> HostSetting {
        HostSetting(
            key: "selectedRepositoryIDs", scope: .githubRepositories, type: "integerArray", value: .array(settings.selectedRepositoryIDs.map { .integer($0) }),
            defaultValue: .array([]), constraints: ["uniqueItems": .bool(true)],
            choices: settings.choices.map { .init(value: .integer($0.id), label: $0.fullName) }, appliesAt: "repositorySynchronization", editable: editable
        )
    }
}
