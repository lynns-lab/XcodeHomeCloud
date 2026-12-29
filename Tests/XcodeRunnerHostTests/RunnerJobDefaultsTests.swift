import ComputeKit
import CryptoKit
import Dispatch
import DistributionKit
import Foundation
import ParameterStoreKit
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    @Test func failedPauseStaysWithTheRunnerControl() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root)
        defer { await closeAuditLogs(coordinator) }
        let window = serviceWindow(coordinator, pane: .github)
        coordinator.hostState = .stopping
        coordinator.setPaused(true)
        await coordinator.audit.flush()
        let error = try #require(coordinator.pauseError)
        #expect(window.issues.isEmpty)
        window.pane = .settings(.mac)
        #expect(window.panes?.mac.pauseError == error)
        #expect(window.issues.isEmpty)
    }

    @Test func clientRefreshKeepsEarlierRepliesWhenTheLastReadFails() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let host = managedMac(at: root)
        defer { await closeAuditLogs(host) }
        let client = PairedMacs(store: MemorySecretStore(), name: "Client", role: .client, browses: false)
        let shown = try await pair(client, with: host.management)
        let (server, endpoint) = try await listener(key: shown.pairing.symmetricKey, identity: shown.id.uuidString) { request, reply, next in
            switch request {
            case .runs: return try await reply(.refused("No history on this coordinator"))
            case .macs(.listRunners): return try await reply(.refused("Capacity unavailable"))
            case .macs(.read): return try await reply(.refused("Runner settings unavailable"))
            case .settings(.read): break
            default: throw HostLinkError.unexpectedReply
            }
            try await reply(await host.answer(.read))
            guard case .github(.read) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(await host.github.answer(.read))
            guard case .macs(.read(refreshing: nil)) = try await next() else { throw HostLinkError.unexpectedReply }
            try await reply(.refused("Inventory unavailable"))
        }
        defer { server.cancel() }
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(client.status(of: shown.id) == .unreachable("Inventory unavailable"))
        #expect(client.settings[shown.id]?.report != nil)
        #expect(client.settings[shown.id]?.github != nil)
        let window = ClientWindowModel(pairing: client)
        #expect(window.workflowSettings == client.settings[shown.id]?.github)
        window.start()
        #expect(window.loadingRuns(in: []))
        #expect(!window.waitingForCoordinator)
        await client.macsManaged(by: shown.id).refresh(UUID())
        try await waitUntil { window.inventoryFailure != nil && window.browser.failure != nil }
        #expect(window.issues == ["Inventory unavailable", "Capacity unavailable", "No history on this coordinator", "Runner settings unavailable"])
        client.browsingStateChanged(.waiting(.posix(.ENETDOWN)))
        #expect(window.coordinator?.location == nil)
        #expect(window.issues.contains("No history on this coordinator"))
        window.stop()
        await host.management.shutDown()
        await client.shutDown()
    }

    @Test func statusReadsSettingsOnceAndReportsFailedJobDefaults() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        try await coordinator.saveJobOptions(.init([.environment: [.init(name: "LANG", value: "fr")]]))
        let reads = Mutex(0)
        let (server, endpoint) = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            switch request {
            case .settings(.read):
                reads.withLock { $0 += 1 }
                try await reply(await worker.answer(.read))
            case .syncJobOptions: try await reply(.refused("Could not save job defaults"))
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.cancel() }
        await macs.checkStatus(of: mac.id, at: endpoint)
        #expect(reads.withLock { $0 } == 1)
        #expect(macs.status(of: mac.id) == .online)
        #expect(macs.settings[mac.id]?.report != nil)
        #expect(macs.settings[mac.id]?.jobOptionsSyncError == "Could not save job defaults")
        await #expect(throws: HostLinkError.refused("Could not save job defaults")) {
            try await macs.synchronizedSettings(of: mac, at: endpoint)
        }
        await worker.management.shutDown()
        await macs.shutDown()
    }

    @Test func swiftBuildFollowsTheCoordinatorIntoDisposableGuests() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let source = root.appending(component: "Package")
        let bundle = source.appending(path: "libexec/swift-build/SWBBuildService.bundle")
        try files.createDirectory(at: bundle, withIntermediateDirectories: true)
        try Data(#"{"version":"v1.2.3","architecture":"arm64"}"#.utf8).write(to: source.appending(component: "manifest.json"))
        let executable = bundle.appending(component: "SWBBuildServiceBundle")
        try Data("original".utf8).write(to: executable)
        let plugin = bundle.appending(path: "PlugIns/Platform.bundle")
        try files.createDirectory(at: plugin, withIntermediateDirectories: true)
        try Data("platform".utf8).write(to: plugin.appending(component: "Info.plist"))
        try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let file = root.appending(component: "service.tar.gz")
        try await runFixtureTool("/usr/bin/tar", ["-czf", file.path, "-C", source.path, "libexec", "manifest.json"])
        let archive = try Data(contentsOf: file)
        let checksum = SHA256.hash(data: archive).map { String(format: "%02x", $0) }.joined()
        let primary = HostJobOptions.SwiftBuildSource(repository: "tools/swift-build", asset: "build-service.tar.gz")
        let release = """
        {"tag_name":"v1.2.3","assets":[{"name":"\(primary.asset)",
          "browser_download_url":"https://github.com/tools/swift-build/asset","digest":"sha256:\(checksum)"}]}
        """
        let other = """
        {"tag_name":"v1.2.3","assets":[
          {"name":"notes","browser_download_url":"https://github.com/sample/build/notes","digest":null},
          {"name":"large.tar.gz","browser_download_url":"https://github.com/sample/build/large","digest":"sha256:\(checksum)","size":\(HostLink.messageLimit)},
          {"name":"intel.tar.gz","browser_download_url":"https://github.com/sample/build/intel","digest":"sha256:\(checksum)"},
          {"name":"service.tar.gz","browser_download_url":"https://github.com/sample/build/arm","digest":"sha256:\(checksum)"}]}
        """
        let overlaps: [HostJobOptions.Edits] = [
            .init([.environment: [.init(name: "LANG", value: "en")]]),
            .init(swiftBatching: .fixed(7)),
            .init(swiftBuild: .runnerDefault)
        ]
        let saves = overlaps.map { ($0, AsyncStream<Void>.makeStream(), AsyncStream<Void>.makeStream()) }
        var replies: [GitHubTestTransport.Reply] = [
            .init(path: "/repos/tools/swift-build/releases/latest", body: release),
            .init(path: "/tools/swift-build/asset", body: ""),
            .init(path: "/repos/sample/build/releases/latest", body: other),
            .init(path: "/repos/sample/build/releases/tags/v1.2.3", body: other),
            .init(path: "/repos/sample/build/releases/tags/v1.2.3", body: other),
            .init(path: "/repos/sample/build/releases/tags/v1.2.3", body: other),
            .init(path: "/sample/build/arm", body: ""),
            .init(path: "/repos/tools/swift-build/releases/tags/v1.2.4", body: release.replacingOccurrences(of: "v1.2.3", with: "v1.2.4")),
            .init(path: "/tools/swift-build/asset", body: "incomplete"),
        ]
        for (_, downloading, resume) in saves {
            replies.append(.init(path: "/repos/tools/swift-build/releases/latest", body: release))
            replies.append(.init(path: "/tools/swift-build/asset", body: "", beforeReply: {
                downloading.continuation.finish()
                for await _ in resume.stream {}
            }))
        }
        let requests = GitHubTestTransport(replies)
        let client = GitHubClient { request in
            #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
            let (data, response) = try await requests.send(request)
            return (data.isEmpty ? archive : data, response)
        }
        let coordinator = managedMac(at: root.appending(component: "Coordinator"), github: { installation in
            GitHubHostSettings(installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory), client: client)
        })
        let runner = managedMac(at: root.appending(component: "Runner"))
        defer { await closeAuditLogs(coordinator, runner) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: runner.management)
        try await waitForObservation { runner.management.managementPort != nil }
        let endpoint = try local(runner.management.managementPort)
        await macs.checkStatus(of: mac.id, at: endpoint)
        try await coordinator.saveJobOptions(.init(swiftBatching: .fixed(10), swiftBuild: .github(source: primary, tag: nil)))
        let selected = try #require(coordinator.jobOptions?.swiftBuild)
        #expect(selected.version == "v1.2.3")
        let choices = try await client.swiftBuildAssets(repository: "sample/build", tag: nil)
        #expect(choices.names == ["intel.tar.gz", "service.tar.gz"])
        let laptop = PairedMacs(store: MemorySecretStore(), name: "Laptop", role: .client, browses: false)
        let paired = try await pair(laptop, with: coordinator.management, access: .admin)
        defer { await laptop.shutDown(); await coordinator.management.shutDown() }
        try await waitForObservation { coordinator.management.ports[paired.id] != nil }
        await laptop.checkStatus(of: paired.id, at: try local(coordinator.management.ports[paired.id]))
        let window = ClientWindowModel(pairing: laptop, pane: .swiftBuild)
        let panes = try #require(window.panes)
        let swiftBuild = panes.swiftBuild
        #expect(swiftBuild.selection.tag == "v1.2.3")
        swiftBuild.selection.repository = "sample/build"
        swiftBuild.selection.asset = "missing.tar.gz"
        panes.environments.swiftBatchCount = 5
        swiftBuild.save()
        try await waitUntil { !swiftBuild.isSaving }
        #expect(swiftBuild.error?.contains("missing.tar.gz") == true)
        #expect(panes.environments.jobOptionsError == nil)
        #expect(coordinator.jobOptions?.swiftBuild == selected)
        #expect(coordinator.jobOptions?.swiftBuildSource == primary)
        swiftBuild.selection.asset = "large.tar.gz"
        swiftBuild.save()
        try await waitUntil { !swiftBuild.isSaving }
        #expect(swiftBuild.error?.contains("too large") == true)
        swiftBuild.selection.asset = "service.tar.gz"
        swiftBuild.save()
        try await waitUntil { !swiftBuild.isSaving }
        let pinned = try coordinator.optionsForJobs()
        #expect(pinned.swiftBuildSource == .init(repository: "sample/build", asset: "service.tar.gz"))
        #expect(pinned.swiftBuild == selected && pinned.swiftBatchCount == 10)
        let audit = HostSettingsReport(coordinator).auditValues("jobDefaults")
        #expect(audit["swiftBuildRepository"] == "sample/build")
        #expect(audit["swiftBuildAsset"] == "service.tar.gz")
        #expect(audit["swiftBuildSHA256"] == checksum)
        #expect(swiftBuild.selection.tag == choices.tag && !swiftBuild.selection.latest)
        #expect(!swiftBuild.hasEdits && swiftBuild.error == nil)
        #expect(panes.environments.swiftBatchCount == 5 && panes.environments.hasEdits)
        panes.environments.revert()
        #expect(swiftBuild.selection.asset == "service.tar.gz")
        swiftBuild.selection.mode = .defaults
        panes.environments[jobOptions: .buildSettings] = [.init(name: "ARCHS", value: "arm64", isEnabled: false)]
        panes.environments.save()
        try await waitUntil { !panes.environments.isSaving }
        #expect(swiftBuild.selection.mode == .defaults && swiftBuild.hasEdits)
        #expect(coordinator.jobOptions?.swiftBuildSource == pinned.swiftBuildSource)
        swiftBuild.revert()
        #expect(swiftBuild.selection.mode == .github)
        #expect(coordinator.jobOptions?.buildSettings.first?.name == "ARCHS")
        let message = HostLinkRequest.syncJobOptions(try coordinator.optionsForJobs(), archive: archive)
        #expect(throws: HostLinkError.messageTooLarge(limit: archive.count)) {
            _ = try HostLink.payload(message, binary: message.isChunk, limit: archive.count)
        }
        let report = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(report.swiftBuildInstalled == true)
        #expect(report.jobOptions?.swiftBuild == selected)
        try await checkStalledPackageDelivery(coordinator, in: root)
        let mislabeled = try SwiftBuildRelease(version: "v1.2.4", archive: archive, expectedDigest: "sha256:" + checksum)
        await #expect(throws: HostSettingsError.self) {
            try await mislabeled.install(archive, in: coordinator.installation.hostRoot)
        }
        let path = runner.installation.hostRoot
        let installed = try selected.executable(in: path)
        let dedicatedRoot = root.appending(component: "Dedicated")
        async let one: Void = selected.install(archive, in: dedicatedRoot)
        async let two: Void = selected.install(archive, in: dedicatedRoot)
        _ = try await (one, two)
        try archive.dropLast().write(to: selected.archiveURL(in: dedicatedRoot))
        let job = GitHubRunnerJob(id: UUID(), repositoryID: 9, repository: "owner/Project", runnerID: 3,
                                  jit: "one-job", policy: nil, swiftBuild: selected)
        let key = SymmetricKey(size: .bits256)
        let server = try await listener(key: key) { first, reply, next in
            guard case .requestSwiftBuild(job.id) = first else { throw HostLinkError.unexpectedReply }
            try await reply(.swiftBuild(archive))
            for _ in 0..<2 {
                guard case .runnerReceived(job.id) = try await next() else { throw HostLinkError.unexpectedReply }
                try await reply(.completed)
            }
        }
        defer { server.task.cancel() }
        try await HostLink.exchange(with: server.endpoint, key: key, identity: "listener") { link in
            await #expect(throws: CancellationError.self) {
                try await job.acknowledge(over: link, root: dedicatedRoot, beforeReceipt: {
                    #expect(selected.isInstalled(in: dedicatedRoot))
                    throw CancellationError()
                })
            }
            try await job.acknowledge(over: link, root: dedicatedRoot)
            try await job.acknowledge(over: link, root: dedicatedRoot)
        }
        #expect(try Data(contentsOf: selected.executable(in: dedicatedRoot)) == Data("original".utf8))
        let failed = try await listener(key: key) { first, reply, _ in
            guard case .requestSwiftBuild(job.id) = first else { throw HostLinkError.unexpectedReply }
            try await reply(.swiftBuild(archive))
        }
        defer { failed.task.cancel() }
        let blocked = root.appending(component: "NotAFolder")
        try Data().write(to: blocked)
        let failure = await #expect(throws: HostSettingsError.self) {
            try await HostLink.exchange(with: failed.endpoint, key: key, identity: "listener") { link in
                try await job.acknowledge(over: link, root: blocked)
            }
        }
        #expect(failure?.localizedDescription.contains(selected.version) == true)
        var environment: [String: String] = [:]
        try selected.configure(&environment, in: path)
        #expect(environment["SWBBUILDSERVICE_PATH"] == installed.path)
        let folder = try nativeFolder(at: root, repository: 1)
        let original = "DEVELOPER_DIR=/other\r\nSWBBUILDSERVICE_PATH=/old\nXCBBUILDSERVICE_PATH=/old\nXCODE_RUNNER_SWIFT_BUILD=old"
        let envFile = folder.directory.url.appending(component: ".env")
        try original.write(to: envFile, atomically: true, encoding: .utf16)
        let runtime = folder.directory.url.appending(component: ".xcode-home-runner-job")
        try files.createDirectory(at: runtime, withIntermediateDirectories: false)
        for version in [selected, nil] {
            let job = try await folder.jobRuntime(installation: runner.installation, jobBin: nil, swiftBuild: version)
            let rendered = try String(contentsOf: job.appending(component: ".env"), encoding: .utf16)
            #expect(rendered == (version == nil ? original : "DEVELOPER_DIR=/other\r\n\n\n"))
        }
        let localService = URL(filePath: "/usr/bin/true")
        _ = try runner.installation.saveBuildServiceExecutableURL(localService)
        environment["XCODE_RUNNER_HOST_ROOT"] = path.path
        environment["XCODE_RUNNER_HOST_STORAGE_DIRECTORY"] = root.path
        environment["GITHUB_REPOSITORY_ID"] = "1"
        let configured = try #require(try HostInstallation.hostedConfiguration(environment: environment))
        #expect(configured.buildServiceExecutableURL == nil)
        #expect(try runner.installation.parameters.read().options(managedBy: UUID()).swiftBuild == nil)
        try Data("different".utf8).write(to: installed)
        try #require(files.isExecutableFile(atPath: installed.path))
        let repaired = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(repaired.swiftBuildInstalled == true)
        #expect(try Data(contentsOf: installed) == Data("original".utf8))
        let resource = installed.deletingLastPathComponent().appending(path: "PlugIns/Platform.bundle/Info.plist")
        try files.removeItem(at: resource)
        #expect(!selected.isInstalled(in: path))
        runner.storageDidBecomeAvailable(try runner.installation.initializeStorage())
        runner.hostState = .running
        try await runner.pool.configure(maximumConcurrentJobs: 1)
        await #expect(throws: HostSettingsError.self) { _ = try await runner.archiveSlot() }
        let explicit = RemoteOperation.Command.xcode(.init(.build, arguments: ["--environment=SWBBUILDSERVICE_PATH=/custom"]))
        var defaults: [String: String] = [:]
        try await coordinator.saveJobOptions(.init(swiftBatching: .fixed(11)))
        let overridden = try await macs.synchronizedSettings(of: mac, at: endpoint, for: explicit)
        #expect(overridden.jobOptions?.swiftBatchCount == 11)
        #expect(overridden.jobOptions?.swiftBuild == selected)
        #expect(overridden.swiftBuildInstalled == false)
        try explicit.configureSwiftBuild(selected, environment: &defaults, root: path)
        #expect(defaults.isEmpty)
        let automatic = RemoteOperation.Command.xcode(.init(.build))
        #expect(throws: HostSettingsError.self) {
            try automatic.configureSwiftBuild(selected, environment: &defaults, root: path)
        }
        _ = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(try String(contentsOf: resource, encoding: .utf8) == "platform")
        let admitted = try await runner.archiveSlot()
        #expect(admitted.buildService == installed)
        try await admitted.reservation.withDescriptor { _ in }
        try archive.dropLast().write(to: selected.archiveURL(in: path))
        try await coordinator.saveJobOptions(.init(swiftBatching: .fixed(8)))
        let refreshed = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(refreshed.jobOptions?.swiftBatchCount == 8)
        #expect(try selected.archive(in: path) == archive)
        await #expect(throws: HostSettingsError.self) {
            try await coordinator.saveJobOptions(.init(swiftBuild: .github(source: primary, tag: "v1.2.4")))
        }
        #expect(try coordinator.optionsForJobs().swiftBuild == selected)
        await #expect(throws: HostSettingsError.self) {
            try await selected.install(archive.dropLast(), in: path)
        }
        #if arch(arm64)
        let package = try VMSwiftBuild(selected, in: path)
        let task = VMTask.run(jit: "one-job", swiftBuild: package)
        var fds: [Int32] = [-1, -1]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
        defer { for fd in fds { close(fd) } }
        let hostWire = try VMWire(fds[0])
        let guestWire = try VMWire(fds[1])
        async let sent: Void = hostWire.send(task, limit: VMWire.jobLimit)
        let received = try await guestWire.receive(VMTask.self, timeout: .seconds(5), limit: VMWire.jobLimit)
        try await sent
        guard case .run(_, _, _, let incoming?) = received else {
            Issue.record("The guest did not receive Swift Build.")
            return
        }
        for index in 1...2 {
            let home = root.appending(component: "Guest-\(index)")
            try await incoming.prepare(in: home)
            let copy = try selected.executable(in: home)
            #expect(try Data(contentsOf: copy) == Data("original".utf8))
            try Data("guest".utf8).write(to: copy)
        }
        #expect(try Data(contentsOf: installed) == Data("original".utf8))
        #endif
        for (edits, downloading, resume) in saves {
            let previous = Task {
                try await coordinator.saveJobOptions(.init(swiftBatching: .fixed(9), swiftBuild: .github(source: primary, tag: nil)))
            }
            for await _ in downloading.stream {}
            try await coordinator.saveJobOptions(edits)
            resume.continuation.finish()
            if edits.entries[.environment] != nil {
                let before = try await previous.value
                #expect(before["environment"] == "1")
                #expect(try coordinator.optionsForJobs().swiftBatchCount == 9)
            } else {
                await #expect(throws: HostSettingsError.self) { _ = try await previous.value }
                #expect(try coordinator.optionsForJobs().swiftBatchCount == 7)
            }
        }
        let cleared = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(cleared.jobOptions?.swiftBuild == nil)
        #expect(coordinator.jobOptions?.swiftBuildSource == nil)
        #expect(cleared.jobOptions?.swiftBatchCount == 7)

        // The installer outlives its connection. A new connection sees the previous
        // settings again after the coordinator switches back to the runner default.
        let installing = AsyncStream<Void>.makeStream()
        let finish = AsyncStream<Void>.makeStream()
        defer { finish.continuation.finish() }
        var superseded = try #require(cleared.jobOptions)
        superseded.swiftBuild = selected
        let pending = Task {
            defer { installing.continuation.finish() }
            try await runner.applyJobOptions(superseded, from: mac.id, archive: archive) { release, bytes, root in
                installing.continuation.finish()
                for await _ in finish.stream {}
                try await release.install(bytes, in: root)
            }
        }
        for await _ in installing.stream {}
        let duringInstall = try await runner.updateStatus()
        #expect(duringInstall.pending["configuration"] == 1)
        #expect(!duringInstall.ready)
        let confirmed = try await macs.synchronizedSettings(of: mac, at: endpoint)
        #expect(confirmed.jobOptions == cleared.jobOptions)
        finish.continuation.finish()
        await #expect(throws: HostSettingsError.self) { try await pending.value }
        #expect(try runner.optionsForJobs() == cleared.jobOptions)
        #expect(try await runner.updateStatus().pending["configuration"] == 0)
        environment["XCODE_RUNNER_SWIFT_BUILD"] = nil
        #expect(try HostInstallation.hostedConfiguration(environment: environment, overridesBuildService: true)?.buildServiceExecutableURL == nil)
        #expect(try HostInstallation.hostedConfiguration(environment: environment)?.buildServiceExecutableURL?.path == localService.path)
        #expect(files.isExecutableFile(atPath: installed.path))
        await runner.management.shutDown()
        await macs.shutDown()
    }

    private func checkStalledPackageDelivery(_ coordinator: HostSettingsModel, in root: URL) async throws {
        let dispatch = coordinator.github.dispatch
        let (intake, transport) = try await publicIntake(1, at: root, runners: [22, 23, 24])
        try dispatch.restore(in: root)
        dispatch.open(intake)
        defer { dispatch.close(intake) }

        let selected = try #require(coordinator.jobOptions?.swiftBuild)
        let source = try #require(coordinator.jobOptions?.swiftBuildSource)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
        let legacy = GitHubJobDispatch.Slot(mac: UUID(), number: 1)
        let unsupported = Task.immediate {
            try await dispatch.offer(legacy, pinned: nil, supportsSwiftBuild: false) { job in
                #expect(job.swiftBuild == nil)
            }
        }
        let plan = dispatch.plan([.init(id: 1, fullName: "owner/Project1", isPrivate: false, visibility: "public")], for: legacy.mac)
        #expect(plan.readySlots.isEmpty && plan.errors[1] != nil)
        #expect(dispatch.capacity(for: 1) == 0)
        let defaults = coordinator.installation.hostRoot.appending(path: "JobDefaults/options.json")
        let contents = try Data(contentsOf: defaults)
        try Data("invalid".utf8).write(to: defaults)
        coordinator.refreshJobOptions()
        #expect(coordinator.jobOptionsReadError != nil)
        #expect(dispatch.capacity(for: 1) == 0)
        try contents.write(to: defaults)
        try await coordinator.saveJobOptions(.init(swiftBuild: .runnerDefault))
        let resumed = try await unsupported.value
        #expect(resumed.runnerID == 22)
        try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)
        try await dispatch.finish(legacy, id: resumed.id, error: nil)
        _ = try coordinator.installation.parameters.update(.init(swiftBuild: .github(source: source, tag: selected.version)), release: selected)
        coordinator.refreshJobOptions()

        for withdrawn in [true, false] {
            try dispatch.receive([], statistics: .init(totalAssignedJobs: 1, totalAvailableJobs: 0), pollID: nil, in: intake)
            let clock = ManualClock()
            let sending = AsyncStream<Void>.makeStream()
            let offered = AsyncStream<UUID>.makeStream()
            let notified = Mutex(false)
            let requests = AsyncStream<HostLinkRequest>.makeStream()
            let stalled = AsyncStream<Void>.makeStream()
            let pickup = Task {
                defer { sending.continuation.finish(); offered.continuation.finish() }
                try await HostLink.$clock.withValue(clock) {
                    try await dispatch.transfer(.init(mac: UUID(), number: 1), pinned: nil, reply: { message in
                        switch message {
                        case .runnerJob(let job):
                            offered.continuation.yield(job.id)
                            requests.continuation.yield(.requestSwiftBuild(job.id))
                        case .runnerWithdrawn:
                            #expect(await transport.requests.last?.httpMethod == "POST")
                            notified.withLock { $0 = true }
                        case .swiftBuild:
                            sending.continuation.finish()
                            for await _ in stalled.stream {}
                            try Task.checkCancellation()
                        default: throw HostLinkError.unexpectedReply
                        }
                    }, next: {
                        var iterator = requests.stream.makeAsyncIterator()
                        guard let request = await iterator.next() else { throw CancellationError() }
                        return request
                    }, paired: { true })
                }
            }
            defer { pickup.cancel() }
            for await _ in sending.stream {}
            if withdrawn {
                var iterator = offered.stream.makeAsyncIterator()
                let id = try #require(await iterator.next())
                try dispatch.receive([], statistics: .init(totalAssignedJobs: 0, totalAvailableJobs: 0), pollID: nil, in: intake)
                stalled.continuation.finish()
                requests.continuation.yield(.runnerReceived(id))
                await #expect(throws: CancellationError.self) { try await pickup.value }
            } else {
                try await clock.waitForTimer(after: PairedMacs.changeTimeout)
                clock.advance(by: PairedMacs.changeTimeout)
                await #expect(throws: HostLinkError.timedOut) { try await pickup.value }
            }
            #expect(notified.withLock { $0 } == withdrawn)
            #expect(await transport.requests.last?.httpMethod == "DELETE")
        }
    }

    @Test func aMacChangesEndpointsWhileReceivingJobDefaults() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        try await coordinator.saveJobOptions(.init([.environment: [.init(name: "LANG", value: "en")]]))

        @Sendable @MainActor func answer(_ request: HostLinkRequest) async throws -> HostLinkReply {
            if case .syncJobOptions(let options, let archive) = request { try await worker.applyJobOptions(options, from: mac.id, archive: archive) }
            return await worker.answer(.read)
        }

        let requested = AsyncStream<Void>.makeStream()
        let release = AsyncStream<Void>.makeStream()
        let old = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            if case .syncJobOptions = request {
                requested.continuation.yield(())
                for await _ in release.stream {}
            }
            try await reply(try await answer(request))
        }
        let replacement = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            try await reply(try await answer(request))
        }
        let first = Task { await macs.checkStatus(of: mac.id, at: old.endpoint) }
        var arrivals = requested.stream.makeAsyncIterator()
        _ = await arrivals.next()
        let snapshot = await coordinator.managedMacsRelay.answer(.read(refreshing: mac.id), from: nil, on: coordinator)
        guard case .macs(let report) = snapshot.reply else {
            release.continuation.finish()
            throw HostLinkError.unexpectedReply
        }
        #expect(report.macs.first?.status == .online)
        try await coordinator.saveJobOptions(.init([.environment: []]))
        let moved = Task { await macs.checkStatus(of: mac.id, at: replacement.endpoint) }
        try await waitUntil { macs.endpoint(for: mac) == replacement.endpoint }
        // The old write completes after the endpoint changes. The new read must observe that write.
        release.continuation.finish()
        await first.value
        await moved.value

        #expect(macs.status(of: mac.id) == .online)
        #expect(worker.jobOptions?.environment == [])
        #expect(macs.settingsSyncErrors().isEmpty)
        // A dispatch may still be reading native settings on a superseded connection.
        let previous = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { _, reply, _ in
            try await reply(.nativeSettings(await HostSettingsReport(worker), hostID: mac.hostID, generation: nil, installed: nil))
        }
        defer { previous.task.cancel() }
        let failure = await #expect(throws: HostLinkError.self) {
            try await macs.synchronizedSettings(of: mac, at: previous.endpoint)
        }
        #expect(failure?.isConnectionFailure == true)
        old.task.cancel()
        replacement.task.cancel()
        await worker.management.shutDown()
        await macs.shutDown()
    }

    @Test func dispatchSharesTheRunnerReadAndAppliesCurrentJobDefaults() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        let concurrentReads = Mutex<Int?>(nil)
        let firstRead = AsyncStream<Void>.makeStream()
        let resumeRead = AsyncStream<Void>.makeStream()
        let runner = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            if case .syncJobOptions(let options, let archive) = request { try await worker.applyJobOptions(options, from: mac.id, archive: archive) }
            let snapshot = await worker.answer(.read)
            if case .settings(.read) = request, concurrentReads.withLock({ value in
                guard let count = value else { return false }
                value = count + 1
                return count == 0
            }) {
                firstRead.continuation.yield(())
                for await _ in resumeRead.stream {}
            }
            try await reply(snapshot)
        }
        defer { runner.task.cancel() }
        await macs.checkStatus(of: mac.id, at: runner.endpoint)
        concurrentReads.withLock { $0 = 0 }
        let one = Task { try await macs.synchronizedSettings(of: mac, at: runner.endpoint) }
        var reads = firstRead.stream.makeAsyncIterator()
        _ = await reads.next()
        let started = AsyncStream<Void>.makeStream()
        let two = Task {
            started.continuation.yield(())
            return try await macs.synchronizedSettings(beforeRegistering: mac.id)
        }
        var callers = started.stream.makeAsyncIterator()
        _ = await callers.next()
        defer { resumeRead.continuation.finish() }
        let explicit = RemoteOperation.Command.xcode(.init(.build, arguments: ["--environment=SWBBUILDSERVICE_PATH=/custom"]))
        let independent = try await macs.synchronizedSettings(of: mac, at: runner.endpoint, for: explicit)
        #expect(independent.jobOptions == worker.jobOptions)
        let options = [HostJobOptions.Entry(name: "DEVELOPER_DIR", value: "")]
        try await coordinator.saveJobOptions(.init([.environment: options]))
        resumeRead.continuation.finish()
        let reports = try await [one.value, two.value]
        #expect(concurrentReads.withLock { $0 } == 2)
        #expect(reports.allSatisfy { $0.jobOptions?.environment == options })
        #expect(try coordinator.distributionDeveloperDirectory() == "")
        #expect(try worker.distributionDeveloperDirectory() == "")
        await worker.management.shutDown()
        await macs.shutDown()
    }

    @Test func aReadAfterSavingLabelsDoesNotShareAnEarlierSnapshot() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        let hold = Mutex(false)
        let captured = AsyncStream<Void>.makeStream()
        let resume = AsyncStream<Void>.makeStream()
        let runner = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { request, reply, _ in
            let action: HostSettingsRequest
            switch request {
            case .settings(let edit), .applySettings(let edit, _): action = edit
            default: throw HostLinkError.unexpectedReply
            }
            let snapshot = await worker.answer(action)
            if case .read = action, case .settings(let report) = snapshot, hold.withLock({ $0 }) {
                captured.continuation.yield(())
                for await _ in resume.stream {}
                return try await reply(.nativeSettings(report, hostID: mac.hostID, generation: nil, installed: nil))
            }
            try await reply(snapshot)
        }
        defer { runner.task.cancel() }
        await macs.checkStatus(of: mac.id, at: runner.endpoint)
        let settings = try #require(macs.settings[mac.id])
        hold.withLock { $0 = true }
        let refresh = Task { await macs.refresh(mac.id) }
        var reads = captured.stream.makeAsyncIterator()
        _ = await reads.next()
        hold.withLock { $0 = false }
        // Dispatch shares the status read in flight when the edit starts.
        let started = AsyncStream<Void>.makeStream()
        let earlier = Task {
            started.continuation.yield(())
            return try await macs.synchronizedSettings(of: mac, at: runner.endpoint)
        }
        var callers = started.stream.makeAsyncIterator()
        _ = await callers.next()
        settings.runnerDraft.runnerLabels = "fast"
        #expect(await macs.saveRunnerLabels(of: mac.id))
        // Let the in-flight read finish once the second caller suspends on the main actor.
        Task { @MainActor in resume.continuation.finish() }
        let fresh = try await macs.synchronizedSettings(of: mac, at: runner.endpoint)
        await refresh.value
        #expect(macs.status(of: mac.id) == .online)
        #expect(settings.report?.runnerLabels == ["fast"])
        #expect(try await earlier.value.runnerLabels != fresh.runnerLabels)
        #expect(fresh.runnerLabels == ["fast"])
        await worker.management.shutDown()
        await macs.shutDown()
    }

    @Test func dispatchSkipsARunnerAfterOneUnansweredSettingsRead() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let coordinator = managedMac(at: root.appending(path: "Coordinator"))
        let worker = managedMac(at: root.appending(path: "Worker"))
        defer { await closeAuditLogs(coordinator, worker) }
        let macs = coordinator.managedMacs
        let mac = try await pair(macs, with: worker.management)
        let clock = ManualClock()
        let unanswered = Mutex<Int?>(nil)
        let runner = try await listener(key: mac.pairing.symmetricKey, identity: mac.id.uuidString) { _, reply, _ in
            if unanswered.withLock({ count in
                guard let current = count else { return false }
                count = current + 1
                return true
            }) {
                clock.advance(by: HostLink.requestTimeout)
                return
            }
            try await reply(await worker.answer(.read))
        }
        defer { runner.task.cancel() }
        await macs.checkStatus(of: mac.id, at: runner.endpoint)
        unanswered.withLock { $0 = 0 }
        await #expect(throws: HostLinkError.timedOut) {
            try await HostLink.$clock.withValue(clock) {
                try await macs.synchronizedSettings(of: mac, at: runner.endpoint)
            }
        }
        #expect(unanswered.withLock { $0 } == 1)
        await worker.management.shutDown()
        await macs.shutDown()
    }
}
