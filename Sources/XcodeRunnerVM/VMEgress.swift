import CryptoExtras
import Darwin
import Foundation
import XcodeRunnerHostProtocol

/// The manager supplies this policy at admission. The checkout never selects the rules.
package struct VMNetworkPolicy: Codable, Sendable {
    package struct Release: Codable, Sendable {
        let workflow: String
        let branch: String
        let environment: String
        let signingTagPrefix: String?
    }
    struct Rules: Codable, Sendable {
        let allow: Set<String>
        let deny: Set<String>

        private enum CodingKeys: CodingKey { case allow, deny }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func names(_ key: CodingKeys) throws -> Set<String> {
                let values = try container.decodeIfPresent([String].self, forKey: key) ?? []
                return try Set(values.map { value in
                    guard value.utf8.allSatisfy({ $0 < 128 }), value.contains("."),
                          value.utf8.contains(where: { (65...90).contains($0) || (97...122).contains($0) }),
                          VMEgress.isHostname(value.lowercased()) else {
                        throw HostSettingsError("Use exact DNS names in the manager’s VM network rules.")
                    }
                    return value.lowercased()
                })
            }
            allow = try names(.allow)
            deny = try names(.deny)
        }
    }

    package let ownerID: Int
    let pypi: Bool?
    let release: Release?
    let jobs: Rules?
    let signing: Rules?
    let publishing: Rules?

    func rules(for access: VMEgress.Access) -> Rules? {
        if access.contains(.sign) { return signing }
        if access.contains(.publish) { return publishing }
        return nil
    }

    func denies(_ host: String, access: VMEgress.Access) -> Bool {
        jobs?.deny.contains(host) == true || rules(for: access)?.deny.contains(host) == true
    }

    // The guest accepts its route table once. A job that validates tickets before
    // release authorization must reserve any later signing routes at the same time.
    package var nativeServices: [VMEgress.Service] {
        var services = release == nil ? [] : signingServices
        if permitsNative(.notaryTickets, access: []), !services.contains(.notaryTickets) {
            services.append(.notaryTickets)
        }
        return services
    }

    package func permitsNative(_ service: VMEgress.Service, access: VMEgress.Access) -> Bool {
        guard !denies(service.host, access: access) else { return false }
        if access.contains(.sign) { return release != nil && signingServices.contains(service) }
        return service == .notaryTickets && jobs?.allow.contains(service.host) == true
    }

    package var signingServices: [VMEgress.Service] {
        var services = VMEgress.appleServices.filter { !denies($0.host, access: .sign) }
        let extra = (jobs?.allow ?? []).union(signing?.allow ?? [])
        let builtIn = Set(services.map(\.host))
        for host in extra.subtracting(builtIn).sorted() where !denies(host, access: .sign) {
            services.append(.init(host, 443))
        }
        return services
    }

    package static func load(at file: URL) throws -> Self? {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        let policy = try JSONDecoder().decode(Self.self, from: data)
        // Synthesized decoding ignores unknown keys, which can silently discard a misspelled denial.
        var keyCount = 0
        func check(_ value: Any?, keys: Set<String>) throws {
            guard let object = value as? [String: Any] else { return }
            keyCount += object.count
            if let key = object.keys.first(where: { !keys.contains($0) }) {
                throw HostSettingsError("Unknown network rule '\(key)' in \(file.lastPathComponent).")
            }
        }
        let object = try JSONSerialization.jsonObject(with: data) as? [String: Any]
        try check(object, keys: ["ownerID", "pypi", "release", "jobs", "signing", "publishing"])
        try check(object?["release"], keys: ["workflow", "branch", "environment", "signingTagPrefix"])
        for role in ["jobs", "signing", "publishing"] {
            try check(object?[role], keys: ["allow", "deny"])
        }
        // Foundation collapses duplicate keys. In valid JSON each member has one colon outside a string.
        var quoted = false
        var escaped = false
        for byte in data {
            if escaped { escaped = false }
            else if byte == 92 { escaped = true }
            else if byte == 34 { quoted.toggle() }
            else if !quoted && byte == 58 { keyCount -= 1 }
        }
        guard keyCount == 0 else { throw HostSettingsError("Use unique keys in \(file.lastPathComponent).") }
        #if arch(arm64)
        _ = try VMWire.encoded(VMTask.networkJob(jit: "", repositoryID: Int.max, policy: policy))
        // The guest has 256 descriptors. Reserve half for the control channel, tools and 32 active tunnels.
        if policy.nativeServices.count > 128 {
            throw HostSettingsError("Reduce the native routes in \(file.lastPathComponent) to 128 or fewer, including built-in services.")
        }
        #endif
        return policy
    }

    #if arch(arm64)
    package func authorize(_ token: String, signing: Bool, repositoryID: Int, audience: String, keys: Data, now: Date) throws -> VMEgress.Access {
        let denied = HostSettingsError("GitHub did not attest the configured release workflow for this VM.")
        guard let release else { throw denied }
        let claims = try ReleaseClaims.verify(token, audience: audience, keys: keys, now: now)
        switch claims.event_name {
        case "workflow_dispatch":
            guard claims.ref.utf8.elementsEqual(("refs/heads/" + release.branch).utf8) else { throw denied }
        case "push" where signing:
            guard let prefix = release.signingTagPrefix, !prefix.isEmpty,
                  claims.ref.utf8.starts(with: ("refs/tags/" + prefix).utf8) else { throw denied }
        default: throw denied
        }
        let workflow = "\(claims.repository)/.github/workflows/\(release.workflow)@\(claims.ref)"
        guard claims.repository_id == String(repositoryID), claims.repository_owner_id == String(ownerID),
              claims.repository_visibility == "public", claims.runner_environment == "self-hosted",
              claims.workflow_ref.utf8.elementsEqual(workflow.utf8),
              claims.job_workflow_ref?.utf8.elementsEqual(workflow.utf8) != false,
              claims.workflow_sha == claims.sha else { throw denied }
        guard claims.environment == (signing ? release.environment : nil) else { throw denied }
        return signing ? .sign : .publish
    }
    #endif
}

package struct ReleaseClaims: Decodable, Sendable {
    package let iss, aud, repository, repository_id, repository_owner_id, repository_visibility: String
    package let event_name, ref, workflow_ref, workflow_sha, sha, runner_environment: String
    package let job_workflow_ref, environment: String?
    package let exp, nbf: Double
    package let run_id, run_attempt, actor_id: String?

    package static func verify(_ token: String, audience: String, keys: Data, now: Date) throws -> Self {
        struct Header: Decodable { let alg, kid: String }
        struct Keys: Decodable {
            struct Key: Decodable { let kty, kid, alg, n, e: String }
            let keys: [Key]
        }
        let denied = HostSettingsError("GitHub did not attest the configured release workflow for this VM.")
        func decode(_ value: some StringProtocol) throws -> Data {
            var base64 = value.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
            base64 += String(repeating: "=", count: (4 - base64.utf8.count % 4) % 4)
            guard let bytes = Data(base64Encoded: base64) else { throw denied }
            return bytes
        }
        let parts = token.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 3 else { throw denied }
        let decoder = JSONDecoder()
        let header = try decoder.decode(Header.self, from: decode(parts[0]))
        guard header.alg == "RS256", let key = try decoder.decode(Keys.self, from: keys).keys.first(where: {
            $0.kty == "RSA" && $0.alg == "RS256" && $0.kid == header.kid
        }) else { throw denied }
        let verifier = try _RSA.Signing.PublicKey(n: decode(key.n), e: decode(key.e))
        let signature = try _RSA.Signing.RSASignature(rawRepresentation: decode(parts[2]))
        guard verifier.isValidSignature(signature, for: Data(parts.prefix(2).joined(separator: ".").utf8),
                                        padding: .insecurePKCS1v1_5) else { throw denied }
        let claims = try decoder.decode(Self.self, from: decode(parts[1]))
        guard claims.iss == "https://token.actions.githubusercontent.com", claims.aud == audience,
              claims.nbf <= now.timeIntervalSince1970, now.timeIntervalSince1970 < claims.exp else { throw denied }
        return claims
    }
}

/// No network adapter is present in a job VM. Parse CONNECT on the physical Mac, even if a guest bypasses its proxy.
package enum VMEgress {
    package static let port: UInt32 = 7404
    package static let proxy = "http://127.0.0.1:8744"

    package struct Access: OptionSet, Sendable {
        package let rawValue: UInt8
        package init(rawValue: UInt8) { self.rawValue = rawValue }
        package static let pypi = Access(rawValue: 1)
        package static let sign = Access(rawValue: 2)
        package static let publish = Access(rawValue: 4)
    }

    package struct Service: Codable, Sendable, Equatable {
        package static let notaryTickets = Service("api.apple-cloudkit.com", 443)

        package let host: String
        package let port: UInt16

        init(_ host: String, _ port: UInt16) {
            self.host = host
            self.port = port
        }
    }

    // Apple tools can ignore the shell proxy, so the guest also needs loopback routes.
    static let appleServices: [Service] = [
        .init("timestamp.apple.com", 80), .init("timestamp.apple.com", 443),
        .init("appstoreconnect.apple.com", 443), .notaryTickets,
        .init("notary-submissions-prod.s3.us-west-2.amazonaws.com", 443),
        .init("notary-submissions-prod.s3-accelerate.amazonaws.com", 443),
        .init("notary-submissions-prod.s3.amazonaws.com", 443),
        .init("notary-artifacts-prod.s3.amazonaws.com", 443)
    ]

    fileprivate static func isHostname(_ host: String) -> Bool {
        host.utf8.count <= 253 && host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy { label in
            (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
            label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
        }
    }

    package static func destination(_ request: String, access: Access = [], policy: VMNetworkPolicy? = nil) -> String? {
        let fields = request.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "CONNECT", ["HTTP/1.1", "HTTP/1.0"].contains(fields[2]),
              fields[1].hasSuffix(":443"), fields[1].utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let host = fields[1].dropLast(4).lowercased()
        if let policy {
            guard !policy.denies(host, access: access) else { return nil }
            if policy.jobs?.allow.contains(host) == true || policy.rules(for: access)?.allow.contains(host) == true {
                return host
            }
        }
        if access.contains(.pypi) && ["pypi.org", "files.pythonhosted.org"].contains(host) { return host }
        if access.contains(.publish) && host == "uploads.github.com" { return host }
        if access.contains(.sign) && appleServices.contains(where: { $0.host == host && $0.port == 443 }) { return host }
        if ["github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com",
            "objects-origin.githubusercontent.com", "github-releases.githubusercontent.com",
            "github-registry-files.githubusercontent.com", "release-assets.githubusercontent.com",
            "raw.githubusercontent.com"].contains(host) { return host }
        guard isHostname(host),
              host.hasSuffix(".actions.githubusercontent.com") || host.hasSuffix(".blob.core.windows.net") else { return nil }
        return host
    }

    /// Only dial the same public IPv4 address that was checked. Never delegate a second resolution to a client.
    package static func isPublic(_ address: in_addr) -> Bool {
        let ip = UInt32(bigEndian: address.s_addr)
        switch ip >> 24 {
        case 0, 10, 127, 224...255: return false
        default: break
        }
        switch ip >> 16 {
        case 0x6440...0x647f, 0xa9fe, 0xac10...0xac1f, 0xc0a8, 0xc612...0xc613: return false
        default: break
        }
        return ![0xc00000, 0xc00002, 0xc05863, 0xc63364, 0xcb0071].contains(ip >> 8)
    }

    #if arch(arm64)
    private static func dial(_ host: String, port: UInt16 = 443) throws -> FileHandle {
        var result: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host + ".", String(port), &hints, &result) == 0, let result else {
            throw HostSettingsError("Unknown HTTPS destination.")
        }
        defer { freeaddrinfo(result) }
        var item: UnsafeMutablePointer<addrinfo>? = result
        while let address = item?.pointee {
            item = address.ai_next
            guard let peer = address.ai_addr, address.ai_family == AF_INET,
                  peer.withMemoryRebound(to: sockaddr_in.self, capacity: 1, { isPublic($0.pointee.sin_addr) }) else { continue }
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { break }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            try prepare(fd)
            if Darwin.connect(fd, peer, address.ai_addrlen) == 0 { return handle }
            if errno == EINPROGRESS {
                var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                var status: Int32 = 0
                var size = socklen_t(MemoryLayout<Int32>.size)
                if poll(&event, 1, 8000) == 1,
                   getsockopt(fd, SOL_SOCKET, SO_ERROR, &status, &size) == 0, status == 0 { return handle }
            }
            try handle.close()
        }
        throw HostSettingsError("No permitted HTTPS destination was reachable.")
    }

    static func serve(_ fd: Int32, access: Access, policy: VMNetworkPolicy?, service: Service?) throws {
        try prepare(fd)
        if let service {
            guard policy?.permitsNative(service, access: access) == true else { return }
            let upstream = try dial(service.host, port: service.port)
            defer { try? upstream.close() }
            try forward(fd, upstream.fileDescriptor)
            return
        }
        var data = Data()
        let deadline = ContinuousClock.now + .seconds(10)
        while data.count < 8192, ContinuousClock.now < deadline {
            var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
            guard poll(&event, 1, 1000) >= 0 else { return }
            if event.revents == 0 { continue }
            var buffer = [UInt8](repeating: 0, count: 1024)
            let n = recv(fd, &buffer, buffer.count, 0)
            guard n > 0 else { return }
            data.append(contentsOf: buffer.prefix(n))
            if data.range(of: Data("\r\n\r\n".utf8)) != nil { break }
        }
        guard data.suffix(4) == Data("\r\n\r\n".utf8),
              let line = String(data: data, encoding: .ascii)?.components(separatedBy: "\r\n").first,
              let host = destination(line, access: access, policy: policy) else {
            try writeAll(Data("HTTP/1.1 403 Forbidden\r\n\r\n".utf8), to: fd)
            return
        }
        let upstream = try dial(host)
        defer { try? upstream.close() }
        try writeAll(Data("HTTP/1.1 200 Connection Established\r\n\r\n".utf8), to: fd)
        try forward(fd, upstream.fileDescriptor)
    }

    private static func prepare(_ fd: Int32) throws {
        var enabled: Int32 = 1
        guard setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &enabled, socklen_t(MemoryLayout<Int32>.size)) == 0,
              fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
    }

    private static func writeAll(_ bytes: Data, to fd: Int32) throws {
        try bytes.withUnsafeBytes { raw in
            guard var ptr = raw.baseAddress else { return }
            var remaining = raw.count
            while remaining > 0 {
                let count = Darwin.send(fd, ptr, remaining, 0)
                if count > 0 {
                    ptr = ptr.advanced(by: count)
                    remaining -= count
                } else if errno == EAGAIN {
                    var event = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
                    guard poll(&event, 1, 10000) == 1 else { throw POSIXError(.ETIMEDOUT) }
                } else { throw POSIXError(.EPIPE) }
            }
        }
    }

    private static func forward(_ left: Int32, _ right: Int32) throws {
        var events = [left, right].map { pollfd(fd: $0, events: Int16(POLLIN), revents: 0) }
        var bytes = [UInt8](repeating: 0, count: 65536)
        while poll(&events, 2, 180000) > 0 {
            for index in events.indices where events[index].revents != 0 {
                let n = recv(events[index].fd, &bytes, bytes.count, 0)
                if n < 0 && errno == EAGAIN { continue }
                guard n > 0 else { return }
                try writeAll(Data(bytes.prefix(n)), to: events[1 - index].fd)
            }
        }
    }

    /// Bind inside the guest only. Idle routes must not occupy dispatch threads.
    static func startProxy(address: String = "127.0.0.1", localPort: UInt16 = 8744, destination: UInt32 = port) throws -> any DispatchSourceRead {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let server = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = localPort.bigEndian
        local.sin_addr = in_addr(s_addr: inet_addr(address))
        let result = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0, listen(fd, 32) == 0 else { throw POSIXError(.EADDRINUSE) }
        guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw POSIXError(.EIO) }
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        let slots = DispatchSemaphore(value: 32)
        source.setCancelHandler { try? server.close() }
        source.setEventHandler {
            // Leave excess connections queued in the kernel until a forwarding slot opens.
            slots.wait()
            let client = accept(fd, nil, nil)
            guard client >= 0 else { slots.signal(); return }
            DispatchQueue.global().async {
                defer { close(client); slots.signal() }
                do {
                    let socket = try VMGuest.connect(to: destination)
                    defer { try? socket.close() }
                    try prepare(client)
                    try prepare(socket.fileDescriptor)
                    try forward(client, socket.fileDescriptor)
                } catch { return }
            }
        }
        source.activate()
        return source
    }
    #endif
}
