import CryptoKit
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

struct TestFlightStatus: Codable, Equatable, Sendable {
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

/// Only the manager reads this Keychain item. No read reply carries a credential.
struct StoreCredentials: Codable {
    let app: String
    let key: String
    let issuer: UUID
    let pem: Data

    static func store(for repository: Int, root: URL) -> KeychainSecretStore {
        KeychainSecretStore(service: "lynnpd.xcodehomerunner.distribution", hostRoot: root,
                            name: "appstore-\(repository)")
    }

    func token(now: Date = Date()) throws -> String {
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
        let signer = try P256.Signing.PrivateKey(pemRepresentation: String(decoding: pem, as: UTF8.self))
        return try message + "." + encode(signer.signature(for: Data(message.utf8)).rawRepresentation)
    }
}

struct AppStoreConnect {
    let credentials: StoreCredentials
    let session: URLSession

    init(_ env: SigningEnvironment, root: URL) throws {
        guard let data = try StoreCredentials.store(for: env.id, root: root).read() else {
            throw HostSettingsError("Register an App Store Connect key in the managing host.")
        }
        credentials = try JSONDecoder().decode(StoreCredentials.self, from: data)
        guard credentials.app == env.appID, credentials.key == env.keyID, credentials.issuer == UUID(uuidString: env.issuerID) else { throw HostSettingsError("The saved key does not match this app.") }
        session = URLSession(configuration: .ephemeral)
    }

    private func get<T: Decodable>(_ path: String, _ parameters: [String: String] = [:]) async throws -> T {
        let url = URL(string: "https://api.appstoreconnect.apple.com/v1/")!.appending(path: path)
            .appending(queryItems: parameters.map { .init(name: $0.key, value: $0.value) })
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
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

    func latest(_ env: SigningEnvironment) async throws -> Int {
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

    func status(_ plan: ArchivePlan) async throws -> TestFlightStatus? {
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
