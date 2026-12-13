import CryptoKit
import Foundation
import Network
import Security
import Synchronization
import X509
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
    /// Identifies this pairing in Bonjour and in both connection proofs.
    let id: UUID
    /// The other Mac's computer name when they paired.
    let name: String
    // Management and pending runner removals depend on the stored Mac identities. Keep them even
    // without a current credential, but never accept the former TLS PSK as an X-Wing pairing key.
    let key: Data?
    private enum CodingKeys: String, CodingKey {
        case id, name
        case key = "xWingKey"
    }

    var needsPairing: Bool { key?.count != 32 }

    var symmetricKey: SymmetricKey {
        get throws {
            guard let key, !needsPairing else { throw HostLinkError.rejected }
            return SymmetricKey(data: key)
        }
    }

    /// The reverse service on the managing Mac must not authenticate as the runner it manages.
    var managerKey: SymmetricKey {
        get throws {
            try HKDF<SHA256>.deriveKey(inputKeyMaterial: symmetricKey, info: Data("XcodeHomeRunner to manager".utf8), outputByteCount: 32)
        }
    }

    func sendToManager(_ request: HostLinkRequest, timeout: Duration = HostLink.requestTimeout) async throws -> HostLinkReply {
        let endpoint = NWEndpoint.service(name: PackageFetch.serviceName(id), type: HostLink.managementService,
                                          domain: "local.", interface: nil)
        return try await HostLink.send(request, to: endpoint, key: managerKey, identity: id.uuidString, timeout: timeout)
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

    var isChunk: Bool {
        switch self {
        case .packageData, .operation(.files): true
        default: false
        }
    }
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

    var isChunk: Bool {
        switch self {
        case .packageData, .operation(.results), .operation(.output(_, nil)): true
        default: false
        }
    }
}

/// A message from the Mac that asks to pair to a Mac that waits to pair.
enum PairingRequest: Codable, Sendable {
    /// The requester commits to a random nonce before seeing the Mac's encapsulation. Neither Mac can
    /// choose its contribution after learning all the inputs to the six-digit code.
    case begin(publicKey: Data, commitment: Data, pairingID: UUID, requesterName: String, role: PairingRole, version: Int)
    case reveal(nonce: Data)
    /// Sent after the person confirms on the asking Mac that both Macs show the same code.
    case confirm(Data)
}

enum PairingReply: Codable, Sendable {
    /// `hostID` stays the same when the Mac pairs again, so the asking Mac replaces its earlier pairing.
    case encapsulation(Data, name: String, hostID: UUID)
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
    /// The other Mac did not prove possession of the pairing key on this connection.
    case rejected
    /// The other Mac runs another version of the app, and one of the Macs could not read the other's message.
    case incompatible(VersionMismatch)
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
        pairingID: UUID, requesterName: String, role: PairingRole, version: Int, macName: String, hostID: UUID
    ) {
        let parts = [
            binding, publicKey, nonce, encapsulation, Data(pairingID.uuidString.utf8), Data(requesterName.utf8),
            Data(role.rawValue.utf8), Data(String(version).utf8), Data(macName.utf8), Data(hostID.uuidString.utf8),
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
    static let version = 45
    /// Version 44 introduced TLS 1.3 channel binding and X-Wing pairing. Earlier peers cannot authenticate.
    ///
    /// Raise it to `version` only with a change that cannot keep to the rules above.
    static let oldestVersion = 44
    /// Bound the handshake even when the peer never answers.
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

    // A TLS close can return a short final buffer. Check its length before interpreting a header.
    private static func read(_ count: Int, on connection: NetworkConnection<TLS>) async throws -> Data {
        let bytes = try await connection.receive(exactly: count).content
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

    /// Finish a fixed-size exchange before accepting any length or decoding any application data.
    static func authenticate(_ connection: NetworkConnection<TLS>, key: SymmetricKey, identity: String, as local: Peer) async throws {
        try await within(requestTimeout) {
            // The first send/receive starts TLS. The exporter is available once that completes.
            let hello = Data([1])
            switch local {
            case .client: try await connection.send(hello)
            case .server:
                guard try await read(hello.count, on: connection) == hello else { throw HostLinkError.rejected }
            }
            let binding = try channelBinding(connection)
            let remote: Peer = local == .client ? .server : .client
            let input = local.proofInput(binding: binding, identity: identity)
            let proof = Data(HMAC<SHA256>.authenticationCode(for: input, using: key))
            if local == .server { try await connection.send(proof) }
            let received = try await read(proof.count, on: connection)
            guard HMAC<SHA256>.isValidAuthenticationCode(
                received, authenticating: remote.proofInput(binding: binding, identity: identity), using: key
            ) else { throw HostLinkError.rejected }
            if local == .client { try await connection.send(proof) }
        }
    }

    /// Pairing carries names, keys and proofs before the Macs trust one another. Authenticated messages
    /// also carry workflow definitions (up to 16 MiB of reusable workflows) and reports. Archives and
    /// package bodies travel in chunks, so neither limit bounds the size of a checkout or result.
    static let pairingMessageLimit = 64 * 1024
    static let messageLimit = 64 * 1024 * 1024

    // Negotiate the chunk encoding in the TLS handshake. A peer without this ALPN identifier
    // continues to exchange JSON over the same authenticated TLS 1.3 transport.
    static let chunkProtocol = "xcrunner-bplist"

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
            if let tls = connection.metadata(definition: NWProtocolTLS.definition) as? NWProtocolTLS.Metadata,
               let selected = sec_protocol_metadata_copy_negotiated_protocol(tls.securityProtocolMetadata) {
                defer { free(UnsafeMutableRawPointer(mutating: selected)) }
                binaryChunks = String(cString: selected) == chunkProtocol
            } else {
                binaryChunks = false
            }
        }

        func send(_ message: Outgoing, isChunk: Bool = false) async throws {
            let bytes: Data
            if binaryChunks && isChunk {
                let encoder = PropertyListEncoder()
                encoder.outputFormat = .binary
                bytes = try encoder.encode(message)
            } else {
                bytes = try JSONEncoder().encode(message)
            }
            guard bytes.count <= limit else { throw HostLinkError.messageTooLarge(limit: limit) }
            let header = withUnsafeBytes(of: UInt32(bytes.count).bigEndian) { Data($0) }
            try await connection.send(header + bytes)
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
        let connection = NetworkConnection(to: endpoint) {
            clientTLS(operation: forOperation).applicationProtocols([chunkProtocol])
        }
        return try await whileConnected(connection, waitForPath: forOperation) { connection in
            try await authenticate(connection, key: key, identity: identity, as: .client)
            let messages = Messages<Versioned<HostLinkRequest>, Versioned<HostLinkReply>>(authenticated: connection)
            return try await body(Exchange(
                send: { request in
                    try Task.checkCancellation()
                    try await messages.send(Versioned(request, version: version), isChunk: request.isChunk)
                },
                receive: {
                    let reply = try await messages.receive()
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
        let tls = try serverTLS().applicationProtocols([chunkProtocol])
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
                try await authenticate(connection, key: key, identity: identity, as: .server)
                let messages = Messages<Versioned<HostLinkReply>, Versioned<HostLinkRequest>>(authenticated: connection)
                // A request handler can finish after the listener is cancelled. Starting another receive then
                // can make Network.framework try to set up the cancelled connection again.
                while !Task.isCancelled {
                    let message = try await messages.receive()
                    await connected(message.version)
                    guard message.version >= oldestVersion, let request = message.payload else {
                        try await messages.send(Versioned(.unsupported, version: version))
                        continue
                    }
                    try await handle(request, { reply in
                        do { try await messages.send(Versioned(reply, version: version), isChunk: reply.isChunk) }
                        catch let error as HostLinkError {
                            try await messages.send(Versioned(.refused(error.localizedDescription), version: version))
                            throw error
                        }
                    }) {
                        guard let request = try await messages.receive().payload else {
                            try await messages.send(Versioned(.unsupported, version: version))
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
        let connection = NetworkConnection(to: endpoint) { clientTLS() }
        return try await whileConnected(connection) { connection in
            let messages = Messages<PairingRequest, PairingReply>(connection: connection, limit: pairingMessageLimit)
            let privateKey = try XWingMLKEM768X25519.PrivateKey()
            let publicKey = privateKey.publicKey.rawRepresentation
            let nonce = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            let reply = try await within(requestTimeout) {
                try await messages.send(.begin(
                    publicKey: publicKey, commitment: Data(SHA256.hash(data: nonce)), pairingID: pairingID,
                    requesterName: requesterName, role: role, version: version
                ))
                return try await messages.receive()
            }
            guard case .encapsulation(let encapsulation, let macName, let hostID) = reply else { throw unexpected(reply) }
            let agreement = try PairingAgreement(
                secret: privateKey.decapsulate(encapsulation), binding: channelBinding(connection),
                publicKey: publicKey, nonce: nonce, encapsulation: encapsulation, pairingID: pairingID,
                requesterName: requesterName, role: role, version: version, macName: macName, hostID: hostID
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
                    try await messages.send(.confirm(agreement.proof(from: .requester)))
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
        name: String, hostID: UUID, role: PairingRole, advertising service: BonjourListenerProvider?,
        ready: @escaping @Sendable (NWEndpoint.Port) async -> Void,
        begin: @escaping @Sendable (_ connection: UUID, _ requesterName: String) async throws -> Void,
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
        on connection: NetworkConnection<TLS>, name: String, hostID: UUID, role: PairingRole,
        begin: @escaping @Sendable (_ requesterName: String) async throws -> Void,
        allow: @escaping @Sendable (_ code: String) async throws -> Void,
        save: @escaping @Sendable (HostPairing) async throws -> Void
    ) async {
        let messages = Messages<PairingReply, PairingRequest>(connection: connection, limit: pairingMessageLimit)
        let notVerified = PairingRefusal("\(name) could not verify the pairing request.")
        enum Step { case allowed, confirmed }
        // Cancelling a pending receive closes the connection, so the reply is sent before the group cancels it.
        await withThrowingTaskGroup(of: Step.self) { group in
            do {
                guard case .begin(let publicKey, let commitment, let pairingID, let requesterName, let requestedRole, let requesterVersion)
                        = try await within(requestTimeout, { try await messages.receive() }) else {
                    throw notVerified
                }
                // This Mac would not answer the requests of a version that it does not read.
                guard requesterVersion >= oldestVersion else {
                    throw PairingRefusal("\(name) runs a newer version of XcodeHomeRunner. Update \(requesterName) to pair.")
                }
                // The person opened this Mac to one role, so a request cannot choose another.
                guard requestedRole == role else {
                    throw PairingRefusal(role == .manager
                        ? "\(name) is waiting for a managing Mac, not a dashboard."
                        : "\(name) is waiting for a dashboard, not a managing Mac.")
                }
                // Each encapsulation gives an intermediary another chance at a matching code.
                // Reserve the pairing window before sending it.
                try await begin(requesterName)
                let result = try XWingMLKEM768X25519.PublicKey(rawRepresentation: publicKey).encapsulate()
                try await messages.send(.encapsulation(result.encapsulated, name: name, hostID: hostID))
                guard case .reveal(let nonce) = try await within(requestTimeout, { try await messages.receive() }),
                      Data(SHA256.hash(data: nonce)) == commitment else {
                    throw notVerified
                }
                let agreement = try PairingAgreement(
                    secret: result.sharedSecret, binding: channelBinding(connection),
                    publicKey: publicKey, nonce: nonce, encapsulation: result.encapsulated, pairingID: pairingID,
                    requesterName: requesterName, role: role, version: requesterVersion, macName: name, hostID: hostID
                )
                // Pairing needs both the person's permission here and the asking Mac's confirmation, in either order.
                group.addTask {
                    try await allow(agreement.code)
                    return .allowed
                }
                group.addTask {
                    guard case .confirm(let proof) = try await messages.receive(),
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
                            _ = try await messages.receive()
                            throw notVerified
                        }
                    }
                }
                try await save(HostPairing(id: pairingID, name: requesterName, key: agreement.key))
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
