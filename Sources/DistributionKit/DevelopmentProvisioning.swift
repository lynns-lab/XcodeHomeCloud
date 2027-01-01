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
        try await list("bundleIds", fields: "identifier")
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
        let request = try SigningRequest(resuming: pending)
        let record: CertificateRecord
        if let issued = certificates.first(where: { request.matches($0.attributes.certificateContent) }) {
            record = issued
        } else {
            if pending == nil { try await stage(request.privateKey) }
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

    struct Resources: Sendable {
        let devices: [ProvisioningClient.Resource<ProvisioningClient.Device>]
        let apps: [String: AppID]
        let profiles: [ProvisioningClient.Resource<ProvisioningClient.Profile>]
        let certificates: [CertificateRecord]

        func invalidates(_ signing: DevelopmentSigning) async throws -> Bool {
            guard certificates.contains(where: { $0.attributes.fingerprint == signing.identity.certificate.id }) else { return true }
            // Apple omits Xcode-managed profiles from the provisioning API.
            let active = Set(profiles.compactMap(\.attributes.uuid))
            for file in signing.profiles {
                let info = try await SigningUpdate.decodeProfile(DevelopmentSigning.Profile.self, data: file)
                guard info.xcodeManaged != true, let uuid = UUID(uuidString: info.uuid) else { continue }
                if !active.contains(uuid) && !profiles.contains(where: { $0.attributes.profileContent == file }) { return true }
            }
            return false
        }
    }

    struct InactiveMac: LocalizedError {
        var errorDescription: String? {
            "A selected Mac is no longer registered or enabled. Check Devices in Apple Developer and update Release Keys."
        }
    }

    /// Resolve the admin's choices before replacing working settings. No
    /// certificate or profile is issued until the local registration is saved.
    func resolve(using client: ProvisioningClient) async throws -> Resources {
        let devices = try await client.devices().filter { device in
            macs.contains { $0.id == device.id && $0.hardware == Mac.fingerprint(device.attributes.udid) }
        }
        guard devices.count == macs.count, !devices.isEmpty else { throw InactiveMac() }
        let ids = try await client.appIDs()
        var apps: [String: AppID] = [:]
        for bundle in bundles { apps[bundle] = try application(for: bundle, from: ids) }
        let certificates = try await client.certificates()
        // An App ID's older seed prefix can differ from its team ID. Check the
        // team on an existing certificate before treating an absence as revocation.
        if let observed = certificates.lazy.compactMap({ DeveloperIdentity.teamID(in: $0.attributes.certificateContent) }).first,
           observed != team {
            throw HostSettingsError("Choose an App Store Connect API key for the specified Apple Developer team.")
        }
        return try await Resources(devices: devices, apps: apps, profiles: client.profiles(), certificates: certificates)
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
    func hasUsableDevelopmentSigning(at date: Date) -> Bool {
        guard developmentInvalidated != true, case .development(let identity?) = kind,
              let expiry = identity.certificate.expiration, expiry > date else { return false }
        return identity.profiles.allSatisfy { $0.expires > date }
    }

    func needsDevelopmentRenewal(at date: Date) -> Bool {
        provisioning != nil && (provisioningIssue != nil || !hasUsableDevelopmentSigning(at: date.addingTimeInterval(DevelopmentProvisioning.renewalInterval)))
    }
}

extension ReleaseKeychain {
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

    private func stageDevelopmentKey(_ bytes: Data, enrollment: UUID) throws {
        try updateEnrollment(enrollment) { $0.pendingDevelopmentKey = bytes }
    }

    func renewDevelopment(_ entry: Entry, resolved: DevelopmentProvisioning.Resources? = nil) async throws {
        guard let policy = entry.requestedProvisioning else { return }
        let id = policy.enrollment
        if let current = renewals[entry.key.id] { return try await current.value }
        let task = Task {
            let client = provisioningClient(policy.api, enrollment: id)
            let signing: DevelopmentSigning
            do {
                let current = entry.privateKey == nil ? nil : try DevelopmentSigning.stored(in: entry)
                let resources = if let resolved { resolved } else { try await policy.resolve(using: client) }
                if let current, try await resources.invalidates(current) {
                    try updateEnrollment(id) { $0.key.developmentInvalidated = true }
                }
                signing = try await policy.prepare(using: client, resources: resources, current: current, pending: entry.pendingDevelopmentKey) { data in
                    try await self.stageDevelopmentKey(data, enrollment: id)
                }
                _ = try provisioningToken(policy.api, enrollment: id)
            } catch {
                let message = error is HostSettingsError || error is DevelopmentProvisioning.InactiveMac ? error.localizedDescription
                    : "Could not prepare the development identity (\((error as NSError).domain) \((error as NSError).code))."
                try updateEnrollment(id) { value in
                    if error is DevelopmentProvisioning.InactiveMac, value.pendingProvisioning == nil {
                        value.key.developmentInvalidated = true
                    }
                    if value.key.developmentInvalidated == true {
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
                value.key.developmentInvalidated = nil
                value.key.provisioningIssue = nil
                value.privateKey = try PropertyListEncoder().encode(signing)
                value.pendingDevelopmentKey = nil
                value.pendingProvisioning = nil
            }
        }
        renewals[entry.key.id] = task
        defer { renewals[entry.key.id] = nil }
        try await task.value
    }
}
