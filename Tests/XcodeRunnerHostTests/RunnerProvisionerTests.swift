import Darwin
import Foundation
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
@testable import XcodeRunnerHostApp

@Suite(.timeLimit(.minutes(1)))
struct RunnerProvisionerTests {
    private let firstRepository = GitHubRepository(id: 1, fullName: "example/First")
    private let secondRepository = GitHubRepository(id: 2, fullName: "example/Second")

    private actor Client: RunnerProvisioningClient {
        let installation: HostInstallation
        var remote: [Int: [GitHubRunner]] = [:]
        var installations: [RunnerProvisioner.InstallationRequest] = []
        var tokenRequests = 0
        var archiveRequests = 0
        var archivePreparations = 0
        var runnerListRequests: [Int] = []
        var failedRepository: Int?
        var failingInstallation: Int?
        var failAfterRegistration = false
        var repositoryResolutions: [String: Result<GitHubRepository, any Error>] = [:]
        var repositoryLookups: [String] = []
        var pendingInstallationFailures = 0
        var failBeforeOptIn = false
        var failBeforeLocalSettings = false
        var removals: [Int] = []
        var failingRemoval: Int?
        var jobStartedDuringInstallation: (id: Int, repository: GitHubRepository)?
        var folderLockedAfterRemoval: Int?
        var jobStartedBeforeRemoval: Int?
        var labelChanges: [Int: [String]] = [:]
        var failsLabelChanges = false
        private var nextIdentifier = 100

        init(installation: HostInstallation) { self.installation = installation }

        func resolveRepository(_ fullName: String, as result: Result<GitHubRepository, any Error>) {
            repositoryResolutions[fullName.lowercased()] = result
        }

        func repository(fullName: String, accessToken: String) throws -> GitHubRepository {
            repositoryLookups.append(fullName)
            guard let result = repositoryResolutions[fullName.lowercased()] else {
                throw GitHubError.response(status: 404, message: "Repository not found.")
            }
            return try result.get()
        }

        func configureFailure(repository: Int? = nil, installation: Int? = nil, afterRegistration: Bool = false) {
            failedRepository = repository
            failingInstallation = installation
            failAfterRegistration = afterRegistration
        }

        func configurePendingFailures(
            count: Int, afterRegistration: Bool = false, beforeLocalSettings: Bool = false
        ) {
            pendingInstallationFailures = count
            failBeforeOptIn = afterRegistration
            failBeforeLocalSettings = beforeLocalSettings
        }

        var forkPolicyAllowsRegistration = true
        func allowForkRegistration(_ allowed: Bool) { forkPolicyAllowsRegistration = allowed }
        func requireForkApproval(for repository: GitHubRepository, accessToken: String) throws {
            if !forkPolicyAllowsRegistration { throw TestFailure("Fork workflows require approval.") }
        }

        func listRunners(repository: GitHubRepository, accessToken: String) throws -> [GitHubRunner] {
            runnerListRequests.append(repository.id)
            if failedRepository == repository.id { throw TestFailure("Repository access denied.") }
            return remote[repository.id, default: []]
        }

        private(set) var removedJobSets: [String] = []
        func removeJobScaleSet(_ name: String, in repository: GitHubRepository, accessToken: String) throws {
            removedJobSets.append(name)
        }

        func removeRunner(_ id: Int, from repository: GitHubRepository, accessToken: String) throws {
            if failingRemoval == id { throw TestFailure("Runner removal failed.") }
            if jobStartedBeforeRemoval == id {
                setBusy(true, of: id, in: repository)
                throw GitHubError.response(status: 422, message: "Bad request - Runner is still running a job")
            }
            if folderLockedAfterRemoval == id, let name = remote[repository.id]?.first(where: { $0.id == id })?.name {
                try FileManager.default.setAttributes(
                    [.posixPermissions: 0o500], ofItemAtPath: try installation.runnersRoot().appending(path: name).path(percentEncoded: false)
                )
            }
            removals.append(id)
            remote[repository.id]?.removeAll { $0.id == id }
        }

        func setCustomLabels(_ labels: [String], ofRunner id: Int, in repository: GitHubRepository, accessToken: String) throws {
            if failsLabelChanges { throw TestFailure("Label change failed.") }
            labelChanges[id] = labels
            guard let index = remote[repository.id]?.firstIndex(where: { $0.id == id }), let runner = remote[repository.id]?[index] else { return }
            remote[repository.id]?[index] = GitHubRunner(
                id: runner.id, name: runner.name, status: runner.status, busy: runner.busy,
                labels: (["self-hosted", "macOS", "ARM64"] + labels).map { GitHubRunnerLabel(name: $0) }
            )
        }

        func failLabelChanges(_ fails: Bool) { failsLabelChanges = fails }

        func customLabels(of id: Int, in repository: GitHubRepository) -> [String] {
            (remote[repository.id]?.first { $0.id == id }?.labels.map(\.name) ?? []).filter { !["self-hosted", "macOS", "ARM64"].contains($0) }
        }

        func failRemoval(of id: Int?) { failingRemoval = id }

        func lockFolderAfterRemoval(of id: Int) { folderLockedAfterRemoval = id }

        func finishJob(of id: Int, in repository: GitHubRepository) { setBusy(false, of: id, in: repository) }

        func startJobDuringInstallation(of id: Int, in repository: GitHubRepository) {
            jobStartedDuringInstallation = (id, repository)
        }

        func startJobBeforeRemoval(of id: Int) { jobStartedBeforeRemoval = id }

        private func setBusy(_ busy: Bool, of id: Int, in repository: GitHubRepository) {
            guard let index = remote[repository.id]?.firstIndex(where: { $0.id == id }), let runner = remote[repository.id]?[index] else { return }
            remote[repository.id]?[index] = GitHubRunner(id: runner.id, name: runner.name, status: runner.status, busy: busy, labels: runner.labels)
        }

        func registrationToken(repository: GitHubRepository, accessToken: String) throws -> String {
            tokenRequests += 1
            return "short-lived-registration-token"
        }

        func runnerDownload(accessToken: String) throws -> GitHubRunnerDownload {
            archiveRequests += 1
            return GitHubRunnerDownload(
                filename: "actions-runner-osx-arm64-test.tar.gz",
                downloadURL: URL(string: "https://example.invalid/runner.tar.gz")!,
                sha256Checksum: "test-checksum"
            )
        }

        func prepareArchive(_ download: GitHubRunnerDownload) -> URL {
            archivePreparations += 1
            return installation.homeDirectory.appending(path: "verified-runner.tar.gz")
        }

        func addRunner(
            repository: GitHubRepository, identifier: Int, name: String, hosted: Bool = true,
            individualService: Bool = false, online: Bool = true, busy: Bool = false,
            localRepository: GitHubRepository? = nil, localIdentifier: Int? = nil,
            labels: [String] = ["self-hosted", "macOS", "ARM64", "xcode-runnerkit"]
        ) throws {
            remote[repository.id, default: []].append(GitHubRunner(
                id: identifier, name: name, status: online ? "online" : "offline", busy: busy,
                labels: labels.map { GitHubRunnerLabel(name: $0) }
            ))
            let directory = try installation.runnersRoot().appending(path: name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let metadata: [String: Any] = [
                "agentId": localIdentifier ?? identifier,
                "agentName": name,
                "gitHubUrl": "https://github.com/\((localRepository ?? repository).fullName)",
            ]
            try JSONSerialization.data(withJSONObject: metadata).write(to: directory.appending(path: ".runner"))
            if hosted { try Data().write(to: directory.appending(path: ".xcode-runner-host")) }
            if individualService { try Data().write(to: directory.appending(path: ".service")) }
        }

        func addRemoteRunner(
            repository: GitHubRepository, identifier: Int, name: String, online: Bool = true, busy: Bool = true
        ) {
            remote[repository.id, default: []].append(GitHubRunner(
                id: identifier, name: name, status: online ? "online" : "offline", busy: busy, labels: []
            ))
        }

        func install(_ request: RunnerProvisioner.InstallationRequest) throws {
            installations.append(request)
            if let job = jobStartedDuringInstallation { setBusy(true, of: job.id, in: job.repository) }
            let directory = try installation.runnersRoot().appending(path: request.runnerName)
            let owner = directory.appending(path: ".xcode-runner-installation")
            if pendingInstallationFailures > 0 {
                pendingInstallationFailures -= 1
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try String(request.repository.id).write(to: owner, atomically: true, encoding: .utf8)
                if failBeforeOptIn {
                    try addRunner(
                        repository: request.repository, identifier: nextIdentifier, name: request.runnerName, hosted: false
                    )
                    nextIdentifier += 1
                } else if failBeforeLocalSettings {
                    addRemoteRunner(
                        repository: request.repository, identifier: nextIdentifier, name: request.runnerName,
                        online: false, busy: false
                    )
                    nextIdentifier += 1
                } else {
                    try Data("extracted runner archive".utf8).write(to: directory.appending(path: "config.sh"))
                }
                throw TestFailure("Installation was interrupted.")
            }
            if FileManager.default.fileExists(atPath: owner.path(percentEncoded: false)),
               FileManager.default.fileExists(atPath: directory.appending(path: ".runner").path(percentEncoded: false)) {
                try Data().write(to: directory.appending(path: ".xcode-runner-host"))
                try FileManager.default.removeItem(at: owner)
                return
            }
            let shouldFail = installations.count == failingInstallation
            if shouldFail && !failAfterRegistration { throw TestFailure("Installation failed: \(request.registrationToken)") }
            var identifier = nextIdentifier
            if request.replaceRegistration {
                identifier = remote[request.repository.id, default: []].first(where: { $0.name == request.runnerName })?.id ?? identifier
                remote[request.repository.id, default: []].removeAll { $0.name == request.runnerName }
            }
            defer { nextIdentifier += 1 }
            try addRunner(
                repository: request.repository, identifier: identifier, name: request.runnerName,
                labels: ["self-hosted", "macOS", "ARM64"] + request.labels
            )
            if shouldFail { throw TestFailure("Installation failed after registration.") }
            if FileManager.default.fileExists(atPath: owner.path(percentEncoded: false)) {
                try FileManager.default.removeItem(at: owner)
            }
        }
    }

    private struct TestFailure: LocalizedError {
        let message: String
        init(_ message: String) { self.message = message }
        var errorDescription: String? { message }
    }

    private func fixture(
        reservations: GitHubJobReservations = .init(), environment: RunnerEnvironment.Detection = .init(labels: [])
    ) throws -> (root: URL, client: Client, provisioner: RunnerProvisioner) {
        let root = URL.temporaryDirectory.appending(path: "Runner provisioning \(UUID().uuidString)")
        let installation = HostInstallation(homeDirectory: root)
        let client = Client(installation: installation)
        return (root, client, RunnerProvisioner(
            installation: installation, installerURL: root.appending(path: "unused-installer.sh"), reservations: reservations, client: client,
            detectEnvironment: { _ in environment }, hostName: "CI Mac", prepareArchive: { await client.prepareArchive($0) },
            installRunner: { try await client.install($0) }
        ))
    }

    @Test func existingManagedRunnersAreAdoptedAndOnlyMissingListenersAreInstalled() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: firstRepository, identifier: 1, name: "existing", busy: true)
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 3, token: "access-token")
        let status = try #require(statuses.first)
        #expect(status.registeredCount == 3)
        #expect(status.onlineCount == 3)
        #expect(status.busyCount == 1)
        #expect(status.errorMessage == nil)
        #expect(await client.installations.count == 2)
        #expect(await client.tokenRequests == 2)
        let repeated = try await provisioner.reconcile(repositories: [firstRepository], capacity: 3, token: "access-token")
        #expect(repeated.first?.registeredCount == 3)
        #expect(await client.installations.count == 2)
    }

    @Test func unusedRunnerFilesDoNotHideAnExistingRunner() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: firstRepository, identifier: 1, name: "existing")
        // Provisioning reads only the runner ID, name, and repository URL, and a runner's installation marker
        // is not read.
        let folder = try HostInstallation(homeDirectory: root).runnersRoot().appending(path: "existing")
        let metadata = folder.appending(path: ".runner")
        var registration = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: metadata)) as? [String: Any])
        registration["workFolder"] = 1
        try JSONSerialization.data(withJSONObject: registration).write(to: metadata)
        try Data([0xFF]).write(to: folder.appending(path: ".xcode-runner-installation"))
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(statuses.first?.registeredCount == 1)
        #expect(statuses.first?.errorMessage == nil)
        #expect(await client.installations.isEmpty)
    }

    @Test func eachRepositoryReceivesTheSharedCapacityAndArchiveIsPreparedOnce() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let statuses = try await provisioner.reconcile(
            repositories: [firstRepository, secondRepository], capacity: 2, token: "access-token"
        )
        #expect(statuses.map(\.registeredCount) == [2, 2])
        #expect(await client.installations.count == 4)
        #expect(await client.archiveRequests == 1)
        #expect(await client.archivePreparations == 1)
        #expect(await client.tokenRequests == 4)
    }

    @Test func malformedUnselectedRegistrationIsReportedWithoutBlockingSelectedRepositories() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appending(path: "Library/XcodeRunnerKit/runners/unselected-malformed")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let metadata = directory.appending(path: ".runner")
        let malformed = Data(#"{"agentId":"#.utf8)
        try malformed.write(to: metadata)
        let statuses = try await provisioner.reconcile(
            repositories: [firstRepository, secondRepository], capacity: 1, token: "access-token"
        )
        #expect(statuses.map(\.registeredCount) == [1, 1])
        #expect(Set(await client.runnerListRequests) == Set([firstRepository.id, secondRepository.id]))
        for status in statuses {
            let message = try #require(status.errorMessage)
            #expect(message.components(separatedBy: metadata.path(percentEncoded: false)).count == 2)
        }
        #expect(try Data(contentsOf: metadata) == malformed)
    }

    @Test func malformedOwnedPendingRegistrationStopsOnlyItsRepository() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = RunnerProvisioner.runnerName(hostName: "CI Mac", repository: firstRepository, slot: 1)
        let directory = root.appending(path: "Library/XcodeRunnerKit/runners/\(name)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try String(firstRepository.id).write(
            to: directory.appending(path: ".xcode-runner-installation"), atomically: true, encoding: .utf8
        )
        let metadata = directory.appending(path: ".runner")
        let malformed = Data(#"{"agentId":"#.utf8)
        try malformed.write(to: metadata)
        let statuses = try await provisioner.reconcile(
            repositories: [firstRepository, secondRepository], capacity: 1, token: "access-token"
        )
        #expect(statuses.map(\.registeredCount) == [0, 1])
        #expect(await client.installations.map(\.repository.id) == [secondRepository.id])
        #expect(statuses.allSatisfy { $0.errorMessage?.contains(metadata.path(percentEncoded: false)) == true })
        #expect(try Data(contentsOf: metadata) == malformed)
    }

    @Test func runnerLabelsAreInheritedAndSharedWithNewRepositories() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(
            repository: firstRepository, identifier: 1, name: "existing-first",
            labels: ["self-hosted", "macOS", "ARM64", "ci-host", "xcode-runnerkit", PublicRunnerStatus.label, "ci-interactive"]
        )
        try await client.addRunner(
            repository: firstRepository, identifier: 2, name: "existing-second",
            labels: ["self-hosted", "macOS", "ARM64", "ci-host", "xcode-runnerkit", PublicRunnerStatus.label, "ci-batch"]
        )
        _ = try await provisioner.reconcile(repositories: [firstRepository, secondRepository], capacity: 3, token: "access-token")
        let requests = await client.installations
        #expect(requests.count == 4)
        #expect(requests.allSatisfy { $0.labels == ["ci-host", "xcode-runnerkit"] })
    }

    @Test func aMacsLabelsGoOnItsRunnersAndLeaveThemWithItsList() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try await client.addRunner(
            repository: firstRepository, identifier: 1, name: "existing",
            labels: ["self-hosted", "macOS", "ARM64", "ci-host", "xcode-runnerkit"]
        )
        try installation.saveRunnerLabels(["fast"])
        _ = try await provisioner.reconcile(repositories: [firstRepository], capacity: 2, token: "access-token")
        // The existing runner keeps the label that someone gave it, and the new one is registered with the same.
        #expect(await client.customLabels(of: 1, in: firstRepository) == ["ci-host", "fast", "xcode-runnerkit"])
        #expect(await client.installations.map(\.labels) == [["ci-host", "fast", "xcode-runnerkit"]])
        #expect(try installation.appliedRunnerLabels() == ["fast"])

        // A label that left the list stays recorded until every runner lost it.
        try installation.saveRunnerLabels(["metal"])
        await client.failLabelChanges(true)
        let failed = try await provisioner.reconcile(repositories: [firstRepository], capacity: 2, token: "access-token")
        #expect(failed.first?.errorMessage == "Label change failed.")
        #expect(try installation.appliedRunnerLabels() == ["fast", "metal"])
        await client.failLabelChanges(false)
        let changed = try await provisioner.reconcile(repositories: [firstRepository], capacity: 2, token: "access-token")
        #expect(changed.first?.errorMessage == nil)
        #expect(await client.customLabels(of: 1, in: firstRepository) == ["ci-host", "metal", "xcode-runnerkit"])
        #expect(await client.customLabels(of: 100, in: firstRepository) == ["ci-host", "metal", "xcode-runnerkit"])
        #expect(try installation.appliedRunnerLabels() == ["metal"])

        // Runners that have the list are left alone.
        let changes = await client.labelChanges
        _ = try await provisioner.reconcile(repositories: [firstRepository], capacity: 2, token: "access-token")
        #expect(await client.labelChanges == changes)
    }

    @Test func missingForkApprovalKeepsExistingRunnersAndStopsNewRegistrations() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: firstRepository, identifier: 1, name: "existing")
        await client.allowForkRegistration(false)
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 2, token: "access-token")
        let status = try #require(statuses.first)
        #expect(status.registeredCount == 1)
        #expect(status.errorMessage == "Fork workflows require approval.")
        #expect(await client.installations.isEmpty)
    }

    @Test func decreasingCapacityPreservesBusyAndIdleListeners() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: firstRepository, identifier: 1, name: "busy", busy: true)
        try await client.addRunner(repository: firstRepository, identifier: 2, name: "idle")
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        let status = try #require(statuses.first)
        #expect(status.registeredCount == 2)
        #expect(status.excessCount == 1)
        #expect(status.busyCount == 1)
        #expect(await client.installations.isEmpty)
        #expect(await client.archiveRequests == 0)
        for name in ["busy", "idle"] {
            #expect(FileManager.default.fileExists(atPath: root.appending(path: "Library/XcodeRunnerKit/runners/\(name)/.runner").path(percentEncoded: false)))
        }
    }

    @Test func remoteRunnersOnOtherMacsAndUnmatchedLocalIdentifiersDoNotReduceTheTarget() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await client.addRemoteRunner(repository: firstRepository, identifier: 1, name: "other-host")
        try await client.addRunner(
            repository: firstRepository, identifier: 2, name: "unmatched-local-id", localIdentifier: 3
        )
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(statuses.first?.registeredCount == 1)
        #expect(await client.installations.count == 1)
    }

    @Test func renamedRepositoryKeepsItsLocalRunnersAndResolvesTheOldNameOnce() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let renamed = GitHubRepository(id: firstRepository.id, fullName: "example/Renamed")
        try await client.addRunner(repository: renamed, identifier: 1, name: "existing-first", localRepository: firstRepository)
        try await client.addRunner(repository: renamed, identifier: 2, name: "existing-second", localRepository: firstRepository)
        await client.resolveRepository(firstRepository.fullName, as: .success(renamed))
        let statuses = try await provisioner.reconcile(repositories: [renamed], capacity: 2, token: "access-token")
        #expect(statuses.first?.registeredCount == 2)
        #expect(statuses.first?.errorMessage == nil)
        #expect(await client.installations.isEmpty)
        #expect(await client.repositoryLookups == [firstRepository.fullName])
        #expect(await client.archiveRequests == 0)
    }

    @Test func matchingRunnerIDAndNameInAnotherRepositoryDoNotEstablishOwnership() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let renamed = GitHubRepository(id: firstRepository.id, fullName: "example/Renamed")
        try await client.addRunner(repository: renamed, identifier: 1, name: "existing", localRepository: firstRepository)
        await client.addRemoteRunner(repository: secondRepository, identifier: 1, name: "existing")
        await client.resolveRepository(firstRepository.fullName, as: .success(renamed))
        let statuses = try await provisioner.reconcile(repositories: [renamed, secondRepository], capacity: 1, token: "access-token")
        #expect(statuses.map(\.registeredCount) == [1, 1])
        let installed = await client.installations
        #expect(installed.count == 1)
        #expect(installed.first?.repository.id == secondRepository.id)
        #expect(await client.repositoryLookups == [firstRepository.fullName])
    }

    @Test func repositoryLookupFailureDoesNotCreateDuplicateRunners() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let renamed = GitHubRepository(id: firstRepository.id, fullName: "example/Renamed")
        try await client.addRunner(repository: renamed, identifier: 1, name: "existing", localRepository: firstRepository)
        await client.resolveRepository(firstRepository.fullName, as: .failure(URLError(.networkConnectionLost)))
        let statuses = try await provisioner.reconcile(repositories: [renamed], capacity: 1, token: "access-token")
        #expect(statuses.first?.errorMessage != nil)
        #expect(await client.installations.isEmpty)
        #expect(await client.archiveRequests == 0)
    }

    @Test func nativeRoutingUsesTheSelectedXcodeAndAvailableSimulatorRuntimes() async throws {
        let selected = try #require(try await RunnerEnvironment.selectedXcode(selection: nil, includeRuntimes: false))
        let developer = URL(filePath: selected.developerDirectory)
        let app = developer.deletingLastPathComponent().deletingLastPathComponent()
        let selection = app.appending(path: "Contents/..").path(percentEncoded: false)
        let xcode = try #require(try await RunnerEnvironment.selectedXcode(selection: selection, includeRuntimes: true))
        #expect(xcode.version == selected.version)
        #expect(xcode.developerDirectory == selected.developerDirectory)
        #expect(xcode.runtimeError == nil)
        let runtimes = try await SimulatorTool(managingRuntimesAt: developer).installedRuntimes()
        let available = runtimes.filter(\.isAvailable)
        #expect(Set(xcode.runtimes.map(\.identifier)) == Set(available.map(\.identifier)))
        for runtime in xcode.runtimes {
            #expect(available.contains { $0.identifier == runtime.identifier && $0.version == runtime.version })
        }
    }

    @MainActor @Test func inventoryRestoresRoutingEvenWhenTheRegistrationDidNotChange() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let developer = root.appending(path: "Xcode.app/Contents/Developer")
        let tools = developer.appending(path: "usr/bin")
        try FileManager.default.createDirectory(at: tools, withIntermediateDirectories: true)
        try PropertyListEncoder().encode(["CFBundleShortVersionString": "27.2"])
            .write(to: developer.deletingLastPathComponent().appending(path: "version.plist"))
        let tool = tools.appending(path: "xcodebuild")
        let executable = Data("#!/bin/sh\nexit 0\n".utf8)
        try executable.write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tool.path)
        _ = try installation.saveDeveloperDirectory(developer)
        let host = HostSettingsModel(installation: installation)
        func inventory() async throws -> RunnerEnvironment.Detection {
            guard case .runners = await host.github.answer(.inventory) else { throw HostLinkError.unexpectedReply }
            return try #require(host.runnerEnvironment)
        }
        let initial = try await inventory()
        let directory = try #require(initial.developerDirectory)
        let registered = Set(initial.labels.filter(RunnerEnvironment.requiresSelectedXcode))
        #expect(registered == ["xcode-27", "xcode-27.2"])
        #expect(initial.runtimeError != nil)

        // A partially installed Xcode loses its labels at connection time, between inventory reads.
        for incomplete in ["#", "#!/missing/interpreter\n"] {
            try Data(incomplete.utf8).write(to: tool)
            #expect(try await RunnerEnvironment.probeXcode(in: directory, includeRuntimes: false) == nil)
        }
        #expect(!initial.changesRouting(since: initial, directory: directory, registered: registered, advertised: []))
        try executable.write(to: tool)
        let restored = try await inventory()
        #expect(restored.changesRouting(since: initial, directory: directory, registered: registered, advertised: []))
        #expect(!restored.changesRouting(since: initial, directory: directory, registered: registered, advertised: registered))
    }

    @Test func registersMacOSWorkloadsSeparatelyFromExistingSimulatorRunners() async throws {
        let detected = RunnerEnvironment.labels(macOS: .init(majorVersion: 27, minorVersion: 2, patchVersion: 1),
            selected: "27.2", installed: ["26.6", "27.2"], runtimes: [
                .init(identifier: "com.apple.CoreSimulator.SimRuntime.iOS-27-2", version: "27.2", isAvailable: true),
                .init(identifier: "com.apple.CoreSimulator.SimRuntime.iOS-26-5", version: "26.5", isAvailable: false),
            ])
        let developerDirectory = "/Applications/Xcode.app/Contents/Developer"
        let (root, client, provisioner) = try fixture(environment: .init(labels: detected.sorted(), developerDirectory: developerDirectory))
        defer { try? FileManager.default.removeItem(at: root) }
        let base = HostExecutionPool(directory: HostInstallation(homeDirectory: root).poolDirectory)
        try await client.addRunner(repository: firstRepository, identifier: 1, name: "existing",
                                   labels: ["self-hosted", "macOS", "ARM64", "xcode-runnerkit", "ios-simulator-26.5", "xcode-26.6"])
        // A custom Mac label saved before workload routing must not move legacy Simulator jobs into the check queue.
        try HostInstallation(homeDirectory: root).saveRunnerLabels([RunnerWorkload.checks.rawValue])
        _ = try await base.configureHosted(.init(maximumConcurrentJobs: 1, macOSJobs: 1, checkJobs: 3))
        let first = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "token")
        #expect(first.first?.registeredCount == 5 && first.first?.desiredCount == 5)
        _ = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "token")
        let requests = await client.installations
        #expect(requests.count(where: { $0.labels.contains(RunnerWorkload.checks.rawValue) }) == 3)
        #expect(requests.count(where: { $0.labels.contains(RunnerWorkload.macOS.rawValue) }) == 1)
        #expect(requests.allSatisfy { !$0.labels.contains("xcode-runnerkit") && !$0.labels.contains("ios-simulator-27.2") })
        #expect(requests.allSatisfy { Set(["macos-27", "macos-27.2.1", "xcode-27.2", "xcode-installed-26.6"]).isSubset(of: $0.labels) })
        #expect(detected.contains("com.apple.coresimulator.simruntime.ios-27-2"))
        #expect(!detected.contains("xcode-26.6") && !detected.contains("ios-simulator-26.5"))
        let simulator = await client.customLabels(of: 1, in: firstRepository)
        #expect(simulator.contains("ios-simulator-27.2") && !simulator.contains("ios-simulator-26.5") && !simulator.contains("xcode-26.6"))
        let registrations = try HostInstallation(homeDirectory: root).runnerDirectories().directories
        for runner in registrations {
            let job = try #require(try runner.jobRegistration())
            #expect(job.developerDirectory == developerDirectory)
        }
    }

    @MainActor @Test func oneFreeSlotIsOfferedToOneRepositoryAtATime() {
        let capacity = GitHubJobCapacity()
        let listeners = [1: ["first-a", "first-b"], 2: ["second"]]
        let now = ContinuousClock.now
        capacity.update(listening: listeners, freeSlots: 1, now: now)
        #expect(capacity.offered == ["first-a"])
        capacity.update(listening: listeners, freeSlots: 1, now: now.advanced(by: .seconds(10)))
        #expect(capacity.offered == ["second"])
        capacity.update(listening: listeners, freeSlots: 0, now: now.advanced(by: .seconds(11)))
        #expect(capacity.offered.isEmpty)
    }

    @MainActor @Test(arguments: [403, 404])
    func queuePermissionDenialBacksOffAndRecoversWithTheSameSignIn(_ status: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        try GitHubHostConfiguration(repositories: [firstRepository]).save(to: installation.hostRoot.appending(path: "github-host.json"))
        let store = MemorySecretStore()
        let account = GitHubAccount(id: 1, login: "owner")
        try store.write(JSONEncoder().encode(GitHubCredentials(clientID: "fixture-app", account: account,
            accessToken: "fixture-token", refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil)))
        let start = ContinuousClock.now
        let clock = Mutex(start)
        let path = "/repositories/\(firstRepository.id)/actions/runs"
        let installations = GitHubTestTransport.Reply(path: "/user/installations", body: #"{"installations":[]}"#)
        let empty = GitHubTestTransport.Reply(path: path, body: #"{"workflow_runs":[]}"#)
        let transport = GitHubTestTransport([installations,
            .init(path: path, body: #"{"message":"Resource not accessible by integration"}"#, status: status),
            installations
        ] + Array(repeating: empty, count: 4) + [
            .init(path: path, body: empty.body, beforeReply: { clock.withLock { $0 = $0.advanced(by: .seconds(95)) } })
        ])
        let client = await transport.client
        let model = GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory),
            client: client, authentication: GitHubAuthentication(clientID: "fixture-app", client: client, store: store),
            queueNow: { clock.withLock { $0 } })
        await model.restore()
        let timeline = GitHubJobTimeline(logsDirectory: root)
        model.queueTimeline = timeline
        for elapsed in [0, 90, 14 * 60 + 59] {
            clock.withLock { $0 = start.advanced(by: .seconds(elapsed)) }
            do {
                _ = try await model.authorizeRunner(repositoryID: firstRepository.id, access: .queuedJobs)
                Issue.record("Expected the cached permission denial")
            } catch GitHubError.queueAccessDenied(let actual) { #expect(actual == status) }
        }
        #expect(await transport.requests.filter { $0.url?.path == path }.count == 1)
        guard case .github(let report) = await model.answer(.reloadRepositories) else {
            Issue.record("Expected a repository report")
            return
        }
        #expect(report.errorMessage == nil)
        #expect(!report.hasRegistrationError)
        #expect(report.queueAccessWarning?.contains("Actions: read") == true)
        #expect(report.queueAccessWarning?.contains(firstRepository.fullName) == true)
        clock.withLock { $0 = start.advanced(by: .seconds(15 * 60)) }
        guard case .queuedJobs(let jobs, let nextRefresh) = try await model.authorizeRunner(repositoryID: firstRepository.id, access: .queuedJobs) else {
            Issue.record("Expected to recover queue access")
            return
        }
        #expect(jobs.isEmpty)
        #expect(nextRefresh == 10)
        #expect(model.report.queueAccessWarning == nil)
        #expect(await transport.requests.filter { $0.url?.path == path }.count == 6)
        #expect(await transport.requests.last?.value(forHTTPHeaderField: "Authorization") == "Bearer fixture-token")
        await timeline.flush()
        let data = try String(contentsOf: root.appending(path: "github-job-timeline.jsonl"), encoding: .utf8)
        #expect(data.split(separator: "\n").filter { $0.contains("\"queueReadResult\":\"failed\"") }.count == 1)
    }

    @MainActor @Test func oldestEligibleRunStartsAtEachRecordedSlotOpening() async throws {
        // Minute and second within the observation window. Each opening represents one observed start,
        // including simultaneous starts on different Macs. Keep the executor's run times out of the replay.
        let minutes = [7, 15, 43, 43, 46, 48, 52, 64, 73, 74, 83, 88, 92, 107]
        let seconds = [52, 4, 40, 46, 31, 4, 50, 1, 59, 15, 23, 28, 32, 56]
        let repos = [1, 1, 2, 2, 1, 1, 1, 2, 1, 1, 1, 1, 1, 3]
        for simulator in [true, false] {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let pool = HostExecutionPool(directory: directory)
            try await pool.configure(maximumConcurrentJobs: 1)
            let capacity = GitHubJobCapacity()
            let listeners = [1: ["a"], 2: ["b"], 3: ["c"]]
            let label = simulator ? "simulator" : "macos"
            let openings = simulator ? [2664, 2665, 3242, 3255, 3293, 3970, 4280, 4280, 4915, 5243, 5417, 5717, 6353]
                                     : [481, 940, 2652, 3088, 3191, 5354]
            var backlog: [Int: [GitHubQueuedJob]] = [:]
            for run in minutes.indices {
                let start = Date(timeIntervalSince1970: Double(minutes[run] * 60 + seconds[run]))
                let count = simulator && repos[run] == 2 ? 3 : 1
                for sibling in 0..<count {
                    backlog[repos[run], default: []].append(.init(id: Int64(run * 10 + sibling), runID: Int64(run),
                        requestedAt: start, queuedAt: start.addingTimeInterval(1), labels: [label], name: "job"))
                }
            }
            var starts: [Int64] = []
            for opening in openings {
                let date = Date(timeIntervalSince1970: Double(opening))
                capacity.labels = ["a": [label], "b": [label], "c": [label]]
                capacity.queues = backlog.mapValues { jobs in
                    jobs.filter { ($0.queuedAt ?? $0.requestedAt) <= date && !($0.runID == 8 && opening >= 5552) }.reversed()
                }
                try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 0, enabled: true)
                let name = try #require(capacity.offered.first)
                let candidate = try #require(capacity.takeCandidate(for: name))
                try await pool.withSlotDescriptor(requestedAt: candidate.job.requestedAt, waiting: candidate.waiter) { _ in () }
                starts.append(candidate.job.runID)
                backlog[repos[Int(candidate.job.runID)]]?.removeAll { $0.id == candidate.job.id }
                capacity.disconnected(name)
            }
            #expect(starts == (simulator ? [0, 1, 2, 2, 2, 3, 3, 3, 4, 5, 6, 7, 7] : [0, 1, 2, 3, 4, 5]))
        }
    }

    @MainActor @Test func newlyReadyDependencyKeepsItsRunAgeAmongLocalRequests() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = HostExecutionPool(directory: directory)
        try await pool.configure(maximumConcurrentJobs: 1)
        let start = Date()
        let local = try await pool.enqueue(requestedAt: start)
        let capacity = GitHubJobCapacity()
        capacity.labels = ["one": ["runtime-a"], "two": ["runtime-a"]]
        let earlier = start.addingTimeInterval(-10)
        capacity.queues = [
            1: [.init(id: 1, runID: 1, requestedAt: earlier, queuedAt: earlier, labels: ["runtime-b"], name: "other"),
                .init(id: 2, runID: 2, requestedAt: earlier, queuedAt: start.addingTimeInterval(2), labels: ["runtime-a"], name: "after build")],
            2: [.init(id: 3, runID: 3, requestedAt: start.addingTimeInterval(1), queuedAt: start.addingTimeInterval(1), labels: ["runtime-a"], name: "build")]
        ]
        try await capacity.schedule(listening: [1: ["one"], 2: ["two"]], pool: pool, freeSlots: 1, waitingJobs: 1, enabled: true)
        #expect(capacity.offered == ["one"])
        #expect(try await pool.reserve(local) == nil)
        let first = try #require(capacity.takeCandidate(for: "one"))
        #expect(first.job.id == 2)
        try await pool.withSlotDescriptor(requestedAt: earlier, waiting: first.waiter) { _ in () }
        let next = try #require(try await pool.reserve(local))
        try await next.withDescriptor { _ in () }
        let last = try #require(capacity.takeCandidate(for: "two"))
        try await pool.withSlotDescriptor(requestedAt: last.job.requestedAt, waiting: last.waiter) { _ in () }
    }

    @MainActor @Test func onlyTheMacWithRoomAdvertisesTheSharedCandidate() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pools = ["first", "second"].map { HostExecutionPool(directory: directory.appending(path: $0)) }
        for pool in pools { try await pool.configure(maximumConcurrentJobs: 1) }
        let busy = try #require(try await pools[0].reserveAvailableSlot())
        let age = Date()
        let queue = [1: [GitHubQueuedJob(id: 4, runID: 2, requestedAt: age, queuedAt: age, labels: ["Xcode"], name: "build")]]
        let capacities = [GitHubJobCapacity(), GitHubJobCapacity()]
        try await busy.withDescriptor { _ in
            for index in pools.indices {
                let capacity = capacities[index]
                await MainActor.run {
                    capacity.labels = ["runner": ["xcode"]]
                    capacity.queues = queue
                }
                try await capacity.schedule(listening: [1: ["runner"]], pool: pools[index], freeSlots: index,
                                            waitingJobs: 0, enabled: true)
            }
            await MainActor.run {
                #expect(capacities[0].offered.isEmpty)
                #expect(capacities[1].offered == ["runner"])
            }
            let candidate = try #require(await capacities[1].takeCandidate(for: "runner"))
            try await pools[1].withSlotDescriptor(requestedAt: age, waiting: candidate.waiter) { _ in () }
        }
    }

    @MainActor @Test func discoveryReachesTheSecondListenerUnderLocalLoad() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = HostExecutionPool(directory: directory)
        try await pool.configure(maximumConcurrentJobs: 1)
        let capacity = GitHubJobCapacity()
        let listeners = [1: ["a", "b"]]
        capacity.labels = ["a": ["a"], "b": ["b"]]
        let clock = ContinuousClock.now
        let local = try await pool.enqueue(requestedAt: Date().addingTimeInterval(-1))
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 1, enabled: true, now: clock)
        #expect(capacity.eligibleSlots == 0)
        let reserved = try #require(try await pool.reserve(local))
        try await reserved.withDescriptor { _ in () }
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 1, enabled: true, now: clock)
        #expect(capacity.offered == ["a"])
        try await pool.configure(maximumConcurrentJobs: 2)
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 2, waitingJobs: 1, enabled: true, now: clock)
        #expect(capacity.offered == ["a", "b"])
        try await pool.configure(maximumConcurrentJobs: 1)
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 1, enabled: true,
                                    now: clock.advanced(by: .seconds(7)))
        let later = try await pool.enqueue(requestedAt: Date().addingTimeInterval(30))
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 1, enabled: true,
                                    now: clock.advanced(by: .seconds(14)))
        #expect(capacity.offered == ["b"])
        let turn = try #require(capacity.takeDiscoveryTurn(for: "b"))
        try await pool.withSlotDescriptor(requestedAt: turn.requestedAt, waiting: turn.waiter) { _ in () }
        let next = try #require(try await pool.reserve(later))
        try await next.withDescriptor { _ in () }
    }

    @MainActor @Test(arguments: [true, false]) func differentAssignmentLeavesTheOldRunAvailableToAnotherListener(_ hasRunID: Bool) async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = HostExecutionPool(directory: directory)
        try await pool.configure(maximumConcurrentJobs: 1)
        let capacity = GitHubJobCapacity()
        let listeners = [1: ["a", "b"]]
        capacity.labels = ["a": ["macos"], "b": ["macos"]]
        let date = Date()
        capacity.queues[1] = [.init(id: 1, runID: 1, requestedAt: date, queuedAt: date, labels: ["macos"], name: "test")]
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 0, enabled: true)
        #expect(capacity.offered == ["a"])
        #expect(capacity.takeCandidate(for: "a", runID: hasRunID ? 2 : nil, jobName: hasRunID ? "test" : "other") == nil)
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 0, enabled: true)
        #expect(capacity.offered == ["b"])
        let oldest = try #require(capacity.takeCandidate(for: "b", runID: 1, jobName: "test"))
        try await pool.withSlotDescriptor(requestedAt: date, waiting: oldest.waiter) { _ in () }
    }

    @MainActor @Test func anUnmatchedBacklogYieldsTheSlotToRunnableWork() async throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let pool = HostExecutionPool(directory: directory)
        try await pool.configure(maximumConcurrentJobs: 1)
        let capacity = GitHubJobCapacity()
        let names = ["a", "b", "c", "d"]
        let listeners = [1: ["a"], 2: ["b"], 3: ["c"], 4: ["d"]]
        let date = Date().addingTimeInterval(-60)
        capacity.labels = Dictionary(uniqueKeysWithValues: names.map { ($0, ["macos"]) })
        for id in 1...4 {
            capacity.queues[id] = [.init(id: Int64(id), runID: Int64(id), requestedAt: date, queuedAt: date, labels: ["macos"], name: "build")]
        }
        let local = try await pool.enqueue(requestedAt: date.addingTimeInterval(1))
        let clock = ContinuousClock.now
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 1, enabled: true, now: clock)
        #expect(try await pool.reserve(local) == nil)
        for seconds in [10, 20, 30] {
            try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 1, enabled: true,
                                        now: clock.advanced(by: .seconds(seconds)))
        }
        #expect(capacity.offered == ["d"])
        let fourth = try #require(capacity.takeCandidate(for: "d"))
        try await pool.withSlotDescriptor(requestedAt: date, waiting: fourth.waiter) { _ in () }
        let slot = try #require(try await pool.reserve(local))
        try await slot.withDescriptor { _ in () }
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 0, enabled: true,
                                    now: clock.advanced(by: .seconds(31)))
        #expect(capacity.offered.count == 1)
    }

    @MainActor @Test func unreadableRepositoryGetsATurnAmongKnownGitHubRequests() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let capacity = GitHubJobCapacity()
        capacity.labels = ["known": ["macos"], "unknown": ["macos"]]
        let listeners = [1: ["known"], 2: ["unknown"]]
        let old = Date().addingTimeInterval(-60)
        capacity.queues[1] = [.init(id: 1, runID: 1, requestedAt: old, queuedAt: old, labels: ["macos"], name: "test")]
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 0, enabled: true)
        let first = try #require(capacity.takeCandidate(for: "known"))
        try await pool.withSlotDescriptor(requestedAt: old, waiting: first.waiter) { _ in () }
        capacity.finishedSession("known")
        let new = Date()
        capacity.queues[1] = [.init(id: 2, runID: 2, requestedAt: new, queuedAt: new, labels: ["macos"], name: "test")]
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 1, enabled: true)
        #expect(capacity.offered == ["unknown"])
    }

    @MainActor @Test func staleSoleCandidateYieldsToWorkQueuedAfterTheSnapshot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let pool = HostExecutionPool(directory: root)
        try await pool.configure(maximumConcurrentJobs: 1)
        let capacity = GitHubJobCapacity()
        capacity.labels = ["a": ["macos"], "b": ["macos"]]
        let old = Date().addingTimeInterval(-60)
        capacity.queues = [1: [.init(id: 1, runID: 1, requestedAt: old, queuedAt: old, labels: ["macos"], name: "build")], 2: []]
        let listeners = [1: ["a"], 2: ["b"]]
        let clock = ContinuousClock.now
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 0, enabled: true, now: clock)
        #expect(capacity.offered == ["a"])
        try await capacity.schedule(listening: listeners, pool: pool, freeSlots: 1, waitingJobs: 2, enabled: true,
                                    now: clock.advanced(by: .seconds(10)))
        #expect(capacity.offered == ["b"])
        let turn = try #require(capacity.takeDiscoveryTurn(for: "b"))
        try await pool.withSlotDescriptor(requestedAt: turn.requestedAt, waiting: turn.waiter) { _ in () }
    }

    @Test func expiringTheOfflineRegistrationKeepsTheScaleSetAndWorkFolder() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: firstRepository, identifier: 11, name: "existing")
        _ = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "token")
        let directory = RunnerDirectory(url: try HostInstallation(homeDirectory: root).runnersRoot().appending(path: "existing"))
        let registration = try directory.jobRegistration()
        let job = try #require(registration)
        try await client.removeRunner(11, from: firstRepository, accessToken: "token")
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "token")
        #expect(statuses.first?.registeredCount == 1)
        #expect(await client.installations.isEmpty)
        #expect(try directory.jobRegistration() == job)
        _ = try await provisioner.reconcile(repositories: [], unlinked: [firstRepository], capacity: 1, token: "token")
        #expect(await client.removedJobSets == [job.name])
        #expect(try directory.isRemoved())
    }

    @MainActor @Test func unlinkWaitsForAnAcceptedJobBeforeGitHubListsItsWorker() async throws {
        let reservations = GitHubJobReservations()
        let (root, client, provisioner) = try fixture(reservations: reservations)
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: secondRepository, identifier: 11, name: "starting")
        let installation = HostInstallation(homeDirectory: root)
        let directory = RunnerDirectory(url: try installation.runnersRoot().appending(path: "starting"))
        let name = try directory.configureJobRunner(repositoryID: secondRepository.id, labels: [], workloadLabel: nil).name
        try reservations.begin(directory, installation: installation)
        let statuses = try await provisioner.reconcile(repositories: [], unlinked: [secondRepository], capacity: 1, token: "access-token")
        #expect(statuses.first?.busyCount == 1)
        #expect(await client.removedJobSets.isEmpty)
        reservations.finish(directory.url)
        _ = try await provisioner.reconcile(repositories: [], unlinked: [secondRepository], capacity: 1, token: "access-token")
        #expect(await client.removedJobSets == [name])
    }

    @Test func unlinkedRepositoriesLoseIdleRunnersAndKeepBusyOnesUntilTheirJobsFinish() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: firstRepository, identifier: 1, name: "selected")
        try await client.addRunner(repository: secondRepository, identifier: 11, name: "idle")
        try await client.addRunner(repository: secondRepository, identifier: 12, name: "busy", busy: true)
        // A runner set up without the app belongs to a repository that never left the selection.
        try await client.addRunner(repository: GitHubRepository(id: 3, fullName: "example/Manual"), identifier: 21, name: "manual")
        let runners = try HostInstallation(homeDirectory: root).runnersRoot()

        let jobName = try RunnerDirectory(url: runners.appending(path: "idle")).configureJobRunner(repositoryID: secondRepository.id, labels: [], workloadLabel: nil).name
        let statuses = try await provisioner.reconcile(
            repositories: [firstRepository], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(await client.removals == [11])
        #expect(try RunnerDirectory(url: runners.appending(path: "idle")).isRemoved())
        #expect(try !RunnerDirectory(url: runners.appending(path: "busy")).isRemoved())
        #expect(await client.removedJobSets == [jobName])
        let unlinked = try #require(statuses.first { $0.repository.id == secondRepository.id })
        #expect(unlinked.isUnlinked)
        #expect(unlinked.registeredCount == 1)
        #expect(unlinked.busyCount == 1)
        #expect(unlinked.errorMessage == nil)

        await client.finishJob(of: 12, in: secondRepository)
        let finished = try await provisioner.reconcile(
            repositories: [firstRepository], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(await client.removals == [11, 12])
        #expect(try RunnerDirectory(url: runners.appending(path: "busy")).isRemoved())
        #expect(finished.first { $0.repository.id == secondRepository.id }?.hasFinishedRemoval == true)
        #expect(try !RunnerDirectory(url: runners.appending(path: "selected")).isRemoved())
        #expect(try !RunnerDirectory(url: runners.appending(path: "manual")).isRemoved())
    }

    @Test func aFolderThatCouldNotBeMarkedAfterUnregisteringIsRemovedAtTheNextSynchronization() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: secondRepository, identifier: 11, name: "idle")
        let directory = RunnerDirectory(url: try HostInstallation(homeDirectory: root).runnersRoot().appending(path: "idle"))
        let unlock = { try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.url.path(percentEncoded: false)) }
        defer { try? unlock() }
        await client.lockFolderAfterRemoval(of: 11)

        let statuses = try await provisioner.reconcile(
            repositories: [], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(statuses.first?.errorMessage?.hasPrefix("Could not stop idle:") == true)
        try unlock()
        #expect(try !directory.isRemoved())

        let retried = try await provisioner.reconcile(
            repositories: [], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(retried.first?.hasFinishedRemoval == true)
        #expect(try directory.isRemoved())
        #expect(await client.removals == [11])
    }

    @Test(arguments: [true, false])
    func aRunnerThatStartsAJobBeforeItsRemovalIsKept(whileProvisioning: Bool) async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: secondRepository, identifier: 11, name: "idle")
        if whileProvisioning {
            await client.startJobDuringInstallation(of: 11, in: secondRepository)
        } else {
            // GitHub refuses to remove a runner that is running a job.
            await client.startJobBeforeRemoval(of: 11)
        }

        let statuses = try await provisioner.reconcile(
            repositories: [firstRepository], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(await client.removals.isEmpty)
        #expect(try !RunnerDirectory(url: try HostInstallation(homeDirectory: root).runnersRoot().appending(path: "idle")).isRemoved())
        let unlinked = statuses.first { $0.repository.id == secondRepository.id }
        #expect(unlinked?.busyCount == 1)
        #expect(unlinked?.errorMessage == nil)
    }

    @Test func aFailedRemovalKeepsTheRunnerAndIsRetried() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: secondRepository, identifier: 11, name: "idle")
        let directory = RunnerDirectory(url: try HostInstallation(homeDirectory: root).runnersRoot().appending(path: "idle"))
        await client.failRemoval(of: 11)

        let statuses = try await provisioner.reconcile(
            repositories: [], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(statuses.first?.registeredCount == 1)
        #expect(statuses.first?.errorMessage == "Could not remove idle from GitHub: Runner removal failed.")
        #expect(try !directory.isRemoved())

        _ = try await provisioner.reconcile(repositories: [secondRepository], capacity: 1, token: "access-token")
        #expect(try directory.unregisteringRepository() == nil)
        await client.failRemoval(of: nil)
        let retried = try await provisioner.reconcile(
            repositories: [], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(retried.first?.hasFinishedRemoval == true)
        #expect(await client.removals == [11])
        #expect(try directory.isRemoved())
    }

    @Test func installationsThatStoppedBeforeOptingInAreRemovedWithTheirRepository() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let runners = try HostInstallation(homeDirectory: root).runnersRoot()
        let registered = RunnerProvisioner.runnerName(hostName: "CI Mac", repository: secondRepository, slot: 1)
        // One installation saved its local settings, and the other stopped after GitHub registered it.
        try await client.addRunner(repository: secondRepository, identifier: 11, name: "configured", hosted: false)
        await client.addRemoteRunner(repository: secondRepository, identifier: 12, name: registered, online: false, busy: false)
        try FileManager.default.createDirectory(at: runners.appending(path: registered), withIntermediateDirectories: true)
        for name in ["configured", registered] {
            try String(secondRepository.id).write(
                to: runners.appending(path: "\(name)/.xcode-runner-installation"), atomically: true, encoding: .utf8
            )
        }

        let statuses = try await provisioner.reconcile(
            repositories: [], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(Set(await client.removals) == [11, 12])
        #expect(try RunnerDirectory(url: runners.appending(path: "configured")).isRemoved())
        #expect(try RunnerDirectory(url: runners.appending(path: registered)).isRemoved())
        #expect(statuses.first?.hasFinishedRemoval == true)

        // Selecting the repository again before the manager deletes the folder installs into another one.
        _ = try await provisioner.reconcile(repositories: [secondRepository], capacity: 1, token: "access-token")
        #expect(await client.installations.map(\.runnerName) == [
            RunnerProvisioner.runnerName(hostName: "CI Mac", repository: secondRepository, slot: 2),
        ])
    }

    @Test func anOnlineRunnerWithAnIncompleteInstallationsNameStaysWithItsOwner() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try HostInstallation(homeDirectory: root).runnersRoot()
            .appending(path: RunnerProvisioner.runnerName(hostName: "CI Mac", repository: secondRepository, slot: 1))
        // Another Mac with the same name registered the runner that this Mac's installation stopped before registering.
        await client.addRemoteRunner(repository: secondRepository, identifier: 12, name: directory.lastPathComponent, online: true, busy: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try String(secondRepository.id).write(
            to: directory.appending(path: ".xcode-runner-installation"), atomically: true, encoding: .utf8
        )

        let statuses = try await provisioner.reconcile(
            repositories: [], unlinked: [secondRepository], capacity: 1, token: "access-token"
        )
        #expect(await client.removals.isEmpty)
        #expect(try !RunnerDirectory(url: directory).isRemoved())
        #expect(statuses.first?.hasFinishedRemoval == false)
        #expect(statuses.first?.errorMessage?.contains("must be offline and idle") == true)
    }

    @Test func aSelectedRepositorysRunnerStaysWhenAnUnlinkedRepositoryTookItsOldName() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let renamed = GitHubRepository(id: firstRepository.id, fullName: "example/Renamed")
        let reused = GitHubRepository(id: secondRepository.id, fullName: firstRepository.fullName)
        try await client.addRunner(repository: renamed, identifier: 1, name: "existing", busy: true, localRepository: firstRepository)
        await client.resolveRepository(firstRepository.fullName, as: .success(reused))

        let statuses = try await provisioner.reconcile(
            repositories: [renamed], unlinked: [reused], capacity: 1, token: "access-token"
        )
        #expect(await client.removals.isEmpty)
        #expect(try !RunnerDirectory(url: try HostInstallation(homeDirectory: root).runnersRoot().appending(path: "existing")).isRemoved())
        #expect(statuses.first { $0.repository.id == reused.id }?.hasFinishedRemoval == true)
    }

    @Test(arguments: [false, true])
    func aRunnerThatCannotBeIdentifiedKeepsItsUnlinkedRepositoryPending(hasMalformedRegistration: Bool) async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let renamed = GitHubRepository(id: secondRepository.id, fullName: "example/Renamed")
        if hasMalformedRegistration {
            let directory = try HostInstallation(homeDirectory: root).runnersRoot().appending(path: "malformed")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try Data(#"{"agentId":"#.utf8).write(to: directory.appending(path: ".runner"))
        } else {
            try await client.addRunner(repository: renamed, identifier: 11, name: "existing", localRepository: secondRepository)
            await client.resolveRepository(secondRepository.fullName, as: .failure(URLError(.networkConnectionLost)))
        }

        let statuses = try await provisioner.reconcile(repositories: [], unlinked: [renamed], capacity: 1, token: "access-token")
        #expect(statuses.first?.hasFinishedRemoval == false)
        #expect(statuses.first?.errorMessage != nil)
        #expect(await client.removals.isEmpty)
    }

    @Test func individualServicesRemainUnchangedAndAreReported() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        try await client.addRunner(repository: firstRepository, identifier: 1, name: "individual", individualService: true)
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(statuses.first?.registeredCount == 1)
        #expect(statuses.first?.errorMessage?.contains("individual service") == true)
        try await client.addRunner(repository: firstRepository, identifier: 9, name: "manual", hosted: false)
        var unrelated = secondRepository
        unrelated.isPrivate = false
        _ = try await provisioner.reconcile(repositories: [], unlinked: [unrelated], capacity: 0, token: "access-token")
        #expect(await !client.runnerListRequests.contains(unrelated.id))
        var published = firstRepository
        published.isPrivate = false
        let cleanup = try await provisioner.reconcile(repositories: [], unlinked: [published], retained: [published.id], capacity: 0, token: "access-token")
        #expect(cleanup.first?.errorMessage?.contains("individual service") == true)
        #expect(cleanup.first?.errorMessage?.contains("have not opted in") == true)
        let invalid = root.appending(path: "Library/XcodeRunnerKit/runners/manual/.xcode-runner-installation")
        try Data([0xFF]).write(to: invalid)
        try await client.addRunner(repository: firstRepository, identifier: 2, name: "managed")
        let partial = try await provisioner.reconcile(repositories: [], unlinked: [published], retained: [published.id], capacity: 0, token: "access-token")
        #expect(partial.first?.errorMessage?.contains("Could not inspect manual") == true)
        #expect(await client.removals.contains(2))
        try FileManager.default.removeItem(at: invalid)
        let deselected = try await provisioner.reconcile(repositories: [], unlinked: [published], capacity: 0, token: "access-token")
        #expect(deselected.first?.hasFinishedRemoval == true)
        #expect(FileManager.default.fileExists(atPath: root.appending(path: "Library/XcodeRunnerKit/runners/individual/.service").path(percentEncoded: false)))
    }

    @Test func repositoryFailureDoesNotPreventOtherRepositoriesFromBeingConfigured() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await client.configureFailure(repository: firstRepository.id)
        let statuses = try await provisioner.reconcile(
            repositories: [firstRepository, secondRepository], capacity: 1, token: "access-token"
        )
        #expect(statuses.first?.errorMessage == "Repository access denied.")
        #expect(statuses.last?.registeredCount == 1)
        #expect(statuses.last?.errorMessage == nil)
    }

    @Test(arguments: [401, 403])
    func onlyUnauthorizedGitHubResponsesRequireSigningInAgain(statusCode: Int) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let transport = GitHubTestTransport([
            .init(path: "/repos/example/First/actions/runners", body: #"{"message":"Rejected credential"}"#, status: statusCode),
        ])
        let provisioner = RunnerProvisioner(
            installation: HostInstallation(homeDirectory: root), installerURL: root.appending(path: "unused.sh"),
            client: await transport.client
        )
        let statuses: [RepositoryRunnerStatus]
        do {
            statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "revoked-token")
            #expect(statusCode != 401)
        } catch let failure as RunnerProvisioningAuthenticationFailure {
            #expect(statusCode == 401)
            guard case .response(status: 401, message: _) = failure.underlyingError else {
                Issue.record("A rejected token was reported as \(failure.underlyingError).")
                return
            }
            statuses = failure.statuses
        }
        #expect(statuses.first?.errorMessage?.contains("Rejected credential") == true)
    }

    @Test func installationFailureReportsCompletedRegistrationsWithoutExposingTheToken() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await client.configureFailure(installation: 2)
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 3, token: "access-token")
        #expect(statuses.first?.registeredCount == 1)
        #expect(statuses.first?.errorMessage?.contains("[redacted]") == true)
        #expect(statuses.first?.errorMessage?.contains("short-lived-registration-token") == false)
        #expect(await client.installations.count == 2)
    }

    @Test func registrationCreatedByAFailedInstallerIsPreservedAndCounted() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await client.configureFailure(installation: 1, afterRegistration: true)
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 2, token: "access-token")
        #expect(statuses.first?.registeredCount == 1)
        #expect(statuses.first?.errorMessage == "Installation failed after registration.")
    }

    @Test func repeatedConfigurationFailuresReuseTheirOwnedDirectory() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await client.configurePendingFailures(count: 3)
        for _ in 0..<3 {
            let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
            #expect(statuses.first?.errorMessage == "Installation was interrupted.")
        }
        let requests = await client.installations
        #expect(requests.count == 3)
        #expect(Set(requests.map(\.runnerName)).count == 1)
        let runnersRoot = try HostInstallation(homeDirectory: root).runnersRoot()
        #expect(try FileManager.default.contentsOfDirectory(atPath: runnersRoot.path(percentEncoded: false)).count == 1)
    }

    @Test func retryAfterRegistrationResumesTheSameRunnerWithoutRegisteringAnother() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await client.configurePendingFailures(count: 1, afterRegistration: true)
        let first = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(first.first?.registeredCount == 0)
        #expect(first.first?.errorMessage == "Installation was interrupted.")
        let retried = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(retried.first?.registeredCount == 1)
        #expect(retried.first?.errorMessage == nil)
        let requests = await client.installations
        #expect(requests.count == 2)
        #expect(Set(requests.map(\.runnerName)).count == 1)
        #expect(requests.allSatisfy { !$0.replaceRegistration })
        #expect(try await client.listRunners(repository: firstRepository, accessToken: "access-token").count == 1)
    }

    @Test func retryRecoversAnOfflineRemoteRegistrationCreatedBeforeLocalSettings() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        await client.configurePendingFailures(count: 1, beforeLocalSettings: true)
        let first = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(first.first?.errorMessage == "Installation was interrupted.")
        let retried = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(retried.first?.registeredCount == 1)
        #expect(retried.first?.errorMessage == nil)
        let requests = await client.installations
        #expect(requests.map(\.replaceRegistration) == [false, true])
        #expect(Set(requests.map(\.runnerName)).count == 1)
        #expect(try await client.listRunners(repository: firstRepository, accessToken: "access-token").count == 1)
    }

    @Test(arguments: ["online", "busy"])
    func recoveryDoesNotReplaceAnOnlineOrBusyRemoteRunner(state: String) async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = RunnerProvisioner.runnerName(hostName: "CI Mac", repository: firstRepository, slot: 1)
        let directory = root.appending(path: "Library/XcodeRunnerKit/runners/\(name)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try String(firstRepository.id).write(
            to: directory.appending(path: ".xcode-runner-installation"), atomically: true, encoding: .utf8
        )
        await client.addRemoteRunner(
            repository: firstRepository, identifier: 1, name: name, online: state == "online", busy: state == "busy"
        )
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(statuses.first?.errorMessage?.contains("must be offline and idle") == true)
        #expect(await client.installations.isEmpty)
    }

    @Test(arguments: ["", "2"])
    func directoriesWithoutMatchingInstallationOwnershipArePreserved(owner: String) async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = RunnerProvisioner.runnerName(hostName: "CI Mac", repository: firstRepository, slot: 1)
        let directory = root.appending(path: "Library/XcodeRunnerKit/runners/\(name)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let payload = directory.appending(path: "user-data")
        try Data("keep existing files".utf8).write(to: payload)
        if !owner.isEmpty {
            try owner.write(to: directory.appending(path: ".xcode-runner-installation"), atomically: true, encoding: .utf8)
        }
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(statuses.first?.registeredCount == 1)
        #expect(await client.installations.first?.runnerName != name)
        #expect(await client.installations.allSatisfy { !$0.replaceRegistration })
        #expect(try Data(contentsOf: payload) == Data("keep existing files".utf8))
    }

    @Test func anOwnedMarkerDoesNotAuthorizeResumingAnUnmatchedRegistration() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let name = RunnerProvisioner.runnerName(hostName: "CI Mac", repository: firstRepository, slot: 1)
        try await client.addRunner(
            repository: firstRepository, identifier: 1, name: name, hosted: false, localIdentifier: 2
        )
        let directory = root.appending(path: "Library/XcodeRunnerKit/runners/\(name)")
        try String(firstRepository.id).write(
            to: directory.appending(path: ".xcode-runner-installation"), atomically: true, encoding: .utf8
        )
        let metadata = try Data(contentsOf: directory.appending(path: ".runner"))
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(statuses.first?.errorMessage?.contains("could not be matched") == true)
        #expect(await client.installations.isEmpty)
        #expect(try Data(contentsOf: directory.appending(path: ".runner")) == metadata)
    }

    @Test(arguments: [false, true])
    func realInstallerReceivesTokenOnStandardInputAndReportsRedactedFailures(resumesOfflineRegistration: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: "Runner installer \(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = root.appending(path: "fake installer.sh")
        try """
        #!/bin/bash
        IFS= read -r token
        printf '%s' "$token" > "$HOME/token-input"
        printf '%s' "$XCODE_RUNNER_INSTALLATION_REPOSITORY_ID" > "$HOME/repository-id"
        printf '%s' "$XCODE_RUNNER_REPLACE_REGISTRATION" > "$HOME/replace-registration"
        printf '%s\\n' "$@" > "$HOME/installer-arguments"
        printf '%s' "$token" >&2
        exit 1
        """.write(to: installer, atomically: true, encoding: .utf8)
        let installation = HostInstallation(homeDirectory: root)
        let client = Client(installation: installation)
        let name = RunnerProvisioner.runnerName(hostName: "CI Mac", repository: firstRepository, slot: 1)
        if resumesOfflineRegistration {
            // GitHub lists the owned installation's runner, but the installer never saved its local settings.
            let directory = try installation.runnersRoot().appending(path: name)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try String(firstRepository.id).write(
                to: directory.appending(path: ".xcode-runner-installation"), atomically: true, encoding: .utf8
            )
            await client.addRemoteRunner(repository: firstRepository, identifier: 1, name: name, online: false, busy: false)
        }
        let archive = root.appending(path: "verified runner.tar.gz")
        let provisioner = RunnerProvisioner(
            installation: installation, installerURL: installer, client: client, detectEnvironment: { _ in .init(labels: ["macos-27"]) }, hostName: "CI Mac",
            prepareArchive: { _ in archive }
        )
        let statuses = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(try String(contentsOf: root.appending(path: "token-input"), encoding: .utf8) == "short-lived-registration-token")
        #expect(try String(contentsOf: root.appending(path: "repository-id"), encoding: .utf8) == String(firstRepository.id))
        let replacement = resumesOfflineRegistration ? "1" : "0"
        #expect(try String(contentsOf: root.appending(path: "replace-registration"), encoding: .utf8) == replacement)
        let arguments = try String(contentsOf: root.appending(path: "installer-arguments"), encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(arguments.count == 5)
        #expect(arguments[0] == firstRepository.fullName)
        #expect(arguments[1] == name)
        #expect(arguments[2] == archive.path(percentEncoded: false))
        #expect(arguments[3] == "macos-27,xcode-runnerkit")
        #expect(arguments[4] == "test-checksum")
        #expect(statuses.first?.errorMessage?.contains("[redacted]") == true)
        #expect(statuses.first?.errorMessage?.contains("short-lived-registration-token") == false)
    }

    @Test func cancellingInstallerTerminatesItsChildrenAndReleasesTheirInheritedStorageLock() async throws {
        let root = URL.temporaryDirectory.appending(path: "Runner cancellation \(UUID().uuidString)")
        let installation = HostInstallation(homeDirectory: root)
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let installer = root.appending(path: "fake installer.sh")
        try #"exec python3 "$HOME/installer.py""#.write(to: installer, atomically: true, encoding: .utf8)
        try """
        import fcntl, json, os, signal, time
        from pathlib import Path
        root = Path.home()
        descriptor = os.open(root / 'Library/Application Support/XcodeRunnerKit/storage.lock', os.O_CREAT | os.O_RDWR, 0o600)
        fcntl.flock(descriptor, fcntl.LOCK_EX)
        os.set_inheritable(descriptor, True)
        child = os.fork()
        if child == 0:
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            signal.signal(signal.SIGINT, signal.SIG_IGN)
            pending = root / 'child.pending'
            pending.write_text(json.dumps({'pid': os.getpid(), 'group': os.getpgrp()}))
            pending.replace(root / 'child.json')
        while True:
            time.sleep(1)
        """.write(to: root.appending(path: "installer.py"), atomically: true, encoding: .utf8)
        let client = Client(installation: installation)
        let archive = root.appending(path: "verified-runner.tar.gz")
        let provisioner = RunnerProvisioner(
            installation: installation, installerURL: installer, client: client, prepareArchive: { _ in archive }
        )
        let provisioning = Task {
            try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        }
        defer { provisioning.cancel() }
        let marker = root.appending(path: "child.json")
        try await waitUntil { FileManager.default.fileExists(atPath: marker.path(percentEncoded: false)) }
        provisioning.cancel()
        struct Child: Decodable { let pid: Int32; let group: Int32 }
        let child = try JSONDecoder().decode(Child.self, from: Data(contentsOf: marker))
        #expect(child.group != getpgrp())
        func childIsRunning() -> Bool {
            var info = proc_bsdshortinfo()
            let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
            return proc_pidinfo(child.pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size
                && info.pbsi_status != UInt32(SZOMB)
        }
        defer { if childIsRunning() { kill(child.pid, SIGKILL) } }
        // A surviving child keeps its output pipes open, so provisioning would never finish.
        // Wait for the child first: the suite time limit can cancel this wait, then the deferred kill runs.
        try await waitUntil { !childIsRunning() }
        _ = try await provisioning.value
        let descriptor = open(installation.hostRoot.appending(path: "storage.lock").path(percentEncoded: false), O_RDWR)
        defer { if descriptor >= 0 { close(descriptor) } }
        try #require(descriptor >= 0)
        // A process that another test starts holds a copy of the lock that provisioning released until it runs its program.
        try await waitUntil { flock(descriptor, LOCK_EX | LOCK_NB) == 0 }
    }

    @Test func checksumMismatchRejectsTheArchive() throws {
        let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appending(path: "runner.tar.gz")
        try Data("abc".utf8).write(to: file)
        let checksum = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"
        #expect(throws: Never.self) { try RunnerProvisioner.verifyArchive(at: file, checksum: checksum) }
        #expect(throws: (any Error).self) { try RunnerProvisioner.verifyArchive(at: file, checksum: String(repeating: "0", count: 64)) }
    }

    @Test func pendingInstallationUnderItsSavedNameIsResumed() async throws {
        let (root, client, provisioner) = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        // The name an existing installation saved for CI Mac, example/First, slot 1. A different
        // generated name would leave this installation behind and register another runner.
        let savedName = "xcrk-ci-mac-first-f05d62d6cc3f-1"
        let directory = root.appending(path: "Library/XcodeRunnerKit/runners/\(savedName)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try String(firstRepository.id).write(
            to: directory.appending(path: ".xcode-runner-installation"), atomically: true, encoding: .utf8
        )
        _ = try await provisioner.reconcile(repositories: [firstRepository], capacity: 1, token: "access-token")
        #expect(await client.installations.map(\.runnerName) == [savedName])
    }

    @Test func runnerNamesDistinguishRepositoryOwnersAndFormOnePathComponent() {
        let first = RunnerProvisioner.runnerName(hostName: "CI Mac", repository: firstRepository, slot: 1)
        #expect(first != RunnerProvisioner.runnerName(
            hostName: "CI Mac", repository: GitHubRepository(id: 3, fullName: "another/First"), slot: 1
        ))
        #expect(!first.contains(" "))
        #expect(!first.contains("/"))
    }
}
