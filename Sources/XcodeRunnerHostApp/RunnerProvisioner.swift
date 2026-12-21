import CryptoKit
import Foundation
import Subprocess
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// A problem found while reconciling one repository's runners.
enum RunnerProvisioningProblem: Sendable, Equatable {
    case reconciliationInProgress
    case unreadableRegistration(path: String, reason: String)
    case individualServices(count: Int)
    case unhostedRegistrations(count: Int)
    case repositoryInaccessible
    /// A failure whose description has had any registration token removed.
    case failed(String)

    var message: String {
        switch self {
        case .reconciliationInProgress: "Runner configuration is already being applied."
        case let .unreadableRegistration(path, reason): "Could not read the registration at \(path): \(reason)"
        case .individualServices(let count): "\(count) runner(s) use an individual service and were left unchanged."
        case .unhostedRegistrations(let count): "\(count) registration(s) have not opted in to XcodeHomeRunner and were left unchanged."
        case .repositoryInaccessible:
            "This repository is no longer accessible to the GitHub App. Check its installation and permissions, then refresh the repository list."
        case .failed(let description): description
        }
    }
}

struct RepositoryRunnerStatus: Sendable, Identifiable {
    let repository: GitHubRepository
    let desiredCount: Int
    let registeredCount: Int
    let onlineCount: Int
    let busyCount: Int
    let excessCount: Int
    let problems: [RunnerProvisioningProblem]
    /// Whether the repository left the selection, so `registeredCount` counts this Mac's runners still to remove.
    var isUnlinked = false

    /// Whether this Mac has no runners left to remove for a repository that left the selection.
    var hasFinishedRemoval: Bool { isUnlinked && registeredCount == 0 && problems.isEmpty }

    var id: Int { repository.id }

    /// The problems as one line of display text, or nil when there are none.
    var errorMessage: String? { problems.isEmpty ? nil : problems.map(\.message).joined(separator: " ") }
}

extension RepositoryRunnerStatus {
    /// Each repository's runners on every Mac. A problem on a managed runner starts with its name.
    ///
    /// - Parameter macs: Each Mac's statuses, where a `nil` name is this Mac.
    static func combining(_ macs: [(name: String?, statuses: [RepositoryRunnerStatus])]) -> [RepositoryRunnerStatus] {
        var combined: [RepositoryRunnerStatus] = []
        for (name, statuses) in macs {
            for status in statuses {
                let problems = name.map { name in status.problems.map { .failed("\(name): \($0.message)") } } ?? status.problems
                let previous = combined.firstIndex { $0.id == status.id }
                let sum = { (count: KeyPath<RepositoryRunnerStatus, Int>) in
                    status[keyPath: count] + (previous.map { combined[$0][keyPath: count] } ?? 0)
                }
                let next = RepositoryRunnerStatus(
                    repository: status.repository, desiredCount: sum(\.desiredCount), registeredCount: sum(\.registeredCount),
                    onlineCount: sum(\.onlineCount), busyCount: sum(\.busyCount), excessCount: sum(\.excessCount),
                    problems: (previous.map { combined[$0].problems } ?? []) + problems, isUnlinked: status.isUnlinked
                )
                if let previous { combined[previous] = next } else { combined.append(next) }
            }
        }
        return combined
    }
}

/// GitHub rejected the access token while runners were reconciled.
///
/// `statuses` describes every repository at that point, so callers can keep
/// showing them while they refresh the token or ask the user to sign in.
struct RunnerProvisioningAuthenticationFailure: Error {
    let statuses: [RepositoryRunnerStatus]
    let underlyingError: GitHubError
}

protocol RunnerProvisioningClient: Sendable {
    func requireForkApproval(for repository: GitHubRepository, accessToken: String) async throws
    func repository(fullName: String, accessToken: String) async throws -> GitHubRepository
    func listRunners(repository: GitHubRepository, accessToken: String) async throws -> [GitHubRunner]
    func registrationToken(repository: GitHubRepository, accessToken: String) async throws -> String
    func runnerDownload(accessToken: String) async throws -> GitHubRunnerDownload
    func removeJobScaleSet(_ name: String, in repository: GitHubRepository, accessToken: String) async throws
    func removeRunner(_ id: Int, from repository: GitHubRepository, accessToken: String) async throws
    func setCustomLabels(_ labels: [String], ofRunner id: Int, in repository: GitHubRepository, accessToken: String) async throws
}

extension GitHubClient: RunnerProvisioningClient {}

actor RunnerProvisioner {
    struct InstallationRequest: Codable, Sendable {
        let repository: GitHubRepository
        let runnerName: String
        let archive: URL
        let sha256Checksum: String
        let registrationToken: String
        let labels: [String]
        let replaceRegistration: Bool
    }

    private struct LocalRunner {
        let folder: RunnerFolder
        let name: String
        let registration: RunnerFolder.Registration
        let job: RunnerDirectory.JobRegistration?
        let hasIndividualService: Bool
        let isHosted: Bool

        func matches(_ remote: GitHubRunner) -> Bool {
            registration.agentId == remote.id && name == remote.name
        }

        func belongs(
            to repository: GitHubRepository, remote: [GitHubRunner],
            resolvedRepositories: [String: Result<GitHubRepository?, any Error>]
        ) throws -> Bool {
            if let job { return job.repositoryID == repository.id }
            guard let fullName = registration.repositoryFullName else { return false }
            if fullName.caseInsensitiveCompare(repository.fullName) == .orderedSame { return true }
            guard remote.contains(where: matches), let resolved = resolvedRepositories[fullName.lowercased()] else { return false }
            return try resolved.get()?.id == repository.id
        }
    }

    private struct PreparedArchive {
        let url: URL
        let checksum: String
    }

    /// The Mac whose runners this provisioner reconciles.
    let mac: any RunnerMac
    private let client: any RunnerProvisioningClient
    // Look up the network name lazily so DNS cannot delay service startup.
    private var resolvedHostName: String?
    private var isReconciling = false

    /// Reconciles this Mac's runners.
    init(
        installation: HostInstallation,
        installerURL: URL,
        reservations: GitHubJobReservations = .init(),
        client: any RunnerProvisioningClient = GitHubClient(),
        detectEnvironment: @escaping @Sendable (HostInstallation) async throws -> RunnerEnvironment.Detection = { try await RunnerEnvironment.detect($0) },
        hostName: @autoclosure @escaping @Sendable () -> String = ProcessInfo.processInfo.hostName,
        prepareArchive: (@Sendable (GitHubRunnerDownload) async throws -> URL)? = nil,
        installRunner: (@Sendable (InstallationRequest) async throws -> Void)? = nil
    ) {
        self.init(
            mac: LocalRunnerMac(
                installation: installation, reservations: reservations, detectEnvironment: detectEnvironment, resolveHostName: hostName,
                prepare: prepareArchive ?? { download in try await Self.downloadArchive(download, installation: installation) },
                installRunner: installRunner ?? { request in
                    try await Self.runInstaller(request, installerURL: installerURL, installation: installation)
                }
            ),
            client: client
        )
    }

    init(mac: any RunnerMac, client: any RunnerProvisioningClient) {
        self.mac = mac
        self.client = client
    }

    private func hostName() async throws -> String {
        if let resolvedHostName { return resolvedHostName }
        let name = try await mac.hostName()
        resolvedHostName = name
        return name
    }

    /// Runs a manager's request on this Mac's runner folders, unless runners are being reconciled.
    func perform<Value: Sendable>(_ operation: @Sendable (any RunnerMac) async throws -> Value) async throws -> Value {
        guard !isReconciling else { throw ProvisioningError(RunnerProvisioningProblem.reconciliationInProgress.message) }
        isReconciling = true
        defer { isReconciling = false }
        return try await operation(mac)
    }

    /// Registers enough runners for each repository, removes this Mac's runners of the unlinked repositories, and
    /// reports their state.
    ///
    /// Other failures are reported per repository. Throws
    /// RunnerProvisioningAuthenticationFailure when GitHub rejects the token.
    ///
    /// - Parameter unlinked: Repositories that left the selection. Only runners that GitHub lists for them are
    ///   removed, and a busy runner is removed at a later call, after its job finishes.
    func reconcile(
        repositories: [GitHubRepository], unlinked: [GitHubRepository] = [], retained: Set<Int> = [], capacity: Int, token: String
    ) async throws -> [RepositoryRunnerStatus] {
        guard !isReconciling else {
            return repositories.map {
                Self.status(repository: $0, capacity: capacity, runners: [], problems: [.reconciliationInProgress])
            } + unlinked.map { Self.removalStatus(repository: $0, problems: [.reconciliationInProgress]) }
        }
        isReconciling = true
        defer { isReconciling = false }
        var archive: Result<PreparedArchive, any Error>?
        var statuses: [RepositoryRunnerStatus] = []
        var inventory: RunnerInventory
        do { inventory = try await mac.runners() }
        catch {
            return repositories.map {
                Self.status(repository: $0, capacity: capacity, runners: [], problems: [.failed(error.localizedDescription)])
            } + unlinked.map { Self.removalStatus(repository: $0, problems: [.failed(error.localizedDescription)]) }
        }
        let simulatorCapacity = capacity
        let extraCapacity = inventory.additionalCapacity ?? [:]
        let capacity = simulatorCapacity + extraCapacity.values.reduce(0, +)
        let initialScan = Self.localRunners(in: inventory)
        let initialLocal = initialScan.runners
        var snapshots: [Int: Result<[GitHubRunner], any Error>] = [:]
        var resolvedRepositories: [String: Result<GitHubRepository?, any Error>] = [:]
        func resolve(_ fullName: String) async -> Result<GitHubRepository?, any Error> {
            do {
                try Task.checkCancellation()
                return .success(try await client.repository(fullName: fullName, accessToken: token))
            } catch GitHubError.response(status: 404, message: _) {
                return .success(nil)
            } catch { return .failure(error) }
        }
        // Resolve legacy registrations before asking for admin-only runner listings.
        if unlinked.contains(where: \.requiresNativeRemoval) {
            for local in initialLocal where local.job == nil {
                if let name = local.registration.repositoryFullName, resolvedRepositories[name.lowercased()] == nil,
                   !(repositories + unlinked).contains(where: { name.caseInsensitiveCompare($0.fullName) == .orderedSame }) {
                    resolvedRepositories[name.lowercased()] = await resolve(name)
                }
            }
        }
        // A public selection stays visible in Actions. Only contact the runners API on Macs
        // that can still own a native registration, including interrupted installations.
        let unlinked = unlinked.filter { repository in
            if !repository.requiresNativeRemoval || !initialScan.problems.isEmpty { return true }
            let pending = initialLocal.contains {
                if let job = $0.job { return job.repositoryID == repository.id }
                guard let name = $0.registration.repositoryFullName else { return false }
                if name.caseInsensitiveCompare(repository.fullName) == .orderedSame { return true }
                guard let resolution = resolvedRepositories[name.lowercased()] else { return false }
                do { return try resolution.get()?.id == repository.id } catch { return true }
            } || inventory.folders.contains { folder in
                do {
                    guard try !folder.isRemoved() else { return false }
                    return try folder.incompleteInstallationOwner() == String(repository.id)
                        || folder.unregisteringRepository() == String(repository.id)
                } catch { return true }
            }
            if !pending {
                statuses.append(Self.removalStatus(repository: repository, remaining: 0, busyCount: 0, problems: []))
            }
            return pending
        }
        for repository in repositories + unlinked {
            do {
                try Task.checkCancellation()
                let runners = try await client.listRunners(repository: repository, accessToken: token)
                snapshots[repository.id] = .success(runners)
            } catch { snapshots[repository.id] = .failure(error) }
        }
        for local in initialLocal where local.job == nil {
            guard let name = local.registration.repositoryFullName, resolvedRepositories[name.lowercased()] == nil else { continue }
            if (repositories + unlinked).contains(where: { repository in
                guard name.caseInsensitiveCompare(repository.fullName) != .orderedSame,
                      case .success(let remote) = snapshots[repository.id] else { return false }
                return remote.contains(where: local.matches)
            }) {
                resolvedRepositories[name.lowercased()] = await resolve(name)
            }
        }
        var localOwnership: [Int: Result<[LocalRunner], any Error>] = [:]
        var sharedRunners: [GitHubRunner] = []
        for repository in repositories {
            guard let snapshot = snapshots[repository.id], case .success(let remote) = snapshot else { continue }
            do {
                let local = try initialLocal.filter {
                    try $0.belongs(to: repository, remote: remote, resolvedRepositories: resolvedRepositories)
                }
                localOwnership[repository.id] = .success(local)
                sharedRunners += Self.managedRunners(local: local, remote: remote)
            } catch { localOwnership[repository.id] = .failure(error) }
        }
        let sharedLabels = Self.commonCustomLabels(of: sharedRunners)
        // The Mac's own labels, and the labels of its earlier lists that its runners can still have. GitHub compares
        // labels without regard to case.
        let workloadLabels = RunnerWorkload.allCases.map(\.rawValue)
        var macLabels = Set(inventory.labels.map { $0.lowercased() }).subtracting(workloadLabels + [PublicRunnerStatus.label])
        if let detected = inventory.environmentLabels {
            macLabels = macLabels.filter { !RunnerEnvironment.isVersionLabel($0) }.union(detected)
        }
        let developerDirectory = inventory.developerDirectory
        let appliedLabels = Set(inventory.appliedLabels.map { $0.lowercased() })
        var retiredLabels = appliedLabels.subtracting(macLabels)
        if inventory.environmentLabels != nil {
            let previousVersions = sharedRunners.flatMap { Self.customLabels(of: $0) }.filter(RunnerEnvironment.isVersionLabel)
            retiredLabels.formUnion(Set(previousVersions).subtracting(macLabels))
        }
        // A runner whose installation stopped after it registered has labels, and is compared once it is installed.
        let installationsArePending = inventory.folders.contains { folder in
            do { return try folder.incompleteInstallationOwner() != nil } catch { return true }
        }
        var labelProblems: [RunnerProvisioningProblem] = []
        if !macLabels.isSubset(of: appliedLabels) {
            // A label is recorded before a runner gets it, so that it can be removed after it leaves the list.
            do {
                try await mac.markLabelsApplied(appliedLabels.union(macLabels).sorted())
            } catch {
                labelProblems = [.failed("Could not record the Mac's runner labels, so they were not changed: \(error.localizedDescription)")]
                macLabels = []
                retiredLabels = []
            }
        }
        var everyRunnerHasItsLabels = labelProblems.isEmpty
        /// The runners whose labels this call compared with the list.
        var runnersWithTheirLabels: Set<String> = []
        var authenticationError: GitHubError?

        for repository in repositories {
            var knownRunners: [GitHubRunner] = []
            var jobRunners: [GitHubRunner] = []
            var problems = initialScan.problems + labelProblems
            if let error = inventory.environmentError { problems.append(.failed(error)) }
            var hasItsLabels = false
            defer {
                if !hasItsLabels { everyRunnerHasItsLabels = false }
            }
            do {
                try Task.checkCancellation()
                guard let snapshot = snapshots[repository.id] else { throw CancellationError() }
                var remote = try snapshot.get()
                for folder in inventory.folders {
                    do { try await retireLegacyScaleSet(in: folder, repository: repository, token: token) }
                    catch { problems.append(.failed("Could not retire \(folder.name): \(error.localizedDescription)")) }
                }
                guard let ownership = localOwnership[repository.id] else { throw CancellationError() }
                var local = try ownership.get()
                knownRunners = Self.managedRunners(local: local, remote: remote)
                for runner in local where knownRunners.contains(where: runner.matches) {
                    if try runner.folder.unregisteringRepository() == String(repository.id) {
                        try await mac.retainRegistration(runner.folder.name)
                    }
                }
                let jobNames = Set(local.compactMap { $0.job?.name })
                jobRunners = remote.filter { jobNames.contains($0.name) }
                // Existing runners get the Mac's labels and lose those that left its list. Their other labels stay.
                let roles = local.reduce(into: [String: RunnerWorkload]()) { roles, runner in
                    if let job = runner.job {
                        roles[runner.name] = job.workloadLabel.flatMap(RunnerWorkload.init(rawValue:)) ?? .simulator
                    } else if let registered = knownRunners.first(where: runner.matches) {
                        // A new bootstrap can register before the next inventory refresh writes its job record.
                        let labels = Self.customLabels(of: registered)
                        roles[runner.name] = labels.contains("xcode-runnerkit") ? .simulator : RunnerWorkload(labels: labels.sorted())
                    }
                }
                for runner in knownRunners {
                    let current = Self.customLabels(of: runner)
                    var next = current.subtracting(retiredLabels).union(macLabels)
                    next.remove(PublicRunnerStatus.label)
                    if !extraCapacity.isEmpty {
                        let kind = roles[runner.name, default: .simulator]
                        next.subtract(workloadLabels)
                        next.insert(kind.rawValue)
                        if kind != .simulator {
                            next.remove("xcode-runnerkit")
                            if inventory.environmentLabels != nil { next = next.filter { !RunnerEnvironment.isSimulatorLabel($0) } }
                        }
                    }
                    if next != current, remote.contains(where: { $0.id == runner.id }) {
                        try await client.setCustomLabels(next.sorted(), ofRunner: runner.id, in: repository, accessToken: token)
                    }
                    if let local = local.first(where: { $0.matches(runner) }) {
                        let system = Set(runner.labels.map { $0.name.lowercased() }).subtracting(current)
                        try await configureJobRunner(local, repository: repository, labels: system.union(next).sorted(),
                                                     developerDirectory: developerDirectory)
                    }
                }
                hasItsLabels = true
                runnersWithTheirLabels.formUnion(knownRunners.map(\.name))
                let inheritedLabels = knownRunners.isEmpty ? sharedLabels : Self.commonCustomLabels(of: knownRunners)
                let commonLabels = Set(inheritedLabels).subtracting(retiredLabels).union(macLabels)
                    .subtracting(workloadLabels).subtracting(["xcode-runnerkit", PublicRunnerStatus.label])
                let individualCount = local.count(where: { $0.hasIndividualService })
                if individualCount > 0 {
                    problems.append(.individualServices(count: individualCount))
                }
                let unhosted = try local.filter { runner in
                    guard !runner.isHosted && !runner.hasIndividualService else { return false }
                    return try !canResumeInstallation(at: runner.folder, repository: repository, remote: remote)
                }
                if !unhosted.isEmpty {
                    problems.append(.unhostedRegistrations(count: unhosted.count))
                }

                // Report a change of policy even when every runner is already registered.
                try await client.requireForkApproval(for: repository, accessToken: token)
                let counts = Dictionary(grouping: knownRunners) { roles[$0.name, default: .simulator] }.mapValues(\.count)
                let missing = RunnerWorkload.allCases.lazy.flatMap { kind in
                    let desired = kind == .simulator ? simulatorCapacity : extraCapacity[kind.rawValue, default: 0]
                    let actual = counts[kind, default: 0]
                    return repeatElement(kind, count: max(0, desired - actual))
                }
                if !missing.isEmpty {
                    let archiveResult: Result<PreparedArchive, any Error>
                    if let archive {
                        archiveResult = archive
                    } else {
                        do {
                            let download = try await client.runnerDownload(accessToken: token)
                            archiveResult = .success(PreparedArchive(
                                url: try await mac.prepareArchive(download), checksum: download.sha256Checksum
                            ))
                        } catch { archiveResult = .failure(error) }
                        archive = archiveResult
                    }
                    let prepared = try archiveResult.get()
                    // Issuing a native token rechecks visibility and fork policy after the download.
                    var registrationToken = try await client.registrationToken(repository: repository, accessToken: token)
                    var nextSlot = 1
                    do {
                        for (index, kind) in missing.enumerated() {
                            var labels = commonLabels
                            if kind == .simulator { labels.insert("xcode-runnerkit") }
                            else if inventory.environmentLabels != nil { labels = labels.filter { !RunnerEnvironment.isSimulatorLabel($0) } }
                            if !extraCapacity.isEmpty { labels.insert(kind.rawValue) }
                            try Task.checkCancellation()
                            let name: String
                            var replaceRegistration = false
                            while true {
                                let candidate = Self.runnerName(hostName: try await hostName(), repository: repository, slot: nextSlot)
                                nextSlot += 1
                                if let folder = inventory.folder(named: candidate),
                                   try canResumeInstallation(at: folder, repository: repository, remote: remote) {
                                    name = candidate
                                    replaceRegistration = try !folder.hasRegistration() && remote.contains(where: { $0.name == candidate })
                                    break
                                }
                                if !remote.contains(where: { $0.name == candidate }), !inventory.entryNames.contains(candidate) {
                                    name = candidate
                                    break
                                }
                            }
                            if index > 0 {
                                registrationToken = try await client.registrationToken(repository: repository, accessToken: token)
                            }
                            try await mac.install(InstallationRequest(
                                repository: repository, runnerName: name, archive: prepared.url,
                                sha256Checksum: prepared.checksum, registrationToken: registrationToken, labels: labels.sorted(),
                                replaceRegistration: replaceRegistration
                            ))
                        }
                    } catch {
                        problems.append(.failed(error.localizedDescription.replacingOccurrences(of: registrationToken, with: "[redacted]")))
                    }
                    // A failed installer can still have registered a runner. Preserve and report that partial result.
                    remote = try await client.listRunners(repository: repository, accessToken: token)
                    inventory = try await mac.runners()
                    let scan = Self.localRunners(in: inventory)
                    for problem in scan.problems where !problems.contains(problem) { problems.append(problem) }
                    local = try scan.runners.filter {
                        try $0.belongs(to: repository, remote: remote, resolvedRepositories: resolvedRepositories)
                    }
                    knownRunners = Self.managedRunners(local: local, remote: remote)
                    for runner in local where runner.job == nil {
                        if let registered = knownRunners.first(where: runner.matches) {
                            try await configureJobRunner(runner, repository: repository, labels: registered.labels.map { $0.name.lowercased() }.sorted(),
                                                         developerDirectory: developerDirectory)
                        }
                    }
                }
            } catch {
                problems.append(.failed(error.localizedDescription))
                if let error = error as? GitHubError, case .response(status: 401, message: _) = error {
                    authenticationError = error
                }
            }
            statuses.append(Self.status(repository: repository, capacity: capacity, runners: knownRunners, jobs: jobRunners, problems: problems))
        }
        // Once every runner has the list, the labels that left it are on no runner. A runner that this call could
        // not compare can still have one: its registration could not be read, or its repository was not reconciled.
        // If this record is not written, the next call finds nothing to change on the runners and writes it then.
        let hostedRunners = Set(initialLocal.filter { $0.isHosted && !$0.hasIndividualService }.map(\.name))
        if everyRunnerHasItsLabels, initialScan.problems.isEmpty, !installationsArePending,
           hostedRunners.isSubset(of: runnersWithTheirLabels), !retiredLabels.isEmpty {
            try? await mac.markLabelsApplied(macLabels.sorted())
        }

        for repository in unlinked {
            var remaining = 0
            var busyCount = 0
            // A registration that could not be read may be one of this repository's runners.
            var problems = initialScan.problems
            do {
                try Task.checkCancellation()
                // Old repository names were resolved from the first listing.
                _ = try snapshots[repository.id]?.get()
                // Provisioning can take long enough for an idle runner to start a job, so its state is listed again.
                let remote = try await client.listRunners(repository: repository, accessToken: token)
                var candidates: [(folder: RunnerFolder, name: String, registered: GitHubRunner?)] = []
                var individual = 0
                var manual = 0
                for runner in initialLocal {
                    do {
                        if runner.hasIndividualService || !runner.isHosted {
                            guard retained.contains(repository.id),
                                  try runner.belongs(to: repository, remote: remote, resolvedRepositories: resolvedRepositories) else { continue }
                            if runner.hasIndividualService { individual += 1 }
                            else if try runner.folder.incompleteInstallationOwner() != String(repository.id) { manual += 1 }
                        } else if let registered = remote.first(where: runner.matches),
                                  try runner.belongs(to: repository, remote: remote, resolvedRepositories: resolvedRepositories) {
                            candidates.append((runner.folder, runner.name, registered))
                        } else if try runner.job?.repositoryID == repository.id || runner.folder.unregisteringRepository() == String(repository.id) {
                            // GitHub removed the registration before the folder could be marked.
                            candidates.append((runner.folder, runner.name, nil))
                        }
                    } catch {
                        problems.append(.failed("Could not inspect \(runner.name): \(error.localizedDescription)"))
                        if let error = error as? GitHubError, case .response(status: 401, message: _) = error { authenticationError = error }
                    }
                }
                if individual > 0 { problems.append(.individualServices(count: individual)) }
                if manual > 0 { problems.append(.unhostedRegistrations(count: manual)) }
                // An installation that stopped before opting in to the service is also this repository's runner.
                for folder in inventory.folders {
                    do {
                        guard try !folder.isHosted(), try !folder.hasIndividualService(), try !folder.isRemoved(),
                              try folder.incompleteInstallationOwner() == String(repository.id) else { continue }
                        if try folder.hasRegistration() {
                            let registration = try folder.registration()
                            let name = registration.agentName ?? folder.name
                            candidates.append((folder, name, remote.first { $0.id == registration.agentId && $0.name == name }))
                        } else if let registered = remote.first(where: { $0.name == folder.name }) {
                            // The official runner registers remotely before saving its local .runner settings, so this
                            // installation's registration cannot be online. Another Mac with the same name can own one that is.
                            guard registered.status == "offline", !registered.busy else {
                                remaining += 1
                                problems.append(.failed("The incomplete runner \(registered.name) must be offline and idle before it can be removed. It was left unchanged."))
                                continue
                            }
                            candidates.append((folder, folder.name, registered))
                        } else {
                            candidates.append((folder, folder.name, nil))
                        }
                    } catch {
                        problems.append(.failed("Could not inspect \(folder.name): \(error.localizedDescription)"))
                    }
                }
                for candidate in candidates {
                    let jobName: String?
                    do { jobName = try candidate.folder.jobRegistration()?.name }
                    catch {
                        remaining += 1
                        problems.append(.failed("Could not inspect \(candidate.name): \(error.localizedDescription)"))
                        continue
                    }
                    if let jobName, remote.contains(where: { $0.name == jobName && $0.busy }) {
                        remaining += 1
                        busyCount += 1
                        continue
                    }
                    if candidate.registered != nil || jobName != nil {
                        guard candidate.registered?.busy != true else {
                            remaining += 1
                            busyCount += 1
                            continue
                        }
                        do {
                            guard try await mac.markUnregistering(candidate.folder.name, from: repository.id) else {
                                remaining += 1
                                busyCount += 1
                                continue
                            }
                        } catch {
                            remaining += 1
                            problems.append(.failed("Could not stop \(candidate.name): \(error.localizedDescription)"))
                            continue
                        }
                        do {
                            try await retireLegacyScaleSet(in: candidate.folder, repository: repository, token: token)
                            if let registered = candidate.registered {
                                try await client.removeRunner(registered.id, from: repository, accessToken: token)
                            }
                        } catch GitHubError.response(status: 422, message: _) {
                            // GitHub refuses to remove a runner that started a job after the listing.
                            remaining += 1
                            busyCount += 1
                            continue
                        } catch {
                            remaining += 1
                            problems.append(.failed("Could not remove \(candidate.name) from GitHub: \(error.localizedDescription)"))
                            if let error = error as? GitHubError, case .response(status: 401, message: _) = error {
                                authenticationError = error
                            }
                            continue
                        }
                    }
                    do {
                        try await mac.markRemoved(candidate.folder.name)
                    } catch {
                        remaining += 1
                        problems.append(.failed("Could not stop \(candidate.name): \(error.localizedDescription)"))
                    }
                }
            } catch {
                problems.append(.failed(error.localizedDescription))
                if let error = error as? GitHubError, case .response(status: 401, message: _) = error {
                    authenticationError = error
                }
            }
            statuses.append(Self.removalStatus(
                repository: repository, remaining: remaining, busyCount: busyCount, problems: problems
            ))
        }
        if let authenticationError {
            throw RunnerProvisioningAuthenticationFailure(statuses: statuses, underlyingError: authenticationError)
        }
        return statuses
    }

    private func retireLegacyScaleSet(in folder: RunnerFolder, repository: GitHubRepository, token: String) async throws {
        guard let job = try folder.jobRegistration(), job.repositoryID == repository.id, job.managerIntake != true else { return }
        try await client.removeJobScaleSet(job.name, in: repository, accessToken: token)
        try await mac.didRetireScaleSet(job.name, in: folder.name)
    }

    private func configureJobRunner(_ runner: LocalRunner, repository: GitHubRepository, labels: [String], developerDirectory: String?) async throws {
        let directory = labels.contains(where: RunnerEnvironment.requiresSelectedXcode) ? developerDirectory : nil
        let needsWorkload = runner.job?.workloadLabel == nil && labels.contains { RunnerWorkload(rawValue: $0) != nil }
        if runner.job?.labels != labels || runner.job?.developerDirectory != directory || needsWorkload {
            try await mac.configureJobRunner(runner.folder.name, repositoryID: repository.id, labels: labels, developerDirectory: directory)
        }
    }

    private func canResumeInstallation(
        at runner: RunnerFolder, repository: GitHubRepository, remote: [GitHubRunner]
    ) throws -> Bool {
        // A folder that the service is about to delete cannot hold a new registration.
        guard try !runner.isHosted(), try !runner.hasIndividualService(), try !runner.isRemoved(),
              try runner.incompleteInstallationOwner() == String(repository.id) else { return false }
        if try runner.hasRegistration() {
            let registration = try runner.registration()
            let name = registration.agentName ?? runner.name
            guard name == runner.name, remote.contains(where: { $0.id == registration.agentId && $0.name == name }) else {
                throw ProvisioningError("The incomplete registration at \(runner.path) could not be matched to this repository on GitHub. It was left unchanged.")
            }
        } else if let registered = remote.first(where: { $0.name == runner.name }) {
            // The official runner registers remotely before saving its local .runner settings.
            guard registered.status == "offline", !registered.busy else {
                throw ProvisioningError("The incomplete runner \(registered.name) must be offline and idle before its registration can be recovered. It was left unchanged.")
            }
        }
        return true
    }

    private static func localRunners(in inventory: RunnerInventory) -> (runners: [LocalRunner], problems: [RunnerProvisioningProblem]) {
        var runners: [LocalRunner] = []
        // An entry whose type cannot be read is reported for that runner alone.
        var problems: [RunnerProvisioningProblem] = inventory.unreadable.map {
            .unreadableRegistration(path: $0.registrationFile, reason: $0.reason)
        }
        for runner in inventory.folders {
            do {
                // Keep the folder until XcodeHomeRunner stops the runner service.
                guard try runner.hasRegistration(), try !runner.isRemoved() else { continue }
                let registration = try runner.registration()
                runners.append(LocalRunner(
                    folder: runner, name: registration.agentName ?? runner.name, registration: registration,
                    job: try runner.jobRegistration(), hasIndividualService: try runner.hasIndividualService(), isHosted: try runner.isHosted()
                ))
            } catch {
                problems.append(.unreadableRegistration(path: runner.registrationFile, reason: error.localizedDescription))
            }
        }
        return (runners, problems)
    }

    private static func managedRunners(local: [LocalRunner], remote: [GitHubRunner]) -> [GitHubRunner] {
        let hosted = local.filter { $0.isHosted && !$0.hasIndividualService }
        return hosted.compactMap { local in
            if let registered = remote.first(where: local.matches) { return registered }
            guard let job = local.job else { return nil }
            return GitHubRunner(id: local.registration.agentId, name: local.name, status: "offline", busy: false,
                                labels: job.labels.map(GitHubRunnerLabel.init))
        }
    }

    private static func commonCustomLabels(of runners: [GitHubRunner]) -> [String] {
        let labelSets = runners.map(customLabels)
        guard let first = labelSets.first else { return [] }
        return labelSets.dropFirst().reduce(first) { $0.intersection($1) }.sorted()
    }

    /// The labels that a runner has besides those that GitHub sets itself.
    private static func customLabels(of runner: GitHubRunner) -> Set<String> {
        let defaults: Set<String> = ["self-hosted", "macos", "arm64"]
        return Set(runner.labels.map { $0.name.lowercased() }.filter { !defaults.contains($0) })
    }

    private static func status(
        repository: GitHubRepository, capacity: Int, runners: [GitHubRunner], jobs: [GitHubRunner] = [], problems: [RunnerProvisioningProblem]
    ) -> RepositoryRunnerStatus {
        RepositoryRunnerStatus(
            repository: repository, desiredCount: capacity, registeredCount: runners.count,
            onlineCount: (runners + jobs).count(where: { $0.status == "online" }), busyCount: (runners + jobs).count(where: \.busy),
            excessCount: max(0, runners.count - capacity), problems: problems
        )
    }

    private static func removalStatus(
        repository: GitHubRepository, remaining: Int = 0, busyCount: Int = 0, problems: [RunnerProvisioningProblem]
    ) -> RepositoryRunnerStatus {
        RepositoryRunnerStatus(
            repository: repository, desiredCount: 0, registeredCount: remaining, onlineCount: 0, busyCount: busyCount,
            excessCount: 0, problems: problems, isUnlinked: true
        )
    }

    static func runnerName(hostName: String, repository: GitHubRepository, slot: Int) -> String {
        func component(_ text: String) -> String {
            String(text.lowercased().map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "-" }.prefix(24))
        }
        let identity = hostName + "/" + repository.fullName
        let hash = SHA256.hash(data: Data(identity.utf8)).prefix(6).map { String(format: "%02x", $0) }.joined()
        let repositoryName = repository.fullName.split(separator: "/").last.map(String.init) ?? repository.fullName
        return "xcrk-\(component(hostName))-\(component(repositoryName))-\(hash)-\(slot)"
    }

    static func verifyArchive(at url: URL, checksum: String) throws {
        let actual = SHA256.hash(data: try Data(contentsOf: url, options: .mappedIfSafe))
            .map { String(format: "%02x", $0) }.joined()
        guard actual == checksum.lowercased() else {
            throw ProvisioningError("The official runner archive did not match its published SHA-256 checksum.")
        }
    }

    private static func downloadArchive(_ download: GitHubRunnerDownload, installation: HostInstallation) async throws -> URL {
        let manager = FileManager.default
        let directory = installation.hostRoot.appending(path: "Downloads")
        try manager.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let archive = directory.appending(path: download.filename)
        if manager.fileExists(atPath: archive.path(percentEncoded: false)) {
            do {
                try verifyArchive(at: archive, checksum: download.sha256Checksum)
                return archive
            } catch is ProvisioningError {
                try manager.removeItem(at: archive)
            }
        }
        let (temporary, response) = try await URLSession.shared.download(from: download.downloadURL)
        do {
            guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
                throw ProvisioningError("Could not download the official runner archive.")
            }
            try verifyArchive(at: temporary, checksum: download.sha256Checksum)
            try manager.moveItem(at: temporary, to: archive)
            return archive
        } catch {
            do { try manager.removeItem(at: temporary) }
            catch let cleanupError {
                throw ProvisioningError("\(error.localizedDescription) The temporary download could not be removed: \(cleanupError.localizedDescription)")
            }
            throw error
        }
    }

    private static func runInstaller(
        _ request: InstallationRequest, installerURL: URL, installation: HostInstallation
    ) async throws {
        var options = Subprocess.PlatformOptions()
        options.createSession = true
        // Installer descendants inherit the storage lock and must leave with their parent on cancellation.
        options.teardownSequence = [
            .send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero),
        ]
        let result = try await Subprocess.run(
            .path("/bin/bash"),
            arguments: .init([
                installerURL.path(percentEncoded: false), request.repository.fullName, request.runnerName, request.archive.path(percentEncoded: false),
                request.labels.joined(separator: ","), request.sha256Checksum,
            ]),
            environment: .inherit.updating([
                "HOME": installation.homeDirectory.path(percentEncoded: false),
                "XCODE_RUNNER_INSTALLATION_REPOSITORY_ID": String(request.repository.id),
                "XCODE_RUNNER_REPLACE_REGISTRATION": request.replaceRegistration ? "1" : "0",
            ]),
            platformOptions: options,
            input: .string(request.registrationToken + "\n"),
            output: .string(limit: 1_048_576), error: .string(limit: 1_048_576)
        )
        guard result.terminationStatus.isSuccess else {
            let details = (result.standardError + "\n" + result.standardOutput)
                .replacingOccurrences(of: request.registrationToken, with: "[redacted]")
            throw ProvisioningError("Could not install \(request.runnerName): \(details)")
        }
    }
}
