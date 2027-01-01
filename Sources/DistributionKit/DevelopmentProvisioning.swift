import CryptoKit
import Foundation
import Security
import X509
import XcodeRunnerHostProtocol
import XcodeRunnerKit

/// An admin chooses the team key, targets and registered Macs. A checkout
/// cannot request new App IDs, enroll devices, or supply provisioning inputs.
package struct DevelopmentProvisioning: Codable, Equatable, Sendable {
    package struct APIKey: Codable, Hashable, Sendable, Identifiable {
        package let id: UUID
        let keyID: String
        let issuer: UUID

        package init?(_ key: ReleaseKey) {
            guard case .notarization(let keyID, let issuer) = key.kind else { return nil }
            id = key.id
            self.keyID = keyID
            self.issuer = issuer
        }
    }

    package struct Mac: Codable, Equatable, Identifiable, Sendable {
        package let id: String
        package let name: String
        let hardware: Data

        init(id: String, name: String, udid: String) {
            self.id = id
            self.name = name
            hardware = Self.fingerprint(udid)
        }

        static func fingerprint(_ udid: String) -> Data {
            Data(SHA256.hash(data: Data(udid.uppercased().utf8)))
        }
    }

    // A grant can follow rotation within this enrollment, but not a subsequent edit.
    var enrollment = UUID()
    package let api: APIKey
    package let team: String
    package let bundles: [String]
    package let macs: [Mac]

    package init(api: APIKey, team: String, bundles: [String], macs: [Mac]) {
        self.api = api
        self.team = team.trimmingCharacters(in: .whitespacesAndNewlines)
        self.bundles = bundles
        self.macs = macs
    }

    func matches(_ other: Self) -> Bool {
        api == other.api && team == other.team && Set(bundles) == Set(other.bundles)
            && Set(macs.map(\.hardware)) == Set(other.macs.map(\.hardware))
    }

    package func validate() throws {
        guard !team.isEmpty, team.utf8.allSatisfy({ (65...90).contains($0) || (48...57).contains($0) }) else {
            throw HostSettingsError("Enter the Apple Developer team ID.")
        }
        guard !bundles.isEmpty, bundles.allSatisfy({ bundle in
            !bundle.isEmpty && bundle.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "." || $0 == "-") }
        }) else { throw HostSettingsError("Enter the bundle ID of the test host and each extension, without wildcards.") }
        guard !macs.isEmpty else { throw HostSettingsError("Choose at least one registered Mac.") }
    }

    static let renewalInterval: TimeInterval = 30 * 24 * 60 * 60
}

/// App Store Connect's provisioning endpoints. Keep the token and Apple
/// responses on the coordinator even when the editor runs on a paired Mac.
struct ProvisioningClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)
    static let send: Transport = { [session = URLSession(configuration: .ephemeral)] in
        try await session.data(for: $0)
    }

    let transport: Transport
    let token: @Sendable () async throws -> String

    struct Resource<Attributes: Decodable & Sendable>: Decodable, Sendable {
        let id: String
        let attributes: Attributes
    }
    private struct Page<A: Decodable & Sendable>: Decodable {
        struct Links: Decodable { let next: URL? }
        let data: [Resource<A>]
        let links: Links?
    }
    private struct Created<A: Decodable & Sendable>: Decodable {
        let data: Resource<A>
    }
    struct Device: Decodable, Sendable {
        let name: String
        let udid: String
    }
    struct AppID: Decodable, Sendable {
        let identifier: String
        let seedId: String?
    }
    struct Issued: Decodable, Sendable {
        let certificateContent: Data
        var fingerprint: String { DeveloperIdentity.fingerprint(of: certificateContent) }
    }
    struct Profile: Decodable, Sendable {
        let profileContent: Data
        let uuid: UUID?
    }

    private static let base = URL(string: "https://api.appstoreconnect.apple.com/v1/")!

    private func request<T: Decodable>(_ type: T.Type, url: URL, body: Data? = nil) async throws -> T {
        guard url.scheme == Self.base.scheme, url.host == Self.base.host, url.port == nil,
              url.user == nil, url.password == nil, url.path.hasPrefix("/v1/") else {
            throw HostSettingsError("App Store Connect returned an unexpected paging link.")
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        if let body {
            request.httpMethod = "POST"
            request.httpBody = body
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        try Task.checkCancellation()
        request.setValue(try await "Bearer " + token(), forHTTPHeaderField: "Authorization")
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await transport(request)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw HostSettingsError("Could not reach App Store Connect for \(url.lastPathComponent) (\((error as NSError).code)).")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == (body == nil ? 200 : 201) else {
            let remedy = switch status {
            case 401, 403: "Check the team API key and its provisioning permissions."
            case 409 where url.lastPathComponent == "certificates": "Review the team's development certificates and issuance limits."
            default: "Check the registered App IDs, development certificate and selected Macs."
            }
            throw HostSettingsError("App Store Connect \(body == nil ? "GET" : "POST") \(url.lastPathComponent) returned HTTP \(status). \(remedy)")
        }
        do { return try JSONDecoder().decode(type, from: data) }
        catch { throw HostSettingsError("App Store Connect returned incomplete \(url.lastPathComponent) data.") }
    }

    private func list<A>(_ resource: String, fields: String, filters: [String: String] = [:]) async throws -> [Resource<A>] {
        var query = [URLQueryItem(name: "fields[\(resource)]", value: fields), URLQueryItem(name: "limit", value: "200")]
        query += filters.map { URLQueryItem(name: "filter[\($0.key)]", value: $0.value) }
        var next: URL? = Self.base.appending(path: resource).appending(queryItems: query)
        var resources: [Resource<A>] = []
        while let url = next {
            let page = try await request(Page<A>.self, url: url)
            resources += page.data
            next = page.links?.next
        }
        return resources
    }

    func devices() async throws -> [Resource<Device>] {
        try await list("devices", fields: "name,udid", filters: ["platform": "MAC_OS", "status": "ENABLED"])
    }

    func appIDs() async throws -> [Resource<AppID>] {
        try await list("bundleIds", fields: "identifier,seedId")
    }

    func certificates() async throws -> [Resource<Issued>] {
        try await list("certificates", fields: "certificateContent", filters: ["certificateType": "DEVELOPMENT"])
    }

    func profiles() async throws -> [Resource<Profile>] {
        try await list("profiles", fields: "profileContent,uuid", filters: ["profileType": "MAC_APP_DEVELOPMENT", "profileState": "ACTIVE"])
    }

    func issueCertificate(csr: String) async throws -> Resource<Issued> {
        let body = try JSONSerialization.data(withJSONObject: [
            "data": ["type": "certificates", "attributes": ["certificateType": "DEVELOPMENT", "csrContent": csr]]
        ])
        return try await request(Created<Issued>.self, url: Self.base.appending(path: "certificates"), body: body).data
    }

    func issueProfile(appID: String, certificate: String, devices: [String]) async throws -> Data {
        let relationships: [String: Any] = [
            "bundleId": ["data": ["type": "bundleIds", "id": appID]],
            "certificates": ["data": [["type": "certificates", "id": certificate]]],
            "devices": ["data": devices.map { ["type": "devices", "id": $0] }],
        ]
        let body = try JSONSerialization.data(withJSONObject: [
            "data": [
                "type": "profiles",
                "attributes": ["name": "XcodeHomeRunner \(appID) \(UUID().uuidString)", "profileType": "MAC_APP_DEVELOPMENT"],
                "relationships": relationships,
            ]
        ])
        return try await request(Created<Profile>.self, url: Self.base.appending(path: "profiles"), body: body).data.attributes.profileContent
    }
}

extension DevelopmentProvisioning {
    typealias AppID = ProvisioningClient.Resource<ProvisioningClient.AppID>
    typealias CertificateRecord = ProvisioningClient.Resource<ProvisioningClient.Issued>

    func application(for bundle: String, from ids: [AppID]) throws -> AppID {
        // Prefer an explicit App ID so that its capabilities are preserved.
        if let explicit = ids.first(where: { $0.attributes.identifier == bundle }) { return explicit }
        let matches = ids.filter { app in
            let identifier = app.attributes.identifier
            return identifier.hasSuffix("*") && bundle.hasPrefix(identifier.dropLast())
        }
        guard let best = matches.max(by: { $0.attributes.identifier.count < $1.attributes.identifier.count }) else {
            throw HostSettingsError("Register an App ID for \(bundle) in Certificates, Identifiers & Profiles.")
        }
        return best
    }

    /// Keep the key of an outstanding CSR in the local registry. If a response
    /// was lost, find its certificate at Apple before submitting another CSR.
    struct SigningRequest {
        struct PendingKey: Codable, Sendable {
            let issuer: UUID
            let data: Data
        }

        let privateKey: Data
        let csr: String
        let publicKey: Data

        init(resuming saved: Data?) throws {
            let attributes: [CFString: Any] = [kSecAttrKeyType: kSecAttrKeyTypeRSA, kSecAttrKeySizeInBits: 2048,
                                              kSecAttrKeyClass: kSecAttrKeyClassPrivate]
            var error: Unmanaged<CFError>?
            let key: SecKey?
            if let saved {
                key = SecKeyCreateWithData(saved as CFData, attributes as CFDictionary, &error)
            } else {
                key = SecKeyCreateRandomKey(attributes as CFDictionary, &error)
            }
            guard let key, let publicKey = SecKeyCopyPublicKey(key),
                  let secret = SecKeyCopyExternalRepresentation(key, &error),
                  let bytes = SecKeyCopyExternalRepresentation(publicKey, &error) else {
                if let error { throw error.takeRetainedValue() }
                throw HostSettingsError("Could not prepare an Apple Development signing request.")
            }
            let subject = try DistinguishedName { CommonName("XcodeHomeRunner") }
            let request = try CertificateSigningRequest(version: .v1, subject: subject, privateKey: .init(key),
                                                        attributes: .init(), signatureAlgorithm: .sha256WithRSAEncryption)
            self.privateKey = secret as Data
            self.publicKey = bytes as Data
            csr = try request.serializeAsPEM().pemString
        }

        func matches(_ certificate: Data) -> Bool {
            guard let leaf = SecCertificateCreateWithData(nil, certificate as CFData),
                  let key = SecCertificateCopyKey(leaf),
                  let bytes = SecKeyCopyExternalRepresentation(key, nil) else { return false }
            return bytes as Data == publicKey
        }
    }

    private func certificate(using client: ProvisioningClient, certificates: [CertificateRecord],
                             current: DevelopmentSigning?, pending: Data?, through horizon: Date,
                             stage: @Sendable (Data) async throws -> Void) async throws -> (CertificateRecord, ReleaseIdentity) {
        if let current, let expiry = current.identity.certificate.expiration, expiry > horizon,
           let saved = certificates.first(where: { $0.attributes.fingerprint == current.identity.certificate.id }) {
            return (saved, current.archive)
        }
        var request = try SigningRequest(resuming: pending)
        let record: CertificateRecord
        let issued = certificates.first(where: { request.matches($0.attributes.certificateContent) })
        if let issued, try Certificate(derEncoded: Array(issued.attributes.certificateContent)).notValidAfter > horizon {
            record = issued
        } else {
            if issued != nil { request = try SigningRequest(resuming: nil) }
            if issued != nil || pending == nil { try await stage(request.privateKey) }
            record = try await client.issueCertificate(csr: request.csr)
        }
        let bytes = record.attributes.certificateContent
        guard request.matches(bytes), let leaf = SecCertificateCreateWithData(nil, bytes as CFData),
              let identity = DeveloperIdentity([leaf], purpose: .development), identity.teamID == team else {
            throw HostSettingsError("The issued Apple Development certificate does not match the signing request and team. Check the API key and Apple WWDR certificate.")
        }
        let archive = try await ReleaseIdentity.development(certificate: bytes, privateKey: request.privateKey)
        return (record, archive)
    }

    typealias Device = ProvisioningClient.Resource<ProvisioningClient.Device>
    static let missingMac = "A selected Mac is no longer registered or enabled. Check Devices in Apple Developer and update Release Keys."

    func selectedDevices(in enabled: [Device]) -> [Device] {
        enabled.filter { device in
            macs.contains { $0.id == device.id && $0.hardware == Mac.fingerprint(device.attributes.udid) }
        }
    }

    enum Inactive: Codable, Equatable, Sendable {
        case certificate
        case profiles(Set<UUID>)
    }

    enum Inventory: Sendable {
        case devices([Device])
        case certificates(Set<String>)
        case profiles(Set<UUID>)

        func invalidation(for policy: DevelopmentProvisioning, identity: DevelopmentIdentity) -> Inactive? {
            switch self {
            case .devices(let enabled):
                guard policy.selectedDevices(in: enabled).count != policy.macs.count else { return nil }
                return .profiles(Set(identity.profiles.map(\.id)))
            case .certificates(let active):
                return active.contains(identity.certificate.id) ? nil : .certificate
            case .profiles(let active):
                let absent = Set(identity.profiles.map(\.id)).subtracting(active)
                return absent.isEmpty ? nil : .profiles(absent)
            }
        }
    }

    struct Resources: Sendable {
        let devices: [Device]
        let apps: [String: AppID]
        let profiles: [ProvisioningClient.Resource<ProvisioningClient.Profile>]
        let certificates: [CertificateRecord]

        func activeProfileIDs() async throws -> Set<UUID> {
            var ids = Set<UUID>()
            for record in profiles {
                if let uuid = record.attributes.uuid { ids.insert(uuid) }
                else {
                    let profile = try await SigningUpdate.decodeProfile(DevelopmentSigning.Profile.self, data: record.attributes.profileContent)
                    guard let uuid = UUID(uuidString: profile.uuid) else { throw HostSettingsError("Apple returned an invalid profile UUID.") }
                    ids.insert(uuid)
                }
            }
            return ids
        }
    }

    // Persist each confirmed invalidation before the next Apple request. An
    // outage later in the sequence must not re-enable a rejected credential.
    func resolve(using client: ProvisioningClient, enabled: [Device],
                 registered: DevelopmentProvisioning? = nil, current: DevelopmentSigning? = nil,
                 observe: @Sendable (Inventory) async throws -> Void,
                 verifyImport: @Sendable ([UUID: Set<Data>]) async throws -> Void,
                 invalidateImport: @Sendable (Inactive) async throws -> Void) async throws -> Resources {
        let sameIssuer = registered?.api.issuer == api.issuer && current != nil
        let devices = selectedDevices(in: enabled)
        let available = devices.count == macs.count && !devices.isEmpty
        // Only an unbound import needs an Apple lookup to identify the team
        // before we can exclude the affected files.
        let verifyingImport = current != nil && !sameIssuer
        guard available || verifyingImport else { throw HostSettingsError(Self.missingMac) }
        let certificates = try await client.certificates()
        let active = Set(certificates.map(\.attributes.fingerprint))
        try await observe(.certificates(active))
        let observed = certificates.lazy.compactMap { DeveloperIdentity.teamID(in: $0.attributes.certificateContent) }.first
        let wrongTeam = HostSettingsError("Choose an App Store Connect API key for the specified Apple Developer team.")
        if let observed, observed != team { throw wrongTeam }
        let recognized = current.map { active.contains($0.identity.certificate.id) } == true
        let missingImport = verifyingImport && !recognized
        if missingImport && observed == team { try await invalidateImport(.certificate) }
        var imported = Set<UUID>()
        if let current, !sameIssuer && recognized {
            // Apple omits Xcode-managed profiles from the profiles endpoint,
            // but disabling any device also invalidates those profiles.
            var membership: [UUID: Set<Data>] = [:]
            for file in current.profiles {
                let info = try await SigningUpdate.decodeProfile(DevelopmentSigning.Profile.self, data: file)
                guard let id = UUID(uuidString: info.uuid) else { throw HostSettingsError("Invalid saved profile UUID.") }
                membership[id] = Set((info.devices ?? []).map(Mac.fingerprint))
                if info.xcodeManaged != true { imported.insert(id) }
            }
            try await verifyImport(membership)
        }
        let ids = try await client.appIDs()
        if !sameIssuer && !recognized && observed == nil {
            // Legacy App ID prefixes can differ from the team. A matching
            // prefix can confirm a new issuer, a mismatch cannot prove revocation.
            guard ids.contains(where: { $0.attributes.seedId == team }) else { throw wrongTeam }
            if missingImport { try await invalidateImport(.certificate) }
        }
        guard available else { throw HostSettingsError(Self.missingMac) }
        var apps: [String: AppID] = [:]
        for bundle in bundles { apps[bundle] = try application(for: bundle, from: ids) }
        let resources = try await Resources(devices: devices, apps: apps, profiles: client.profiles(), certificates: certificates)
        let profileIDs = try await resources.activeProfileIDs()
        try await observe(.profiles(profileIDs))
        let inactive = imported.subtracting(profileIDs)
        if !inactive.isEmpty { try await invalidateImport(.profiles(inactive)) }
        return resources
    }

    @concurrent func prepare(using client: ProvisioningClient, resources: Resources, current: DevelopmentSigning?, pending: Data?,
                             stage: @Sendable (Data) async throws -> Void) async throws -> DevelopmentSigning {
        let horizon = Date.now.addingTimeInterval(Self.renewalInterval)
        let (certificate, archive) = try await certificate(using: client, certificates: resources.certificates, current: current, pending: pending,
                                                           through: horizon, stage: stage)
        var files: [Data] = []
        var specifiers: [String: String] = [:]
        let required = Set(resources.devices.map { $0.attributes.udid.uppercased() })
        typealias Profile = DevelopmentSigning.Profile
        func usable(_ profile: Profile) -> Bool {
            profile.xcodeManaged != true && profile.teams.contains(team) && profile.expires > horizon
                && profile.certificates.contains(certificate.attributes.certificateContent)
                && Set((profile.devices ?? []).map { $0.uppercased() }) == required
        }
        var profiles: [String: (Profile, Data)] = [:]
        for item in resources.profiles {
            let bytes = item.attributes.profileContent
            let profile = try await SigningUpdate.decodeProfile(Profile.self, data: bytes)
            guard usable(profile) else { continue }
            let info = try profile.summary(for: certificate.attributes.certificateContent, team: team)
            if let old = profiles[info.bundle], old.0.expires >= profile.expires { continue }
            profiles[info.bundle] = (profile, bytes)
        }
        let groups = Dictionary(grouping: resources.apps, by: { $0.value.id })
        for (id, targets) in groups.sorted(by: { $0.key < $1.key }) {
            let identifier = targets[0].value.attributes.identifier
            let selected: (Profile, Data)
            if let available = profiles[identifier] {
                selected = available
            } else {
                let bytes = try await client.issueProfile(appID: id, certificate: certificate.id, devices: resources.devices.map(\.id))
                let profile = try await SigningUpdate.decodeProfile(Profile.self, data: bytes)
                guard usable(profile), try profile.summary(for: certificate.attributes.certificateContent, team: team).bundle == identifier else {
                    throw HostSettingsError("Apple returned an incompatible Mac development profile for \(identifier). Check the certificate and selected devices.")
                }
                selected = (profile, bytes)
            }
            files.append(selected.1)
            for target in targets { specifiers[target.key] = selected.0.uuid }
        }
        var signing = try await DevelopmentSigning.prepare(archive: archive, profiles: files, previous: nil)
        signing.selection = .init(team: team, specifiers: specifiers)
        return signing
    }
}

extension ReleaseKey {
    mutating func invalidate(_ inactive: DevelopmentProvisioning.Inactive) {
        switch (inactiveDevelopment, inactive) {
        case (.certificate, _): break
        case (.profiles(let prior), .profiles(let ids)): inactiveDevelopment = .profiles(prior.union(ids))
        default: inactiveDevelopment = inactive
        }
    }

    func hasUsableDevelopmentSigning(at date: Date) -> Bool {
        guard inactiveDevelopment == nil, case .development(let identity?) = kind,
              let expiry = identity.certificate.expiration, expiry > date else { return false }
        return identity.profiles.allSatisfy { $0.expires > date }
    }

    func needsDevelopmentRenewal(at date: Date) -> Bool {
        provisioning != nil && (provisioningIssue != nil || !hasUsableDevelopmentSigning(at: date.addingTimeInterval(DevelopmentProvisioning.renewalInterval)))
    }
}

extension ReleaseKeychain {
    // Until a switch from manual signing commits, an independent device read
    // can invalidate a profile in the import we would retain on failure.
    struct DevelopmentRenewal {
        let policy: DevelopmentProvisioning
        let task: Task<Void, any Error>
        var imported: [UUID: Set<Data>]?
        var enabled: Set<Data>?
        var includesSelectedMacs: Bool {
            guard let enabled else { return true }
            return policy.macs.allSatisfy { enabled.contains($0.hardware) }
        }

        mutating func check(_ devices: [DevelopmentProvisioning.Device]) -> Set<UUID> {
            let listed = Set(devices.map { DevelopmentProvisioning.Mac.fingerprint($0.attributes.udid) })
            let valid = enabled?.intersection(listed) ?? listed
            enabled = valid
            guard let imported else { return [] }
            return Set(imported.compactMap { id, hardware in hardware.isSubset(of: valid) ? nil : id })
        }
    }

    private func verifyImport(_ membership: [UUID: Set<Data>], enabled: [DevelopmentProvisioning.Device],
                              key: UUID, enrollment: UUID) throws {
        guard var renewal = renewals[key], renewal.policy.enrollment == enrollment else {
            throw HostSettingsError("Automatic provisioning changed. Refresh Release Keys.")
        }
        renewal.imported = membership
        let inactive = renewal.check(enabled)
        renewals[key] = renewal
        if !inactive.isEmpty { try updateEnrollment(enrollment) { $0.key.invalidate(.profiles(inactive)) } }
        guard renewal.includesSelectedMacs else { throw HostSettingsError(DevelopmentProvisioning.missingMac) }
    }

    func provisioningClient(_ api: DevelopmentProvisioning.APIKey, enrollment: UUID? = nil) -> ProvisioningClient {
        ProvisioningClient(transport: provisioningTransport) {
            try await self.provisioningToken(api, enrollment: enrollment)
        }
    }

    private func provisioningToken(_ api: DevelopmentProvisioning.APIKey, enrollment: UUID?) throws -> String {
        let local = try localKeys()
        if let enrollment, !local.contains(where: { $0.requestedProvisioning?.enrollment == enrollment }) {
            throw HostSettingsError("Automatic provisioning changed. Refresh Release Keys.")
        }
        let entries = try registry().entries + local
        guard let entry = entries.first(where: { DevelopmentProvisioning.APIKey($0.key) == api }),
              let raw = entry.privateKey else {
            throw HostSettingsError("The team API key changed or was removed. Select the key again in Release Keys.")
        }
        return try StoreCredentials.token(key: api.keyID, issuer: api.issuer, signer: .init(rawRepresentation: raw))
    }

    // Always edit the live local record. Network calls can outlive a permission
    // change, a key replacement, or removal by another administrator.
    private func updateEnrollment(_ id: UUID, _ update: (inout Entry) throws -> Void) throws {
        var entries = try localKeys()
        guard let index = entries.firstIndex(where: { $0.requestedProvisioning?.enrollment == id }) else {
            throw HostSettingsError("Automatic provisioning changed. Refresh Release Keys.")
        }
        try update(&entries[index])
        try saveLocal(entries)
    }

    func enabledDevices(for api: DevelopmentProvisioning.APIKey, enrollment: UUID? = nil) async throws -> [DevelopmentProvisioning.Device] {
        let enabled = try await provisioningClient(api, enrollment: enrollment).devices()
        try observe(.devices(enabled), issuer: api.issuer, source: enrollment)
        return enabled
    }

    // Each Apple list covers the whole issuer. Invalidate affected identities
    // together, including those outside the editor's current selection.
    private func observe(_ inventory: DevelopmentProvisioning.Inventory, issuer: UUID, source: UUID?) throws {
        var entries = try localKeys()
        var changed = false
        for i in entries.indices {
            var key = entries[i].key
            if var renewing = renewals[key.id], renewing.policy.enrollment != source, renewing.policy.api.issuer == issuer,
               case .devices(let enabled) = inventory, entries[i].requestedProvisioning?.enrollment == renewing.policy.enrollment {
                if entries[i].pendingProvisioning != nil {
                    let inactive = renewing.check(enabled)
                    renewals[key.id] = renewing
                    if !inactive.isEmpty { key.invalidate(.profiles(inactive)) }
                }
                // Let an import finish decoding its signed files. Only then do
                // we know which manual profiles must be excluded on fallback.
                let inspectingImport = entries[i].pendingProvisioning != nil && key.provisioning == nil && renewing.imported == nil
                if !inspectingImport, renewing.policy.selectedDevices(in: enabled).count != renewing.policy.macs.count {
                    renewing.task.cancel()
                }
            }
            if let policy = key.provisioning, policy.api.issuer == issuer,
               case .development(let identity?) = key.kind,
               let inactive = inventory.invalidation(for: policy, identity: identity) {
                key.invalidate(inactive)
            }
            if key.inactiveDevelopment != entries[i].key.inactiveDevelopment {
                switch inventory {
                case .devices: key.provisioningIssue = DevelopmentProvisioning.missingMac
                case .certificates, .profiles:
                    key.provisioningIssue = "Apple no longer lists the saved certificate or profile as active."
                }
                entries[i].key = key
                changed = true
            }
        }
        if changed { try saveLocal(entries) }
    }

    func renewDevelopment(_ entry: Entry, devices: [DevelopmentProvisioning.Device]? = nil) async throws {
        guard let policy = entry.requestedProvisioning else { return }
        let id = policy.enrollment
        if let current = renewals[entry.key.id] {
            guard current.policy.enrollment == id else { throw HostSettingsError("Automatic provisioning changed. Refresh Release Keys.") }
            return try await current.task.value
        }
        // A team's certificate and profile lists must cover any issuance by
        // earlier requests. Other teams and read-only device checks can proceed.
        let earlier = renewals.values.filter { $0.policy.api.issuer == policy.api.issuer }.map(\.task)
        let task = Task {
            for other in earlier { _ = await other.result }
            let client = provisioningClient(policy.api, enrollment: id)
            let signing: DevelopmentSigning
            do {
                let enabled = if let devices, earlier.isEmpty { devices } else { try await enabledDevices(for: policy.api, enrollment: id) }
                let current = entry.privateKey == nil ? nil : try DevelopmentSigning.stored(in: entry)
                let resources = try await policy.resolve(using: client, enabled: enabled, registered: entry.key.provisioning,
                                                         current: current) { inventory in
                    try await self.observe(inventory, issuer: policy.api.issuer, source: id)
                } verifyImport: { membership in
                    try await self.verifyImport(membership, enabled: enabled, key: entry.key.id, enrollment: id)
                } invalidateImport: { inactive in
                    try await self.updateEnrollment(id) { $0.key.invalidate(inactive) }
                }
                if renewals[entry.key.id]?.includesSelectedMacs == false { throw HostSettingsError(DevelopmentProvisioning.missingMac) }
                let pending = entry.pendingDevelopmentKey.flatMap { $0.issuer == policy.api.issuer ? $0.data : nil }
                signing = try await policy.prepare(using: client, resources: resources, current: current, pending: pending) { data in
                    try await self.updateEnrollment(id) { $0.pendingDevelopmentKey = .init(issuer: policy.api.issuer, data: data) }
                }
                try Task.checkCancellation()
                _ = try provisioningToken(policy.api, enrollment: id)
            } catch {
                let message = Task.isCancelled ? "Apple signing information changed during renewal. Check again." : (error as? HostSettingsError)?.localizedDescription
                    ?? "Could not prepare the development identity (\((error as NSError).domain) \((error as NSError).code))."
                try updateEnrollment(id) { value in
                    if value.key.provisioning == nil, case .profiles = value.key.inactiveDevelopment {
                        value.key.provisioningIssue = "Inactive manual profiles will be excluded. \(message)"
                    } else if value.key.inactiveDevelopment != nil {
                        value.key.provisioningIssue = "The saved signing assets are no longer active. \(message)"
                    } else {
                        value.key.provisioningIssue = value.pendingProvisioning == nil ? message : "Kept the previous settings. \(message)"
                    }
                    value.pendingProvisioning = nil
                }
                return
            }
            try updateEnrollment(id) { value in
                value.key.kind = .development(signing.identity)
                value.key.revision = UUID()
                value.key.provisioning = policy
                value.key.inactiveDevelopment = nil
                value.key.provisioningIssue = nil
                value.privateKey = try PropertyListEncoder().encode(signing)
                value.pendingDevelopmentKey = nil
                value.pendingProvisioning = nil
            }
        }
        var renewal = DevelopmentRenewal(policy: policy, task: task)
        // Re-enabling a Mac while waiting for an earlier issuance does not
        // restore a profile invalidated when that Mac was disabled.
        if let devices, entry.pendingProvisioning != nil { _ = renewal.check(devices) }
        renewals[entry.key.id] = renewal
        defer { renewals[entry.key.id] = nil }
        try await task.value
    }
}
