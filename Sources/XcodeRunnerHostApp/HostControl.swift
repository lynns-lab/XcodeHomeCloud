import ArgumentParser
import ComputeKit
import Foundation
import ParameterStoreKit
import SecretsManagerKit
import XcodeRunnerGitHub
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// Implements the app commands behind `xcode-runner host`. The CLI starts the app with `--control --`
/// so commands can use the same pairings and requests as the paired Mac. Commands support JSON
/// and report the reason for a refusal.
struct HostControl: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "xcode-runner host",
        abstract: "Configure the paired coordinator, its runners, and the local XcodeHomeRunner service.",
        subcommands: [
            Status.self, UpdateIdentity.self, Audit.self, Runs.self, Runners.self, Runtimes.self, Configure.self, Pause.self, Resume.self, Restart.self, Labels.self, GitHub.self, Repositories.self, Secrets.self, Pairing.self, Macs.self, VMCommand.self,
        ]
    )

    struct UpdateIdentity: ParsableCommand {
        static let configuration = CommandConfiguration(commandName: "update-identity", shouldDisplay: false)
        func run() throws { try HostControl.write(try HostUpdateIdentity.current()) }
    }

    /// Changes the same settings as the selected Mac's pane.
    /// `xcode-runner host settings` changes the same settings on this Mac, with a catalog of their types.
    struct Configure: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Change the job limit, Simulator retention, Xcode, build service, storage folder, or repository selection.",
            discussion: """
                Each option is one change, applied in the order above, and prints the service's response as JSON. The \
                repository selection is a command of its own.
                """
        )

        @Option(name: [.customLong("simulator-jobs"), .customLong("maximum-jobs")], help: "Maximum concurrent Simulator jobs. Zero disables admission.")
        var maximumJobs: Int?
        @Option(name: .customLong("vm-count"), help: "Concurrent VMs (0, 1 or 2). Zero drains VM jobs.")
        var vmCount: Int?
        @Option(help: "Count VM jobs against --simulator-jobs and let Simulators reclaim idle VMs (true or false).")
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
        @Option(help: "Select a Swift Build release on the coordinator. Use a tag, latest to pin the current release, or none to restore runner defaults.")
        var swiftBuild: String?
        @Option(help: "Public GitHub owner/repository. Required with --swift-build TAG or latest.")
        var swiftBuildRepository: String?
        @Option(help: "Exact public release asset name. Required with --swift-build TAG or latest.")
        var swiftBuildAsset: String?
        @Option(help: "Storage folder on the runner. Native runners apply it at restart. VM runners copy the template to a new folder between jobs.")
        var storage: String?
        @Option(help: "Move the VM image after active jobs finish.") var vmStorage: String?
        @Option(help: "Change native job storage on a Mac with VMs.") var nativeStorage: String?
        @Option(parsing: .upToNextOption, help: "The IDs of the repositories whose runners the coordinator registers, as `github status` lists them. They replace the selection.")
        var repositories: [Int] = []
        @Flag(help: "Select no repository, which removes the coordinator's runners.")
        var noRepositories = false

        @OptionGroup var mac: MacOption

        func validate() throws {
            if let swiftBuild, swiftBuild != "none" {
                guard !swiftBuild.isEmpty, swiftBuildRepository?.isEmpty == false, swiftBuildAsset?.isEmpty == false else {
                    throw ValidationError("Supply --swift-build TAG or latest, --swift-build-repository OWNER/REPO and --swift-build-asset FILE.")
                }
            } else if swiftBuildRepository != nil || swiftBuildAsset != nil {
                throw ValidationError("Specify --swift-build with a tag or latest when choosing a repository or asset.")
            }
            if swiftBuild != nil && mac.mac != nil {
                throw ValidationError("Select Swift Build on the coordinator. Omit --mac.")
            }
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
                throw ValidationError("The coordinator registers runners. Omit --mac to select repositories.")
            }
            // The coordinator registers runners after a changed limit, and takes no selection while it does.
            guard selection == nil || settingsRequests.isEmpty else {
                throw ValidationError("Apply the other settings first, then select repositories in a separate command.")
            }
        }

        /// Changes to the selected Mac’s settings, in the order shown in the window.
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
            if swiftBuild == "none" {
                requests.append(.saveJobDefaults(.init(swiftBuild: .runnerDefault)))
            } else if let swiftBuild, let repository = swiftBuildRepository, let asset = swiftBuildAsset {
                let source = HostJobOptions.SwiftBuildSource(repository: repository, asset: asset)
                let tag = swiftBuild == "latest" ? nil : swiftBuild
                requests.append(.saveJobDefaults(.init(swiftBuild: .github(source: source, tag: tag))))
            }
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
                    throw HostSettingsError("Update the dedicated VM service to change native limits or disable VMs.")
                }
                try await HostControl.setVMCount(vmCount, mac: name, on: host)
                return
            }
            for request in settingsRequests { try await HostControl.perform(request, host: host, mac: mac.mac) }
            if let selection { try await HostControl.perform(.github(.selectRepositoriesWithPrivateRunners(selection)), on: host) }
        }
    }

    /// Manages runner pairings on behalf of the coordinator.
    struct Macs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Manage runner pairings. Use xcode-runner host runners to see runners and free slots.",
            subcommands: [Status.self, Pair.self, Remove.self]
        )

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Print paired Macs in macs and native capacity and VM status in runnerMacs."
            )

            func run() async throws { try HostControl.write(try await HostControl.macs(.read(refreshing: nil), on: HostControl.destination())) }
        }

        struct Pair: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Pair the coordinator with a runner using the code shown on the runner.",
                discussion: """
                    Run `xcode-runner host pairing allow coordinator` on the runner first. This command asks the coordinator to find \
                    the runner and prints the coordinator's code. Enter the runner's code on standard input. On the runner, \
                    confirm the coordinator's code with `xcode-runner host pairing confirm`. The codes must match.
                    """
            )

            @Argument(help: "The Mac's name, as it is named on the network.")
            var mac: String
            @Option(help: "How many seconds the coordinator looks for the Mac.")
            var timeout = 60

            func run() async throws {
                let mac = mac
                let report = try await HostControl.pairManagedMac(named: mac, on: HostControl.destination(), timeout: .seconds(timeout)) { shown in
                    try HostControl.write(shown)
                } otherCode: {
                    // Reading blocks its thread, and the coordinator is read meanwhile.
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
                abstract: "Unpair a runner from the coordinator. Its GitHub registrations stay in place."
            )

            @Argument(help: "The Mac's name or ID, as `status` prints them.")
            var mac: String

            func run() async throws {
                let host = try await HostControl.destination()
                let listed = try await HostControl.macs(.read(refreshing: nil), on: host).macs.filter {
                    $0.name == mac || $0.id.uuidString.caseInsensitiveCompare(mac) == .orderedSame
                }
                guard let match = listed.first else { throw HostSettingsError("No managed runner is named \(mac).") }
                guard listed.count == 1 else {
                    throw HostSettingsError("\(listed.count) managed runners are named \(mac). Pass the ID of one.")
                }
                let report = try await HostControl.macs(.remove(mac: match.id), on: host)
                try HostControl.write(report)
                if report.macs.contains(where: { $0.id == match.id }) {
                    throw HostSettingsError(report.message ?? "The coordinator could not remove \(mac).")
                }
            }
        }
    }

    /// The window’s This Mac and Paired Macs sections: the Macs that this Mac is paired with.
    ///
    /// Two Macs pair once each was told the code that the other shows, which is the same code unless someone on the
    /// network changed the keys between them. In the window a person compares the codes; `confirm` takes the other
    /// Mac's code and compares it itself, so whoever runs commands on both Macs pairs them.
    struct Pairing: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Pair Macs, change access, or remove pairings.",
            subcommands: [
                Status.self, Access.self, Allow.self, Confirm.self, Refuse.self, Cancel.self, Request.self, Remove.self, StopManagement.self,
            ]
        )

        struct Status: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Print the paired Macs, and the Mac that asks to pair with its code, as JSON."
            )

            func run() async throws {
                guard await HostControl.runsHost else {
                    let hosts = await HostControl.clientPairing()
                    return try HostControl.write(await ClientPairingReport(hosts))
                }
                try HostControl.write(try await HostControl.pairing(.read))
            }
        }

        struct Access: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List paired Macs and their access levels. Admins can change another Mac’s access.")
            @Option(help: "Pairing ID from the access list.") var mac: String?
            @Option(help: "Access for the selected Mac.") var set: MacAccess?
            @Flag(help: "Manage access on this Mac’s own coordinator service.") var local = false

            @MainActor func run() async throws {
                let request: AccessRequest
                switch (mac, set) {
                case (nil, nil): request = .list
                case let (raw?, role?):
                    guard let id = UUID(uuidString: raw) else { throw ValidationError("Enter a pairing ID.") }
                    request = .set(id, role)
                default: throw ValidationError("Use --mac ID and --set together.")
                }
                let host = try local ? nil : HostControl.destination()
                guard case .access(let report) = try await HostControl.reply(to: .access(request), on: host)
                else { throw HostLinkError.unexpectedReply }
                try HostControl.write(report)
            }
        }

        struct Request: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Pair this Mac with a coordinator using the code shown on the coordinator.",
                discussion: """
                    Run `xcode-runner host pairing allow mac` on the coordinator first. This command finds the coordinator \
                    on the local network and prints the paired Mac's code. Enter the coordinator's code on standard input. \
                    On the coordinator, confirm the paired Mac's code with `xcode-runner host pairing confirm`. The codes must match.
                    """
            )

            @Option(help: "Request Admin or Developer access.") var access = MacAccess.developer
            @Argument(help: "The coordinator’s network name.")
            var host: String
            @Option(help: "How many seconds to look for the coordinator.")
            var timeout = 60

            func run() async throws {
                guard await !HostControl.runsHost else {
                    throw HostSettingsError("Run this command on a Mac without the XcodeHomeRunner service installed.")
                }
                let hosts = await HostControl.clientPairing()
                if let host = await hosts.macs.first {
                    throw HostSettingsError("Disconnect \(host.name) before pairing this Mac with another coordinator.")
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
                                await hosts.discoveryMessage ?? "No Mac named \(host) is accepting pairing requests on the local network."
                            )
                        }
                        try await Task.sleep(for: .milliseconds(500))
                    }
                }
                guard let found else { return }
                _ = try await hosts.pair(with: found.id, access: access) { shown in
                    try HostControl.write(shown)
                } otherCode: {
                    // Reading blocks its thread, and the Macs' connection needs the main actor meanwhile.
                    let line = await Task.detached { readLine() }.value
                    guard let code = line?.trimmingCharacters(in: .whitespacesAndNewlines), !code.isEmpty else {
                        throw HostSettingsError("Standard input ended without the code that \(host) shows.")
                    }
                    return code
                }
                try HostControl.write(await ClientPairingReport(hosts))
                await hosts.stopDiscoveringPairableMacs()
                await hosts.shutDown()
            }
        }

        struct Allow: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Wait up to five minutes for another Mac to pair."
            )

            @Argument(help: "Use mac for a Mac requesting Admin or Developer access. Use coordinator to register runners.")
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

            @Option(help: "Approve the requested access.") var access = MacAccess.developer
            @Argument(help: "The code that the other Mac shows for this pairing.")
            var code: String

            func run() async throws {
                var report = try await HostControl.pairing(.confirm(code: code, access: access))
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
            var client: String

            func run() async throws {
                guard await HostControl.runsHost else { return try await removeHost() }
                let clients = try await HostControl.pairing(.read).clients
                let named = clients.filter { $0.name == client || $0.id.uuidString.caseInsensitiveCompare(client) == .orderedSame }
                guard let match = named.first else {
                    throw HostSettingsError("This Mac is paired with no Mac named \(client).")
                }
                guard named.count == 1 else {
                    throw HostSettingsError("This Mac is paired with \(named.count) Macs named \(client). Pass the ID of one.")
                }
                try HostControl.write(try await HostControl.pairing(.removeClient(match.id)))
            }

            /// Removes a coordinator from this Mac's client, and tells the coordinator if it is found on the network.
            @MainActor private func removeHost() async throws {
                let hosts = HostControl.clientPairing()
                let named = hosts.macs.filter { $0.name == client || $0.id.uuidString.caseInsensitiveCompare(client) == .orderedSame }
                guard let match = named.first else {
                    throw HostSettingsError("This Mac is paired with no coordinator named \(client).")
                }
                guard named.count == 1 else {
                    throw HostSettingsError("This Mac is paired with \(named.count) coordinators named \(client). Pass the ID of one.")
                }
                // The coordinator forgets this Mac when it is told, so it is looked for first.
                hosts.start()
                let deadline = ContinuousClock.now + .seconds(5)
                while hosts.status(of: match.id) != .online, ContinuousClock.now < deadline {
                    try await Task.sleep(for: .milliseconds(250))
                }
                await hosts.remove(match.id)
                try HostControl.write(ClientPairingReport(hosts))
                let stayed = hosts.macs.contains { $0.id == match.id }
                await hosts.shutDown()
                if stayed { throw HostSettingsError(hosts.message ?? "Could not remove \(match.name).") }
            }
        }

        struct StopManagement: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                commandName: "stop-management",
                abstract: "Forget the coordinator. It can no longer connect until the Macs pair again."
            )

            func run() async throws { try HostControl.write(try await HostControl.pairing(.stopManagement)) }
        }
    }

    struct Secrets: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "List secret names stored on the paired coordinator for a selected private repository."
        )
        @Option(help: "Private repository in owner/name form.") var repository: String

        @MainActor func run() async throws {
            guard let host = try RemoteOperationClient.pairedHost(installation: HostInstallation()) else {
                throw HostSettingsError("Pair with a coordinator in XcodeHomeRunner first.")
            }
            let report = try await HostControl.github(on: host)
            let request = try Self.request(for: repository, in: report)
            guard case .repositoryEntries(let entries) = try await HostControl.reply(to: .repositoryEntries(request), on: host) else {
                throw HostControl.unexpectedAnswer
            }
            try HostControl.write(entries.map(\.name))
        }

        static func request(for name: String, in report: GitHubReport) throws -> RepositoryEnvironmentRequest {
            let repository = try report.privateEnvironmentRepository(named: name)
            return .init(repository: repository, kind: .secret, action: .list)
        }
    }

    /// The GitHub pane's controls. The repository selection is a setting of `xcode-runner host settings`.
    struct Repositories: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List or update one repository group on the coordinator.")
        enum Action: String, ExpressibleByArgument { case list, add, remove, cacheBranch = "cache-branch" }
        enum Visibility: String, ExpressibleByArgument { case `private`, `public` }
        @Argument var action: Action
        @Argument(help: "Repository name in owner/name form.") var repository: String?
        @Option(help: "Repository visibility: private or public.") var visibility: Visibility

        @Option(help: "For cache-branch, the destination branch for merged contributions. Pass an empty string to follow the repository default.")
        var branch: String?

        private struct Entry: Encodable {
            let id: Int
            let fullName: String
            let selected: Bool
            let requiresReauthorization: Bool
            let cacheBranch: String?

            init(_ repository: GitHubRepository, in report: GitHubReport) {
                id = repository.id
                fullName = repository.fullName
                selected = report.savedRepositoryIDs.contains(id)
                requiresReauthorization = report.changedVisibility.contains(id)
                cacheBranch = report.cacheBranches?[id]
            }
        }

        func validate() throws {
            guard (action == .list) == (repository == nil) else {
                throw ValidationError("Specify owner/name for add, remove or cache-branch.")
            }
            guard (action == .cacheBranch) == (branch != nil) else {
                throw ValidationError("Specify --branch only with cache-branch.")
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
                throw HostSettingsError("Run `xcode-runner host github reload` and check the name and visibility of \(repository).")
            }
            if action == .cacheBranch {
                let updated = try await HostControl.github(.setCacheBranch(repository: choice.id, login: login, branch: branch),
                                                           on: host, over: bridge)
                return Entry(choice, in: updated)
            }
            if action == .add, report.changedVisibility.contains(choice.id) {
                throw HostSettingsError("Repository visibility changed. Remove \(choice.fullName) and add it again with --visibility \(visibility.rawValue) to authorize jobs.")
            }
            let edits = RepositoryEdits(scope: scope, login: login, added: action == .add ? [choice.id] : [],
                                        removed: action == .remove ? [choice.id] : [])
            // The coordinator refuses failed saves. Registration starts after this reply, which can still show an earlier error.
            let updated = try await HostControl.github(.editRepositories(edits), on: host, over: bridge)
            // Removing a repository GitHub no longer lists also removes it from the choices.
            let current = updated.selectableRepositories.first { $0.id == choice.id } ?? choice
            return Entry(current, in: updated)
        }
    }

    struct GitHub: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "github",
            abstract: "Connect the coordinator to GitHub and check its account, repositories, and runners.",
            subcommands: [Status.self, Connect.self, Cancel.self, Disconnect.self, Reload.self, IdleJobs.self]
        )

        struct IdleJobs: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Read or replace the coordinator’s idle workflow schedule.")
            @OptionGroup var host: LocalHostOption
            @Option(help: "Replace the schedule with a JSON file. Use - for stdin.") var apply: String?
            @Option(help: "Clear this dispatch UUID after confirming on GitHub that no job is running.") var acknowledge: String?

            @MainActor func run() async throws {
                let destination = try host.destination()
                let report = try await HostControl.github(.idleJobs(nil), on: destination)
                guard let current = report.idleJobs else {
                    throw HostControl.unexpectedAnswer
                }
                guard apply != nil || acknowledge != nil else { return try HostControl.write(current) }
                guard let login = report.accountLogin else { throw GitHubError.notSignedIn }
                guard apply == nil || acknowledge == nil else {
                    throw ValidationError("Clear the dispatch separately from changing the schedule.")
                }
                var schedule: IdleSchedule?
                if let apply {
                    let data = try apply == "-" ? FileHandle.standardInput.readToEnd() ?? Data() : Data(contentsOf: URL(filePath: apply))
                    schedule = try JSONDecoder().decode(IdleSchedule.self, from: data)
                }
                let id = acknowledge.flatMap(UUID.init(uuidString:))
                if acknowledge != nil && id == nil { throw ValidationError("Specify the active dispatch UUID.") }
                let edit = IdleJobEdit(login: login, schedule: schedule, acknowledge: id,
                                       original: apply == nil ? nil : current.state.schedule)
                guard let updated = try await HostControl.github(.idleJobs(edit), on: destination).idleJobs else {
                    throw HostControl.unexpectedAnswer
                }
                try HostControl.write(updated)
            }
        }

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
                    The answer's `signInCode` has the code and the page. The coordinator finishes the sign-in once the code \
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
                // Until the coordinator has read its saved sign-in, it shows no account although it may have one.
                guard current.hasRestored else {
                    throw HostSettingsError("The coordinator has not read its saved GitHub sign-in yet. Try again in a moment.")
                }
                if let login = current.accountLogin {
                    throw HostSettingsError("The coordinator is connected to GitHub as \(login). Disconnect it before connecting again.")
                }
                guard case .github(var report) = try await HostControl.reply(to: .github(.signIn), on: host) else {
                    throw HostControl.unexpectedAnswer
                }
                // The coordinator answers before GitHub issues the code, so that a paired Mac can cancel meanwhile.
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
                abstract: "Sign the coordinator out of GitHub. Its runners stay registered until it is connected again."
            )

            func run() async throws { try await HostControl.change(.signOut, on: HostControl.destination()) }
        }

        struct Reload: AsyncParsableCommand {
            static let configuration = CommandConfiguration(
                abstract: "Reload the coordinator's GitHub repositories.",
                discussion: """
                    A signed-out coordinator rereads its repository settings and GitHub credentials. If the settings \
                    load and the coordinator has no saved credentials, the command succeeds without contacting GitHub.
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
                case vmSetup, maximumVMCount, activeVMJobs, vmError, runnerSlots, resourceSample, jobStorageFreeBytes, jobStorageTotalBytes, jobStorageVolumeUUID
                case additionalPoolStatus, hostState, isPaused, savedPaused, pausedWorkloads, pausePublicationWarning
                case runnerLabels, runnerLabelsReadError, environmentLabels, runners, runnerScanError, nativeListenerErrors, poolStatus, hasLoadedPoolStatus
                case poolError, defaultPoolError, simulatorPoolError, configurationCleanupError
                case savedStorageDirectory, activeStorageDirectory, externalVolumes, storageError, storageReadError
                case savedDeveloperDirectory, installedXcodes, savedXcodeIsMissing, xcodeStorageAccessDeniedOnVolume, xcodeStorageWarning, xcodeError
                case savedBuildService, buildServiceIsMissing, buildServiceError
                case jobOptions, jobOptionsReadError, swiftBuildInstalled, canApplyPoolConfiguration, canEditStorage, canRestart
            }

            func encode(to encoder: any Encoder) throws {
                var container = encoder.container(keyedBy: CodingKeys.self)
                if let mac {
                    try container.encode(mac.id, forKey: .id)
                    try container.encode(mac.name, forKey: .name)
                    if let vm = mac.publicVM, vm.details?.hosted != true {
                        // The native listener is deliberately absent on a dedicated VM runner.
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
                try container.encodeIfPresent(report.vmSetup ?? report.vmReplacement, forKey: .vmSetup)
                try container.encodeIfPresent(report.vmError, forKey: .vmError)
                try container.encodeIfPresent(report.maximumVMCount, forKey: .maximumVMCount)
                try container.encode(report.runnerSlots, forKey: .runnerSlots)
                try container.encodeIfPresent(report.resourceSample, forKey: .resourceSample)
                try container.encodeIfPresent(report.jobStorageFreeBytes, forKey: .jobStorageFreeBytes)
                try container.encodeIfPresent(report.jobStorageTotalBytes, forKey: .jobStorageTotalBytes)
                try container.encodeIfPresent(report.jobStorageVolumeUUID, forKey: .jobStorageVolumeUUID)
                try container.encode(report.additionalPoolStatus, forKey: .additionalPoolStatus)
                try container.encode(report.hostState, forKey: .hostState)
                try container.encode(report.isPaused, forKey: .isPaused)
                try container.encodeIfPresent(report.pausedWorkloads, forKey: .pausedWorkloads)
                try container.encodeIfPresent(report.savedPaused, forKey: .savedPaused)
                try container.encodeIfPresent(report.pausePublicationWarning, forKey: .pausePublicationWarning)
                try container.encode(report.runnerLabels, forKey: .runnerLabels)
                try container.encodeIfPresent(report.runnerLabelsReadError, forKey: .runnerLabelsReadError)
                try container.encodeIfPresent(report.environmentLabels, forKey: .environmentLabels)
                try container.encode(report.runners, forKey: .runners)
                try container.encodeIfPresent(report.nativeListenerErrors, forKey: .nativeListenerErrors)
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
                try container.encode(report.xcodeStorageAccessDeniedOnVolume, forKey: .xcodeStorageAccessDeniedOnVolume)
                if let warning = report.xcodeStorageWarning {
                    try container.encode("\(warning) \(XcodeStorageAccess.instructions())", forKey: .xcodeStorageWarning)
                }
                try container.encodeIfPresent(report.xcodeError, forKey: .xcodeError)
                try container.encodeIfPresent(report.savedBuildService, forKey: .savedBuildService)
                try container.encode(report.savedBuildServiceIsMissing, forKey: .buildServiceIsMissing)
                try container.encodeIfPresent(report.buildServiceError, forKey: .buildServiceError)
                try container.encodeIfPresent(report.jobOptions, forKey: .jobOptions)
                try container.encodeIfPresent(report.swiftBuildInstalled, forKey: .swiftBuildInstalled)
                try container.encodeIfPresent(report.jobOptionsReadError, forKey: .jobOptionsReadError)
                try container.encode(report.canApplyPoolConfiguration, forKey: .canApplyPoolConfiguration)
                try container.encode(report.canEditStorage, forKey: .canEditStorage)
                try container.encode(report.canRestart, forKey: .canRestart)
            }
        }
    }

    struct Runs: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Show runs from paired Macs, newest first.")
        @Flag(help: "Print the run report as JSON.") var json = false

        @MainActor func run() async throws {
            let paired = try RemoteOperationClient.pairedHost(installation: HostInstallation())
            guard HostControl.runsHost || paired != nil else { throw HostSettingsError("Pair with a coordinator in XcodeHomeRunner first.") }
            guard case .runs(let report) = try await HostControl.reply(to: .runs, on: paired) else {
                throw HostSettingsError("Update XcodeHomeRunner on the coordinator to read run history.")
            }
            if json { return try HostControl.write(report) }
            if let warning = report.warning { try FileHandle.standardError.write(contentsOf: Data((warning + "\n").utf8)) }
            if report.runs.isEmpty { print("No runs yet.") }
            for run in report.runs {
                let runner = run.runner.map { " → " + $0 } ?? ""
                let exit = run.exitCode.map { " (exit \($0))" } ?? ""
                let cache = run.compilationCache.map { "  Cache " + $0.summary } ?? ""
                print("\(run.requestedAt.ISO8601Format())  \(run.outcome)\(exit)  \(run.project)  \(run.title)  \(run.client)\(runner)\(cache)")
            }
        }
    }

    struct Runners: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "List the coordinator’s runners and their available Xcode slots.")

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
                let title = mac.isDedicatedVM ? "\(mac.name)  Actions VM" : "  Actions VM"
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
                if text { throw HostSettingsError("Pair with a coordinator in XcodeHomeRunner first.") }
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

    enum IntakeScope: String, ExpressibleByArgument {
        case all, publicVM = "public", simulator, macOS = "macos", checks

        var workload: RunnerWorkload? { RunnerWorkload(commandName: rawValue) }
    }

    @MainActor static func setPaused(_ paused: Bool, scope: IntakeScope, mac: MacOption) async throws {
        let host = try await mac.destination()
        if let workload = scope.workload {
            try await setWorkloadPaused(paused, workload: workload, host: host, mac: mac.mac)
        } else if scope == .publicVM {
            try await publicChange(.setPaused(paused), host: host, mac: mac.mac)
        } else {
            try await perform(.setPaused(paused), host: host, mac: mac.mac)
        }
    }

    @MainActor static func setWorkloadPaused(
        _ paused: Bool, workload: RunnerWorkload, host: PairedMac?, mac: String?,
        over bridge: HostSettingsBridge = .init()
    ) async throws {
        func requireSupport(_ report: HostSettingsReport?) throws {
            guard let report else { throw HostSettingsError("The selected Mac has no native queue settings.") }
            guard report.pausedWorkloads != nil else {
                throw HostSettingsError("Update XcodeHomeRunner on the selected Mac to pause individual workloads.")
            }
        }
        if let mac {
            try write(try await managed(mac, on: host, over: bridge) { id in
                let current = try await macs(.read(refreshing: id), on: host, over: bridge)
                try requireSupport(current.macs.first { $0.id == id }?.settings)
                return .setWorkloadPaused(paused, workload: workload, mac: id)
            })
        } else {
            guard case .settings(let current) = try await reply(to: .settings(.read), on: host, over: bridge) else {
                throw unexpectedAnswer
            }
            try requireSupport(current)
            guard case .settings(let updated) = try await reply(to: .settings(.setWorkloadPaused(paused, workload: workload)), on: host, over: bridge) else {
                throw unexpectedAnswer
            }
            try write(updated)
        }
    }

    struct Pause: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Take no new jobs. Runner services stop after the jobs that they run."
        )

        @OptionGroup var mac: MacOption

        @Option(help: "Pause all managed jobs (all), all VM jobs (public) or a native queue (simulator, macos, checks).")
        var scope: IntakeScope = .all

        func run() async throws {
            try await HostControl.setPaused(true, scope: scope, mac: mac)
        }
    }

    struct Resume: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Take jobs again after a pause.")

        @OptionGroup var mac: MacOption

        @Option(help: "Resume all managed jobs (all), all VM jobs (public) or a native queue (simulator, macos, checks).")
        var scope: IntakeScope = .all

        func run() async throws {
            try await HostControl.setPaused(false, scope: scope, mac: mac)
        }
    }

    struct Restart: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Restart XcodeHomeRunner on the selected Mac. This stops any jobs running there."
        )

        @Flag(help: "Restart although Xcode jobs run on the Mac. The jobs of its runners end.")
        var stopJobs = false

        @OptionGroup var mac: MacOption

        func run() async throws {
            let host = try await mac.destination()
            // The window names the running jobs before a person confirms, and a command is refused in their place.
            // The count is the service's last, as it is in the window: a job can start after it.
            let report = try await HostControl.settings(host: host, mac: mac.mac)
            if !stopJobs {
                let running = report?.activeJobsForRestart
                guard running == 0 else {
                    let jobs = switch running {
                    case nil: "XcodeHomeRunner has not counted the Xcode jobs"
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
        HostSettingsError("XcodeHomeRunner returned an unexpected response.")
    }

    /// Sends a request to the selected service and prints its response.
    @MainActor static func perform(_ request: HostLinkRequest, on host: PairedMac? = nil) async throws {
        switch try await reply(to: request, on: host) {
        case .settings(let report): try write(report)
        case .github(let report): try write(report)
        default: throw unexpectedAnswer
        }
    }

    /// Reads or changes the selected Mac’s settings and prints them.
    @MainActor static func perform(_ request: HostSettingsRequest, host: PairedMac?, mac: String?) async throws {
        guard let mac else { return try await perform(.settings(request), on: host) }
        try write(try await managed(mac, on: host) { id in
            switch request {
            case .prepareVM(let setup): .prepareVM(setup, mac: id)
            case .changeVM(let operation, let target): .changeHostedVM(operation, target: target, mac: id)
            case .saveJobDefaults: throw HostSettingsError("Job defaults belong to the coordinator.")
            case .read: .read(refreshing: id)
            case .configureRunner(let changes): .configureRunner(changes, mac: id)
            case .configureSharedRunner(let changes): .configureSharedRunner(changes, mac: id)
            case .saveStorage(let directory): .saveStorage(directory: directory, mac: id)
            case .saveXcode(let developerDirectory): .saveXcode(developerDirectory: developerDirectory, mac: id)
            case .saveBuildService(let path): .saveBuildService(path: path, mac: id)
            case .saveRunnerLabels(let labels): .saveRunnerLabels(labels, mac: id)
            case .setPaused(let isPaused): .setPaused(isPaused, mac: id)
            case .setWorkloadPaused(let isPaused, let workload): .setWorkloadPaused(isPaused, workload: workload, mac: id)
            case .restart: .restart(mac: id)
            case .restartStoppingVMs: .restartStoppingVMs(mac: id)
            }
        })
    }

    /// Reads the coordinator’s settings or its last report from a managed runner.
    @MainActor static func settings(host: PairedMac?, mac: String?) async throws -> HostSettingsReport? {
        if let mac { return try await managed(mac, on: host) { .read(refreshing: $0) }.settings }
        guard case .settings(let report) = try await reply(to: .settings(.read), on: host) else { throw unexpectedAnswer }
        return report
    }

    /// Requests the runner list or changes to it on behalf of the paired Mac.
    @MainActor static func macs(
        _ request: ManagedMacsRequest, on host: PairedMac?,
        over bridge: HostSettingsBridge = .init()
    ) async throws -> ManagedMacsReport {
        guard case .macs(let report) = try await reply(to: .macs(request), on: host, over: bridge) else { throw unexpectedAnswer }
        return report
    }

    /// Asks the coordinator to pair with a waiting runner and compares the codes on behalf of the paired Mac.
    ///
    /// - Parameters:
    ///   - bridge: Sends the requests to the local service. Tests supply their own connection.
    ///   - showCode: Called with the coordinator's code once the Macs exchanged keys.
    ///   - otherCode: Returns the code that the Mac shows. The coordinator ends the pairing if it differs. It is not waited
    ///     for once the Mac refused or left.
    /// - Returns: The updated runner list, including the newly paired runner.
    @MainActor static func pairManagedMac(
        named mac: String, on host: PairedMac?, timeout: Duration,
        over bridge: HostSettingsBridge = .init(),
        showCode: (PairedMacs.CodeConfirmation) throws -> Void, otherCode: @escaping @MainActor () async throws -> String
    ) async throws -> ManagedMacsReport {
        // The coordinator lists the Macs that wait to pair while it is asked for them.
        let deadline = ContinuousClock.now + timeout
        var found: WaitingMac?
        while found == nil {
            let report = try await macs(.discover, on: host, over: bridge)
            guard report.canAddMacs else {
                throw HostSettingsError("A managed runner cannot manage other runners.")
            }
            let named = report.waitingMacs.filter { $0.name == mac }
            guard named.count <= 1 else {
                throw HostSettingsError("\(named.count) Macs named \(mac) wait to pair. Rename one, or pair in the window.")
            }
            found = named.first
            if found == nil {
                guard ContinuousClock.now < deadline else {
                    throw HostSettingsError(
                        report.discoveryMessage ?? "No runner named \(mac) is waiting for a coordinator on the local network."
                    )
                }
                try await Task.sleep(for: .milliseconds(500))
            }
        }
        guard let found else { throw unexpectedAnswer }
        // The coordinator tells the pairings that it runs for clients and commands apart by this name.
        let attempt = UUID()
        do {
            var report = try await macs(.pair(waitingMac: found.id, attempt: attempt), on: host, over: bridge)
            func paired() throws -> Bool {
                guard report.pairingAttempt == attempt else {
                    throw HostSettingsError("The coordinator started another pairing in place of this one.")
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
            // The Mac can refuse or leave while its code is awaited, which the coordinator's reads then show.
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
                    "\(shown.macName) shows the code \(code), and the coordinator shows \(shown.code) for it. The Macs did not pair."
                )
            }
            report = try await macs(.confirmCode(attempt: attempt), on: host, over: bridge)
            while try !paired() {
                try await Task.sleep(for: .milliseconds(200))
                report = try await macs(.read(refreshing: nil), on: host, over: bridge)
            }
            return report
        } catch {
            // The coordinator pairs with one Mac at a time, so a pairing that this command leaves is ended. An interrupt
            // cancelled this task, and the request is sent from one that is not.
            await Task { _ = try? await macs(.cancelPairing(attempt: attempt), on: host, over: bridge) }.value
            throw error
        }
    }

    /// Sends a request to the coordinator for a specific runner and returns the updated entry for that runner.
    ///
    /// - Parameters:
    ///   - bridge: Sends the request to the local service. Tests supply their own connection.
    ///   - request: Makes the request for the Mac's ID, which the coordinator's list gives for its name.
    @MainActor static func managed(
        _ mac: String, on host: PairedMac?,
        over bridge: HostSettingsBridge = .init(),
        _ request: (HostPairing.ID) async throws -> ManagedMacsRequest
    ) async throws -> ManagedMacsReport.Mac {
        let (id, publicVM) = try await managedRunner(mac, on: host, over: bridge)
        var change = try await request(id)
        if let publicVM {
            switch change {
            case .read, .changePublic: break
            case .setPaused(let paused, _):
                guard let target = publicVM.target else { throw HostSettingsError("The VM runner is unavailable.") }
                change = .changePublic(.setPaused(paused), target: target, mac: id)
            case .saveStorage(let path, _) where publicVM.details?.storage != nil:
                guard let target = publicVM.target else { throw HostSettingsError("The VM runner is unavailable.") }
                change = .changePublic(.saveStorage(directory: path), target: target, mac: id)
            default: throw HostSettingsError("This setting is unavailable on the VM runner.")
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
            throw HostSettingsError("Select a VM runner that supports changing its VM count.")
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
            throw HostSettingsError("No managed runner is named \(mac)." + (listed.isEmpty ? "" : " Managed runners: \(listed)."))
        }
        guard named.count == 1 else {
            throw HostSettingsError("\(named.count) managed runners are named \(mac). Pass the ID of one.")
        }
        return (match.id, list.runnerMacs.first { $0.id == match.id && $0.isDedicatedVM }?.publicVM)
    }

    /// Prints the response and throws if the requested operation failed.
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
        guard let error = report.errorMessage else { return }
        // When both fail, the coordinator puts the listing failure before the outstanding registration.
        if case .reloadRepositories = request, GitHubReport.isRegistrationError(error) { return }
        throw HostSettingsError(error)
    }

    @MainActor static func github(
        _ request: GitHubRequest = .read, on host: PairedMac?,
        over bridge: HostSettingsBridge = .init()
    ) async throws -> GitHubReport {
        guard case .github(let report) = try await reply(to: .github(request), on: host, over: bridge) else { throw unexpectedAnswer }
        return report
    }

    /// Whether the installer set up the service on this Mac. Without one the app is a paired Mac.
    @MainActor static var runsHost: Bool {
        guard let label = Bundle.main.bundleIdentifier else { return false }
        return hasInstalledHost(label, in: HostInstallation())
    }

    /// Resolve once per command so a pairing change cannot redirect the second half of an operation.
    @MainActor static func destination() throws -> PairedMac? {
        try destination(in: PairedMacs(clientOf: HostInstallation(), browses: false), runsHost: runsHost)
    }

    @MainActor static func destination(in client: PairedMacs, runsHost: @autoclosure () -> Bool) throws -> PairedMac? {
        if let host = try RemoteOperationClient.pairedHost(in: client) { return host }
        guard runsHost() else { throw HostSettingsError("Pair with a coordinator in XcodeHomeRunner first.") }
        return nil
    }

    /// The coordinator paired with this Mac.
    @MainActor static func clientPairing() -> PairedMacs { PairedMacs(clientOf: HostInstallation()) }

    /// Existing clients also receive this notification after a command changes the pairing.
    static let clientHostChangedNotification = Notification.Name("lynnpd.xcodehomerunner.client-hosts-changed")

    static func clientHostChanged() {
        DistributedNotificationCenter.default().postNotificationName(
            clientHostChangedNotification, object: nil, userInfo: nil, deliverImmediately: true
        )
    }

    /// Asks the local service to list or change pairings. Throws the service's reason when it refuses.
    ///
    /// - Parameter bridge: Sends the request to the running service. Tests supply their own connection.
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

    /// Sends a request to XcodeHomeRunner and returns its answer. Throws the service's reason when it refuses.
    ///
    /// - Parameters:
    ///   - host: The paired Mac's paired coordinator, or `nil` to use the local settings service.
    ///   - bridge: Sends the request to the local service. Tests supply their own connection.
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
extension MacAccess: ExpressibleByArgument {}

struct LocalHostOption: ParsableArguments {
    @Flag(help: "Address the XcodeHomeRunner service on this Mac, even when this Mac is paired.")
    var local = false

    @MainActor func destination() throws -> PairedMac? {
        if local { return nil }
        return try HostControl.destination()
    }
}

/// The Mac that a command reads or changes through its coordinator.
struct MacOption: ParsableArguments {
    @Option(help: "Name or ID of a managed runner. Omit to address the paired coordinator or the local service.")
    var mac: String?
    @OptionGroup var host: LocalHostOption

    func validate() throws {
        if host.local, mac != nil { throw ValidationError("Choose either --local or --mac.") }
    }

    @MainActor func destination() throws -> PairedMac? {
        try host.destination()
    }
}
