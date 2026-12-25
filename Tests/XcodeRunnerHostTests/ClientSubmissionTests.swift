@testable import CompilerCacheKit
import ComputeKit
import DistributionKit
import Foundation
import RunnerBuildKit
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM
@testable import XcodeRunnerHostApp

extension HostPairingTests {
    @Test func clientJobsRunFromTheSelectedCheckoutAndKeepTheirLocalFiles() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        try await host.pool.configure(maximumConcurrentJobs: 1)
        let installation = HostInstallation(homeDirectory: root.appending(path: "Client"))
        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let plan = RunPlan(source: source, scheme: "App")
        let ignore = source.deletingLastPathComponent().appending(path: ".gitignore")
        try Data("Package.swift\n".utf8).write(to: ignore)
        let checkout = try await Checkout.containing(source.deletingLastPathComponent())
        await #expect(throws: RemoteOperationFailure.self) { try await checkout.requireBuildSource(source) }
        let store = MemorySecretStore()
        let client = try pairedClient(host: shown, store: store)
        let jobs = client.clientJobs
        let browser = RunBrowser()
        let rejected = jobs.submit(plan, to: shown, installation: installation) { _ in
            Issue.record("Checkout validation should fail before connecting to the coordinator.")
            return endpoint
        }
        browser.selection = .submitted(.mac(rejected.id))
        rejected.isDetailVisible = true
        await rejected.task?.value
        #expect(rejected.issue?.contains("Package.swift") == true)
        #expect(!rejected.isUnopenedFailure && client.runMenu.icon == .idle)
        browser.show(RunReport(runs: []), selectionAtRequest: browser.selection, jobs: jobs.jobs)
        #expect(browser.selection == .submitted(.mac(rejected.id)))
        let failed = browser.history(in: [], jobs: jobs.jobs, submitter: shown.id)
        #expect(failed.visibleID == .mac(rejected.id))
        #expect(failed.current?.row.status == "Could not complete run")
        #expect(browser.history(in: [], jobs: jobs.jobs, submitter: UUID()).rows.isEmpty)

        try FileManager.default.removeItem(at: ignore)
        let connect = AsyncStream<Void>.makeStream()
        let job = jobs.submit(plan, to: shown, installation: installation) { _ in
            for await _ in connect.stream {}
            return endpoint
        }
        #expect(job.title == "Build · App" && job.projectName == "Package.swift")
        browser.selection = .submitted(.mac(job.id))
        #expect(jobs.quitConfirmation?.message.hasPrefix("1 run you started will stop.") == true)
        #expect(client.runMenu.inProgress.first?.status == "Preparing checkout…")
        try await waitUntil { job.status.hasPrefix("Connecting to ") }
        #expect(client.runMenu.inProgress.first?.status == job.status)
        connect.continuation.finish()
        await job.task?.value
        #expect(jobs.quitConfirmation == nil)
        #expect(job.exitCode == 3)
        #expect(job.isUnopenedFailure && client.runMenu.icon == .failure)
        #expect(client.runMenu.failures.first?.status == "Failed (exit 3)")
        #expect(job.output.contains("--package=. --scheme=App --destination=platform=macOS"))
        let pending = browser.history(in: [], jobs: jobs.jobs, submitter: shown.id)
        #expect(pending.selection == .submitted(.mac(job.id)))
        #expect(pending.rows.first?.id == .mac(job.id))
        #expect(pending.visibleID == .mac(job.id))
        browser.filter = .active
        let hidden = browser.history(in: [], jobs: jobs.jobs, submitter: shown.id)
        #expect(hidden.visibleID == nil && hidden.current?.id == .mac(job.id))
        browser.filter = .all
        let report = await host.operations.history.report()
        #expect(report.runs.first?.id == job.id)
        var previous = try #require(report.runs.first)
        previous.finishedAt = nil
        previous.exitCode = nil
        previous.state = .running
        browser.show(RunReport(runs: [previous]), selectionAtRequest: pending.selection)
        browser.failure = "Offline"
        #expect(browser.history(in: [], jobs: jobs.jobs, submitter: shown.id).inProgress.isEmpty)
        browser.show(report, selectionAtRequest: pending.selection)
        let arrived = browser.history(in: [], jobs: jobs.jobs, submitter: shown.id)
        #expect(arrived.rows.count { $0.id == .mac(job.id) } == 1)
        #expect(arrived.current?.id == .mac(job.id))
        #expect(arrived.submissionMessage == nil)
        job.isDetailVisible = true
        #expect(!job.isUnopenedFailure && client.runMenu.icon == .idle)
        #expect(browser.history(in: [], jobs: jobs.jobs).current?.row.status == "Failure")
        let file = LocalRun.file(for: job.id, in: installation)
        let local = try JSONDecoder().decode(LocalRun.self, from: Data(contentsOf: file))
        #expect(!local.usedCommandLine)
        let folder = try #require(local.folders?.first)
        try Data("error: Missing package dependency\n".utf8).write(to: folder.appending(path: "xcodebuild.log"))
        let result = try await ResultFolderView.contents(of: folder, failed: true)
        #expect(result.issues == ["error: Missing package dependency"])
        #expect(result.files.map(\.lastPathComponent).sorted() == ["Results.xcresult", "xcodebuild.log"])
        var again = try #require(local.plan)
        #expect(again.source == source)
        again.action = .test
        again.onlyTesting = "AppTests"
        let pane = MacPaneModel(macs: client, id: shown.id, removed: {})
        let disconnect = "This Mac will disconnect from \(shown.name). To show it again, pair the Macs again."
        await client.checkStatus(of: shown.id, at: endpoint)
        #expect(await pane.removalConsequence() == disconnect)
        let test = jobs.submit(again, to: shown, installation: installation, endpoint: { _ in endpoint })
        defer { test.stop() }
        try await waitUntil { test.output.contains("started") }
        #expect(test.output.contains("-only-testing:AppTests"))
        #expect(await pane.removalConsequence() == "1 run you started on \(shown.name) will stop. " + disconnect)
        let second = jobs.submit(again, to: shown, installation: installation, endpoint: { _ in endpoint })
        #expect(await pane.removalConsequence() == "2 runs you started on \(shown.name) will stop. " + disconnect)
        second.stop()
        #expect(await pane.removalConsequence() == "1 run you started on \(shown.name) will stop. " + disconnect)
        store.remove()
        client.reload()
        await client.shutDown()
        #expect(jobs.jobs.isEmpty)
        #expect(test.task == nil)
        try await waitUntil { try await host.pool.status()?.activeJobCount == 0 }
        #expect(test.status == "Stopped")
        #expect(!test.isUnopenedFailure)
        let stopped = try Data(contentsOf: LocalRun.file(for: test.id, in: installation))
        #expect(try JSONDecoder().decode(LocalRun.self, from: stopped).plan?.onlyTesting == "AppTests")
        await host.management.shutDown()
    }

    @Test(arguments: [false, true])
    func coordinatorSubmitsWithoutPairingWithItself(forward: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = try await makeCheckout(at: root)
        let tool = try operationTool(at: root)
        let store = MemorySecretStore()
        let host = managedMac(named: "Coordinator", store: store, at: root, operationTool: tool)
        let runner = managedMac(named: "Mini", at: root.appending(path: "Runner"), operationTool: tool)
        defer { await closeAuditLogs(host, runner) }
        let window = serviceWindow(host)
        let coordinator = try #require(window.coordinator)
        let jobs = window.pairing.clientJobs
        defer {
            await jobs.shutDown()
            await host.managedMacs.shutDown()
            await runner.management.shutDown()
        }
        let worker = forward ? runner : host
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        if forward {
            host.setPaused(true)
            let mac = try await pair(host.managedMacs, with: runner.management)
            try await waitForObservation { runner.management.managementPort != nil }
            await host.managedMacs.checkStatus(of: mac.id, at: try local(runner.management.managementPort))
        }
        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let job = try coordinator.submit(RunPlan(source: source, scheme: "App"), jobs: jobs)
        await job.task?.value
        #expect(job.exitCode == 3)
        let record = try JSONDecoder().decode(HostManagement.Record.self, from: #require(store.read()))
        #expect(record.coordinator == nil && record.clients.isEmpty)
        #expect(record.hostID == job.id.client)
        window.browser.showSubmission(.mac(job.id))
        window.start()
        defer { window.stop() }
        try await waitUntil { window.browser.results[job.id]?.local?.folders != nil && window.browser.report != nil }
        let run = try #require(window.browser.report?.runs.first)
        #expect(run.id == job.id && run.runner == worker.management.name)
        #expect(run.runnerID == runner.management.coordinator?.id)
        let index = try #require(window.browser.results[job.id]?.local)
        let folder = try #require(index.folders?.first)
        let result = try await ResultFolderView.contents(of: folder, failed: true)
        #expect(result.files.map(\.lastPathComponent).sorted() == ["Results.xcresult", "xcodebuild.log"])

        let test = try coordinator.submit(RunPlan(action: .test, source: source, scheme: "App"), jobs: jobs)
        try await waitUntil { test.output.contains("started") || test.task == nil }
        try #require(test.output.contains("started"))
        if forward {
            let running = try #require(try await CoordinatorSource.local(runner).history().runs.first)
            #expect(running.id.submission == test.id.submission && running.state == .running)
            #expect(await runner.operations.history.report().runs.isEmpty)
        }
        #expect(host.quitConsequence(githubJobs: 0, clientJobs: jobs) == """
            1 run you started will stop.

            Quitting stops runner services and public VMs on this Mac.
            """)
        test.stop()
        await test.task?.value
        #expect(test.status == "Stopped")
        try await waitUntil { try await worker.pool.status()?.activeJobCount == 0 }
        #expect(store.writeCount == 1)
    }

    @Test func localSubmissionPreservesAnUnreadablePairing() throws {
        let store = MemorySecretStore()
        let bytes = Data("unreadable".utf8)
        try store.write(bytes)
        let management = HostManagement(store: store, name: "Coordinator", advertises: false)
        #expect(throws: DecodingError.self) { try management.prepareLocalSubmission() }
        #expect(store.read() == bytes)
    }

    @Test(arguments: [true, false])
    func managementConfirmationsCountEachGrantedSubmissionOnce(runsOnSubmitter: Bool) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        let worker = managedMac(named: "Mini", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root))
        defer { await closeAuditLogs(host, worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        try await host.pool.configure(maximumConcurrentJobs: 1)
        host.setPaused(runsOnSubmitter)
        worker.setPaused(!runsOnSubmitter)
        let runner = try await pair(host.managedMacs, with: worker.management)
        let client = PairedMacs(store: MemorySecretStore(), name: "Mini", role: .client, browses: false)
        worker.management.attachClient(client)
        host.management.start()
        let observer = try pairedClient(host: shown)
        defer {
            await observer.shutDown()
            await client.shutDown()
            await host.management.shutDown()
            await host.managedMacs.shutDown()
            await worker.management.shutDown()
        }
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: runner.id, at: try local(worker.management.managementPort))
        let granted = try #require(client.grantedHost)
        try await waitForObservation { host.management.ports[granted.id] != nil }
        let address = try local(host.management.ports[granted.id])
        await client.checkStatus(of: granted.id, at: address)
        await observer.checkStatus(of: shown.id, at: endpoint)
        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let job = client.clientJobs.submit(RunPlan(action: .test, source: source, scheme: "App"), to: granted,
                                              installation: worker.installation, endpoint: { _ in address })
        defer { job.stop() }
        try await waitUntil { job.output.contains("started") || job.task == nil }
        try #require(job.output.contains("started"))
        #expect(worker.runsFromCoordinator.count == (runsOnSubmitter ? 1 : 0))
        #expect(worker.management.stopManagementConsequence.hasPrefix("1 run will stop. This Mac will become a coordinator."))
        let expected = runsOnSubmitter ? "1 run on Mini may stop." : "1 run may stop."
        #expect(await host.managedMacs.removalImpact(of: runner.listed) == expected)
        #expect(await observer.macsManaged(by: shown.id).removalImpact(of: runner.listed) == expected)
        await worker.management.stopManagement()
        await job.task?.value
        #expect(job.task == nil && !host.authorizesClient(granted.id))
    }

    @Test func quittingAManagedRunnerCountsItsOwnForwardedRunOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        let worker = managedMac(named: "Mini", at: root.appending(path: "Runner"), operationTool: try operationTool(at: root))
        defer { await closeAuditLogs(worker) }
        worker.storageDidBecomeAvailable(try worker.installation.initializeStorage())
        try await worker.pool.configure(maximumConcurrentJobs: 1)
        let runner = try await pair(host.managedMacs, with: worker.management)
        try await waitForObservation { worker.management.managementPort != nil }
        await host.managedMacs.checkStatus(of: runner.id, at: try local(worker.management.managementPort))

        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let jobs = ClientJobs()
        let job = jobs.submit(RunPlan(action: .test, source: source, scheme: "App"), to: shown,
                              installation: worker.installation, endpoint: { _ in endpoint })
        defer { job.stop() }
        try await waitUntil { job.output.contains("started") || job.task == nil }
        try #require(job.output.contains("started"))
        #expect(worker.management.stopManagementConsequence.hasPrefix("1 run will stop."))
        #expect(worker.quitConsequence(githubJobs: 0, clientJobs: ClientJobs()) ==
            "1 run will stop. Quitting stops runner services and public VMs on this Mac.")
        #expect(worker.quitConsequence(githubJobs: 0, clientJobs: jobs) == """
            1 run you started will stop.

            Quitting stops runner services and public VMs on this Mac.
            """)
        #expect(worker.quitConsequence(githubJobs: 1, clientJobs: jobs) == """
            1 GitHub Actions job on this Mac will stop.

            1 run you started will stop.

            Quitting stops runner services and public VMs on this Mac.
            """)
        await jobs.shutDown()
        await host.management.shutDown()
        await host.managedMacs.shutDown()
        await worker.management.shutDown()
        #expect(worker.quitConsequence(githubJobs: 0, clientJobs: jobs) == nil)
    }

    @Test func removingACoordinatorWhileReceivingResultsCountsTheTransferOnce() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let (host, _, shown, endpoint, directory) = try await hostAndCheckout(at: root)
        defer { await closeAuditLogs(host) }
        host.setPaused(true)
        let worker = managedMac(named: "Mini", at: root.appending(path: "Runner"))
        defer { await closeAuditLogs(worker) }
        let runner = try await pair(host.managedMacs, with: worker.management)
        // Hold back the final message so the paired Mac is still receiving results when it disconnects.
        let (server, address) = try await listener(key: runner.pairing.symmetricKey, identity: runner.id.uuidString) { request, reply, next in
            switch request {
            case .settings(.read): try await reply(await worker.answer(.read))
            case .operation(.monitorSubmission):
                try await reply(.completed)
                while case .operation(.keepalive) = try await next() {}
            case .operation(.startIfAvailable):
                try await reply(.operation(.accepted(checkoutDirectory: "/Checkout", outputDirectory: "/Output", runner: "Mini")))
                upload: while true {
                    switch try await next() {
                    case .operation(.files), .operation(.keepalive): continue
                    case .operation(.filesEnd): break upload
                    default: throw HostLinkError.unexpectedReply
                    }
                }
                try await reply(.operation(.exited(0)))
                try await reply(.operation(.results(Data([1]))))
                while case .operation(.keepalive) = try await next() {}
            default: throw HostLinkError.unexpectedReply
            }
        }
        defer { server.cancel() }
        await host.managedMacs.checkStatus(of: runner.id, at: address)
        let store = MemorySecretStore()
        try store.write(JSONEncoder().encode([shown]))
        let client = PairedMacs(store: store, name: "Client", role: .client, browses: false)
        await client.checkStatus(of: shown.id, at: endpoint)
        let center = NotificationRecorder()
        let notifications = try center.install(on: client)
        await notifications.select(.all)
        let source = directory.appending(path: "App/Package.swift")
        try Data().write(to: source)
        let installation = HostInstallation(homeDirectory: root.appending(path: "Client"))
        let job = client.clientJobs.submit(RunPlan(source: source, scheme: "App"), to: shown,
                                                 installation: installation, endpoint: { _ in endpoint })
        defer { job.task?.cancel() }
        try await waitUntil { job.stage == .receiving || job.task == nil }
        try #require(job.stage == .receiving)
        #expect(worker.quitConsequence(githubJobs: 0, clientJobs: client.clientJobs) == """
            Results for 1 run are still downloading. Incomplete downloads are discarded after \(RemoteOperation.keepaliveTimeout.components.seconds) seconds.

            Quitting stops runner services and public VMs on this Mac.
            """)
        #expect(await client.removalImpact(of: shown.listed) == "1 result transfer may stop.")
        let transfer = job.task
        await client.remove(shown.id)
        #expect(host.management.clients.isEmpty)
        await transfer?.value
        #expect(job.task == nil)
        #expect(job.issue != nil)
        #expect(center.posted.isEmpty)
        await client.shutDown()
        await host.management.shutDown()
        await host.managedMacs.shutDown()
        await worker.management.shutDown()
    }

    @Test func quittingDistinguishesActiveRunsFromResultsBeingDownloadedOrSaved() throws {
        let confirmation = try #require(ClientJobs.QuitConfirmation(stages: [nil, .receiving, nil, .unpacking]))
        #expect(confirmation.message == """
            2 runs you started will stop.

            Results for 1 run are still downloading. Incomplete downloads are discarded after \(RemoteOperation.keepaliveTimeout.components.seconds) seconds.

            XcodeHomeRunner will finish saving results for 1 run before quitting.

            Runs started from the command line, GitHub Actions jobs and archives the coordinator has accepted keep going.
            """)

        let transfer = try #require(ClientJobs.QuitConfirmation(stages: [.receiving, .receiving, .unpacking, .unpacking]))
        #expect(transfer.message.contains("Results for 2 runs are still downloading."))
        #expect(transfer.message.contains("finish saving results for 2 runs"))
        #expect(!transfer.message.contains("will stop"))
        #expect(ClientJobs.QuitConfirmation(stages: []) == nil)
    }

    @Test func onlyCommandLineResultsHaveFoldersWithoutARunPlan() {
        #expect(LocalRun(folders: [], plan: nil).usedCommandLine)
        #expect(!LocalRun(folders: nil, plan: nil).usedCommandLine)
        #expect(!LocalRun(folders: nil, plan: RunPlan()).usedCommandLine)
    }

    @Test func stopInstructionsIdentifyWhereTheRunStarted() {
        let client = HostPairing(id: UUID(), name: "Laptop", key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.test)))
        var run = HostRun(operation: operation, client: client)
        run.runner = "Mini"
        run.state = .running
        let other = UUID()
        #expect(run.stopInstructions(for: client.id, hasClientJob: true, local: nil) == nil)
        #expect(run.stopInstructions(for: client.id, hasClientJob: false, local: nil) ==
            "This run started outside the app on this Mac. To stop it, cancel the original command or task.")
        #expect(run.stopInstructions(for: other, hasClientJob: false, local: nil) ==
            "This run started from Laptop. To stop it, use that Mac.")

        for local in [LocalRun(folders: nil, plan: RunPlan()), LocalRun(folders: [], plan: nil), LocalRun(folders: nil, plan: nil)] {
            #expect(run.stopInstructions(for: client.id, hasClientJob: false, local: local) == nil)
        }
        run.state = .collecting
        #expect(run.stopInstructions(for: other, hasClientJob: false, local: nil) == nil)
        run.state = .succeeded
        run.finishedAt = .now
        #expect(run.stopInstructions(for: client.id, hasClientJob: false, local: nil) == nil)
        #expect(run.stopInstructions(for: other, hasClientJob: false, local: nil) == nil)
    }

    @Test(arguments: ["", "This Mac"])
    func stopInstructionsDoNotMistakeAnUnnamedClientForThisMac(_ name: String) {
        let client = HostPairing(id: UUID(), name: name, key: Data())
        let operation = RemoteOperation(repository: "App", name: "App", directory: "", command: .xcode(.init(.build)))
        let run = HostRun(operation: operation, client: client)
        #expect(run.stopInstructions(for: UUID(), hasClientJob: false, local: nil) ==
            "This run started from another Mac. To stop it, use that Mac.")
    }

    @Test func anUnreadableRunIndexDropsItsFoldersAndPlanUntilItRecovers() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let id = HostRun.ID(client: UUID(), submission: UUID())
        let index = LocalRun.file(for: id, in: installation)
        let local = LocalRun(folders: [root], plan: RunPlan(scheme: "App"))
        try local.save(to: index)
        let log = root.appending(path: "xcodebuild.log")
        try Data("error: Build failed\n".utf8).write(to: log)
        let results = RunResults(id: id, installation: installation)
        results.update(failed: true, finished: true, running: false, revision: 0)
        let folder = try #require(results.folders.first)
        try await waitUntil { folder.result != nil }
        let contents = try #require(try folder.result?.get())
        #expect(contents.files.map(\.lastPathComponent) == ["xcodebuild.log"])
        #expect(contents.issues == ["error: Build failed"])
        #expect(results.local?.plan?.scheme == "App")

        try FileManager.default.removeItem(at: log)
        try Data("invalid".utf8).write(to: index)
        results.refresh()
        #expect(results.error != nil)
        #expect(results.folders.isEmpty && results.local == nil)

        try local.save(to: index)
        results.refresh()
        #expect(results.error == nil && results.local?.plan?.scheme == "App")
        let restored = try #require(results.folders.first)
        try await waitUntil { restored.result != nil }
        let updated = try #require(try restored.result?.get())
        #expect(updated.files.isEmpty && updated.issues.isEmpty)
    }

    @Test func missingResultFoldersCanBeReadAgainAfterRestoringThem() async throws {
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let model = ResultFolder(folder: folder, failed: true)
        model.refresh()
        #expect(model.isLoading)
        model.stop()
        #expect(!model.isLoading)
        model.refresh()
        try await waitUntil { model.result != nil }
        #expect(throws: ResultFolderView.ReadFailure.missing) { try model.result?.get() }
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appending(path: "xcodebuild.log")
        try Data(String(repeating: "error: Build failed\n", count: 6).utf8).write(to: log)
        model.refresh()
        try await waitUntil { if case .success = model.result { true } else { false } }
        let restored = try #require(try model.result?.get())
        #expect(restored.files.map(\.lastPathComponent) == ["xcodebuild.log"])
        #expect(restored.issues == Array(repeating: "error: Build failed", count: 5))

        model.open(log) { _ in false }
        #expect(model.openFailure == "Could not open xcodebuild.log.")
        model.refresh()
        try await waitUntil { model.openFailure == nil }

        try FileManager.default.removeItem(at: folder)
        model.refresh()
        try await waitUntil { if case .failure = model.result { true } else { false } }
        #expect(throws: ResultFolderView.ReadFailure.missing) { try model.result?.get() }
    }

    @Test func unreadableResultFoldersKeepTheReason() {
        #expect(ResultFolderView.ReadFailure(CocoaError(.fileReadNoPermission)) ==
            .unreadable("You don’t have permission to view its contents."))
        #expect(ResultFolderView.ReadFailure(RemoteOperationFailure("Read failed.")) == .unreadable("Read failed."))
    }

    @Test func aRepeatedRunSendsSourceButLeavesDownloadedResultsOnTheClient() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let output = root.appending(path: "XcodeRunnerOutput")
        let job = output.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", in: root)
        let nested = root.appending(path: "App/XcodeRunnerOutput/" + UUID().uuidString + ".noindex")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try Data().write(to: nested.appending(path: "xcodebuild.log"))
        let manifest = nested.appending(path: "Package.swift")
        try Data().write(to: manifest)
        for name in ["workflow.log", "tracked.txt"] { try Data().write(to: job.appending(path: name)) }
        try await git("add", "*.txt", in: root)
        let link = root.appending(path: UUID().uuidString)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: job)
        let sources = root.appending(path: ".results-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: sources, withIntermediateDirectories: false)
        try Data().write(to: sources.appending(path: "new.swift"))
        let checkout = try await Checkout.containing(root)
        let files = try await checkout.files(excludingResultsIn: output)
        let insideResults = try await Checkout.containing(nested)
        await #expect(throws: RemoteOperationFailure.self) { try await insideResults.requireBuildSource(manifest) }
        #expect(Set(files) == [link.lastPathComponent, sources.lastPathComponent + "/new.swift", "XcodeRunnerOutput/" + job.lastPathComponent + "/tracked.txt"])
    }

    @Test func checkoutDistinguishesDeletedFilesFromUnreadableInputs() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let sources = root.appending(path: "Sources")
        let file = sources.appending(path: "Input.swift")
        let coordinator = FileManager.default
        try coordinator.createDirectory(at: sources, withIntermediateDirectories: true)
        defer { try? coordinator.removeItem(at: root) }
        try await git("init", "--quiet", in: root)
        try Data().write(to: file)
        try await git("add", "Sources/Input.swift", in: root)
        let checkout = try await Checkout.containing(root)

        do {
            try coordinator.setAttributes([.posixPermissions: 0o000], ofItemAtPath: sources.path)
            defer { try? coordinator.setAttributes([.posixPermissions: 0o700], ofItemAtPath: sources.path) }
            let failure = await #expect(throws: CocoaError.self) { _ = try await checkout.files() }
            #expect(failure?.code == .fileReadNoPermission)
        }

        try coordinator.removeItem(at: file)
        #expect(try await checkout.files().isEmpty)
        try coordinator.removeItem(at: sources)
        try Data().write(to: sources)
        #expect(try await checkout.files() == ["Sources"])

        try coordinator.removeItem(at: sources)
        let replacement = root.appending(path: "New")
        try coordinator.createDirectory(at: replacement, withIntermediateDirectories: false)
        try Data().write(to: replacement.appending(path: "Input.swift"))
        try coordinator.createSymbolicLink(atPath: sources.path, withDestinationPath: "New")
        #expect(try await checkout.files().sorted() == ["New/Input.swift", "Sources"])
    }

    @Test func checkoutAddsOnlyTheSelectedIgnoredPaths() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let package = root.appending(path: "Generated/Local Package")
        try FileManager.default.createDirectory(at: package.appending(path: "Empty"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", in: root)
        try Data("Generated/\nVersion.txt\n".utf8).write(to: root.appending(path: ".gitignore"))
        for path in ["Generated/Unselected", "Generated/Local Package/Package.swift", "Generated/Local Package/.git", "Version.txt"] {
            try Data().write(to: root.appending(path: path))
        }
        let tracked = "Generated/Local Package/tracked.swift"
        let renamed = "Generated/Local Package/Tracked.swift"
        try Data().write(to: root.appending(path: tracked))
        try await git("add", "-f", tracked, in: root)
        let intermediate = root.appending(path: "rename-in-progress")
        try FileManager.default.moveItem(at: root.appending(path: tracked), to: intermediate)
        try FileManager.default.moveItem(at: intermediate, to: root.appending(path: renamed))
        let trackedEntry = FileManager.default.fileExists(atPath: root.appending(path: tracked).path) ? tracked : renamed

        let generated = package.deletingLastPathComponent()
        let originalDirectory = "Generated/PackageFolder"
        let renamedDirectory = "Generated/packageFolder"
        try FileManager.default.createDirectory(at: root.appending(path: originalDirectory), withIntermediateDirectories: false)
        try Data().write(to: root.appending(path: originalDirectory + "/Manifest"))
        try await git("add", "-f", originalDirectory + "/Manifest", in: root)
        try FileManager.default.moveItem(at: root.appending(path: originalDirectory), to: intermediate)
        try FileManager.default.moveItem(at: intermediate, to: root.appending(path: renamedDirectory))
        try Data().write(to: root.appending(path: renamedDirectory + "/Input"))
        let trackedDirectory = FileManager.default.fileExists(atPath: root.appending(path: originalDirectory).path)
            ? originalDirectory : renamedDirectory

        try FileManager.default.createSymbolicLink(
            atPath: generated.appending(path: "Package Alias").path, withDestinationPath: "Local Package"
        )
        try FileManager.default.createSymbolicLink(
            atPath: generated.appending(path: "Checkout Alias").path, withDestinationPath: ".."
        )
        let alias = FileManager.default.fileExists(atPath: generated.appending(path: "package alias").path)
            ? "package alias/" : "Package Alias/"
        let checkout = try await Checkout.containing(generated)
        let output = root.appending(path: "XcodeRunnerOutput")
        let files = try await checkout.files(
            including: ["Local Package", "Local Package/Package.swift", "packageFolder", alias, "Checkout Alias", "../Version.txt"],
            excludingResultsIn: output
        )
        #expect(files.sorted() == ([
            ".gitignore", "Generated/Checkout Alias", "Generated/Local Package/Empty", "Generated/Local Package/Package.swift",
            "Generated/Package Alias", "Version.txt", trackedEntry, trackedDirectory + "/Manifest", trackedDirectory + "/Input",
        ]).sorted())
    }

    @Test func checkoutRejectsInvalidPathsBeforeTransfer() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let directory = root.appending(path: "Checkout")
        let generated = directory.appending(path: "Generated")
        let outside = root.appending(path: "Outside")
        for folder in [generated, outside] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        defer { try? FileManager.default.removeItem(at: root) }
        try await git("init", "--quiet", in: directory)
        try Data().write(to: outside.appending(path: "Input"))
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "External"), withDestinationURL: outside)
        try FileManager.default.createSymbolicLink(at: directory.appending(path: "Alias"), withDestinationURL: generated)
        let checkout = try await Checkout.containing(directory)
        let output = directory.appending(path: "Alias/Results")
        for (path, diagnostic) in [
            ("Missing", "does not exist"),
            ("Missing/../Generated", "does not exist"),
            ("../Outside/Input", "inside the checkout"),
            ("External/Input", "symlinked parent"),
            ("External/../Generated", "symlinked parent"),
            ("External", "outside the checkout"),
            (".git/config", "cannot include Git metadata"),
            ("Generated", "overlaps --output-directory"),
        ] {
            let failure = await #expect(throws: RemoteOperationFailure.self) {
                try await checkout.files(including: [path], excludingResultsIn: output)
            }
            #expect(failure?.localizedDescription.contains(diagnostic) == true)
        }

        let pairing = HostPairing(id: UUID(), name: "Coordinator", key: Data(repeating: 1, count: 32))
        let host = PairedMac(pairing: pairing, hostID: UUID())
        let failure = await #expect(throws: RemoteOperationFailure.self) {
            try await RemoteOperationClient.run(
                ["test"], in: checkout, host: host, outputDirectory: output, includePaths: ["Missing"],
                endpoint: { _ in throw HostLinkError.unexpectedReply }, output: { _ in }
            )
        }
        #expect(failure?.localizedDescription.contains("--include-path does not exist") == true)
    }
}
