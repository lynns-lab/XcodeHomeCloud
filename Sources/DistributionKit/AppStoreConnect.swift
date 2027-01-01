import CryptoKit
import Foundation
import SecretsManagerKit
import XcodeRunnerHostProtocol

package struct TestFlightStatus: Codable, Equatable, Sendable {
    let id: String
    var stage: DistributionRun.Stage
    var message: String?

    init(id: String, processing: String, beta: String?) {
        self.id = id
        switch (processing, beta) {
        case ("FAILED", _), ("INVALID", _), (_, "PROCESSING_EXCEPTION"): stage = .rejected
        case ("VALID", "READY_FOR_BETA_TESTING"): stage = .ready
        case ("VALID", "IN_BETA_TESTING"): stage = .testing
        case ("VALID", "EXPIRED"): stage = .expired
        case ("VALID", "MISSING_EXPORT_COMPLIANCE"), ("VALID", "IN_EXPORT_COMPLIANCE_REVIEW"):
            stage = .compliance
            message = beta == "MISSING_EXPORT_COMPLIANCE" ? "Answer the export compliance questions in App Store Connect." : "Apple is reviewing export compliance."
        default: stage = .processing
        }
    }
}

/// Only the coordinator reads this Keychain item. No read reply carries a credential.
struct StoreCredentials: Codable {
    let app: String
    let key: String
    let issuer: UUID
    let pem: Data

    static func store(for repository: Int, root: URL) -> KeychainSecretStore {
        KeychainSecretStore.appStoreConnect(repositoryID: repository, hostRoot: root)
    }

    func token(now: Date = Date()) throws -> String {
        let signer = try P256.Signing.PrivateKey(pemRepresentation: String(decoding: pem, as: UTF8.self))
        return try Self.token(key: key, issuer: issuer, signer: signer, now: now)
    }

    static func token(key: String, issuer: UUID, signer: P256.Signing.PrivateKey, now: Date = Date()) throws -> String {
        func encode(_ bytes: Data) -> String {
            bytes.base64EncodedString().replacingOccurrences(of: "=", with: "")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
        }
        let issued = Int(now.timeIntervalSince1970)
        let header = try JSONSerialization.data(withJSONObject: ["alg": "ES256", "kid": key, "typ": "JWT"])
        let payload = try JSONSerialization.data(withJSONObject: [
            "iss": issuer.uuidString.lowercased(), "iat": issued, "exp": issued + 300, "aud": "appstoreconnect-v1"
        ])
        let message = encode(header) + "." + encode(payload)
        return try message + "." + encode(signer.signature(for: Data(message.utf8)).rawRepresentation)
    }
}

package struct AppStoreConnect {
    let credentials: StoreCredentials
    let target: SigningEnvironment
    let operation: KeyGrant.Operation
    let session: URLSession

    let authorize: @MainActor @Sendable () async throws -> Void

    func requireUpload(for environment: SigningEnvironment) throws {
        guard operation == .upload, target == environment else {
            throw HostSettingsError("Request upload permission for this TestFlight build.")
        }
    }

    private func get<T: Decodable>(_ path: String, _ parameters: [String: String] = [:]) async throws -> T {
        let url = URL(string: "https://api.appstoreconnect.apple.com/v1/")!.appending(path: path)
            .appending(queryItems: parameters.map { .init(name: $0.key, value: $0.value) })
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        try await authorize()
        request.setValue(try "Bearer " + credentials.token(), forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw HostSettingsError("App Store Connect returned HTTP \((response as? HTTPURLResponse)?.statusCode ?? 0). Check the app and API key permissions.")
        }
        return try JSONDecoder().decode(T.self, from: data)
    }

    private struct Listing: Decodable {
        struct Build: Decodable {
            struct Attributes: Decodable {
                let version: String
                let processingState: String
                let buildAudienceType: String?
            }
            let id: String
            let attributes: Attributes
        }
        let data: [Build]
    }

    package func latest(_ env: SigningEnvironment) async throws -> Int {
        guard env == target else { throw HostSettingsError("Request access to this TestFlight app.") }
        struct App: Decodable {
            struct Entry: Decodable {
                struct Attributes: Decodable { let bundleId: String }
                let attributes: Attributes
            }
            let data: Entry
        }
        let app: App = try await get("apps/\(env.appID)")
        guard app.data.attributes.bundleId == env.bundleID else { throw HostSettingsError("The App Store Connect app has another bundle ID.") }
        let builds: Listing = try await get("builds", [
            "filter[app]": env.appID, "filter[preReleaseVersion.platform]": "IOS", "sort": "-version", "limit": "1"
        ])
        guard let value = builds.data.first?.attributes.version else { return 0 }
        return try Self.buildNumberFloor(value)
    }

    // We submit integer build numbers. The next integer after 42.3.1 must exceed 42.
    static func buildNumberFloor(_ value: String) throws -> Int {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        guard (1...3).contains(parts.count), parts.allSatisfy({ !$0.isEmpty && $0.utf8.allSatisfy { (48...57).contains($0) } }),
              let first = parts.first, let number = Int(first) else {
            throw HostSettingsError("Could not read the previous CFBundleVersion from App Store Connect.")
        }
        return number
    }

    package func status(_ plan: ArchivePlan) async throws -> TestFlightStatus? {
        let environment = plan.environment
        guard environment.id == target.id, environment.appID == target.appID,
              environment.revision == target.revision, environment.apiKey == target.apiKey else {
            throw HostSettingsError("Request access to this TestFlight app.")
        }
        struct Details: Decodable {
            struct Entry: Decodable {
                struct Attributes: Decodable { let internalBuildState: String? }
                let attributes: Attributes
            }
            let data: Entry?
        }
        let builds: Listing = try await get("builds", [
            "filter[app]": plan.environment.appID, "filter[preReleaseVersion.platform]": "IOS",
            "filter[preReleaseVersion.version]": plan.environment.version, "filter[version]": String(plan.number)
        ])
        guard let build = builds.data.first else { return nil }
        guard builds.data.count == 1, build.attributes.version == String(plan.number) else {
            throw HostSettingsError("Verify the build number in App Store Connect.")
        }
        var beta: String?
        if build.attributes.processingState == "VALID" {
            let detail: Details = try await get("builds/\(build.id)/buildBetaDetail")
            beta = detail.data?.attributes.internalBuildState
        }
        return TestFlightStatus(id: build.id, processing: build.attributes.processingState, beta: beta)
    }
}

extension ReleaseKeychain {
    package func store(for env: SigningEnvironment, access: KeyAccess,
                       authorize: @escaping @MainActor @Sendable () async throws -> Void) async throws -> AppStoreConnect {
        try await authorize()
        guard let issuer = UUID(uuidString: env.issuerID), let user = access.grant.user,
              [.read, .upload].contains(access.grant.operation),
              try self.access(env, upload: access.grant.operation == .upload,
                              repository: access.grant.repository, actor: user.id, workflowBranch: access.grant.branch) == access,
              let first = access.keys.first, let raw = try (registry().entries + localKeys()).first(where: { $0.key == first })?.privateKey
        else { throw HostSettingsError("App Store Connect permissions changed.") }
        let pem = try P256.Signing.PrivateKey(rawRepresentation: raw).pemRepresentation
        let credentials = StoreCredentials(app: env.appID, key: env.keyID, issuer: issuer, pem: Data(pem.utf8))
        return AppStoreConnect(credentials: credentials, target: env, operation: access.grant.operation,
                               session: URLSession(configuration: .ephemeral), authorize: authorize)
    }
}
