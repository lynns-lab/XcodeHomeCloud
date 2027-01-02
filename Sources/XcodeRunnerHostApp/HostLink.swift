import ComputeKit
import CryptoKit
import DistributionKit
import Foundation
import Network
import ParameterStoreKit
import SecretsManagerKit
import Security
import Synchronization
import X509
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit
import XcodeRunnerVM

enum MacAccess: String, CaseIterable, Codable, Sendable {
    case admin, developer

    var title: String { self == .admin ? "Admin" : "Developer" }
}

enum AccessRequest: Codable, Sendable {
    case list
    case set(UUID, MacAccess)
}

struct AccessReport: Codable, Equatable, Sendable {
    struct Mac: Codable, Equatable, Identifiable, Sendable {
        let id: UUID
        let name: String
        let access: MacAccess
        /// A managed runner's client grant and management pairing have different IDs.
        var runnerID: UUID?
    }
    let access: MacAccess
    let macs: [Mac]
}

/// What the Mac that asks to pair does with the other Mac.
enum PairingRole: String, Codable, Sendable {
    /// Registers the Mac's runners and changes its settings.
    case coordinator
    /// Shows the Mac's status and changes its settings from another Mac's window.
    case client = "mac"

    // Bonjour must discover the peer before it can report a protocol mismatch.
    var discoveryID: String {
        switch self {
        case .coordinator: "manager"
        case .client: "dashboard"
        }
    }
}

/// Both Macs store the pairing, whether a coordinator adds a runner or a paired Mac connects to a Mac.
struct HostPairing: Codable, Equatable, Identifiable, Sendable {
    /// Identifies this pairing in Bonjour and in both connection proofs.
    let id: UUID
    /// The other Mac's computer name when they paired.
    let name: String
    /// Local submissions have no network credential.
    let key: Data?
    /// The paired Mac identity, when available, lets a coordinator recognize a new pairing from the same Mac.
    var clientID: UUID?
    private enum CodingKeys: String, CodingKey {
        case id, name
        case clientID = "dashboardID"
        case key = "xWingKey"
    }

    var needsPairing: Bool { key?.count != 32 }

    var symmetricKey: SymmetricKey {
        get throws {
            guard let key, !needsPairing else { throw HostLinkError.rejected }
            return SymmetricKey(data: key)
        }
    }

    /// The reverse service on the coordinator must not authenticate as the runner it manages.
    var coordinatorKey: SymmetricKey {
        get throws {
            try HKDF<SHA256>.deriveKey(inputKeyMaterial: symmetricKey, info: Data("XcodeHomeRunner to manager".utf8), outputByteCount: 32)
        }
    }

    var coordinatorEndpoint: NWEndpoint {
        .service(name: PackageFetch.serviceName(id), type: HostLink.managementService, domain: "local.", interface: nil)
    }

    func sendToCoordinator(_ request: HostLinkRequest, timeout: Duration = HostLink.requestTimeout) async throws -> HostLinkReply {
        try await HostLink.send(request, to: coordinatorEndpoint, key: coordinatorKey, identity: id.uuidString, timeout: timeout)
    }
}

/// Stored alongside one management pairing. Neither direction of that pairing uses this key.
struct ClientGrant: Codable, Equatable, Sendable {
    private enum CodingKeys: String, CodingKey {
        case managementID, generation, id, key
        case coordinatorID = "managerID"
    }
    let managementID: UUID
    let coordinatorID: UUID
    let generation: UUID?
    let id: UUID
    let key: Data

    func pairing(named name: String) -> HostPairing {
        HostPairing(id: id, name: name, key: key)
    }
}

/// A request from a coordinator or a paired Mac to a Mac paired with it.
enum HostLinkRequest: Codable, Sendable {
    case provisioningDevice
    case developmentSigning(DevelopmentSigningJob)
    case signingJob(repository: Int, runner: Int, publicVM: Bool, request: SigningFrame)
    case signingFrame(SigningFrame)
    case compilerCache(CompilerRequest)
    case fetchPackage(PackageFetch)
    case nativeReport(NativeReport)
    case nativeReady(NativeOffer)
    case nativePrepared(RunnerTarget)
    case nativeFinished(workload: RunnerWorkload, slot: Int, id: UUID, error: String?, usage: CompilationCacheUsage? = nil)
    case publicVMReady(slot: Int, repositoryID: Int?, supportsSwiftBuild: Bool, supportsPrivateVM: Bool? = nil)
    case requestSwiftBuild(UUID)
    case runnerReceived(UUID)
    case publicVMFinished(slot: Int, id: UUID, error: String?, usage: CompilationCacheUsage? = nil)
    case publicRepositories(repositoryID: Int?, supportsPrivateVM: Bool?)
    case publicRunnerReport(repositoryID: Int?, state: RunnerServiceState, details: PublicRunnerStatus.Details, activity: [RunnerMetricSample])
    case packageData(Data)
    case packageEnd
    case actions(repository: Int, attempt: ActionAttempt?)
    case actionSummary(repository: Int, attempt: ActionAttempt, refresh: Bool? = nil)
    case runs
    case audit(AuditRequest)
    case deliverAudit(AuditDelivery)
    case repositoryEntries(RepositoryEnvironmentRequest)
    case access(AccessRequest)
    case keyRequest(UUID, KeyRequest?)
    case cancelPreparation(UUID)
    case cancelKeyJob(UUID)
    case distribution(DistributionRequest)
    case buildArchive(ArchiveJob)
    case archiveChunk(Data)
    case runnerSlots
    /// Reads this runner's activity, or a runner reached through its coordinator.
    case activity(mac: HostPairing.ID?, after: RunnerMetricSample.SampleClock?)
    case simulatorRuntimes(SimulatorRuntimeRequest, mac: HostPairing.ID?)
    case settings(HostSettingsRequest)
    case applySettings(HostSettingsRequest, operation: UUID)
    case syncJobOptions(HostJobOptions, archive: Data? = nil)
    case installClientGrant(ClientGrant)
    case github(GitHubRequest)
    case macs(ManagedMacsRequest)
    case runners(RunnerRequest)
    case operation(RemoteOperationRequest)
    /// Asks the Mac to forget this pairing.
    case unpair

    var requiresAdmin: Bool {
        switch self {
        case .settings(let change): change.isChange
        case .macs(.read), .macs(.listRunners), .github(.read): false
        case .macs, .github, .simulatorRuntimes(.install, _): true
        case .repositoryEntries(let request): request.isChange
        default: false
        }
    }

    var isChunk: Bool {
        switch self {
        case .syncJobOptions(_, .some), .signingFrame, .compilerCache(.upload), .packageData, .operation(.files), .archiveChunk: true
        default: false
        }
    }
}

/// Reads or changes a paired Mac's settings. The Mac answers with its settings afterwards.
enum HostSettingsRequest: Codable, Sendable {
    case read
    case configureRunner(HostExecutionPool.ConfigurationUpdate)
    // XPC commands have no version handshake. Older services must reject the whole update.
    case configureSharedRunner(HostExecutionPool.ConfigurationUpdate)
    case prepareVM(VMSetupRequest)
    case changeVM(PublicRunnerChange.Operation, target: PublicRunnerChange.Target)
    case saveStorage(directory: String)
    /// Saves the Xcode that the Mac's jobs use when they name none, as its `Contents/Developer` directory, or `nil`
    /// for the Xcode that `xcode-select` names.
    case saveXcode(developerDirectory: String?)
    /// Saves the build service that the Mac's jobs use when they name none, as the path of its executable, or `nil`
    /// to save none.
    case saveBuildService(path: String?)
    case saveJobDefaults(HostJobOptions.Edits)
    /// Saves the labels that the Mac's runners get besides `xcode-runnerkit`. Whoever registers the Mac's runners
    /// puts them on the runners afterwards.
    case saveRunnerLabels([String])
    /// Pauses or resumes execution on this Mac. Existing jobs finish and paired submissions can wait in the queue.
    case setPaused(Bool)
    /// Stops new managed work in one native queue without changing its capacity or the public VM service.
    case setWorkloadPaused(Bool, workload: RunnerWorkload)
    /// Restarts XcodeHomeRunner after sending the reply. The restart applies a saved storage folder
    /// and temporarily stops runner services.
    case restart
    case restartStoppingVMs
}

/// Reads or changes a coordinator's GitHub sign-in and repository selection. The coordinator answers with its GitHub state
/// afterwards, and keeps its tokens.
enum GitHubRequest: Codable, Sendable {
    case read
    /// Starts the device flow on the coordinator. A later read carries the code for the person to enter on GitHub's page.
    case signIn
    case cancelSignIn
    case signOut
    case disconnectAccount(String)
    case reloadRepositories
    case selectRepositoriesWithPrivateRunners(Set<Int>)
    case editRepositories(RepositoryEdits)
    case setCacheBranch(repository: Int, login: String, branch: String?)
    case idleJobs(IdleJobEdit?)
    /// Reconciles the coordinator's current saved selection without writing repositories from a paired Mac's last read.
    case retryPrivateRunnerRegistration

    var updatesRunnerRegistrations: Bool {
        switch self {
        case .selectRepositoriesWithPrivateRunners, .editRepositories, .retryPrivateRunnerRegistration: true
        default: false
        }
    }
}

/// Reads or changes a managed runner's registration folders. The coordinator compares them with GitHub and makes the GitHub
/// requests, so only registration tokens leave it. A Mac refuses these requests from a paired Mac.
enum RunnerRequest: Codable, Sendable {
    case hostName
    case inventory
    case prepareArchive(GitHubRunnerDownload)
    case installPrivateRunner(RunnerProvisioner.InstallationRequest)
    case configureJobRunner(runner: String, repositoryID: Int, labels: [String], developerDirectory: String?)
    case retainRegistration(runner: String)
    case markUnregistering(runner: String, repositoryID: Int)
    case markRemoved(runner: String)
    case markLabelsApplied([String])
}

/// Submits the paired Mac's checkout to the coordinator for a build or test. One operation's messages share a connection: the
/// client sends `start`, the checkout's files, and `filesEnd`, and the coordinator answers with `RemoteOperationEvent`s
/// until `finished`. The coordinator stops the operation when the connection ends before the paired Mac sends `received`.
enum RemoteOperationRequest: Codable, Sendable {
    /// Hold a submission whose client sends keepalives until a runner accepts it.
    case monitorSubmission(UUID, hold: UUID)
    case start(RemoteOperation)
    /// Reserve a free execution slot before the paired Mac sends its checkout.
    case startIfAvailable(RemoteOperation, allowRuntimeDownload: Bool)
    /// Ask a paired coordinator to choose among its own execution pool and its managed runners.
    case dispatch(RemoteOperation, allowRuntimeDownload: Bool)
    /// A workflow reserves one slot for its jobs on the selected Mac.
    case workflow(RemoteOperation, dispatch: Bool)

    var dispatches: Bool {
        switch self {
        case .dispatch, .workflow(_, dispatch: true): true
        default: false
        }
    }

    /// Only the coordinator sends this, after a runner accepts the job.
    case repositoryValues(RepositoryValues)
    /// A piece of a tar archive of the checkout's files.
    case files(Data)
    case filesEnd
    /// Check that a waiting submission or accepted operation can still reach its client.
    case keepalive
    /// The paired Mac has every event up to `finished`.
    case received
}

/// Saved client runs pin the repository ID. The CLI names a repository at invocation time.
struct RepositoryEnvironmentSelection: Codable, Hashable, Sendable {
    let name: String
    let id: Int?

    init(_ repository: GitHubRepository) {
        name = repository.fullName
        id = repository.id
    }

    init(commandLine name: String) {
        self.name = name
        id = nil
    }

    init(name: String, id: Int) {
        self.name = name
        self.id = id
    }
}

/// An operation that a paired Mac asks a coordinator to run with a snapshot of its checkout.
struct RemoteOperation: Codable, Equatable, Sendable {
    static let keepaliveInterval = Duration.seconds(5)
    static let keepaliveTimeout = Duration.seconds(60)

    /// Identifies the checkout's local Git repository for workspace allocation on the runner.
    let repository: String
    /// The name of the folder that the runner unpacks the checkout into.
    let name: String
    /// The directory inside the checkout that the operation runs in, or an empty string for the checkout itself.
    let directory: String
    enum Command: Codable, Equatable, Sendable {
        case xcode(XcodeInvocation)
        case workflow(WorkflowInvocation)
    }
    var command: Command

    var workflow: WorkflowInvocation? {
        if case .workflow(let invocation) = command { invocation } else { nil }
    }

    struct Submission: Codable, Equatable, Sendable {
        let id: UUID
        let requestedAt: Date
        /// The coordinator shares this opaque ID with every pool holding a place for the request.
        var waiterID: UUID?
    }
    var submission: Submission? = nil
    /// Set after this hop acknowledges a monitored submission. An attempt may only use that live hold.
    var submissionHold: UUID? = nil
    var githubRepository: String? = nil
    /// A paired workflow may wait for optional GitHub IDs while its client has time for discovery.
    var waitForRepositoryContext: Bool? = nil
    var repositoryEnvironment: RepositoryEnvironmentSelection? = nil
    /// Set only by the coordinator when forwarding to a runner.
    var cacheRepositoryID: Int? = nil
    /// Only the coordinator can bind a forwarded checkout to the selected runner.
    var developmentSigning: DevelopmentSigningJob.Offer? = nil
}

struct XcodeInvocation: Codable, Equatable, Sendable {
    let action: XcodeBuildAction
    /// CLI options for the job, excluding the runner's own folders.
    let arguments: [String]

    init(_ action: XcodeBuildAction, arguments: [String] = []) {
        self.action = action
        self.arguments = arguments
    }
}

struct WorkflowInvocation: Codable, Equatable, Sendable {
    let file: String
    let event: String
    let repository: String
    let sha: String
    let ref: String
    let base: String
    let definition: String
    let localWorkflows: [String: String]
    var output: WorkflowOutput = .concise
    struct RepositoryContext: Codable, Equatable, Sendable {
        let id: Int
        let ownerID: Int?
        let isPrivate: Bool?
    }
    /// The coordinator supplies the same GitHub metadata to every candidate runner.
    var repositoryContext: RepositoryContext?
    struct Routing: Codable, Equatable, Sendable {
        let axes: [[String]]
        let deferred: Bool
    }
    let routingLabels: [Routing]
    var planningVariables: [String: String] = [:]

    var minimumWorkload: RunnerWorkload {
        let kinds = routingLabels.compactMap { job -> RunnerWorkload? in
            let expression = /\$\{\{\s*vars\s*(?:\.(\w+)|\[\s*'(\w+)'\s*\])\s*\}\}/.ignoresCase()
            let axes = job.axes.map { choices in
                choices.map { label in
                    guard let match = label.wholeMatch(of: expression), let key = match.1 ?? match.2 else {
                        return label.lowercased()
                    }
                    return (planningVariables[key.uppercased()] ?? label).lowercased()
                }
            }
            // Unlabelled jobs use the Simulator queue. Let the planner evaluate conditions
            // for explicit jobs unless they depend on results that don't exist yet.
            guard axes.contains(where: { $0.allSatisfy { RunnerWorkload(rawValue: $0) != nil } }) else { return .simulator }
            guard job.deferred else { return nil }
            let required = axes.joined()
            let workloads = required.compactMap(RunnerWorkload.init(rawValue:))
            if required.contains(where: { $0.contains("${{") || $0 == "xcode-runnerkit" || RunnerEnvironment.isSimulatorLabel($0) }) {
                return .simulator
            }
            return RunnerWorkload.allCases.first(where: workloads.contains) ?? .simulator
        }
        return RunnerWorkload.allCases.first(where: kinds.contains) ?? .checks
    }
}

enum WorkflowOutput: String, Codable, Sendable {
    case concise, json, verbose
}

enum RemoteOperationEvent: Codable, Sendable {
    /// Bind a CLI selection to the coordinator's repository before a retry can reach another process.
    case dispatching(repositoryID: Int? = nil)
    /// A previous attempt is still active or the host is starting up. Keep the same retry deadline.
    case dispatchInProgress
    case needsRuntimeDownload
    case busy
    case unavailable(String)
    /// The runner takes the operation. Its output names the checkout and the operation's output by these folders.
    case accepted(checkoutDirectory: String, outputDirectory: String, runner: String)
    /// A start announcement carries the runner separately so a paired Mac can show it outside command output.
    case output(Data, startedOn: String? = nil)
    /// The command's exit status. The log and result bundle follow.
    case exited(Int32, workflowSkipped: Bool? = nil, compilationCache: CompilationCacheUsage? = nil)
    /// A piece of a tar archive of the log and result bundle.
    case results(Data)
    /// A complete result can have a separate runner cleanup warning.
    case finished(cleanupWarning: String? = nil)
}

enum KeyRequest: Codable, Sendable {
    case keys(ReleaseKeyRequest)
    case distribution(DistributionRequest)
}

enum HostLinkReply: Codable, Sendable {
    case provisioningDevice(Data)
    case access(AccessReport)
    case pendingKeyRequest(UUID)
    case developmentSigning(DevelopmentSigning)
    case signingFrame(SigningFrame)
    case compilerCache(CompilerReply)
    case nativePlan(NativePlan)
    case prepareNative(Int)
    case actionSummary(ActionSummary)
    case actionRuns([ActionRun], refreshAfter: TimeInterval? = nil, readAt: Date? = nil)
    case actionJobs([ActionJob], status: String? = nil, conclusion: String? = nil,
                    refreshAfter: TimeInterval? = nil, readAt: Date? = nil, dependencies: ActionJobGraph? = nil)
    case runs(RunReport)
    case audit(AuditPage)
    case repositoryEntries([RepositoryEntry])
    case releaseKeys(ReleaseKeyReport)
    case distribution(DistributionReport)
    case archiveEvent(ArchiveEvent)
    case runnerSlots(RunnerSlots, publicVM: PublicRunnerStatus? = nil)
    case publicRunnerPlan(PublicRunnerPlan, change: PublicRunnerChange?)
    case runnerJob(GitHubRunnerJob)
    case runnerWithdrawn
    case swiftBuild(Data)
    case canRemoveRunner(Bool)
    case activity([RunnerMetricSample])
    case simulatorRuntimes(SimulatorRuntimeReply)
    case packageResponse(PackageFetch.Response)
    case packageData(Data)
    case packageEnd
    case settings(HostSettingsReport)
    /// Only a native runner answers its coordinator with this receipt. It is not part of a settings report.
    case nativeSettings(HostSettingsReport, hostID: UUID, generation: UUID?, installed: UUID?)
    case github(GitHubReport)
    case macs(ManagedMacsReport)
    case operation(RemoteOperationEvent)
    case hostName(String)
    case runners(RunnerInventory)
    case archive(URL)
    /// The Mac finished a change to its runner folders.
    case completed
    case unpaired
    case refused(String)

    var isChunk: Bool {
        switch self {
        case .swiftBuild, .signingFrame, .developmentSigning, .compilerCache(.data(.some)), .packageData, .operation(.results),
             .operation(.output(_, nil)), .archiveEvent(.bytes): true
        default: false
        }
    }
}

/// A message from the Mac that asks to pair to a Mac that waits to pair.
enum PairingRequest: Codable, Sendable {
    /// The requester commits to a random nonce before seeing the Mac's encapsulation. Neither Mac can
    /// choose its contribution after learning all the inputs to the six-digit code.
    case begin(publicKey: Data, commitment: Data, pairingID: UUID, requesterName: String, role: PairingRole, version: Int, access: MacAccess = .developer)
    case reveal(nonce: Data)
    /// Sent after the person confirms on the asking Mac that both Macs show the same code.
    ///
    /// `clientID` stays the same when a paired Mac pairs again, so the coordinator replaces the paired Mac's earlier
    /// pairing. It comes only now, so that a Mac learns it once the person confirmed that Mac's code. A Mac that has
    /// not updated sends none and ignores it, so it is no input to the proof.
    case confirm(Data, clientID: UUID? = nil)
}

enum PairingReply: Codable, Sendable {
    /// `hostID` stays the same when the Mac pairs again, so the asking Mac replaces its earlier pairing.
    case encapsulation(Data, name: String, hostID: UUID, version: Int)
    /// Sent after the person allows the pairing on the Mac and the Mac saves it.
    case paired(Data)
    case refused(String)
}

/// Why a Mac refused to pair, as the asking Mac shows it.
struct PairingRefusal: Error {
    let message: String

    init(_ message: String) { self.message = message }
}

/// Which Mac needs an update before it can communicate with its peer.
enum VersionMismatch: String, Codable, Equatable, Sendable {
    /// The other Mac runs an older version.
    case older
    /// The other Mac runs a newer version.
    case newer

    init?(theirs: Int, own: Int) {
        guard theirs != own else { return nil }
        self = theirs < own ? .older : .newer
    }
}

enum HostLinkError: LocalizedError, Equatable {
    /// The other Mac did not prove possession of the pairing key on this connection.
    case rejected
    /// The Macs use different protocol versions.
    case incompatible(VersionMismatch)
    /// macOS denied local network access. A retry would only replace this reason with a timeout.
    case localNetworkDenied
    case unreachable(String)
    case timedOut
    case refused(String)
    case messageTooLarge(limit: Int)
    case unexpectedReply

    var isConnectionFailure: Bool {
        switch self {
        case .timedOut, .unreachable: true
        default: false
        }
    }

    init(_ error: NWError) {
        self = .unreachable(error.localizedDescription)
    }

    var errorDescription: String? {
        switch self {
        case .rejected: "Could not verify the pairing. Disconnect the Macs and pair them again."
        case .incompatible(.older): "The Mac runs an older version of XcodeHomeRunner. Update it."
        case .incompatible(.newer): "The Mac runs a newer version of XcodeHomeRunner. Update this Mac."
        case .localNetworkDenied: HostLink.localNetworkDenialMessage
        case .unreachable(let message): "The Mac could not be reached: \(message)"
        case .timedOut: "The Mac did not answer."
        case .refused(let message): message
        case .messageTooLarge(let limit): "A message exceeded the limit of \(limit) bytes."
        case .unexpectedReply: "The Mac sent an unexpected reply."
        }
    }
}

/// What both Macs derive from the key agreement while pairing.
struct PairingAgreement: Sendable {
    enum Role: String {
        /// The Mac that asked to pair.
        case requester
        case mac
    }

    /// The pairing key stays in the Keychain. It never crosses the network.
    let key: Data
    let code: String
    private let confirmationKey: SymmetricKey

    init(
        secret: SymmetricKey, binding: Data, publicKey: Data, nonce: Data, encapsulation: Data,
        pairingID: UUID, requesterName: String, role: PairingRole, version: Int, macName: String, hostID: UUID, access: MacAccess = .developer
    ) {
        let parts = [
            binding, publicKey, nonce, encapsulation, Data(pairingID.uuidString.utf8), Data(requesterName.utf8),
            Data(role.rawValue.utf8), Data(access.rawValue.utf8), Data(String(version).utf8), Data(macName.utf8), Data(hostID.uuidString.utf8),
        ]
        var transcript = SHA256()
        for part in parts {
            withUnsafeBytes(of: UInt64(part.count).bigEndian) { transcript.update(bufferPointer: $0) }
            transcript.update(data: part)
        }
        let salt = Data(transcript.finalize())
        func derive(_ purpose: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(
                inputKeyMaterial: secret, salt: salt, info: Data("XcodeHomeRunner \(purpose)".utf8), outputByteCount: 32
            )
        }
        key = derive("management key").withUnsafeBytes { Data($0) }
        confirmationKey = derive("pairing confirmation")
        let digits = derive("pairing code").withUnsafeBytes { $0.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } }
        code = String(format: "%06d", digits % 1_000_000)
    }

    /// Shows the other Mac that this Mac derived the same keys.
    func proof(from role: Role) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(role.rawValue.utf8), using: confirmationKey))
    }

    func isValid(_ proof: Data, from role: Role) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data(role.rawValue.utf8), using: confirmationKey)
    }
}

protocol HostDeadlineClock: Clock where Instant == ContinuousClock.Instant {}
extension ContinuousClock: HostDeadlineClock {}

/// Connections between paired Macs: a coordinator and the Macs it manages, or a paired Mac and the coordinators it shows.
enum HostLink {
    @TaskLocal static var clock: any HostDeadlineClock = ContinuousClock()

    /// Advertised by a Mac for each Mac paired with it. The app's `NSBonjourServices` lists both types.
    static let managementService = "_xcrunner._tcp"
    /// Advertised by a Mac while it waits to pair.
    static let pairingService = "_xcrunner-pair._tcp"
    /// The management service's TXT record key holding the pairing ID, so each paired Mac finds its own service.
    static let pairingKeyName = "pairing"
    /// The pairing service's TXT record key holding the role that the Mac waits for, so a Mac lists only the Macs
    /// it can pair with.
    static let roleKeyName = "role"
    /// The TXT record key of both services holding `version`, so a Mac can tell before it connects.
    static let versionKeyName = "version"
    /// Increment whenever the protocol changes. Each connection requires an exact match.
    static let version = 80

    private struct Greeting: Codable, Sendable {
        let version: Int
    }

    /// Bound the handshake even when the peer never answers.
    static let requestTimeout = Duration.seconds(10)

    static let localNetworkDenialMessage = "macOS denied local network access. Allow XcodeHomeRunner, or the app that ran xcode-runner, "
        + "in System Settings > Privacy & Security > Local Network."

    static func isLocalNetworkDenial(_ error: any Error) -> Bool {
        if case .dns(let code) = error as? NWError { code == kDNSServiceErr_PolicyDenied } else { false }
    }

    static func localNetworkDenial(
        in state: NetworkConnection<TLS>.State, unsatisfiedReason: NWPath.UnsatisfiedReason?
    ) -> HostLinkError? {
        guard case .waiting(let error) = state,
              unsatisfiedReason == .localNetworkDenied || isLocalNetworkDenial(error) else { return nil }
        return .localNetworkDenied
    }

    /// A run lasting a full retry interval ends the previous streak of short-lived attempts.
    static func serviceRetryDelay(afterRunningFor uptime: Duration, previousDelay: Duration?) -> Duration {
        let maximumDelay = Duration.seconds(60)
        guard let previousDelay, uptime < maximumDelay else { return .seconds(1) }
        return min(previousDelay * 2, maximumDelay)
    }

    @MainActor static func maintainService(
        onFailure: (any Error) -> Void, run: @MainActor () async throws -> Void
    ) async {
        var previousDelay: Duration?
        while !Task.isCancelled {
            let started = ContinuousClock.now
            do {
                try await run()
            } catch {
                guard !Task.isCancelled else { return }
                onFailure(error)
            }
            let delay = serviceRetryDelay(afterRunningFor: started.duration(to: .now), previousDelay: previousDelay)
            previousDelay = delay
            do { try await Task.sleep(for: delay) } catch { return }
        }
    }

    /// A listener needs a signing identity for TLS 1.3. It lives only as long as the listener.
    /// The peers authenticate the TLS channel using the pairing code or the stored key (RFC 9266).
    static func serverTLS() throws -> TLS {
        let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom, kSecAttrKeySizeInBits: 256]
        var error: Unmanaged<CFError>?
        guard let key = SecKeyCreateRandomKey(attributes as CFDictionary, &error) else {
            if let error { throw error.takeRetainedValue() }
            throw HostLinkError.unreachable("Could not generate the TLS signing key.")
        }
        let signingKey = try Certificate.PrivateKey(key)
        let name = try DistinguishedName { CommonName("XcodeHomeRunner") }
        let now = Date()
        let certificate = try Certificate(
            version: .v3, serialNumber: .init(), publicKey: signingKey.publicKey,
            notValidBefore: now, notValidAfter: now.addingTimeInterval(365 * 24 * 60 * 60),
            issuer: name, subject: name, signatureAlgorithm: .ecdsaWithSHA256, extensions: .init(),
            issuerPrivateKey: signingKey
        )
        guard let identity = SecIdentityCreate(nil, try SecCertificate.makeWithCertificate(certificate), key),
              let local = sec_identity_create(identity) else {
            throw HostLinkError.unreachable("Could not create the TLS identity.")
        }
        return TLS().version(min: .TLSv13).earlyDataEnabled(false).ticketsEnabled(false).localIdentity(local)
    }

    static func clientTLS(operation: Bool = false) -> TLS {
        let tcp = operation ? TCP().keepalive(idleTimeInSeconds: 5, count: 12, intervalInSeconds: 5).retransmitConnectionDropTime(60) : TCP()
        // Bonjour names and the temporary certificate are not trust anchors. Check the channel proof
        // before sending even the first request, including on connections initiated by a runner.
        return TLS { tcp }.version(min: .TLSv13).earlyDataEnabled(false).ticketsEnabled(false).peerAuthentication(.none)
    }

    static func channelBinding(_ connection: NetworkConnection<TLS>) throws -> Data {
        let label = "EXPORTER-Channel-Binding"
        guard let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
              let bytes = sec_protocol_metadata_create_secret(tls.securityProtocolMetadata, label.utf8.count, label, 32)
        else { throw HostLinkError.unreachable("Could not obtain the TLS channel binding.") }
        return Data(bytes as DispatchData)
    }

    // A send or receive can finish as the task is cancelled. Starting the next one can
    // ask Network to start the connection again during teardown.
    private static func write(_ bytes: Data, on connection: NetworkConnection<TLS>) async throws {
        try Task.checkCancellation()
        try await connection.send(bytes)
    }

    private static func read(_ count: Int, on connection: NetworkConnection<TLS>) async throws -> Data {
        try Task.checkCancellation()
        let bytes = try await connection.receive(exactly: count).content
        // A TLS close can return a short final buffer. Check its length before interpreting a header.
        guard bytes.count == count else { throw NWError.posix(.ECONNRESET) }
        return bytes
    }

    enum Peer: String {
        case client, server

        /// Different labels keep one side's proof from serving as the other's.
        func proofInput(binding: Data, identity: String) -> Data {
            Data("XcodeHomeRunner \(rawValue)".utf8) + binding + Data(identity.utf8)
        }
    }

    /// Authenticate both peers, then agree on a protocol before either can send requests.
    static func authenticate(
        _ connection: NetworkConnection<TLS>, key: SymmetricKey, identity: String, as local: Peer,
        version: Int = version, connected: @escaping @Sendable (Int) async -> Void = { _ in }
    ) async throws {
        try await within(requestTimeout) {
            // The first send/receive starts TLS. The exporter is available once that completes.
            let hello = Data([1])
            switch local {
            case .client: try await write(hello, on: connection)
            case .server:
                guard try await read(hello.count, on: connection) == hello else { throw HostLinkError.rejected }
            }
            let binding = try channelBinding(connection)
            let remote: Peer = local == .client ? .server : .client
            let input = local.proofInput(binding: binding, identity: identity)
            let proof = Data(HMAC<SHA256>.authenticationCode(for: input, using: key))
            if local == .server { try await write(proof, on: connection) }
            let received = try await read(proof.count, on: connection)
            guard HMAC<SHA256>.isValidAuthenticationCode(
                received, authenticating: remote.proofInput(binding: binding, identity: identity), using: key
            ) else { throw HostLinkError.rejected }
            if local == .client { try await write(proof, on: connection) }

            let greetings = Messages<Greeting, Greeting>(connection: connection, limit: 128)
            let own = Greeting(version: version)
            if local == .client { try await greetings.send(own) }
            let peer = try await greetings.receive()
            await connected(peer.version)
            if local == .server { try await greetings.send(own) }
            if let mismatch = VersionMismatch(theirs: peer.version, own: version) {
                throw HostLinkError.incompatible(mismatch)
            }
        }
    }

    /// Pairing carries names, keys and proofs before the Macs trust one another. Authenticated messages
    /// also carry workflow definitions (up to 16 MiB of reusable workflows) and reports. Archives and
    /// package bodies travel in chunks, so neither limit bounds the size of a checkout or result.
    static let pairingMessageLimit = 64 * 1024
    static let messageLimit = 64 * 1024 * 1024

    static func payload(_ message: some Encodable, binary: Bool, limit: Int) throws -> Data {
        let bytes: Data
        if binary {
            let encoder = PropertyListEncoder()
            encoder.outputFormat = .binary
            bytes = try encoder.encode(message)
        } else {
            bytes = try JSONEncoder().encode(message)
        }
        guard bytes.count <= limit else { throw HostLinkError.messageTooLarge(limit: limit) }
        return bytes
    }

    struct Messages<Outgoing: Encodable & Sendable, Incoming: Decodable & Sendable>: Sendable {
        let connection: NetworkConnection<TLS>
        let limit: Int
        let binaryChunks: Bool

        init(connection: NetworkConnection<TLS>, limit: Int) {
            self.connection = connection
            self.limit = limit
            binaryChunks = false
        }

        init(authenticated connection: NetworkConnection<TLS>) {
            self.connection = connection
            limit = messageLimit
            binaryChunks = true
        }

        func send(_ message: Outgoing, isChunk: Bool = false) async throws {
            let bytes = try HostLink.payload(message, binary: binaryChunks && isChunk, limit: limit)
            let header = withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) }
            try await write(header + bytes, on: connection)
        }

        func receive() async throws -> Incoming {
            let header = try await read(4, on: connection)
            let length = header.reduce(0) { $0 << 8 | Int($1) }
            guard length > 0 else { throw HostLinkError.unexpectedReply }
            guard length <= limit else { throw HostLinkError.messageTooLarge(limit: limit) }
            let bytes = try await read(length, on: connection)
            if binaryChunks && bytes.starts(with: "bplist00".utf8) {
                return try PropertyListDecoder().decode(Incoming.self, from: bytes)
            }
            return try JSONDecoder().decode(Incoming.self, from: bytes)
        }
    }

    /// Sends one request and returns the reply, failing promptly when the Mac rejects the key or cannot be reached.
    ///
    /// - Parameters:
    ///   - version: The version of this Mac's messages.
    ///   - timeout: How long the Mac has to reply.
    static func send(
        _ request: HostLinkRequest, to endpoint: NWEndpoint, key: SymmetricKey, identity: String,
        version: Int = version, timeout: Duration = requestTimeout
    ) async throws -> HostLinkReply {
        try await within(timeout) {
            try await exchange(with: endpoint, key: key, identity: identity, version: version) { exchange in
                try await exchange.send(request)
                return try await exchange.receive()
            }
        }
    }

    /// One connection's messages, for a request that takes several.
    struct Exchange: Sendable {
        let send: @Sendable (HostLinkRequest) async throws -> Void
        let receive: @Sendable () async throws -> HostLinkReply
    }

    /// Connects to a paired Mac for `body`, failing promptly when the Mac rejects the key or cannot be reached. The
    /// connection ends when `body` returns.
    ///
    /// - Parameter version: The version of this Mac's messages.
    static func exchange<Result: Sendable>(
        with endpoint: NWEndpoint, key: SymmetricKey, identity: String, version: Int = version, forOperation: Bool = false,
        authenticationDeadline: ContinuousClock.Instant? = nil,
        _ body: @escaping @Sendable (Exchange) async throws -> Result
    ) async throws -> Result {
        let connection = NetworkConnection(to: endpoint) {
            clientTLS(operation: forOperation)
        }
        return try await whileConnected(connection, waitForPath: forOperation) { connection in
            if let authenticationDeadline {
                try await before(authenticationDeadline) {
                    try await authenticate(connection, key: key, identity: identity, as: .client, version: version)
                }
            } else {
                try await authenticate(connection, key: key, identity: identity, as: .client, version: version)
            }
            let messages = Messages<HostLinkRequest, HostLinkReply>(authenticated: connection)
            return try await body(Exchange(
                send: { request in
                    try Task.checkCancellation()
                    try await messages.send(request, isChunk: request.isChunk)
                },
                receive: { try await messages.receive() }
            ))
        }
    }

    /// Accepts authenticated connections from Macs using this protocol.
    ///
    /// - Parameters:
    ///   - version: The version of this Mac's messages.
    ///   - ready: Called with the listening port each time the listener becomes ready.
    ///   - waiting: Called with the reason the listener is waiting for a network.
    ///   - connected: Called with the authenticated peer's protocol version.
    ///   - handle: Answers a request through `reply`, and can act after replying. `next` waits for the following
    ///     message of a request that takes several, and throws when the connection ends.
    static func listen(
        key: SymmetricKey, identity: String, version: Int = version, advertising service: BonjourListenerProvider?,
        localEndpoint: NWEndpoint? = nil,
        ready: @escaping @MainActor (NWEndpoint.Port) -> Void,
        waiting: @escaping @MainActor (NWError) -> Void = { _ in },
        connected: @escaping @Sendable (_ version: Int) async -> Void,
        handle: @escaping @Sendable (
            HostLinkRequest, _ reply: @escaping @Sendable (HostLinkReply) async throws -> Void,
            _ next: @escaping @Sendable () async throws -> HostLinkRequest
        ) async throws -> Void
    ) async throws {
        let tls = try serverTLS()
        let parameters = NWParametersBuilder.parameters { tls }.localEndpoint(localEndpoint)
        let listener = try NetworkListener(for: service, using: parameters)
        // A state update queued on the main actor must not publish a port after this attempt has ended.
        let isListening = Mutex(true)
        defer { isListening.withLock { $0 = false } }
        listener.onStateUpdate { @MainActor listener, state in
            guard isListening.withLock({ $0 }) else { return }
            switch state {
            case .ready:
                if let port = listener.port { ready(port) }
            case .waiting(let error): waiting(error)
            default: break
            }
        }
        try await listener.run { connection in
            do {
                try await authenticate(connection, key: key, identity: identity, as: .server, version: version, connected: connected)
                let messages = Messages<HostLinkReply, HostLinkRequest>(authenticated: connection)
                while !Task.isCancelled {
                    let request = try await messages.receive()
                    try await handle(request, { reply in
                        do { try await messages.send(reply, isChunk: reply.isChunk) }
                        catch let error as HostLinkError {
                            try await messages.send(.refused(error.localizedDescription))
                            throw error
                        }
                    }, { try await messages.receive() })
                }
            } catch {
                // One connection's failure, such as a wrong key, does not stop the listener.
            }
        }
    }

    /// Pairs with the Mac at `endpoint`.
    ///
    /// - Parameters:
    ///   - role: What this Mac does with the Mac. The Mac refuses a role that it does not wait for.
    ///   - clientID: Identifies this Mac's client to the Mac, which replaces the paired Mac's earlier pairing. It
    ///     is sent once the person confirmed the Mac's code.
    ///   - confirm: Shows the code and returns once the person confirms that the Mac shows the same code.
    /// - Returns: The pairing and the Mac's installation ID.
    static func requestPairing(
        at endpoint: NWEndpoint, pairingID: UUID, requesterName: String, role: PairingRole, version: Int = version,
        clientID: UUID? = nil, access: MacAccess = .developer,
        confirm: @escaping @Sendable (_ macName: String, _ code: String) async throws -> Void
    ) async throws -> (pairing: HostPairing, hostID: UUID) {
        let connection = NetworkConnection(to: endpoint) { clientTLS() }
        return try await whileConnected(connection) { connection in
            let messages = Messages<PairingRequest, PairingReply>(connection: connection, limit: pairingMessageLimit)
            let privateKey = try XWingMLKEM768X25519.PrivateKey()
            let publicKey = privateKey.publicKey.rawRepresentation
            let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let reply = try await within(requestTimeout) {
                try await messages.send(.begin(
                    publicKey: publicKey, commitment: Data(SHA256.hash(data: nonce)), pairingID: pairingID,
                    requesterName: requesterName, role: role, version: version, access: access
                ))
                return try await messages.receive()
            }
            guard case .encapsulation(let encapsulation, let macName, let hostID, let peerVersion) = reply else { throw unexpected(reply) }
            if let mismatch = VersionMismatch(theirs: peerVersion, own: version) { throw HostLinkError.incompatible(mismatch) }
            let agreement = try PairingAgreement(
                secret: privateKey.decapsulate(encapsulation), binding: channelBinding(connection),
                publicKey: publicKey, nonce: nonce, encapsulation: encapsulation, pairingID: pairingID,
                requesterName: requesterName, role: role, version: version, macName: macName, hostID: hostID, access: access
            )
            try await messages.send(.reveal(nonce: nonce))
            // The Mac can refuse while the person compares the codes here, and the person can allow the pairing on the
            // Mac first.
            let outcome = try await withThrowingTaskGroup(of: PairingReply?.self) { group in
                group.addTask {
                    try await within(.seconds(HostManagement.pairingDuration)) { try await messages.receive() }
                }
                group.addTask {
                    try await confirm(macName, agreement.code)
                    try await messages.send(.confirm(agreement.proof(from: .requester), clientID: clientID))
                    return nil
                }
                defer { group.cancelAll() }
                var reply: PairingReply?
                var isConfirmed = false
                while let result = try await group.next() {
                    if let result { reply = result } else { isConfirmed = true }
                    switch reply {
                    case nil: continue
                    // Whoever answered can prove the key, so only the person's confirmation here lets the pairing finish.
                    case .paired? where !isConfirmed: continue
                    case let reply?: return reply
                    }
                }
                throw HostLinkError.unexpectedReply
            }
            guard case .paired(let proof) = outcome else { throw unexpected(outcome) }
            guard agreement.isValid(proof, from: .mac) else { throw HostLinkError.unexpectedReply }
            return (HostPairing(id: pairingID, name: macName, key: agreement.key), hostID)
        }
    }

    /// Accepts pairing requests until the task is cancelled.
    ///
    /// - Parameters:
    ///   - role: What the Mac that pairs may do. A request for another role is refused.
    ///   - begin: Takes a request before this Mac encapsulates the secret, or throws to refuse it.
    ///   - allow: Shows the code for a request and returns once the person allows the pairing on this Mac.
    ///   - save: Keeps the pairing once the person allowed it and the asking Mac confirmed the code.
    ///   - ended: Called after each connection, once the asking Mac got the reply.
    static func acceptPairing(
        name: String, hostID: UUID, role: PairingRole, version: Int = version, advertising service: BonjourListenerProvider?,
        ready: @escaping @Sendable (NWEndpoint.Port) async -> Void,
        begin: @escaping @Sendable (_ connection: UUID, _ requesterName: String, _ access: MacAccess) async throws -> Void,
        allow: @escaping @Sendable (_ connection: UUID, _ code: String) async throws -> Void,
        save: @escaping @Sendable (HostPairing) async throws -> Void,
        ended: @escaping @Sendable (_ connection: UUID) async -> Void
    ) async throws {
        let tls = try serverTLS()
        let listener = try NetworkListener(for: service) { tls }
        listener.onStateUpdate { listener, state in
            guard case .ready = state, let port = listener.port else { return }
            Task { await ready(port) }
        }
        try await listener.run { connection in
            let id = UUID()
            await answerPairing(
                on: connection, name: name, hostID: hostID, role: role, version: version,
                begin: { requesterName, access in try await begin(id, requesterName, access) },
                allow: { code in try await allow(id, code) },
                save: save
            )
            await ended(id)
        }
    }

    /// Answers one Mac's request to pair, with the pairing's proof or the reason this Mac refused.
    private static func answerPairing(
        on connection: NetworkConnection<TLS>, name: String, hostID: UUID, role: PairingRole, version: Int,
        begin: @escaping @Sendable (_ requesterName: String, _ access: MacAccess) async throws -> Void,
        allow: @escaping @Sendable (_ code: String) async throws -> Void,
        save: @escaping @Sendable (HostPairing) async throws -> Void
    ) async {
        let messages = Messages<PairingReply, PairingRequest>(connection: connection, limit: pairingMessageLimit)
        let notVerified = PairingRefusal("\(name) could not verify the pairing request.")
        enum Step { case allowed, confirmed(clientID: UUID?) }
        // Cancelling a pending receive closes the connection, so the reply is sent before the group cancels it.
        await withThrowingTaskGroup(of: Step.self) { group in
            do {
                guard case .begin(let publicKey, let commitment, let pairingID, let requesterName, let requestedRole, let requesterVersion, let access)
                        = try await within(requestTimeout, { try await messages.receive() }) else {
                    throw notVerified
                }
                if let mismatch = VersionMismatch(theirs: requesterVersion, own: version) {
                    let older = mismatch == .older ? requesterName : name
                    let newer = mismatch == .older ? name : requesterName
                    throw PairingRefusal("\(newer) runs a newer version of XcodeHomeRunner. Update \(older) to pair.")
                }
                // The person opened this Mac to one role, so a request cannot choose another.
                guard requestedRole == role else {
                    throw PairingRefusal(role == .coordinator
                        ? "\(name) is waiting for a coordinator. Open pairing for another Mac to connect."
                        : "\(name) is waiting for an Admin or Developer pairing.")
                }
                // Each encapsulation gives an intermediary another chance at a matching code.
                // Reserve the pairing window before sending it.
                try await begin(requesterName, access)
                let result = try XWingMLKEM768X25519.PublicKey(rawRepresentation: publicKey).encapsulate()
                try await messages.send(.encapsulation(result.encapsulated, name: name, hostID: hostID, version: version))
                guard case .reveal(let nonce) = try await within(requestTimeout, { try await messages.receive() }),
                      Data(SHA256.hash(data: nonce)) == commitment else {
                    throw notVerified
                }
                let agreement = try PairingAgreement(
                    secret: result.sharedSecret, binding: channelBinding(connection),
                    publicKey: publicKey, nonce: nonce, encapsulation: result.encapsulated, pairingID: pairingID,
                    requesterName: requesterName, role: role, version: requesterVersion, macName: name, hostID: hostID, access: access
                )
                // Pairing needs both the person's permission here and the asking Mac's confirmation, in either order.
                group.addTask {
                    try await allow(agreement.code)
                    return .allowed
                }
                group.addTask {
                    guard case .confirm(let proof, let clientID) = try await messages.receive(),
                          agreement.isValid(proof, from: .requester) else { throw notVerified }
                    return .confirmed(clientID: clientID)
                }
                var isAllowed = false
                var isConfirmed = false
                var clientID: UUID?
                // Unlike `waitForAll()`, this stops at the first failure, such as the person refusing.
                while !(isAllowed && isConfirmed), let step = try await group.next() {
                    switch step {
                    case .allowed: isAllowed = true
                    case .confirmed(let id):
                        isConfirmed = true
                        clientID = id
                        // The asking Mac sends nothing more, so a message or the end of the connection means that
                        // it stopped pairing while the person here decides.
                        group.addTask {
                            _ = try await messages.receive()
                            throw notVerified
                        }
                    }
                }
                try await save(HostPairing(id: pairingID, name: requesterName, key: agreement.key, clientID: clientID))
                try? await messages.send(.paired(agreement.proof(from: .mac)))
            } catch let refusal as PairingRefusal {
                try? await messages.send(.refused(refusal.message))
            } catch {
                // The asking Mac left, or this Mac stopped waiting to pair.
            }
            group.cancelAll()
        }
    }

    private static func unexpected(_ reply: PairingReply) -> HostLinkError {
        if case .refused(let message) = reply { return .refused(message) }
        return .unexpectedReply
    }

    /// An operation has its own deadlines and can wait through a recoverable path change.
    private static func whileConnected<Result: Sendable>(
        _ connection: NetworkConnection<TLS>, waitForPath: Bool = false,
        _ body: @escaping @Sendable (NetworkConnection<TLS>) async throws -> Result
    ) async throws -> Result {
        let failures = AsyncStream<HostLinkError>.makeStream()
        let connected = Mutex(false)
        connection.onStateUpdate { connection, state in
            switch state {
            case .ready: connected.withLock { $0 = true }
            case .waiting(let error):
                if let denial = localNetworkDenial(in: state, unsatisfiedReason: connection.currentPath?.unsatisfiedReason) {
                    failures.continuation.yield(denial)
                } else if !waitForPath || !connected.withLock({ $0 }) {
                    failures.continuation.yield(HostLinkError(error))
                }
            case .failed(let error): failures.continuation.yield(HostLinkError(error))
            default: break
            }
        }
        return try await withThrowingTaskGroup { group in
            group.addTask {
                // A send or receive can throw the connection's failure before its state reports it.
                do { return try await body(connection) } catch let error as NWError {
                    throw localNetworkDenial(in: connection.state, unsatisfiedReason: connection.currentPath?.unsatisfiedReason)
                        ?? HostLinkError(error)
                }
            }
            group.addTask {
                for await error in failures.stream { throw error }
                throw CancellationError()
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    /// Runs `operation`, and throws `HostLinkError.timedOut` when it takes longer than `timeout`.
    static func within<Result: Sendable>(
        _ timeout: Duration, _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await before(clock.now + timeout, operation)
    }

    /// Keep one deadline across several steps of the same request.
    static func before<Result: Sendable>(
        _ deadline: ContinuousClock.Instant, _ operation: @escaping @Sendable () async throws -> Result
    ) async throws -> Result {
        try await withThrowingTaskGroup { group in
            group.addTask { try await operation() }
            group.addTask {
                try await clock.sleep(until: deadline, tolerance: nil)
                throw HostLinkError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
