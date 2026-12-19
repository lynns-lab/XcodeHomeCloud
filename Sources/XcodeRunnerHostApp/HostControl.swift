import ArgumentParser
import ComputeKit
import Foundation
import ParameterStoreKit
import SecretsManagerKit
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// The commands of `xcode-runner host` that read and change a host as its window does.
///
/// `xcode-runner` starts the app with them after `--control --`: they send a host the requests that a dashboard
/// sends it, whose types are the app's, and the host answers them as it answers a dashboard. The commands support JSON
/// and fail with the host's reason when the host refuses.
struct HostControl: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcode-runner host",
        abstract: "Manage the paired host and its runners, or the local service on an unpaired host Mac.",
        subcommands: [
            Status.self, Runs.self, Runners.self, Runtimes.self, Configure.self, Pause.self, Resume.self, Restart.self, Labels.self, GitHub.self, Repositories.self, Secrets.self, Pairing.self, Macs.self, VMCommand.self,
        ]
    )

    /// The settings that a Mac's pane saves with Save, for the host on this Mac or on another one.
    /// `xcode-runner host settings` changes the same settings on this Mac, with a catalog of their types.
    struct Configure: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change the job limit, Simulator retention, Xcode, build service, storage folder, or repository selection.",
            discussion: """
                Each option is one change, applied in the order above, and prints the host's answer as JSON. The \
                repository selection is a command of its own.
                """
        )

        @Option(name: [.customLong("simulator-jobs"), .customLong("maximum-jobs")], help: "Maximum concurrent Simulator jobs. Zero disables admission.")
        var maximumJobs: Int?
        @Option(name: .customLong("vm-count"), help: "Concurrent public VMs (0, 1 or 2). Zero drains public jobs.")
        var vmCount: Int?
        @Option(help: "Count public VM jobs against --simulator-jobs and let Simulators reclaim idle VMs (true or false).")
        var shareSimulatorSlots: Bool?
        @Option(name: .customLong("macos-jobs"), help: "Maximum concurrent native macOS builds and tests.")
        var macOSJobs: Int?
        @Option(help: "Maximum concurrent jobs explicitly routed to the short-check queue.")
        var checkJobs: Int?
        @Option(help: "How long idle Simulators are kept: `forever`, or a number of minutes.")
        var simulatorRetention: String?
        @Option(help: "The Xcode for jobs that name none: an Xcode's Contents/Developer path, or `system` for the system's selection.")
        var xcode: String?
        @Option(help: "The build service for jobs that name none: the path of its executable, or `none` to save no path.")
        var buildService: String?
        @Option(help: "Storage folder on the runner. Private runners apply it at restart. Public runners copy the template to a new folder between jobs.")
        var storage: String?
        @Option(help: "Move the public VM image after active jobs finish.") var vmStorage: String?
        @Option(help: "Change native job storage on a Mac with public VMs.") var nativeStorage: String?
        @Option(parsing: .upToNextOption, help: "The IDs of the repositories whose runners the host registers, as `github status` lists them. They replace the selection.")
        var repositories: [Int] = []
        @Flag(help: "Select no repository, which removes the host's runners.")
        var noRepositories = false

        @OptionGroup var mac: MacOption

        func validate() throws {
            if let vmCount, !HostExecutionPool.Configuration.supportedVMCounts.contains(vmCount) {
                throw ValidationError("Use --vm-count 0, 1 or 2.")
            }
            if vmStorage != nil && (!settingsRequests.isEmpty || selection != nil) {
                throw ValidationError("Move VM storage in a separate command.")
            }
            if nativeStorage != nil && storage != nil { throw ValidationError("Choose one native storage folder.") }
            guard !settingsRequests.isEmpty || selection != nil || vmStorage != nil else {
                throw ValidationError("Name a setting to change.")
            }
            if let simulatorRetention, simulatorRetention != "forever", Int(simulatorRetention) == nil {
                throw ValidationError("--simulator-retention takes `forever` or a number of minutes.")
            }
            guard repositories.isEmpty || !noRepositories else {
                throw ValidationError("Pass repository IDs or --no-repositories, not both.")
            }
            guard selection == nil || mac.mac == nil else {
                throw ValidationError("A managed Mac's runners are registered by its host. Select repositories without --mac.")
            }
            // The host registers runners after a changed limit, and takes no selection while it does.
            guard selection == nil || settingsRequests.isEmpty else {
                throw ValidationError("Select repositories in a command of their own, after the host applied the other settings.")
            }
        }

        /// The changes to the host's settings that the options ask for, in the order of the window's sections.
        var settingsRequests: [HostSettingsRequest] {
            var requests: [HostSettingsRequest] = []
            let retention: HostExecutionPool.SimulatorRetention? = simulatorRetention.map {
                $0 == "forever" ? .forever : .idleTimeout(minutes: Int($0) ?? 0)
            }
            let update = HostExecutionPool.ConfigurationUpdate(
                maximumConcurrentJobs: maximumJobs, simulatorRetention: retention, macOSJobs: macOSJobs, checkJobs: checkJobs,
                vmCount: vmCount, shareSimulatorSlots: shareSimulatorSlots
            )
            if !update.isEmpty {
                requests.append(shareSimulatorSlots == nil ? .configureRunner(update) : .configureSharedRunner(update))
            }
            if let xcode { requests.append(.saveXcode(developerDirectory: xcode == "system" ? nil : xcode)) }
            if let buildService { requests.append(.saveBuildService(path: buildService == "none" ? nil : buildService)) }
            if let storage = nativeStorage ?? storage { requests.append(.saveStorage(directory: storage)) }
            return requests
        }

        /// The repository selection that the options ask for.
        var selection: Swift.Set<Int>? {
            noRepositories ? [] : repositories.isEmpty ? nil : Swift.Set(repositories)
        }

        func run() async throws {
            let host = try await mac.destination()
            if let vmStorage {
                try await HostControl.publicChange(.saveStorage(directory: vmStorage), host: host, mac: mac.mac)
                return
            }
            if storage != nil || nativeStorage != nil {
                let report = try await HostControl.settings(host: host, mac: mac.mac)
                if storage != nil, report?.publicVM != nil || report?.vmError != nil {
                    throw HostSettingsError("Specify --native-storage or --vm-storage on a Mac with a VM template.")
                }
                if nativeStorage != nil && report == nil { throw HostSettingsError("Native storage is unavailable.") }
            }
            if let vmCount, let name = mac.mac,
               let dedicated = try await HostControl.managedRunner(name, on: host, over: .init()).1 {
                guard settingsRequests.count == 1, maximumJobs == nil, macOSJobs == nil, checkJobs == nil,
                      simulatorRetention == nil, shareSimulatorSlots == nil, PublicRunnerStatus.supportedVMCounts.contains(vmCount),
                      dedicated.target != nil else {
                    throw HostSettingsError("Update the dedicated VM service to change native limits or disable public VMs.")
                }
                try await HostControl.setVMCount(vmCount, mac: name, on: host)
                return
            }
            for request in settingsRequests { try await HostControl.perform(request, host: host, mac: mac.mac) }
            if let selection { try await HostControl.perform(.github(.selectRepositoriesWithPrivateRunners(selection)), on: host) }
        }
    }

    /// The Macs that a host manages: the Runners section of its window. The host pairs with a Mac that allowed a
    /// managing host, with `pairing allow manager` there, and then registers that Mac's runners as its own.
    struct Macs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage pairings with other Macs. Use host runners to see all runner Macs and free slots.",
            subcommands: [Status.self, Pair.self, Remove.self]
        )

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Print paired Macs in macs and native capacity and public VM status in runnerMacs."
            )

            func run() async throws { try HostControl.write(try await HostControl.macs(.read(refreshing: nil), on: HostControl.destination())) }
        }

        struct Pair: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Pair the host with a Mac that waits for a managing host, given the code that the Mac shows.",
                discussion: """
                    Run `xcode-runner host pairing allow manager` on the Mac first. This command has the host find \
                    the Mac and prints the code that the host shows for the pairing. It then reads the code that \
                    the Mac shows from standard input, and has the host pair if the two are the same. The Mac needs \
                    the host's code as well, with `xcode-runner host pairing confirm`.
                    """
            )

            @Argument(help: "The Mac's name, as it is named on the network.")
            var mac: String
            @Option(help: "How many seconds the host looks for the Mac.")
            var timeout = 60

            func run() async throws {
                let mac = mac
                let report = try await HostControl.pairManagedMac(named: mac, on: HostControl.destination(), timeout: .seconds(timeout)) { shown in
                    try HostControl.write(shown)
                } otherCode: {
                    // Reading blocks its thread, and the host is read meanwhile.
                    let line = await Task.detached { readLine() }.value
                    guard let code = line?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else {
                        throw HostSettingsError("Standard input ended without the code that \(mac) shows.")
                    }
                    return code
                }
                try HostControl.write(report)
            }
        }

        struct Remove: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "End the host's pairing with a Mac that it manages. The Mac's runners stay registered."
            )

            @Argument(help: "The Mac's name or ID, as `status` prints them.")
            var mac: String

            func run() async throws {
                let host = try await HostControl.destination()
                let listed = try await HostControl.macs(.read(refreshing: nil), on: host).macs.filter {
                    $0.name == mac || $0.id.uuidString.caseInsensitiveCompare(mac) == .orderedSame
                }
                guard let match = listed.first else { throw HostSettingsError("The host manages no Mac named \(mac).") }
                guard listed.count == 1 else {
                    throw HostSettingsError("The host manages \(listed.count) Macs named \(mac). Pass the ID of one.")
                }
                let report = try await HostControl.macs(.remove(mac: match.id), on: host)
                try HostControl.write(report)
                if report.macs.contains(where: { $0.id == match.id }) {
                    throw HostSettingsError(report.message ?? "The host could not remove \(mac).")
                }
            }
        }
    }

    /// The window's Management and Dashboards sections: the Macs that this host is paired with.
    ///
    /// Two Macs pair once each was told the code that the other shows, which is the same code unless someone on the
    /// network changed the keys between them. In the window a person compares the codes; `confirm` takes the other
    /// Mac's code and compares it itself, so whoever runs commands on both Macs pairs them.
    struct Pairing: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Pair this host with a dashboard or a managing Mac, and list or remove its pairings.",
            subcommands: [
                Status.self, Allow.self, Confirm.self, Refuse.self, Cancel.self, Request.self, Remove.self, StopManagement.self,
            ]
        )

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Print the paired Macs, and the Mac that asks to pair with its code, as JSON."
            )

            func run() async throws {
                guard await HostControl.runsHost else {
                    let hosts = await HostControl.dashboardPairing()
                    return try HostControl.write(await DashboardPairingReport(hosts))
                }
                try HostControl.write(try await HostControl.pairing(.read))
            }
        }

        struct Request: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Pair this Mac's dashboard with a host that waits for one, given the code that the host shows.",
                discussion: """
                    Run `xcode-runner host pairing allow dashboard` on the host first. This command finds the host \
                    on the local network and prints the code that this Mac shows for the pairing. It then reads the \
                    code that the host shows from standard input, and pairs if the two are the same. The host needs \
                    this Mac's code as well, with `xcode-runner host pairing confirm`.
                    """
            )

            @Argument(help: "The host's name, as its Mac is named on the network.")
            var host: String
            @Option(help: "How many seconds to look for the host.")
            var timeout = 60

            func run() async throws {
                guard await !HostControl.runsHost else {
                    throw HostSettingsError("This Mac runs a host, which pairs with the Macs that it manages in its window.")
                }
                let hosts = await HostControl.dashboardPairing()
                if let host = await hosts.macs.first {
                    throw HostSettingsError("Disconnect \(host.name) before pairing this dashboard with a host.")
                }
                await hosts.start()
                await hosts.discoverPairableMacs()
                let deadline = ContinuousClock.now + .seconds(timeout)
                var found: PairedMacs.PairableMac?
                while found == nil {
                    let named = await hosts.pairableMacs.filter { $0.name == host }
                    guard named.count <= 1 else {
                        throw HostSettingsError("\(named.count) Macs named \(host) wait to pair. Rename one, or pair in the window.")
                    }
                    found = named.first
                    if found == nil {
                        guard ContinuousClock.now < deadline else {
                            throw HostSettingsError(
                                await hosts.discoveryMessage ?? "No Mac named \(host) waits for a dashboard on the local network."
                            )
                        }
                        try await Task.sleep(for: .milliseconds(500))
                    }
                }
                guard let found else { return }
                _ = try await hosts.pair(with: found.id) { shown in
                    try HostControl.write(shown)
                } otherCode: {
                    // Reading blocks its thread, and the Macs' connection needs the main actor meanwhile.
                    let line = await Task.detached { readLine() }.value
                    guard let code = line?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else {
                        throw HostSettingsError("Standard input ended without the code that \(host) shows.")
                    }
                    return code
                }
                try HostControl.write(await DashboardPairingReport(hosts))
                await hosts.stopDiscoveringPairableMacs()
                await hosts.shutDown()
            }
        }

        struct Allow: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Wait five minutes for a Mac to pair as a dashboard or as the managing Mac."
            )

            @Argument(help: "dashboard: shows this Mac and changes its settings. manager: registers this Mac's runners too.")
            var role: PairingRole
            @Flag(help: "Return once a Mac asked to pair and shows its code, or the wait ended.")
            var wait = false

            func run() async throws {
                var report = try await HostControl.pairing(.allow(role))
                // A wait that starts after this one ended is another one, with another Mac's request.
                let allowed = report.window?.id
                while wait, let window = report.window, window.id == allowed, window.code == nil {
                    try await Task.sleep(for: .seconds(1))
                    report = try await HostControl.pairing(.read)
                }
                try HostControl.write(report)
                if wait, report.window?.id != allowed {
                    throw HostSettingsError(report.message ?? "The wait for a Mac to pair ended.")
                }
            }
        }

        struct Confirm: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Allow the Mac that asks to pair, given the code that it shows.",
                discussion: """
                    The request is refused if this Mac shows another code for it. The command returns once the Macs \
                    are paired, which needs the other Mac's confirmation as well, and fails if they did not pair.
                    """
            )

            @Argument(help: "The code that the other Mac shows for this pairing.")
            var code: String

            func run() async throws {
                var report = try await HostControl.pairing(.confirm(code: code))
                // The wait ends when the other Mac confirmed too, refused, or left, or when its time is over. A wait
                // that starts afterwards is another one.
                let confirmed = report.window?.id
                while let window = report.window, window.id == confirmed {
                    try await Task.sleep(for: .seconds(1))
                    report = try await HostControl.pairing(.read)
                }
                try HostControl.write(report)
                guard let ended = report.ended, ended.id == confirmed, ended.paired != nil else {
                    throw HostSettingsError(report.errorMessage ?? report.message ?? "The Macs did not pair.")
                }
            }
        }

        struct Refuse: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Refuse the Mac that asks to pair, and stop waiting.")

            func run() async throws { try HostControl.write(try await HostControl.pairing(.refuse)) }
        }

        struct Cancel: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Stop waiting for a Mac to pair.")

            func run() async throws { try HostControl.write(try await HostControl.pairing(.cancel)) }
        }

        struct Remove: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Disconnect a pairing on this Mac. Reconnecting requires pairing again."
            )

            @Argument(help: "The paired Mac’s name or ID from pairing status.")
            var dashboard: String

            func run() async throws {
                guard await HostControl.runsHost else { return try await removeHost() }
                let dashboards = try await HostControl.pairing(.read).dashboards
                let named = dashboards.filter { $0.name == dashboard || $0.id.uuidString.caseInsensitiveCompare(dashboard) == .orderedSame }
                guard let match = named.first else {
                    throw HostSettingsError("This host is paired with no dashboard named \(dashboard).")
                }
                guard named.count == 1 else {
                    throw HostSettingsError("This host is paired with \(named.count) dashboards named \(dashboard). Pass the ID of one.")
                }
                try HostControl.write(try await HostControl.pairing(.removeDashboard(match.id)))
            }

            /// Removes a host from this Mac's dashboard, and tells the host if it is found on the network.
            @MainActor private func removeHost() async throws {
                let hosts = HostControl.dashboardPairing()
                let named = hosts.macs.filter { $0.name == dashboard || $0.id.uuidString.caseInsensitiveCompare(dashboard) == .orderedSame }
                guard let match = named.first else {
                    throw HostSettingsError("This Mac's dashboard shows no host named \(dashboard).")
                }
                guard named.count == 1 else {
                    throw HostSettingsError("This Mac's dashboard shows \(named.count) hosts named \(dashboard). Pass the ID of one.")
                }
                // The host forgets this Mac when it is told, so it is looked for first.
                hosts.start()
                let deadline = ContinuousClock.now + .seconds(5)
                while !hosts.hasLegacyHosts, hosts.status(of: match.id) != .online, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(250))
                }
                await hosts.remove(match.id)
                try HostControl.write(DashboardPairingReport(hosts))
                let stayed = hosts.macs.contains { $0.id == match.id }
                await hosts.shutDown()
                if stayed { throw HostSettingsError(hosts.message ?? "Could not remove \(match.name).") }
            }
        }

        struct StopManagement: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "stop-management",
                abstract: "Forget the managing Mac. It can no longer connect until the Macs pair again."
            )

            func run() async throws { try HostControl.write(try await HostControl.pairing(.stopManagement)) }
        }
    }

    struct Secrets: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List secret names stored on the paired managing Mac for a selected private repository."
        )
        @Option(help: "Private repository in owner/name form.") var repository: String

        @MainActor func run() async throws {
            guard let host = try RemoteOperationClient.pairedHost(installation: HostInstallation()) else {
                throw HostSettingsError("Pair a managing host in XcodeHomeRunner first.")
            }
            let report = try await HostControl.github(on: host)
            let request = try Self.request(for: repository, in: report)
            guard case .repositoryEntries(let entries) = try await HostControl.reply(to: .repositoryEntries(request), on: host) else {
                throw HostControl.unexpectedAnswer
            }
            try HostControl.write(entries.map(\.name))
        }

        static func request(for name: String, in report: GitHubReport) throws -> RepositoryEnvironmentRequest {
            let matches = report.environmentRepositories(in: .privateRunners).filter { $0.fullName.caseInsensitiveCompare(name) == .orderedSame }
            guard matches.count == 1, let repository = matches.first else {
                throw HostSettingsError("Select this private repository on the managing Mac first.")
            }
            return .init(repository: repository, kind: .secret, action: .list)
        }
    }

    /// The GitHub pane's controls. The repository selection is a setting of `xcode-runner host settings`.
    struct Repositories: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List or update one repository group on the managing host.")
        enum Action: String, ExpressibleByArgument { case list, add, remove }
        enum Visibility: String, ExpressibleByArgument { case `private`, `public` }
        @Argument var action: Action
        @Argument(help: "Repository name in owner/name form.") var repository: String?
        @Option(help: "Repository visibility: private or public.") var visibility: Visibility

        private struct Entry: Encodable {
            let id: Int
            let fullName: String
            let selected: Bool
            let requiresReauthorization: Bool

            init(_ repository: GitHubRepository, in report: GitHubReport) {
                id = repository.id
                fullName = repository.fullName
                selected = report.savedRepositoryIDs.contains(id)
                requiresReauthorization = report.changedVisibility.contains(id)
            }
        }

        func validate() throws {
            guard (action == .list) == (repository == nil) else {
                throw ValidationError("Specify owner/name for add or remove only.")
            }
        }

        @MainActor func run() async throws {
            try await HostControl.write(output(on: HostControl.destination()))
        }

        @MainActor func output(on host: PairedMac?, over bridge: HostSettingsBridge = .init()) async throws -> any Encodable {
            let report = try await HostControl.github(on: host, over: bridge)
            guard let login = report.accountLogin else { throw GitHubError.notSignedIn }
            let scope: RepositoryScope = visibility == .private ? .privateRunners : .publicRunners
            let choices = report.repositories(in: scope)
            guard let repository else {
                return choices.map { Entry($0, in: report) }
            }
            let matches = choices.filter { $0.fullName.caseInsensitiveCompare(repository) == .orderedSame }
            guard matches.count == 1, let choice = matches.first else {
                throw HostSettingsError("Reload GitHub repositories and check the name and visibility of \(repository).")
            }
            if action == .add, report.changedVisibility.contains(choice.id) {
                throw HostSettingsError("Repository visibility changed. Remove \(choice.fullName) and add it again with --visibility \(visibility.rawValue) to authorize jobs.")
            }
            let edits = RepositoryEdits(scope: scope, login: login, added: action == .add ? [choice.id] : [],
                                        removed: action == .remove ? [choice.id] : [])
            // The host refuses failed saves. Registration starts after this reply, which can still show an earlier error.
            let updated = try await HostControl.github(.editRepositories(edits), on: host, over: bridge)
            // Removing a repository GitHub no longer lists also removes it from the choices.
            let current = updated.selectableRepositories.first { $0.id == choice.id } ?? choice
            return Entry(current, in: updated)
        }
    }

    struct GitHub: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "github",
            abstract: "Connect the host to GitHub, and read its sign-in, repositories, and runners.",
            subcommands: [Status.self, Connect.self, Cancel.self, Disconnect.self, Reload.self]
        )

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Print the sign-in, the repositories, and their runners as JSON."
            )

            func run() async throws { try await HostControl.perform(.github(.read), on: HostControl.destination()) }
        }

        struct Connect: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Start a sign-in and print the code to enter on GitHub's page.",
                discussion: """
                    The answer's `signInCode` has the code and the page. The host finishes the sign-in once the code \
                    is entered there; `github status` then names the account. With --wait the command returns when \
                    the sign-in has ended, and fails if it ended without an account.
                    """
            )

            @Flag(help: "Print the code, then wait until the sign-in has ended and print the result.")
            var wait = false

            func run() async throws {
                // The window offers no sign-in while an account is connected, and a sign-in that failed then would
                // leave that account in place of a result.
                let host = try await HostControl.destination()
                let current = try await HostControl.github(on: host)
                // Until the host has read its saved sign-in, it shows no account although it may have one.
                guard current.hasRestored else {
                    throw HostSettingsError("The host has not read its saved GitHub sign-in yet. Try again in a moment.")
                }
                if let login = current.accountLogin {
                    throw HostSettingsError("The host is connected to GitHub as \(login). Disconnect it before connecting again.")
                }
                guard case .github(var report) = try await HostControl.reply(to: .github(.signIn), on: host) else {
                    throw HostControl.unexpectedAnswer
                }
                // The host answers before GitHub issues the code, so that a dashboard can cancel meanwhile.
                while report.isConnecting, report.signInCode == nil {
                    try await Task.sleep(for: .milliseconds(500))
                    report = try await HostControl.github(on: host)
                }
                try HostControl.write(report)
                guard report.signInCode != nil else {
                    throw HostSettingsError(report.errorMessage ?? "The sign-in ended before GitHub issued a code.")
                }
                guard wait else { return }
                while report.isConnecting {
                    try await Task.sleep(for: .seconds(2))
                    report = try await HostControl.github(on: host)
                }
                try HostControl.write(report)
                guard report.accountLogin != nil else {
                    throw HostSettingsError(report.errorMessage ?? "The sign-in ended without an account.")
                }
            }
        }

        struct Cancel: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "End a sign-in that waits for its code.")

            func run() async throws { try await HostControl.perform(.github(.cancelSignIn), on: HostControl.destination()) }
        }

        struct Disconnect: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Sign the host out of GitHub. Its runners stay registered until it is connected again."
            )

            func run() async throws { try await HostControl.change(.signOut, on: HostControl.destination()) }
        }

        struct Reload: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Reload the host's GitHub repositories.",
                discussion: """
                    A signed-out host rereads its repository settings and GitHub credentials. If the settings \
                    load and the host has no saved credentials, the command succeeds without contacting GitHub.
                    """
            )

            func run() async throws { try await HostControl.change(.reloadRepositories, on: HostControl.destination()) }
        }
    }

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Print the selected Mac's build provenance, state, jobs, runners, and settings as JSON."
        )

        @OptionGroup var mac: MacOption

        @MainActor func run() async throws {
            try await HostControl.write(Self.output(host: mac.destination(), mac: mac.mac))
        }

        @MainActor static func output(
            host: PairedMac?, mac: String?,
            over bridge: HostSettingsBridge = .init()
        ) async throws -> Output {
            if let mac {
                return Output(try await HostControl.managed(mac, on: host, over: bridge) { .read(refreshing: $0) })
            }
            guard case .settings(let report) = try await HostControl.reply(to: .settings(.read), on: host, over: bridge) else {
                throw HostControl.unexpectedAnswer
            }
            return Output(report)
        }

        /// The CLI's JSON contract, independent of the reports exchanged by paired Macs.
        struct Output: Encodable {
            private let report: HostSettingsReport?
            private let mac: ManagedMacsReport.Mac?

            init(_ report: HostSettingsReport) {
                self.report = report
                mac = nil
            }

            init(_ mac: ManagedMacsReport.Mac) {
                report = mac.settings
                self.mac = mac
            }

            private enum CodingKeys: String, CodingKey {
                case id, name, status, readAt, buildProvenance, publicVM
                case vmSetup, maximumVMCount, activeVMJobs, vmError, runnerSlots, resourceSample, jobStorageFreeBytes, jobStorageVolumeUUID
                case additionalPoolStatus, hostState, isPaused
                case runnerLabels, runnerLabelsReadError, environmentLabels, runners, runnerScanError, poolStatus, hasLoadedPoolStatus
                case poolError, defaultPoolError, simulatorPoolError, configurationCleanupError
                case savedStorageDirectory, activeStorageDirectory, externalVolumes, storageError, storageReadError
                case savedDeveloperDirectory, installedXcodes, savedXcodeIsMissing, xcodeError
                case savedBuildService, buildServiceIsMissing, buildServiceError
                case jobOptions, jobOptionsReadError, canApplyPoolConfiguration, canEditStorage, canRestart
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                if let mac {
                    try container.encode(mac.id, forKey: .id)
                    try container.encode(mac.name, forKey: .name)
                    if let vm = mac.publicVM, vm.details?.hosted != true {
                        // The native listener is deliberately absent on a dedicated VM host.
                        try container.encode(vm.state == .offline ? mac.status : .online, forKey: .status)
                        try container.encode(vm, forKey: .publicVM)
                        try container.encodeNil(forKey: .buildProvenance)
                        return
                    }
                    try container.encode(mac.status, forKey: .status)
                    try container.encodeIfPresent(mac.readAt, forKey: .readAt)
                }
                // Cached settings from an offline Mac cannot verify which build is running now.
                let provenance = mac == nil || mac?.status == .online ? report?.buildProvenance : nil
                try container.encode(provenance, forKey: .buildProvenance)
                guard let report else { return }

                var vm = mac?.publicVM ?? report.publicVM
                if let mac, mac.status != .online { vm?.state = .offline }
                try container.encodeIfPresent(vm, forKey: .publicVM)
                try container.encodeIfPresent(report.activeVMJobs, forKey: .activeVMJobs)
                try container.encodeIfPresent(report.vmSetup, forKey: .vmSetup)
                try container.encodeIfPresent(report.vmError, forKey: .vmError)
                try container.encodeIfPresent(report.maximumVMCount, forKey: .maximumVMCount)
                try container.encode(report.runnerSlots, forKey: .runnerSlots)
                try container.encodeIfPresent(report.resourceSample, forKey: .resourceSample)
                try container.encodeIfPresent(report.jobStorageFreeBytes, forKey: .jobStorageFreeBytes)
                try container.encodeIfPresent(report.jobStorageVolumeUUID, forKey: .jobStorageVolumeUUID)
                try container.encode(report.additionalPoolStatus, forKey: .additionalPoolStatus)
                try container.encode(report.hostState, forKey: .hostState)
                try container.encode(report.isPaused, forKey: .isPaused)
                try container.encode(report.runnerLabels, forKey: .runnerLabels)
                try container.encodeIfPresent(report.runnerLabelsReadError, forKey: .runnerLabelsReadError)
                try container.encodeIfPresent(report.environmentLabels, forKey: .environmentLabels)
                try container.encode(report.runners, forKey: .runners)
                try container.encodeIfPresent(report.runnerScanError, forKey: .runnerScanError)
                try container.encodeIfPresent(report.poolStatus, forKey: .poolStatus)
                try container.encode(report.hasLoadedPoolStatus, forKey: .hasLoadedPoolStatus)
                try container.encodeIfPresent(report.poolError, forKey: .poolError)
                try container.encodeIfPresent(report.defaultPoolError, forKey: .defaultPoolError)
                try container.encodeIfPresent(report.simulatorPoolError, forKey: .simulatorPoolError)
                try container.encodeIfPresent(report.configurationCleanupError, forKey: .configurationCleanupError)
                try container.encodeIfPresent(report.savedStorageDirectory, forKey: .savedStorageDirectory)
                try container.encodeIfPresent(report.activeStorageDirectory, forKey: .activeStorageDirectory)
                try container.encodeIfPresent(report.externalVolumes, forKey: .externalVolumes)
                try container.encodeIfPresent(report.storageError, forKey: .storageError)
                try container.encodeIfPresent(report.storageReadError, forKey: .storageReadError)
                try container.encodeIfPresent(report.savedDeveloperDirectory, forKey: .savedDeveloperDirectory)
                try container.encode(report.installedXcodes, forKey: .installedXcodes)
                try container.encode(report.savedXcodeIsMissing, forKey: .savedXcodeIsMissing)
                try container.encodeIfPresent(report.xcodeError, forKey: .xcodeError)
                try container.encodeIfPresent(report.savedBuildService, forKey: .savedBuildService)
                try container.encode(report.savedBuildServiceIsMissing, forKey: .buildServiceIsMissing)
                try container.encodeIfPresent(report.buildServiceError, forKey: .buildServiceError)
                try container.encodeIfPresent(report.jobOptions, forKey: .jobOptions)
                try container.encodeIfPresent(report.jobOptionsReadError, forKey: .jobOptionsReadError)
                try container.encode(report.canApplyPoolConfiguration, forKey: .canApplyPoolConfiguration)
                try container.encode(report.canEditStorage, forKey: .canEditStorage)
                try container.encode(report.canRestart, forKey: .canRestart)
            }
        }
    }

    struct Runs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show runs from paired dashboards, newest first.")
        @Flag(help: "Print the run report as JSON.") var json = false

        @MainActor func run() async throws {
            let paired = try RemoteOperationClient.pairedHost(installation: HostInstallation())
            guard HostControl.runsHost || paired != nil else { throw HostSettingsError("Pair a host in XcodeHomeRunner first.") }
            guard case .runs(let report) = try await HostControl.reply(to: .runs, on: paired) else {
                throw HostSettingsError("Update XcodeHomeRunner on the host to read run history.")
            }
            if json { return try HostControl.write(report) }
            if let warning = report.warning { try FileHandle.standardError.write(contentsOf: Data((warning + "\n").utf8)) }
            if report.runs.isEmpty { print("No runs yet.") }
            for run in report.runs {
                let runner = run.runner.map { " → " + $0 } ?? ""
                let exit = run.exitCode.map { " (exit \($0))" } ?? ""
                let cache = run.compilationCache.map { "  Cache " + $0.summary } ?? ""
                print("\(run.requestedAt.ISO8601Format())  \(run.outcome)\(exit)  \(run.project)  \(run.title)  \(run.dashboard)\(runner)\(cache)")
            }
        }
    }

    struct Runners: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List the host's runner Macs and available Xcode slots.")

        typealias Group = RunnerGroup<RunnerMacStatus>

        @Flag(help: "Show per-workload limits and queued jobs as text. The default is JSON.") var text = false

        static func summary(_ mac: RunnerMacStatus) -> String {
            let slots = mac.slots
            var rows = mac.isDedicatedVM ? [] : ["\(mac.name)  \(slots.summary)"]
            if let vm = mac.publicVM {
                let slots = vm.state == .offline ? [] : vm.details?.slots ?? []
                let states = slots.map { slot in
                    ["VM \(slot.number) \(slot.state.rawValue)", slot.repository].compactMap { $0 }.joined(separator: " ")
                }
                let title = mac.isDedicatedVM ? "\(mac.name)  Public VM" : "  Public VM"
                rows.append(([title, vm.repositoryTitle, vm.state.rawValue] + states).joined(separator: " · "))
            }
            if let workloads = slots.workloads {
                for work in workloads { rows.append("  \(work.name)  \(work.summary)") }
            } else if let limit = slots.limit, let active = slots.active, let waiting = slots.waiting {
                rows.append("  \(active) of \(limit) in use · \(waiting) waiting")
            }
            return rows.joined(separator: "\n")
        }

        @MainActor func run() async throws {
            let paired = try RemoteOperationClient.pairedHost(installation: HostInstallation())
            guard HostControl.runsHost || paired != nil else {
                if text { throw HostSettingsError("Pair a host in XcodeHomeRunner first.") }
                return try HostControl.write([Group]())
            }
            let name = paired?.name ?? HostPane.macName
            do {
                guard case .macs(let report) = try await HostControl.reply(to: .macs(.listRunners), on: paired) else {
                    throw HostControl.unexpectedAnswer
                }
                let runners = report.runnerMacs
                if text {
                    for runner in runners { print(Self.summary(runner)) }
                    if let message = report.message { try FileHandle.standardError.write(contentsOf: Data((message + "\n").utf8)) }
                } else {
                    try HostControl.write([Group(host: name, runnerMacs: runners, error: report.message)])
                }
            } catch {
                if text { throw error }
                try HostControl.write([Group(host: name, runnerMacs: nil, error: error.localizedDescription)])
                throw ExitCode.failure
            }
        }
    }

    @MainActor static func publicChange(_ operation: PublicRunnerChange.Operation, host: PairedMac?, mac: String?) async throws {
        if let mac {
            let current = try await managed(mac, on: host) { .read(refreshing: $0) }
            guard let target = (current.settings?.publicVM ?? current.publicVM)?.target else {
                throw HostSettingsError("No active VM service on this Mac.")
            }
            try write(try await managed(mac, on: host) { id in
                if current.settings?.publicVM?.target == target { return .changeHostedVM(operation, target: target, mac: id) }
                return .changePublic(operation, target: target, mac: id)
            })
        } else {
            guard let target = try await settings(host: host, mac: nil)?.publicVM?.target else {
                throw HostSettingsError("No active VM service on this Mac.")
            }
            try await perform(.settings(.changeVM(operation, target: target)), on: host)
        }
    }

    enum IntakeScope: String, ExpressibleByArgument { case all, publicVM = "public" }

    struct Pause: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take no new jobs. Runner services stop after the jobs that they run."
        )

        @OptionGroup var mac: MacOption

        @Option(help: "Apply to the whole Mac (all) or just the VM service (public).")
        var scope: IntakeScope = .all

        func run() async throws {
            let host = try await mac.destination()
            if scope == .publicVM { try await HostControl.publicChange(.setPaused(true), host: host, mac: mac.mac) }
            else { try await HostControl.perform(.setPaused(true), host: host, mac: mac.mac) }
        }
    }

    struct Resume: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Take jobs again after a pause.")

        @OptionGroup var mac: MacOption

        @Option(help: "Apply to the whole Mac (all) or just the VM service (public).")
        var scope: IntakeScope = .all

        func run() async throws {
            let host = try await mac.destination()
            if scope == .publicVM { try await HostControl.publicChange(.setPaused(false), host: host, mac: mac.mac) }
            else { try await HostControl.perform(.setPaused(false), host: host, mac: mac.mac) }
        }
    }

    struct Restart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Stop the host and start it again. Its runner services stop with the jobs that they run."
        )

        @Flag(help: "Restart although Xcode jobs run on the Mac. The jobs of its runners end.")
        var stopJobs = false

        @OptionGroup var mac: MacOption

        func run() async throws {
            let host = try await mac.destination()
            // The window names the running jobs before a person confirms, and a command is refused in their place.
            // The count is the host's last, as it is in the window: a job can start after it.
            let report = try await HostControl.settings(host: host, mac: mac.mac)
            if !stopJobs {
                let running = report?.activeJobsForRestart
                guard running == 0 else {
                    let jobs = switch running {
                    case nil: "The host has not counted the Xcode jobs"
                    case 1: "An Xcode job runs"
                    case let count?: "\(count) Xcode jobs run"
                    }
                    throw HostSettingsError(
                        "\(jobs) on the Mac. Restarting ends the jobs of its runners: wait for them, or pass --stop-jobs."
                    )
                }
            }
            let restart: HostSettingsRequest = stopJobs && report?.activeVMJobs != nil ? .restartStoppingVMs : .restart
            try await HostControl.perform(restart, host: host, mac: mac.mac)
        }
    }

    struct Labels: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Replace the selected Mac's runner labels. `status` prints the current ones."
        )

        @Argument(help: "The labels that the runners get beside the ones that GitHub sets.")
        var labels: [String] = []
        @Flag(help: "Leave the runners with no label of their own.")
        var none = false

        @OptionGroup var mac: MacOption

        func validate() throws {
            guard labels.isEmpty == none else {
                throw ValidationError("Name the labels, or pass --none to remove them all.")
            }
        }

        func run() async throws { try await HostControl.perform(.saveRunnerLabels(labels), host: mac.destination(), mac: mac.mac) }
    }

    static var unexpectedAnswer: HostSettingsError {
        HostSettingsError("The host answered with something else than what the command asked for.")
    }

    /// Sends a host a request and prints its answer.
    @MainActor static func perform(_ request: HostLinkRequest, on host: PairedMac? = nil) async throws {
        switch try await reply(to: request, on: host) {
        case .settings(let report): try write(report)
        case .github(let report): try write(report)
        default: throw unexpectedAnswer
        }
    }

    /// Reads or changes the settings of a host, or of a Mac that it manages, and prints them.
    @MainActor static func perform(_ request: HostSettingsRequest, host: PairedMac?, mac: String?) async throws {
        guard let mac else { return try await perform(.settings(request), on: host) }
        try write(try await managed(mac, on: host) { id in
            switch request {
            case .prepareVM(let setup): .prepareVM(setup, mac: id)
            case .changeVM(let operation, let target): .changeHostedVM(operation, target: target, mac: id)
            case .saveJobOptions: throw HostSettingsError("Job defaults belong to the managing host.")
            case .read: .read(refreshing: id)
            case .configureRunner(let changes): .configureRunner(changes, mac: id)
            case .configureSharedRunner(let changes): .configureSharedRunner(changes, mac: id)
            case .saveStorage(let directory): .saveStorage(directory: directory, mac: id)
            case .saveXcode(let developerDirectory): .saveXcode(developerDirectory: developerDirectory, mac: id)
            case .saveBuildService(let path): .saveBuildService(path: path, mac: id)
            case .saveRunnerLabels(let labels): .saveRunnerLabels(labels, mac: id)
            case .setPaused(let isPaused): .setPaused(isPaused, mac: id)
            case .restart: .restart(mac: id)
            case .restartStoppingVMs: .restartStoppingVMs(mac: id)
            }
        })
    }

    /// Reads the settings of a host, or the ones that the host last read from a Mac that it manages.
    @MainActor static func settings(host: PairedMac?, mac: String?) async throws -> HostSettingsReport? {
        if let mac { return try await managed(mac, on: host) { .read(refreshing: $0) }.settings }
        guard case .settings(let report) = try await reply(to: .settings(.read), on: host) else { throw unexpectedAnswer }
        return report
    }

    /// Asks a host about the Macs that it manages, or to change them, as a dashboard does.
    @MainActor static func macs(
        _ request: ManagedMacsRequest, on host: PairedMac?,
        over bridge: HostSettingsBridge = .init()
    ) async throws -> ManagedMacsReport {
        guard case .macs(let report) = try await reply(to: .macs(request), on: host, over: bridge) else { throw unexpectedAnswer }
        return report
    }

    /// Has a host pair with a Mac that waits for a managing host, as a dashboard does through the host, with the
    /// Mac's code compared in place of a person comparing the two.
    ///
    /// - Parameters:
    ///   - bridge: Sends the requests to the host on this Mac. Tests pass a connection to a host of their own.
    ///   - showCode: Called with the host's code once the Macs exchanged keys.
    ///   - otherCode: Returns the code that the Mac shows. The host ends the pairing if it differs. It is not waited
    ///     for once the Mac refused or left.
    /// - Returns: The host's Macs after the pairing, with the Mac that it added.
    @MainActor static func pairManagedMac(
        named mac: String, on host: PairedMac?, timeout: Duration,
        over bridge: HostSettingsBridge = .init(),
        showCode: (PairedMacs.CodeConfirmation) throws -> Void, otherCode: @escaping @MainActor () async throws -> String
    ) async throws -> ManagedMacsReport {
        // The host lists the Macs that wait to pair while it is asked for them.
        let deadline = ContinuousClock.now + timeout
        var found: WaitingMac?
        while found == nil {
            let report = try await macs(.discover, on: host, over: bridge)
            guard report.canAddMacs else {
                throw HostSettingsError("The host is managed by another Mac, so it cannot manage one itself.")
            }
            let named = report.waitingMacs.filter { $0.name == mac }
            guard named.count <= 1 else {
                throw HostSettingsError("\(named.count) Macs named \(mac) wait to pair. Rename one, or pair in the window.")
            }
            found = named.first
            if found == nil {
                guard ContinuousClock.now < deadline else {
                    throw HostSettingsError(
                        report.discoveryMessage ?? "No Mac named \(mac) waits for a managing host on the local network."
                    )
                }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        guard let found else { throw unexpectedAnswer }
        // The host tells the pairings that it runs for dashboards and commands apart by this name.
        let attempt = UUID()
        do {
            var report = try await macs(.pair(waitingMac: found.id, attempt: attempt), on: host, over: bridge)
            func paired() throws -> Bool {
                guard report.pairingAttempt == attempt else {
                    throw HostSettingsError("The host started another pairing in place of this one.")
                }
                if let error = report.pairingError { throw HostSettingsError(error) }
                return report.pairedMac != nil
            }
            while try !paired(), report.codeConfirmation == nil {
                try await Task.sleep(for: .milliseconds(200))
                report = try await macs(.read(refreshing: nil), on: host, over: bridge)
            }
            guard let shown = report.codeConfirmation else { return report }
            try showCode(shown)
            // The Mac can refuse or leave while its code is awaited, which the host's reads then show.
            final class Outcome { var result: Result<String, any Error>? }
            let other = Outcome()
            let reading = Task {
                do { other.result = .success(try await otherCode()) } catch { other.result = .failure(error) }
            }
            defer { reading.cancel() }
            while other.result == nil {
                try await Task.sleep(for: .milliseconds(200))
                report = try await macs(.read(refreshing: nil), on: host, over: bridge)
                _ = try paired()
            }
            guard let code = try other.result?.get(), code == shown.code else {
                let code = (try? other.result?.get()) ?? ""
                throw HostSettingsError(
                    "\(shown.macName) shows the code \(code), and the host shows \(shown.code) for it. The Macs did not pair."
                )
            }
            report = try await macs(.confirmCode(attempt: attempt), on: host, over: bridge)
            while try !paired() {
                try await Task.sleep(for: .milliseconds(200))
                report = try await macs(.read(refreshing: nil), on: host, over: bridge)
            }
            return report
        } catch {
            // The host pairs with one Mac at a time, so a pairing that this command leaves is ended. An interrupt
            // cancelled this task, and the request is sent from one that is not.
            await Task { _ = try? await macs(.cancelPairing(attempt: attempt), on: host, over: bridge) }.value
            throw error
        }
    }

    /// Sends a host a request about a Mac that it manages, as a dashboard does through the host, and returns what
    /// the host then lists for the Mac.
    ///
    /// - Parameters:
    ///   - bridge: Sends the request to the host on this Mac. Tests pass a connection to a host of their own.
    ///   - request: Makes the request for the Mac's ID, which the host's list gives for its name.
    @MainActor static func managed(
        _ mac: String, on host: PairedMac?,
        over bridge: HostSettingsBridge = .init(),
        _ request: (HostPairing.ID) throws -> ManagedMacsRequest
    ) async throws -> ManagedMacsReport.Mac {
        let (id, publicVM) = try await managedRunner(mac, on: host, over: bridge)
        var change = try request(id)
        if let publicVM {
            switch change {
            case .read, .changePublic: break
            case .setPaused(let paused, _):
                guard let target = publicVM.target else { throw HostSettingsError("The public runner is unavailable.") }
                change = .changePublic(.setPaused(paused), target: target, mac: id)
            case .saveStorage(let path, _) where publicVM.details?.storage != nil:
                guard let target = publicVM.target else { throw HostSettingsError("The public runner is unavailable.") }
                change = .changePublic(.saveStorage(directory: path), target: target, mac: id)
            default: throw HostSettingsError("This setting is unavailable on the public runner.")
            }
        }
        guard case .macs(let report) = try await reply(to: .macs(change), on: host, over: bridge),
              var answered = report.macs.first(where: { $0.id == id }) else { throw unexpectedAnswer }
        answered.publicVM = report.runnerMacs.first { $0.id == id }?.publicVM
        return answered
    }

    @MainActor private static func setVMCount(_ count: Int, mac: String, on host: PairedMac?) async throws {
        let (id, vm) = try await managedRunner(mac, on: host, over: .init())
        guard let target = vm?.target, vm?.details?.vmCount != nil else {
            throw HostSettingsError("Select a public runner that supports changing its VM count.")
        }
        let change = ManagedMacsRequest.changePublic(.setVMCount(count), target: target, mac: id)
        guard case .macs(let report) = try await reply(to: .macs(change), on: host),
              let updated = report.runnerMacs.first(where: { $0.id == id })?.publicVM else { throw unexpectedAnswer }
        try write(updated)
    }

    @MainActor static func managedID(
        _ mac: String, on host: PairedMac?,
        over bridge: HostSettingsBridge = .init()
    ) async throws -> HostPairing.ID {
        try await managedRunner(mac, on: host, over: bridge).0
    }

    @MainActor private static func managedRunner(
        _ mac: String, on host: PairedMac?, over bridge: HostSettingsBridge
    ) async throws -> (HostPairing.ID, PublicRunnerStatus?) {
        guard case .macs(let list) = try await reply(to: .macs(.read(refreshing: nil)), on: host, over: bridge) else {
            throw unexpectedAnswer
        }
        let named = list.macs.filter { $0.name == mac || $0.id.uuidString.caseInsensitiveCompare(mac) == .orderedSame }
        guard let match = named.first else {
            let listed = list.macs.map(\.name).sorted().joined(separator: ", ")
            throw HostSettingsError("The host manages no Mac named \(mac)." + (listed.isEmpty ? "" : " It manages \(listed)."))
        }
        guard named.count == 1 else {
            throw HostSettingsError("The host manages \(named.count) Macs named \(mac). Pass the ID of one.")
        }
        return (match.id, list.runnerMacs.first { $0.id == match.id && $0.isDedicatedVM }?.publicVM)
    }

    /// Prints the host's answer and throws if the requested operation failed.
    /// Unreadable repository settings prevent a reload but do not prevent sign-out.
    @MainActor static func change(
        _ request: GitHubRequest, on host: PairedMac?,
        over bridge: HostSettingsBridge = .init()
    ) async throws {
        let report = try await github(request, on: host, over: bridge)
        try write(report)
        if case .reloadRepositories = request, let error = report.configurationReadError {
            throw HostSettingsError("\(error) You can also retry with `xcode-runner host github reload`.")
        }
        if let error = report.errorMessage { throw HostSettingsError(error) }
    }

    @MainActor static func github(
        _ request: GitHubRequest = .read, on host: PairedMac?,
        over bridge: HostSettingsBridge = .init()
    ) async throws -> GitHubReport {
        guard case .github(let report) = try await reply(to: .github(request), on: host, over: bridge) else { throw unexpectedAnswer }
        return report
    }

    /// Whether the installer set up a host on this Mac. Without one the app is a dashboard.
    @MainActor static var runsHost: Bool {
        guard let label = Bundle.main.bundleIdentifier else { return false }
        return hasInstalledHost(label, in: HostInstallation())
    }

    /// Resolve once per command so a pairing change cannot redirect the second half of an operation.
    @MainActor static func destination() throws -> PairedMac? {
        try destination(in: PairedMacs(dashboardOf: HostInstallation(), browses: false), runsHost: runsHost)
    }

    @MainActor static func destination(in dashboard: PairedMacs, runsHost: @autoclosure () -> Bool) throws -> PairedMac? {
        if let host = try RemoteOperationClient.pairedHost(in: dashboard) { return host }
        guard runsHost() else { throw HostSettingsError("Pair a host in XcodeHomeRunner first.") }
        return nil
    }

    /// The host paired with this dashboard.
    @MainActor static func dashboardPairing() -> PairedMacs { PairedMacs(dashboardOf: HostInstallation()) }

    /// Existing dashboards also receive this notification after a command changes the pairing.
    static let dashboardHostChangedNotification = Notification.Name("lynnpd.xcodehomerunner.dashboard-hosts-changed")

    static func dashboardHostChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            dashboardHostChangedNotification, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    /// Asks this Mac's host about its pairings, or to change them. Throws the host's reason when it refuses.
    ///
    /// - Parameter bridge: Sends the request to the running host. Tests pass a connection to a host of their own.
    @MainActor static func pairing(
        _ request: HostPairingRequest,
        over bridge: HostSettingsBridge = .init()
    ) async throws -> HostPairingReport {
        try await bridge.send(request) { $0.pairing($1, withReply: $2) }
    }

    static func write(_ answer: some Encodable) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        try FileHandle.standardOutput.write(contentsOf: encoder.encode(answer) + Data("\n".utf8))
    }

    /// Sends a host a request and returns its answer. Throws the host's reason when it refuses.
    ///
    /// - Parameters:
    ///   - host: A host that this Mac's dashboard shows, which gets the request over the Macs' pairing. `nil` for the
    ///     host on this Mac, which gets it over its settings service.
    ///   - bridge: Sends the request to the host on this Mac. Tests pass a connection to a host of their own.
    @MainActor static func reply(
        to request: HostLinkRequest, on host: PairedMac? = nil,
        over bridge: HostSettingsBridge = .init()
    ) async throws -> HostLinkReply {
        let reply: HostLinkReply
        if let paired = host {
            reply = try await HostLink.send(
                request, to: try await RemoteOperationClient.find(paired), key: paired.pairing.symmetricKey,
                identity: paired.id.uuidString, timeout: request.replyTimeout
            )
        } else {
            reply = try await bridge.send(request) { $0.link($1, withReply: $2) }
        }
        if case .refused(let reason) = reply { throw HostSettingsError(reason) }
        // Commands print both whole reports and individual Macs with only their pairing IDs.
        if case .macs(var report) = reply {
            for index in report.macs.indices { report.macs[index].hostID = nil }
            return .macs(report)
        }
        return reply
    }
}

extension PairingRole: ExpressibleByArgument {}

struct LocalHostOption: ParsableArguments {
    @Flag(help: "Address the runner service on this Mac, even when this dashboard is paired.")
    var local = false

    @MainActor func destination() throws -> PairedMac? {
        if local { return nil }
        return try HostControl.destination()
    }
}

/// The Mac that a command reads or changes through its host.
struct MacOption: ParsableArguments {
    @Option(help: "A Mac that the host manages, by its name or ID. Without it, the host itself.")
    var mac: String?
    @OptionGroup var host: LocalHostOption

    func validate() throws {
        if host.local, mac != nil { throw ValidationError("Choose either --local or --mac.") }
    }

    @MainActor func destination() throws -> PairedMac? {
        try host.destination()
    }
}
