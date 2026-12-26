import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerKit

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
    case paused(Bool, workload: RunnerWorkload? = nil)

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
        case labels, paused, workload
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
            fields = ["scope", "paused", "workload"]
            let workload: RunnerWorkload?
            if container.contains(.workload) {
                let name = try container.decode(String.self, forKey: .workload)
                guard let value = RunnerWorkload(commandName: name) else {
                    throw HostSettingsError("Choose simulator, macos or checks for workload.")
                }
                workload = value
            } else { workload = nil }
            self = .paused(try container.decode(Bool.self, forKey: .paused), workload: workload)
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
        // The running service checks the labels as its window does, and takes any pause.
        case .runnerLabels, .paused: break
        }
    }
}

package struct HostSettingsService: Sendable {
    package let installation: HostInstallation
    package let pool: HostExecutionPool
    /// Lists the Xcode apps on this Mac.
    package let installedXcodes: @Sendable () -> [InstalledXcode]
    /// Asks the running service for what only it knows or applies: the GitHub repositories, the runner labels, and a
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
        // The running service applies these three, so they can be edited only while it answers.
        let hostSettings: [HostSettingsScope] = [.githubRepositories, .runnerLabels, .paused]
        if scope.map(hostSettings.contains) ?? true {
            let repositories = await savedRepositories()
            var unavailableReason: String?
            if case .failure(let error) = repositories { unavailableReason = error.localizedDescription }
            if scope == nil || scope == .githubRepositories { settings.append(repositorySetting(repositories.map(\.settings))) }
            if scope == nil || scope == .runnerLabels {
                var item = runnerLabelsSetting()
                item.editable = unavailableReason == nil
                item.unavailableReason = unavailableReason
                settings.append(item)
            }
            if scope == nil || scope == .paused {
                settings += pausedSettings(service: repositories.map(\.supportsWorkloadPauses))
            }
        }
        return HostSettingsSnapshot(settings: settings)
    }

    package func update(_ update: HostSettingsUpdate, source: AuditObservation.Source = .cli) async throws -> HostSettingsUpdateResult {
        try update.validate()
        let field: String
        switch update {
        case .pool(let patch) where patch.vmCount == nil && patch.shareSimulatorSlots == nil: field = "limits"
        case .xcode: field = "xcode"
        case .buildService: field = "buildService"
        case .storage: field = "storage"
        default: return try await apply(update, source: source)
        }
        var audit = LocalSettingAudit(installation, field: field, source: source)
        let result: HostSettingsUpdateResult
        do {
            result = try await apply(update, source: source) { previous, saved in
                audit.saved(previous: previous, current: saved)
            }
        } catch {
            audit.failed()
            if let warning = audit.warning { throw HostSettingsError("\(error.localizedDescription) \(warning)") }
            throw error
        }
        if !result.errors.isEmpty { audit.failed() }
        if let warning = audit.warning {
            return HostSettingsUpdateResult(scope: result.scope, state: "savedWithErrors", settings: result.settings,
                                            errors: result.errors + [warning])
        }
        return result
    }

    private func apply(
        _ update: HostSettingsUpdate, source: AuditObservation.Source,
        onSave: ([String: String], [String: String]) -> Void = { _, _ in }
    ) async throws -> HostSettingsUpdateResult {
        func configuration(_ getter: () throws -> URL?) -> [String: String] {
            do { return ["configured": String(try getter() != nil)] }
            catch { return [:] }
        }
        func send(_ request: HostSettingsBridgeRequest) async throws -> HostSettingsBridgeResponse {
            try await hostRequest(source == .mcp ? .mcp(request) : request)
        }
        var errors: [String] = []
        switch update {
        case .pool(let changes) where changes.vmCount != nil || changes.shareSimulatorSlots != nil:
            let request: HostSettingsBridgeRequest = changes.shareSimulatorSlots == nil
                ? .updateRunnerLimits(changes, root: installation.hostRoot)
                : .updateSharedRunnerLimits(changes, root: installation.hostRoot)
            if case .cleanupFailed(let error) = try await send(request) { errors.append(error) }
        case .pool(let changes):
            do {
                try await pool.configureHosted(changes) { previous, saved in
                    onSave(LocalSettingAudit.auditValues(previous), LocalSettingAudit.auditValues(saved))
                }
            }
            catch let failure as HostExecutionPool.ConfigurationCleanupFailure { errors.append(failure.localizedDescription) }
        case .buildService(let path):
            let previous = configuration(installation.buildServiceExecutableURL)
            let saved = try installation.saveBuildServiceExecutableURL(path.map { URL(filePath: $0) })
            onSave(previous, configuration { saved })
        case .xcode(let developerDirectory):
            let previous = configuration(installation.developerDirectory)
            let saved = try installation.saveDeveloperDirectory(developerDirectory.map { URL(filePath: $0) })
            onSave(previous, configuration { saved })
        case .storage(let directory):
            let previous = configuration { try installation.requestedStorageDirectory() ?? installation.storage()?.directory }
            let saved = try await installation.requestStorageDirectory(URL(filePath: directory))
            onSave(previous, configuration { saved })
        case .githubRepositories(let ids):
            switch try await send(.selectRepositoriesWithPrivateRunners(ids)) {
            case .repositories(let saved, let synchronizationError, _):
                if let synchronizationError { errors.append(synchronizationError) }
                return HostSettingsUpdateResult(
                    scope: update.scope, state: errors.isEmpty ? "saved" : "savedWithErrors",
                    settings: [Self.repositorySetting(saved, editable: true)], errors: errors
                )
            case .rejectedSelection(_, let reason): throw HostSettingsError(reason)
            case .saved, .cleanupFailed, .vmCapacity, .updateStatus, .updateHealth, .updatePause: throw HostSettingsError("The service did not return the saved repository selection.")
            }
        case .runnerLabels(let labels):
            _ = try await send(.updateRunnerLabels(labels))
        case .paused(let isPaused, let workload):
            let response: HostSettingsBridgeResponse
            if let workload {
                let service = try await savedRepositories().get()
                guard service.supportsWorkloadPauses else { throw HostSettingsError(Self.workloadPauseUnavailable) }
                response = try await send(.setWorkloadPaused(isPaused, workload: workload, root: installation.hostRoot))
            } else { response = try await send(.setPaused(isPaused)) }
            if case .cleanupFailed(let warning) = response { errors.append(warning) }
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
        var sharing = HostSetting(key: "shareSimulatorSlots", scope: .pool, type: "boolean", defaultValue: .bool(false),
                                  constraints: [:], choices: [], appliesAt: "nextSlotAcquisition")
        if capacity == nil {
            sharing.editable = false
            sharing.unavailableReason = vms.unavailableReason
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
            sharing.value = configuration.map { .bool($0.shareSimulatorSlots ?? false) } ?? .null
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
            sharing.readError = error.localizedDescription
            checks.readError = error.localizedDescription
            retention.readError = error.localizedDescription
        }
        retention.choices = [
            .init(value: .retention(.forever), label: "Keep idle Simulators indefinitely"),
            .init(value: timeout, label: "Delete after idle minutes"),
        ]
        return [maximum, macOS, checks, vms, sharing, retention]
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

    private static let workloadPauseUnavailable = "Update the running XcodeHomeRunner service to pause individual workloads."

    private func pausedSettings(service: Result<Bool, any Error>) -> [HostSetting] {
        let savedPaused = installation.savedPaused
        let allPaused = savedPaused || installation.intake.isUpdating
        let workloads = installation.pausedWorkloads()
        func setting(_ workload: RunnerWorkload?) -> HostSetting {
            var item = HostSetting(
                key: workload.map { $0.commandName + "Paused" } ?? "paused", scope: .paused, type: "boolean",
                defaultValue: .bool(false), constraints: [:], choices: [], appliesAt: "afterRunningJobs"
            )
            switch service {
            case .success(let supported):
                item.editable = workload == nil || supported
                item.unavailableReason = item.editable ? nil : Self.workloadPauseUnavailable
                item.activeValue = .bool(allPaused || (supported && workload.map(workloads.contains) == true))
            case .failure(let error):
                item.editable = false
                item.unavailableReason = error.localizedDescription
            }
            if let workload {
                item.value = .bool(workloads.contains(workload))
            } else {
                item.value = .bool(savedPaused)
            }
            return item
        }
        return [setting(nil)] + RunnerWorkload.allCases.map { setting($0) }
    }

    /// Asks the running service for its repository selection, which fails only when the service does not answer.
    private func savedRepositories() async -> Result<(settings: HostGitHubRepositorySettings, supportsWorkloadPauses: Bool), any Error> {
        do {
            guard case .repositories(let settings, _, let supportsWorkloadPauses) = try await hostRequest(.getRepositories(root: installation.hostRoot)) else {
                throw HostSettingsError("The service did not return repository settings.")
            }
            return .success((settings, supportsWorkloadPauses == true))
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

/// Save the observation at commit time. Cleanup and refreshing settings may outlive the CLI process.
package struct LocalSettingAudit {
    private let queue: AuditQueue
    private let destination: Result<String, any Error>
    private let operation = UUID()
    private let field: String
    private let source: AuditObservation.Source
    private var committed = false
    package private(set) var warning: String?

    package init(_ installation: HostInstallation, field: String, source: AuditObservation.Source = .cli) {
        self.init(queue: installation.auditQueue, field: field, source: source)
    }

    package init?(pool: HostExecutionPool) {
        let local = HostInstallation()
        let selected = pool.directory.resolvingSymlinksInPath().standardizedFileURL.path
        let queue: AuditQueue
        if selected == local.poolDirectory.resolvingSymlinksInPath().standardizedFileURL.path {
            queue = local.auditQueue
        } else if let path = ProcessInfo.processInfo.environment["XCODE_RUNNER_HOST_ROOT"], !path.isEmpty,
                  selected == HostInstallation.poolDirectory(hostRoot: URL(filePath: path)).resolvingSymlinksInPath().standardizedFileURL.path {
            queue = AuditQueue(hostRoot: URL(filePath: path))
        } else { return nil }
        self.init(queue: queue, field: "limits", source: .cli)
    }

    private init(queue: AuditQueue, field: String, source: AuditObservation.Source) {
        self.queue = queue
        self.destination = Result { try queue.auditDestinationKey() }
        self.field = field
        self.source = source
    }

    package mutating func saved(previous: [String: String], current: [String: String]) {
        committed = true
        var details = [String: String]()
        for key in Set(previous.keys).union(current.keys) where previous[key] != current[key] {
            details["before." + key] = previous[key]
            details["after." + key] = current[key]
        }
        record("configuration." + field, outcome: "succeeded", details: details)
    }

    package mutating func failed() {
        record(committed ? "operation.afterSave" : "configuration." + field, outcome: "failed", details: [:])
    }

    private mutating func record(_ name: String, outcome: String, details: [String: String]) {
        do {
            guard case .success(let key) = destination else {
                queue.reportAuditLoss(at: .now, destination: "unknown")
                throw HostSettingsError("The audit destination is unavailable.")
            }
            try queue.enqueue(AuditObservation(operation: operation, name: name, outcome: outcome,
                                                      source: source, details: details), destination: key)
        } catch { warning = "Could not queue the audit report." }
    }

    package static func auditValues(_ pool: HostExecutionPool.Configuration?) -> [String: String] {
        guard let pool else { return [:] }
        let retention: String = switch pool.simulatorRetention {
        case .idleTimeout(let minutes): String(minutes)
        case .forever: "forever"
        }
        return ["maximumConcurrentJobs": String(pool.maximumConcurrentJobs), "macOSJobs": String(pool.macOSJobs ?? 0),
                "checkJobs": String(pool.checkJobs ?? 0), "simulatorRetention": retention]
    }
}
