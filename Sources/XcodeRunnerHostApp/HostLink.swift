import CryptoKit
import Foundation
import Network
import Security
import Synchronization
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

/// What the Mac that asks to pair does with the other Mac.
enum PairingRole: String, Codable, Sendable {
    /// Registers the Mac's runners and changes its settings.
    case manager
    /// Shows the Mac's status and changes its settings from another Mac's window.
    case dashboard
}

/// A pairing between two Macs, kept by both of them: a managing host and a Mac it manages, or a dashboard and a host
/// it shows.
struct HostPairing: Codable, Equatable, Identifiable, Sendable {
    /// Names this pairing on each connection as the TLS pre-shared key identity.
    let id: UUID
    /// The other Mac's computer name when they paired.
    let name: String
    let key: Data

    var symmetricKey: SymmetricKey { SymmetricKey(data: key) }

    func sendToManager(_ request: HostLinkRequest, timeout: Duration = HostLink.requestTimeout) async throws -> HostLinkReply {
        let endpoint = NWEndpoint.service(name: PackageFetch.serviceName(id), type: HostLink.managementService,
                                          domain: "local.", interface: nil)
        return try await HostLink.send(request, to: endpoint, key: symmetricKey, identity: id.uuidString, timeout: timeout)
    }
}

/// A request from a managing host or a dashboard to a Mac paired with it.
enum HostLinkRequest: Codable, Sendable {
    case fetchPackage(PackageFetch)
    case runnerAdmission(repositoryID: Int, access: GitHubRunnerAccess)
    case retirePublicRunner(repositoryID: Int, slot: Int)
    case publicRunner(repositoryID: Int, state: RunnerServiceState)
    case publicRepositories
    case publicRunnerReport(repositoryID: Int?, state: RunnerServiceState, details: PublicRunnerStatus.Details, activity: [RunnerMetricSample])
    case packageData(Data)
    case packageEnd
    case actions(repository: Int, attempt: ActionAttempt?)
    case runs
    case distribution(DistributionRequest)
    case buildArchive(ArchiveJob)
    case archiveChunk(Data)
    case runnerSlots
    /// Reads this runner's activity, or a runner reached through its managing host.
    case activity(mac: HostPairing.ID?, after: RunnerMetricSample.SampleClock?)
    case simulatorRuntimes(SimulatorRuntimeRequest, mac: HostPairing.ID?)
    case settings(HostSettingsRequest)
    case syncJobOptions(HostJobOptions)
    case github(GitHubRequest)
    case macs(ManagedMacsRequest)
    case runners(RunnerRequest)
    case operation(RemoteOperationRequest)
    /// Asks the Mac to forget this pairing.
    case unpair
}

/// Reads or changes a paired Mac's settings. The Mac answers with its settings afterwards.
enum HostSettingsRequest: Codable, Sendable {
    case read
    case configurePool(HostExecutionPool.ConfigurationUpdate)
    // Older peers must reject the entire write instead of dropping just the VM count.
    case configureRunner(HostExecutionPool.ConfigurationUpdate)
    case prepareVM(VMSetupRequest)
    case changeVM(PublicRunnerChange.Operation, target: PublicRunnerChange.Target)
    static func limits(_ update: HostExecutionPool.ConfigurationUpdate) -> Self {
        update.vmCount == nil ? .configurePool(update) : .configureRunner(update)
    }
    case saveStorage(directory: String)
    /// Saves the Xcode that the Mac's jobs use when they name none, as its `Contents/Developer` directory, or `nil`
    /// for the Xcode that `xcode-select` names.
    case saveXcode(developerDirectory: String?)
    /// Saves the build service that the Mac's jobs use when they name none, as the path of its executable, or `nil`
    /// to save none.
    case saveBuildService(path: String?)
    case saveJobOptions(HostJobOptions.Edits)
    /// Saves the labels that the Mac's runners get besides `xcode-runnerkit`. Whoever registers the Mac's runners
    /// puts them on the runners afterwards.
    case saveRunnerLabels([String])
    /// Pauses or resumes the Mac. While paused, it stops its runner services once their jobs finish, starts none,
    /// and refuses a dashboard's builds. Its runners stay registered.
    case setPaused(Bool)
    /// Restarts the Mac's host after it answered, which applies a saved storage folder and stops its runner services
    /// meanwhile.
    case restart
    case restartStoppingVMs
}

/// Reads or changes a host's GitHub sign-in and repository selection. The host answers with its GitHub state
/// afterwards, and keeps its tokens.
enum GitHubRequest: Codable, Sendable {
    case read
    /// Starts the device flow on the host. A later read carries the code for the person to enter on GitHub's page.
    case signIn
    case cancelSignIn
    case signOut
    case disconnectAccount(String)
    case reloadRepositories
    /// Use a distinct request so earlier hosts cannot register native runners for public selections.
    case selectRepositoriesWithPrivateRunners(Set<Int>)
    case editRepositories(RepositoryEdits)
    /// Reconciles the host's current saved selection without writing repositories from a dashboard's last read.
    case retryPrivateRunnerRegistration

    var updatesRunnerRegistrations: Bool {
        switch self {
        case .selectRepositoriesWithPrivateRunners, .editRepositories, .retryPrivateRunnerRegistration: true
        default: false
        }
    }
}

/// Reads or changes a managed Mac's runner folders. The managing host compares them with GitHub and makes the GitHub
/// requests, so only registration tokens leave it. A Mac refuses these requests from a dashboard.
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

/// Runs a build or test of a dashboard's checkout on a host. One operation's messages share a connection: the
/// dashboard sends `start`, the checkout's files, and `filesEnd`, and the host answers with `RemoteOperationEvent`s
/// until `finished`. The host stops the operation when the connection ends before the dashboard sends `received`.
enum RemoteOperationRequest: Codable, Sendable {
    /// A paired dashboard or managing host holds this connection while routing a submission.
    case holdSubmission(UUID)
    /// Hold a submission whose client sends keepalives until a runner accepts it.
    case monitorSubmission(UUID, hold: UUID)
    case start(RemoteOperation)
    /// Reserve a free execution slot before the dashboard sends its checkout.
    case startIfAvailable(RemoteOperation, allowRuntimeDownload: Bool)
    /// Ask a paired host to choose among its own execution pool and its managed Macs.
    case dispatch(RemoteOperation, allowRuntimeDownload: Bool)
    /// A workflow reserves one slot for its jobs on the selected Mac. Older hosts do not accept this request.
    case workflow(RemoteOperation, dispatch: Bool)

    var dispatches: Bool {
        switch self {
        case .dispatch, .workflow(_, dispatch: true): true
        default: false
        }
    }

    /// A piece of a tar archive of the checkout's files.
    case files(Data)
    case filesEnd
    /// Check that a waiting submission or accepted operation can still reach its dashboard.
    case keepalive
    /// The dashboard has every event up to `finished`.
    case received
}

/// An operation that a dashboard asks a host to run with a snapshot of its checkout.
struct RemoteOperation: Equatable, Sendable {
    static let keepaliveVersion = 24
    static let keepaliveInterval = Duration.seconds(5)
    static let keepaliveTimeout = Duration.seconds(60)

    /// Identifies the checkout's local Git repository for workspace allocation on the host.
    let repository: String
    /// The name of the folder that the host unpacks the checkout into.
    let name: String
    /// The directory inside the checkout that the operation runs in, or an empty string for the checkout itself.
    let directory: String
    enum Command: Equatable, Sendable {
        case xcode(XcodeInvocation)
        case workflow(WorkflowInvocation)
    }
    let command: Command

    var workflow: WorkflowInvocation? {
        if case .workflow(let invocation) = command { invocation } else { nil }
    }

    struct Submission: Codable, Equatable, Sendable {
        let id: UUID
        let requestedAt: Date
    }
    var submission: Submission? = nil
    var supportsKeepalive: Bool? = nil
    /// Set after this hop acknowledges a monitored submission. An attempt may only use that live hold.
    var submissionHold: UUID? = nil
    var githubRepository: String? = nil
    /// Set only by the managing host when forwarding to a worker.
    var cacheRepositoryID: Int? = nil
}

// Paired Macs exchange the action and its arguments at the top level, including an empty argument list for workflows.
extension RemoteOperation: Codable {
    private enum CodingKeys: String, CodingKey {
        case repository, name, directory, action, arguments, workflow
        case submission, supportsKeepalive, submissionHold, githubRepository, cacheRepositoryID
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        repository = try values.decode(String.self, forKey: .repository)
        name = try values.decode(String.self, forKey: .name)
        directory = try values.decode(String.self, forKey: .directory)
        let action = try values.decode(String.self, forKey: .action)
        if action == "workflow" {
            command = .workflow(try values.decode(WorkflowInvocation.self, forKey: .workflow))
        } else {
            guard let action = XcodeBuildAction(rawValue: action) else {
                throw DecodingError.dataCorruptedError(forKey: .action, in: values, debugDescription: "Unknown Xcode action.")
            }
            command = .xcode(XcodeInvocation(action, arguments: try values.decode([String].self, forKey: .arguments)))
        }
        submission = try values.decodeIfPresent(Submission.self, forKey: .submission)
        supportsKeepalive = try values.decodeIfPresent(Bool.self, forKey: .supportsKeepalive)
        submissionHold = try values.decodeIfPresent(UUID.self, forKey: .submissionHold)
        githubRepository = try values.decodeIfPresent(String.self, forKey: .githubRepository)
        cacheRepositoryID = try values.decodeIfPresent(Int.self, forKey: .cacheRepositoryID)
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(repository, forKey: .repository)
        try values.encode(name, forKey: .name)
        try values.encode(directory, forKey: .directory)
        switch command {
        case .xcode(let build):
            try values.encode(build.action.rawValue, forKey: .action)
            try values.encode(build.arguments, forKey: .arguments)
        case .workflow(let workflow):
            try values.encode("workflow", forKey: .action)
            try values.encode([String](), forKey: .arguments)
            try values.encode(workflow, forKey: .workflow)
        }
        try values.encodeIfPresent(submission, forKey: .submission)
        try values.encodeIfPresent(supportsKeepalive, forKey: .supportsKeepalive)
        try values.encodeIfPresent(submissionHold, forKey: .submissionHold)
        try values.encodeIfPresent(githubRepository, forKey: .githubRepository)
        try values.encodeIfPresent(cacheRepositoryID, forKey: .cacheRepositoryID)
    }
}

struct XcodeInvocation: Equatable, Sendable {
    let action: XcodeBuildAction
    /// Options for the hosted CLI, excluding the host's own folders.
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
    var workloadLabel: String? = nil
}

enum WorkflowOutput: String, Codable, Sendable {
    case concise, json, verbose
}

enum RemoteOperationEvent: Codable, Sendable {
    case dispatching
    /// The previous attempt for this held submission is still in progress.
    case dispatchInProgress
    case needsRuntimeDownload
    case busy
    case unavailable(String)
    /// The host takes the operation. Its output names the checkout and the operation's output by these folders.
    case accepted(checkoutDirectory: String, outputDirectory: String, runner: String? = nil, keepalive: Bool? = nil)
    /// A start announcement carries the runner separately so a dashboard can show it outside command output.
    case output(Data, startedOn: String? = nil)
    /// The command's exit status. The log and result bundle follow.
    case exited(Int32, workflowSkipped: Bool? = nil, compilationCache: CompilationCacheUsage? = nil)
    /// A piece of a tar archive of the log and result bundle.
    case results(Data)
    /// A complete result can have a separate host cleanup warning. Older peers ignore the optional field.
    case finished(cleanupWarning: String? = nil)
}

enum HostLinkReply: Codable, Sendable {
    case queuedJobs([GitHubQueuedJob], refreshAfter: TimeInterval? = nil)
    case queueReadPaused(retryAfter: TimeInterval)
    case actionRuns([ActionRun])
    case actionJobs([ActionJob])
    case runs(RunReport)
    case distribution(DistributionReport)
    case archiveEvent(ArchiveEvent)
    case runnerSlots(RunnerSlots, publicVM: PublicRunnerStatus? = nil)
    case publicRunnerChange(PublicRunnerChange)
    case publicRunnerPlan([GitHubRepository], change: PublicRunnerChange?)
    case runnerGrant(GitHubRunnerScaleSet.Grant)
    case finishingGitHubJob
    case activity([RunnerMetricSample])
    case simulatorRuntimes(SimulatorRuntimeReply)
    case packageResponse(PackageFetch.Response)
    case packageData(Data)
    case packageEnd
    case settings(HostSettingsReport)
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
    /// The Mac could not read the request, which a version of the app that it does not run sent.
    case unsupported
}

/// A message from the Mac that asks to pair to a Mac that waits to pair.
enum PairingRequest: Codable, Sendable {
    /// Commits to the asking Mac's public key, and sends the other values that the code covers, before the Mac sends
    /// its key. Someone in between then has to choose every value before learning the one that decides the code.
    ///
    /// - Parameter version: The version of the asking Mac's messages. A Mac from before messages carried a version
    ///   sends none.
    case begin(commitment: Data, pairingID: UUID, requesterName: String, role: PairingRole, version: Int?)
    case reveal(publicKey: Data)
    /// Sent after the person confirms on the asking Mac that both Macs show the same code.
    case confirm(Data)
}

enum PairingReply: Codable, Sendable {
    /// `hostID` stays the same when the Mac pairs again, so the asking Mac replaces its earlier pairing.
    case publicKey(Data, name: String, hostID: UUID)
    /// Sent after the person allows the pairing on the Mac and the Mac saves it.
    case paired(Data)
    case refused(String)
}

/// Why a Mac refused to pair, as the asking Mac shows it.
struct PairingRefusal: Error {
    let message: String

    init(_ message: String) { self.message = message }
}

/// How the app version of a Mac that cannot do what another Mac asks compares with that Mac's: one that runs a version
/// from before `HostLink.oldestVersion`, or one that does not know a request or cannot read a reply.
enum VersionMismatch: String, Codable, Equatable, Sendable {
    /// The other Mac runs an older version.
    case older
    /// The other Mac runs a newer version.
    case newer

    /// - Parameter version: The other Mac's version of the messages, which differs from `own`.
    init(theirs version: Int, own: Int) { self = version < own ? .older : .newer }
}

/// A request or a reply with the version of its sender's messages, so that a Mac that cannot read one can say which
/// Mac to update.
struct Versioned<Payload: Codable & Sendable>: Codable, Sendable {
    let version: Int
    /// `nil` when the payload could not be read, as when another version sent it.
    let payload: Payload?

    init(_ payload: Payload, version: Int) {
        self.version = version
        self.payload = payload
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Versions from before messages carried one sent the payload alone.
        version = try container.decodeIfPresent(Int.self, forKey: .version) ?? 0
        payload = try? container.decode(Payload.self, forKey: .payload)
    }
}

enum HostLinkError: LocalizedError, Equatable {
    /// The TLS handshake failed: the other Mac does not have this key.
    case rejected
    /// The other Mac runs another version of the app, and one of the Macs could not read the other's message.
    case incompatible(VersionMismatch)
    case unreachable(String)
    case timedOut
    case refused(String)
    case unexpectedReply

    var isConnectionFailure: Bool {
        switch self {
        case .timedOut, .unreachable: true
        default: false
        }
    }

    init(_ error: NWError) {
        // A Mac that stops listening while the connection is made closes it in the handshake without an alert. A Mac
        // without the key answers with one.
        if case .tls(let status) = error, status != errSSLClosedNoNotify {
            self = .rejected
        } else {
            self = .unreachable(error.localizedDescription)
        }
    }

    var errorDescription: String? {
        switch self {
        case .rejected: "The Mac did not accept the key."
        case .incompatible(.older): "The Mac runs an older version of XcodeHomeRunner. Update it."
        case .incompatible(.newer): "The Mac runs a newer version of XcodeHomeRunner. Update this Mac."
        case .unreachable(let message): "The Mac could not be reached: \(message)"
        case .timedOut: "The Mac did not answer."
        case .refused(let message): message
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

    /// The pre-shared key for the paired Macs' connections. It never crosses the network.
    let key: Data
    /// Six digits that both Macs show. Anyone else taking part in the exchange changes the code on at least one Mac.
    let code: String
    private let confirmationKey: SymmetricKey

    init(privateKey: Curve25519.KeyAgreement.PrivateKey, peerPublicKey: Data, transcript: Data) throws {
        let secret = try privateKey.sharedSecretFromKeyAgreement(
            with: Curve25519.KeyAgreement.PublicKey(rawRepresentation: peerPublicKey)
        )
        let salt = Data(SHA256.hash(data: transcript))
        func derive(_ purpose: String) -> SymmetricKey {
            secret.hkdfDerivedSymmetricKey(
                using: SHA256.self, salt: salt, sharedInfo: Data("XcodeHomeRunner \(purpose)".utf8), outputByteCount: 32
            )
        }
        key = derive("management key").withUnsafeBytes { Data($0) }
        confirmationKey = derive("pairing confirmation")
        let digest = SHA256.hash(data: Data("XcodeHomeRunner pairing code".utf8) + transcript)
        code = String(format: "%06d", digest.prefix(4).reduce(UInt32(0)) { $0 << 8 | UInt32($1) } % 1_000_000)
    }

    /// Every value exchanged while pairing, so that a changed value changes the code.
    static func transcript(
        commitment: Data, requesterKey: Data, macKey: Data, pairingID: UUID, requesterName: String, role: PairingRole,
        macName: String, hostID: UUID
    ) -> Data {
        let parts = [
            commitment, requesterKey, macKey, Data(pairingID.uuidString.utf8), Data(requesterName.utf8),
            Data(role.rawValue.utf8), Data(macName.utf8), Data(hostID.uuidString.utf8),
        ]
        return parts.reduce(into: Data()) { transcript, part in
            withUnsafeBytes(of: UInt32(part.count).bigEndian) { transcript.append(contentsOf: $0) }
            transcript.append(part)
        }
    }

    /// Shows the other Mac that this Mac derived the same keys.
    func proof(from role: Role) -> Data {
        Data(HMAC<SHA256>.authenticationCode(for: Data(role.rawValue.utf8), using: confirmationKey))
    }

    func isValid(_ proof: Data, from role: Role) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: Data(role.rawValue.utf8), using: confirmationKey)
    }
}

/// Connections between paired Macs: a managing host and the Macs it manages, or a dashboard and the hosts it shows.
enum HostLink {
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
    /// The version of the messages that paired Macs exchange. Raise it with every change to them, so that the Macs
    /// can tell which one runs the older version.
    ///
    /// Macs of different versions work together, so the messages change by addition:
    /// - A new request or reply is a new case. A Mac that does not know a request answers `unsupported`, and a Mac
    ///   that cannot read a reply reports the other Mac's version.
    /// - A request that asks for more than an existing one is a new case too, and existing requests gain no values.
    ///   A Mac ignores a value that it does not know, and would answer as if it had done what the value asks.
    /// - A new value in a reply or a report is optional.
    /// - A state that a report names is a type that keeps a raw value it does not know, as `HostState` does. Enums
    ///   that reports carry gain no cases.
    static let version = 44
    /// The oldest version whose messages this version reads. A Mac that runs an earlier one is shown as running
    /// another version, and the Macs do not pair. Versions before 7 answered only their own version.
    ///
    /// Raise it to `version` only with a change that cannot keep to the rules above.
    static let oldestVersion = 7
    /// A connection whose key the other Mac rejects keeps waiting instead of failing, so requests stop after this long.
    static let requestTimeout = Duration.seconds(10)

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

    typealias ServerProtocol = Coder<Versioned<HostLinkReply>, Versioned<HostLinkRequest>, NetworkJSONCoder>
    typealias ClientProtocol = Coder<Versioned<HostLinkRequest>, Versioned<HostLinkReply>, NetworkJSONCoder>
    typealias PairingServerProtocol = Coder<PairingReply, PairingRequest, NetworkJSONCoder>

    /// TLS with the pairing key as the pre-shared key. The ephemeral ECDH exchange keeps recorded connections secret
    /// if the key leaks later. Network.framework negotiates external pre-shared keys only up to TLS 1.2.
    static func tlsParameters(key: SymmetricKey, identity: String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let options = tls.securityProtocolOptions
        let keyData = key.withUnsafeBytes { DispatchData(bytes: $0) }
        let identityData = Data(identity.utf8).withUnsafeBytes { DispatchData(bytes: $0) }
        sec_protocol_options_add_pre_shared_key(options, keyData as __DispatchData, identityData as __DispatchData)
        sec_protocol_options_set_max_tls_protocol_version(options, .TLSv12)
        sec_protocol_options_append_tls_ciphersuite(
            options, tls_ciphersuite_t(rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256))!
        )
        return NWParameters(tls: tls)
    }

    static func clientParameters(key: SymmetricKey, identity: String, operation: Bool = false) -> NWParametersBuilder<ClientProtocol> {
        let tcp = operation ? TCP().keepalive(idleTimeInSeconds: 5, count: 12, intervalInSeconds: 5).retransmitConnectionDropTime(60) : TCP()
        return .parameters(initialParameters: tlsParameters(key: key, identity: identity)) {
            Coder(sending: Versioned<HostLinkRequest>.self, receiving: Versioned<HostLinkReply>.self, using: .json) { tcp }
        }
    }

    static func serverParameters(key: SymmetricKey, identity: String) -> NWParametersBuilder<ServerProtocol> {
        .parameters(initialParameters: tlsParameters(key: key, identity: identity)) {
            Coder(sending: Versioned<HostLinkReply>.self, receiving: Versioned<HostLinkRequest>.self, using: .json) { TCP() }
        }
    }

    /// Sends one request and returns the reply, failing promptly when the Mac rejects the key or cannot be reached.
    ///
    /// Throws `HostLinkError.incompatible` when the Mac's version does not know the request, or when this Mac
    /// cannot read its reply.
    ///
    /// - Parameters:
    ///   - version: The version of this Mac's messages.
    ///   - timeout: How long the Mac has to reply.
    static func send(
        _ request: HostLinkRequest, to endpoint: NWEndpoint, key: SymmetricKey, identity: String,
        version: Int = version, timeout: Duration = requestTimeout
    ) async throws -> HostLinkReply {
        try await exchange(with: endpoint, key: key, identity: identity, version: version) { exchange in
            try await within(timeout) {
                try await exchange.send(request)
                return try await exchange.receive()
            }
        }
    }

    /// One connection's messages, for a request that takes several.
    struct Exchange: Sendable {
        let send: @Sendable (HostLinkRequest) async throws -> Void
        /// Throws `HostLinkError.incompatible` when the Mac's version does not know the request, or when this Mac
        /// cannot read its reply.
        let receive: @Sendable () async throws -> HostLinkReply
    }

    /// Connects to a paired Mac for `body`, failing promptly when the Mac rejects the key or cannot be reached. The
    /// connection ends when `body` returns.
    ///
    /// - Parameter version: The version of this Mac's messages.
    static func exchange<Result: Sendable>(
        with endpoint: NWEndpoint, key: SymmetricKey, identity: String, version: Int = version, forOperation: Bool = false,
        _ body: @escaping @Sendable (Exchange) async throws -> Result
    ) async throws -> Result {
        let connection = NetworkConnection(to: endpoint, using: clientParameters(key: key, identity: identity, operation: forOperation))
        return try await whileConnected(connection, waitForPath: forOperation) { connection in
            try await body(Exchange(
                send: { request in
                    try Task.checkCancellation()
                    try await connection.send(Versioned(request, version: version))
                },
                receive: {
                    let reply = try await connection.receive().content
                    // A version from before `oldestVersion` answers only its own version.
                    guard reply.version >= oldestVersion else { throw HostLinkError.incompatible(.older) }
                    switch reply.payload {
                    case .unsupported?, nil:
                        // One of the Macs could not read the other's message. Macs of one version read each other's.
                        guard reply.version != version else { throw HostLinkError.unexpectedReply }
                        throw HostLinkError.incompatible(VersionMismatch(theirs: reply.version, own: version))
                    case let payload?: return payload
                    }
                }
            ))
        }
    }

    /// Accepts connections that use `key` until the task is cancelled or the listener fails.
    ///
    /// A request that this Mac cannot read, or one from a version before `oldestVersion`, is answered with
    /// `unsupported` and not handled. So is a following message that this Mac cannot read, which ends its request.
    /// The sender tells from the reply's version which Mac to update.
    ///
    /// - Parameters:
    ///   - version: The version of this Mac's messages.
    ///   - ready: Called with the listening port each time the listener becomes ready.
    ///   - waiting: Called with the reason the listener is waiting for a network.
    ///   - connected: Called with the version of each request's sender.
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
        let parameters = serverParameters(key: key, identity: identity).localEndpoint(localEndpoint)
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
                // A request handler can finish after the listener is cancelled. Starting another receive then
                // can make Network.framework try to set up the cancelled connection again.
                while !Task.isCancelled {
                    let message = try await connection.receive().content
                    await connected(message.version)
                    guard message.version >= oldestVersion, let request = message.payload else {
                        try await connection.send(Versioned(HostLinkReply.unsupported, version: version))
                        continue
                    }
                    // An earlier manager can still administer this Mac but could issue a token for a public repository.
                    if message.version < 32, case .runners(.installPrivateRunner) = request {
                        let refusal = HostLinkReply.refused("Update the managing Mac to verify repository visibility and fork approval before registering runners.")
                        try await connection.send(Versioned(refusal, version: version))
                        continue
                    }
                    try await handle(request, { try await connection.send(Versioned($0, version: version)) }) {
                        guard let request = try await connection.receive().content.payload else {
                            try await connection.send(Versioned(HostLinkReply.unsupported, version: version))
                            throw HostLinkError.unexpectedReply
                        }
                        return request
                    }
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
    ///   - confirm: Shows the code and returns once the person confirms that the Mac shows the same code.
    /// - Returns: The pairing and the Mac's host ID.
    static func requestPairing(
        at endpoint: NWEndpoint, pairingID: UUID, requesterName: String, role: PairingRole, version: Int = version,
        confirm: @escaping @Sendable (_ macName: String, _ code: String) async throws -> Void
    ) async throws -> (pairing: HostPairing, hostID: UUID) {
        let connection = NetworkConnection(to: endpoint) {
            Coder(sending: PairingRequest.self, receiving: PairingReply.self, using: .json) { TCP() }
        }
        return try await whileConnected(connection) { connection in
            let privateKey = Curve25519.KeyAgreement.PrivateKey()
            let publicKey = privateKey.publicKey.rawRepresentation
            let commitment = Data(SHA256.hash(data: publicKey))
            let reply = try await within(requestTimeout) {
                try await connection.send(PairingRequest.begin(
                    commitment: commitment, pairingID: pairingID, requesterName: requesterName, role: role, version: version
                ))
                return try await connection.receive().content
            }
            guard case .publicKey(let macKey, let macName, let hostID) = reply else { throw unexpected(reply) }
            try await connection.send(PairingRequest.reveal(publicKey: publicKey))
            let agreement = try PairingAgreement(
                privateKey: privateKey, peerPublicKey: macKey,
                transcript: PairingAgreement.transcript(
                    commitment: commitment, requesterKey: publicKey, macKey: macKey, pairingID: pairingID,
                    requesterName: requesterName, role: role, macName: macName, hostID: hostID
                )
            )
            // The Mac can refuse while the person compares the codes here, and the person can allow the pairing on the
            // Mac first.
            let outcome = try await withThrowingTaskGroup(of: PairingReply?.self) { group in
                group.addTask {
                    try await within(.seconds(HostManagement.pairingDuration)) { try await connection.receive().content }
                }
                group.addTask {
                    try await confirm(macName, agreement.code)
                    try await connection.send(PairingRequest.confirm(agreement.proof(from: .requester)))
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
    ///   - begin: Takes a request before this Mac sends its key, or throws to refuse it.
    ///   - allow: Shows the code for a request and returns once the person allows the pairing on this Mac.
    ///   - save: Keeps the pairing once the person allowed it and the asking Mac confirmed the code.
    ///   - ended: Called after each connection, once the asking Mac got the reply.
    static func acceptPairing(
        name: String, hostID: UUID, role: PairingRole, advertising service: BonjourListenerProvider?,
        ready: @escaping @Sendable (NWEndpoint.Port) async -> Void,
        begin: @escaping @Sendable (_ connection: UUID, _ requesterName: String) async throws -> Void,
        allow: @escaping @Sendable (_ connection: UUID, _ code: String) async throws -> Void,
        save: @escaping @Sendable (HostPairing) async throws -> Void,
        ended: @escaping @Sendable (_ connection: UUID) async -> Void
    ) async throws {
        let listener = try NetworkListener(for: service) {
            Coder(sending: PairingReply.self, receiving: PairingRequest.self, using: .json) { TCP() }
        }
        listener.onStateUpdate { listener, state in
            guard case .ready = state, let port = listener.port else { return }
            Task { await ready(port) }
        }
        try await listener.run { connection in
            let id = UUID()
            await answerPairing(
                on: connection, name: name, hostID: hostID, role: role,
                begin: { requesterName in try await begin(id, requesterName) },
                allow: { code in try await allow(id, code) },
                save: save
            )
            await ended(id)
        }
    }

    /// Answers one Mac's request to pair, with the pairing's proof or the reason this Mac refused.
    private static func answerPairing(
        on connection: NetworkConnection<PairingServerProtocol>, name: String, hostID: UUID, role: PairingRole,
        begin: @escaping @Sendable (_ requesterName: String) async throws -> Void,
        allow: @escaping @Sendable (_ code: String) async throws -> Void,
        save: @escaping @Sendable (HostPairing) async throws -> Void
    ) async {
        let notVerified = PairingRefusal("\(name) could not verify the pairing request.")
        enum Step { case allowed, confirmed }
        // Cancelling a pending receive closes the connection, so the reply is sent before the group cancels it.
        await withThrowingTaskGroup(of: Step.self) { group in
            do {
                guard case .begin(let commitment, let pairingID, let requesterName, let requestedRole, let requesterVersion)
                        = try await within(requestTimeout, { try await connection.receive().content }) else {
                    throw notVerified
                }
                // This Mac would not answer the requests of a version that it does not read.
                guard let requesterVersion, requesterVersion >= oldestVersion else {
                    throw PairingRefusal("\(name) runs a newer version of XcodeHomeRunner. Update \(requesterName) to pair.")
                }
                // The person opened this Mac to one role, so a request cannot choose another.
                guard requestedRole == role else {
                    throw PairingRefusal(role == .manager
                        ? "\(name) is waiting for a managing Mac, not a dashboard."
                        : "\(name) is waiting for a dashboard, not a managing Mac.")
                }
                // Each key this Mac sends gives someone in between another chance at a matching code, so a request is
                // taken before the key is sent.
                try await begin(requesterName)
                let privateKey = Curve25519.KeyAgreement.PrivateKey()
                let publicKey = privateKey.publicKey.rawRepresentation
                try await connection.send(PairingReply.publicKey(publicKey, name: name, hostID: hostID))
                guard case .reveal(let requesterKey) = try await within(requestTimeout, { try await connection.receive().content }),
                      Data(SHA256.hash(data: requesterKey)) == commitment else {
                    throw notVerified
                }
                let agreement = try PairingAgreement(
                    privateKey: privateKey, peerPublicKey: requesterKey,
                    transcript: PairingAgreement.transcript(
                        commitment: commitment, requesterKey: requesterKey, macKey: publicKey, pairingID: pairingID,
                        requesterName: requesterName, role: role, macName: name, hostID: hostID
                    )
                )
                // Pairing needs both the person's permission here and the asking Mac's confirmation, in either order.
                group.addTask {
                    try await allow(agreement.code)
                    return .allowed
                }
                group.addTask {
                    guard case .confirm(let proof) = try await connection.receive().content,
                          agreement.isValid(proof, from: .requester) else { throw notVerified }
                    return .confirmed
                }
                var isAllowed = false
                var isConfirmed = false
                // Unlike `waitForAll()`, this stops at the first failure, such as the person refusing.
                while !(isAllowed && isConfirmed), let step = try await group.next() {
                    switch step {
                    case .allowed: isAllowed = true
                    case .confirmed:
                        isConfirmed = true
                        // The asking Mac sends nothing more, so a message or the end of the connection means that
                        // it stopped pairing while the person here decides.
                        group.addTask {
                            _ = try await connection.receive()
                            throw notVerified
                        }
                    }
                }
                try await save(HostPairing(id: pairingID, name: requesterName, key: agreement.key))
                try? await connection.send(PairingReply.paired(agreement.proof(from: .mac)))
            } catch let refusal as PairingRefusal {
                try? await connection.send(PairingReply.refused(refusal.message))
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
    private static func whileConnected<ApplicationProtocol: SendableMetatype, Result: Sendable>(
        _ connection: NetworkConnection<ApplicationProtocol>, waitForPath: Bool = false,
        _ body: @escaping @Sendable (NetworkConnection<ApplicationProtocol>) async throws -> Result
    ) async throws -> Result {
        let failures = AsyncStream<NWError>.makeStream()
        let connected = Mutex(false)
        connection.onStateUpdate { _, state in
            switch state {
            case .ready: connected.withLock { $0 = true }
            case .waiting(let error) where !waitForPath || !connected.withLock({ $0 }):
                failures.continuation.yield(error)
            case .failed(let error): failures.continuation.yield(error)
            default: break
            }
        }
        return try await withThrowingTaskGroup { group in
            group.addTask {
                // A send or receive can throw the connection's failure before its state reports it.
                do { return try await body(connection) } catch let error as NWError { throw HostLinkError(error) }
            }
            group.addTask {
                for await error in failures.stream { throw HostLinkError(error) }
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
        try await withThrowingTaskGroup { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw HostLinkError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
