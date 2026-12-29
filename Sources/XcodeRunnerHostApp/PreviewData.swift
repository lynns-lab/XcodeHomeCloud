#if DEBUG
import AppKit
import Foundation
import Network
import SecretsManagerKit
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// Keeps preview sign-ins and pairings out of the Keychain.
final class PreviewSecretStore: SecretStore {
    private let data = Mutex<Data?>(nil)

    func read() -> Data? { data.withLock { $0 } }
    func write(_ data: Data) { self.data.withLock { $0 = data } }
    func insert(_ value: Data) throws {
        try data.withLock {
            guard $0 == nil else { throw CocoaError(.fileWriteFileExists) }
            $0 = value
        }
    }
    func remove() { data.withLock { $0 = nil } }
}

/// What the previews show: Macs whose settings are in temporary folders, with GitHub answered in memory and without
/// Bonjour.
@MainActor
enum HostPreview {
    static let actionRun = ActionsView.Selection(
        source: .init(login: "example", repository: GitHubRepository(id: 1, fullName: "example/App")),
        run: ActionRun(id: 42, name: "CI", displayTitle: "Check the release build", runNumber: 42, runAttempt: 1,
                       event: "push", headBranch: "main", headSha: "abc1234", status: "completed", conclusion: "failure",
                       createdAt: Date(timeIntervalSince1970: 1_800_000_000),
                       htmlUrl: URL(string: "https://github.com/example/App/actions/runs/42")!,
                       runStartedAt: Date(timeIntervalSince1970: 1_800_000_000),
                       updatedAt: Date(timeIntervalSince1970: 1_800_000_228), actor: .init(login: "example"))
    )

    static func actionDetails() -> ActionDetails {
        let details = ActionDetails()
        Task {
            await details.watch(attempt: actionRun.run.runAttempt) { _ in actionJobs }
            await details.loadSummary(for: actionRun.run) { _ in
                ActionSummary(artifacts: 1, cache: .init(hits: 243, cacheableTasks: 268))
            }
        }
        return details
    }

    static var actionJobs: HostLinkReply {
        func job(_ id: Int64, _ name: String, _ start: TimeInterval, _ duration: TimeInterval,
                 _ runner: String, conclusion: String = "success") -> ActionJob {
            let date = actionRun.run.createdAt.addingTimeInterval(start)
            let end = date.addingTimeInterval(duration)
            return ActionJob(id: id, name: name, status: "completed", conclusion: conclusion, htmlUrl: nil,
                             steps: [.init(name: "Set up job", number: 1, status: "completed", conclusion: "success",
                                           startedAt: date, completedAt: date.addingTimeInterval(3)),
                                     .init(name: name, number: 2, status: "completed", conclusion: conclusion,
                                           startedAt: date.addingTimeInterval(3), completedAt: end)],
                             startedAt: date, completedAt: end, runnerName: runner)
        }
        let jobs = [
            job(1, "Build", 0, 98, "Mac Studio"),
            job(2, "Lint", 0, 32, "Mac mini"),
            job(3, "Test (macOS)", 98, 62, "Mac Studio"),
            job(4, "Test (iOS)", 98, 112, "Mac mini", conclusion: "failure"),
            job(5, "Build documentation", 98, 42, "MacBook Pro"),
            job(6, "Check licenses", 32, 17, "Mac mini"),
            job(7, "Upload coverage", 210, 14, "Mac Studio"),
            job(8, "Collect results", 210, 18, "Mac mini"),
            ActionJob(id: 9, name: "Publish", status: "completed", conclusion: "skipped", htmlUrl: nil, steps: nil),
        ]
        let graph = ActionJobGraph(jobs: [
            .init(id: "build", jobIDs: [1], needs: []),
            .init(id: "lint", jobIDs: [2], needs: []),
            .init(id: "test", jobIDs: [3, 4], needs: ["build"]),
            .init(id: "docs", jobIDs: [5], needs: ["build"]),
            .init(id: "licenses", jobIDs: [6], needs: ["lint"]),
            .init(id: "coverage", jobIDs: [7], needs: ["test"]),
            .init(id: "results", jobIDs: [8], needs: ["build", "test", "docs", "licenses"]),
            .init(id: "publish", jobIDs: [9], needs: ["coverage", "results"]),
        ], reason: nil)
        return .actionJobs(jobs, status: "completed", conclusion: "failure", dependencies: graph)
    }

    /// The Macs that previews list under Runners.
    static let managedMacs = ["MacBook Air", "Mac Studio"].enumerated().map { index, name in
        PairedMac(
            pairing: HostPairing(id: UUID(uuidString: "6F1C0B7E-2D7A-4C55-9E0B-3E0D2B7C1A0\(index)")!, name: name, key: Data(count: 32)),
            hostID: UUID()
        )
    }

    enum Pairing {
        case none
        case managing
        /// Manages the preview Macs, and the first one answers until it `stopsAnswering`.
        case managingConnected(stopsAnswering: Bool)
        case managed(by: String)
        case waitingToPair
        /// Another Mac asks to manage this one.
        case asked(by: String)
        /// Manages the preview Macs while other Macs show this one.
        case shown(on: [String])
        /// Another Mac asks to show this one.
        case askedToShow(by: String)
    }

    /// The Xcodes that the previews' Macs list, in place of the ones on the Mac that shows the preview.
    static let xcodes = [
        InstalledXcode(application: URL(filePath: "/Applications/Xcode_27.2.app"), version: "27.2", build: "27B48"),
        InstalledXcode(application: URL(filePath: "/Applications/Xcode_26.6.app"), version: "26.6", build: "17F42"),
    ]

    /// A coordinator window's content, which shows `pane` of a Mac with `settings(isSignedIn:pairing:isPaused:savedXcodeIsRemoved:)`.
    static func hostWindow(
        pane: HostPane, isSignedIn: Bool, pairing: Pairing = .none, isPaused: Bool = false, savedXcodeIsRemoved: Bool = false
    ) -> ClientSplitViewController {
        let settings = settings(
            isSignedIn: isSignedIn, pairing: pairing, isPaused: isPaused, savedXcodeIsRemoved: savedXcodeIsRemoved
        )
        let hosts = PairedMacs(store: PreviewSecretStore(), name: HostPane.macName, role: .client, browses: false)
        return ClientSplitViewController(model: ClientWindowModel(pairing: hosts, service: settings, pane: pane))
    }

    /// A Mac's settings.
    ///
    /// - Parameter savedXcodeIsRemoved: Whether the Mac's saved Xcode is none of the ones that it lists.
    static func settings(
        isSignedIn: Bool, pairing: Pairing = .none, isPaused: Bool = false, savedXcodeIsRemoved: Bool = false
    ) -> HostSettingsModel {
        let installation = HostInstallation(homeDirectory: .temporaryDirectory.appending(path: UUID().uuidString))
        let github = gitHubSettings(installation: installation, isSignedIn: isSignedIn)
        let managingHost = PreviewSecretStore()
        let managedMacStore = PreviewSecretStore()
        switch pairing {
        case .managing, .managingConnected: try? managedMacStore.write(JSONEncoder().encode(managedMacs))
        case .managed(let name):
            let coordinator = HostPairing(id: UUID(), name: name, key: Data(count: 32))
            try? managingHost.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), coordinator: coordinator)))
        case .shown(let names):
            try? managedMacStore.write(JSONEncoder().encode(managedMacs))
            let clients = names.map { HostPairing(id: UUID(), name: $0, key: Data(count: 32)) }
            try? managingHost.write(JSONEncoder().encode(HostManagement.Record(hostID: UUID(), clients: clients)))
        case .none, .waitingToPair, .asked, .askedToShow: break
        }
        if savedXcodeIsRemoved {
            // An app in the Mac's temporary folder is on no Mac that shows the preview.
            let removed = InstalledXcode(
                application: installation.applicationsDirectory.appending(path: "Xcode_26.5.app"), version: "26.5", build: nil
            )
            _ = try? installation.saveDeveloperDirectory(removed.developerDirectory)
        }
        let settings = HostSettingsModel(
            installation: installation, github: github,
            management: HostManagement(store: managingHost, name: HostPane.macName, advertises: false),
            managedMacs: PairedMacs(store: managedMacStore, name: HostPane.macName, role: .coordinator, browses: false),
            installedXcodes: { [xcodes] in xcodes }
        )
        switch pairing {
        case .waitingToPair: settings.management.allowManagement()
        case .asked(let name):
            requestPairing(
                from: PairedMacs(store: PreviewSecretStore(), name: name, role: .coordinator, browses: false), with: settings.management
            )
        case .askedToShow(let name):
            requestPairing(
                from: PairedMacs(store: PreviewSecretStore(), name: name, role: .client, browses: false), with: settings.management
            )
        case .managingConnected(let stopsAnswering):
            connect(managedMacs[0], to: settings.managedMacs, stopsAnswering: stopsAnswering)
        case .managing, .shown: settings.managedMacs.browsingStateChanged(.ready, discoveryTimeout: .zero)
        case .none, .managed: break
        }
        settings.hostState = .running
        settings.storageDidBecomeAvailable(HostInstallation.Storage(directory: installation.hostRoot.appending(path: "Storage")))
        if isPaused { settings.setPaused(true) }
        if isSignedIn {
            settings.runners = [
                RunnerSettingsRow(directory: installation.legacyRunnersRoot.appending(path: "1"), name: "Mac-mini-XcodeRunnerKit-1", state: isPaused ? .finishing : .running, configurationError: nil),
                RunnerSettingsRow(directory: installation.legacyRunnersRoot.appending(path: "2"), name: "Mac-mini-App-1", state: isPaused ? .paused : .starting, configurationError: nil),
            ]
        }
        Task {
            await settings.configureDefaultPool()
            await settings.refreshPoolStatus()
            await github.restore()
        }
        return settings
    }

    /// GitHub settings that are answered in memory, with two selected repositories when signed in.
    static func gitHubSettings(installation: HostInstallation, isSignedIn: Bool) -> GitHubHostSettings {
        let repositories = #"""
        {"repositories":[
            {"id":1,"full_name":"lynns-lab/XcodeHomeCloud","private":false,"visibility":"public"},
            {"id":2,"full_name":"example/App","private":true,"visibility":"private"},
            {"id":3,"full_name":"example/Website","private":true,"visibility":"private"}
        ]}
        """#
        let store = PreviewSecretStore()
        if isSignedIn {
            try? GitHubHostConfiguration(repositories: [
                GitHubRepository(id: 1, fullName: "lynns-lab/XcodeHomeCloud", isPrivate: false, visibility: "public"),
                GitHubRepository(id: 2, fullName: "example/App", isPrivate: true, visibility: "private"),
            ]).save(to: installation.hostRoot.appending(path: "github-host.json"))
            try? store.write(JSONEncoder().encode(GitHubCredentials(
                clientID: GitHubApp.xcodeHomeRunner.clientID, account: GitHubAccount(id: 1, login: "lynnswap"), accessToken: "preview",
                refreshToken: nil, expiresAt: nil, refreshExpiresAt: nil
            )))
        }
        let client = GitHubClient(transport: { request in
            let body: String
            switch request.url?.path {
            case "/user/installations": body = #"{"installations":[{"id":1}]}"#
            case let path? where path.hasSuffix("/actions/runs"):
                body = #"{"workflow_runs":[{"id":10,"name":"Xcode CI","display_title":"Update test plan","run_number":58,"run_attempt":1,"event":"push","head_branch":"main","head_sha":"a9f5b46","status":"completed","conclusion":"failure","created_at":"2026-12-11T08:12:44Z","html_url":"https://github.com/example/App/actions/runs/10"}]}"#
            case let path? where path.hasSuffix("/jobs"):
                body = #"{"jobs":[{"id":1,"name":"Build","status":"completed","conclusion":"success"},{"id":2,"name":"Tests","status":"completed","conclusion":"failure","steps":[{"number":1,"name":"Check out sources","status":"completed","conclusion":"success"},{"number":2,"name":"Test Reader","status":"completed","conclusion":"failure"}],"html_url":"https://github.com/example/App/actions/runs/10/job/2"}]}"#
            default: body = repositories
            }
            return (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        })
        return GitHubHostSettings(
            installation: installation, pool: HostExecutionPool(directory: installation.poolDirectory), client: client,
            authentication: GitHubAuthentication(clientID: GitHubApp.xcodeHomeRunner.clientID, client: client, store: store),
            openURL: { _ in false }
        )
    }

    /// Answers as `mac` over the loopback interface with its own settings, and has `macs` read them as browsing does.
    ///
    /// - Parameter managing: A Mac that the answering Mac manages, which a paired Mac then lists under it.
    static func connect(_ mac: PairedMac, to macs: PairedMacs, stopsAnswering: Bool, managing managed: PairedMac? = nil) {
        let store = PreviewSecretStore()
        let pairing = HostPairing(id: mac.id, name: HostPane.macName, key: mac.pairing.key)
        let record = switch macs.role {
        case .coordinator: HostManagement.Record(hostID: mac.hostID, coordinator: pairing)
        case .client: HostManagement.Record(hostID: mac.hostID, clients: [pairing])
        }
        try? store.write(JSONEncoder().encode(record))
        let installation = HostInstallation(homeDirectory: .temporaryDirectory.appending(path: UUID().uuidString))
        let managedMacs = PreviewSecretStore()
        if let managed { try? managedMacs.write(JSONEncoder().encode([managed])) }
        let settings = HostSettingsModel(
            installation: installation, github: gitHubSettings(installation: installation, isSignedIn: true),
            management: HostManagement(store: store, name: mac.name, advertises: false),
            managedMacs: PairedMacs(store: managedMacs, name: mac.name, role: .coordinator, browses: false)
        )
        if let managed { connect(managed, to: settings.managedMacs, stopsAnswering: false) }
        settings.hostState = .running
        if let storage = try? installation.initializeStorage() { settings.storageDidBecomeAvailable(storage) }
        settings.runners = [
            RunnerSettingsRow(directory: installation.legacyRunnersRoot.appending(path: "1"), name: "\(mac.name)-XcodeRunnerKit-1", state: .running, configurationError: nil),
        ]
        settings.management.start()
        if macs.role == .client {
            for (index, scheme) in ["Reader", "Networking", "Reader", "Widget", "Reader"].enumerated() {
                let operation = RemoteOperation(repository: "sample", name: "Reader", directory: "",
                    command: .xcode(.init(index.isMultiple(of: 2) ? .test : .build, arguments: ["--scheme=" + scheme])))
                let date = Date.now.addingTimeInterval(-Double(5 - index) * 360)
                var run = HostRun(operation: operation, client: pairing, requestedAt: date)
                run.runner = index.isMultiple(of: 2) ? mac.name : managed?.name
                run.startedAt = date.addingTimeInterval(12)
                run.state = index == 4 ? .running : (index == 2 ? .failed : .succeeded)
                if index < 4 {
                    run.exitCode = index == 2 ? 65 : 0
                    run.compilationCache = .init(hits: [0, 119, 87, 243][index], cacheableTasks: 268)
                    run.finishedAt = date.addingTimeInterval(Double(65 + index * 43))
                }
                settings.operations.history.begin(run)
            }
        }
        Task {
            await settings.configureDefaultPool()
            if macs.role == .client {
                _ = try? await settings.pool.configureHosted(.init(macOSJobs: 2, checkJobs: 1))
            }
            await settings.refreshPoolStatus()
            await settings.github.restore()
            // The preview shows the Mac as not found if it cannot listen.
            while settings.management.ports[mac.id] == nil {
                do { try await Task.sleep(for: .milliseconds(10)) } catch { return }
            }
            guard let port = settings.management.ports[mac.id] else { return }
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
            await macs.checkStatus(of: mac.id, at: endpoint)
            if stopsAnswering {
                await settings.management.shutDown()
                await macs.checkStatus(of: mac.id, at: endpoint)
            } else {
                // The task keeps the Mac's settings, which its pairing listener answers from, while the preview shows it.
                do { try await Task.sleep(for: .seconds(3600)) } catch {}
            }
        }
    }

    /// Pairs over loopback so previews can show either end of the request.
    static func requestPairing(from macs: PairedMacs, in model: AddMacModel? = nil, with management: HostManagement) {
        switch macs.role {
        case .coordinator: management.allowManagement()
        case .client: management.allowClient()
        }
        Task {
            // The preview shows the request while both Macs wait, and shows nothing if it fails.
            do {
                while let window = management.pairingWindow {
                    guard let port = window.port, model == nil || macs.isDiscovering else {
                        try await Task.sleep(for: .milliseconds(10))
                        continue
                    }
                    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
                    if let model {
                        macs.pairableMacsChanged([.init(id: "preview", name: management.name, endpoint: endpoint)])
                        model.pair()
                    } else {
                        try await macs.pair(at: endpoint)
                    }
                    return
                }
            } catch {}
        }
    }

    /// The managed runner shown on the paired Mac.
    static let hostManagedMac = PairedMac(pairing: HostPairing(id: UUID(), name: "MacBook Air", key: Data(count: 32)), hostID: UUID())

    /// A client window's content. Its coordinator answers over the loopback interface unless it is `notFound`.
    static func client(
        hasHost: Bool, notFound: Bool = false, pane: HostPane? = nil
    ) -> ClientSplitViewController {
        let store = PreviewSecretStore()
        let host = PairedMac(pairing: HostPairing(id: UUID(), name: "Mac mini", key: Data(count: 32)), hostID: UUID())
        if hasHost { try? store.write(JSONEncoder().encode([host])) }
        let hosts = PairedMacs(store: store, name: HostPane.macName, role: .client, browses: false)
        if notFound { hosts.browsingStateChanged(.ready, discoveryTimeout: .zero) }
        else if hasHost { connect(host, to: hosts, stopsAnswering: false, managing: hostManagedMac) }
        return ClientSplitViewController(
            model: ClientWindowModel(pairing: hosts, pane: pane)
        )
    }
}
#endif
