#!/usr/bin/env swift
// Run inside a GitHub Actions job on XcodeHomeCloud. No shared library or guest image update is required.
import CryptoKit
import Darwin
import Foundation

struct Failure: LocalizedError {
    let errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

struct Entry: Encodable {
    let path: String
    var size: Int?
    var executable: Bool?
    var link: String?
    var sign: Bool?
}

func package(_ product: URL, targets: Set<String>, to file: URL) throws -> String {
    let files = FileManager.default
    guard files.createFile(atPath: file.path, contents: nil) else { throw Failure("Cannot prepare release package.") }
    let output = try FileHandle(forWritingTo: file)
    defer { try? output.close() }
    var hash = SHA256()
    func write(_ bytes: Data) throws {
        hash.update(data: bytes)
        try output.write(contentsOf: bytes)
    }
    var remaining = targets
    func append(_ url: URL, relative: String) throws {
        let attributes = try files.attributesOfItem(atPath: url.path)
        let kind = attributes[.type] as? FileAttributeType
        var entry = Entry(path: relative.isEmpty ? product.lastPathComponent : product.lastPathComponent + "/" + relative)
        switch kind {
        case .typeRegular:
            entry.size = attributes[.size] as? Int
            entry.executable = files.isExecutableFile(atPath: url.path)
        case .typeDirectory: break
        case .typeSymbolicLink: entry.link = try files.destinationOfSymbolicLink(atPath: url.path)
        default: throw Failure("Unsupported file type at \(relative).")
        }
        if relative.isEmpty && (kind == .typeRegular || product.pathExtension.lowercased() == "app") {
            entry.sign = true
        } else if remaining.remove(relative) != nil { entry.sign = true }
        let data = try JSONEncoder().encode(entry)
        try write(withUnsafeBytes(of: UInt32(data.count).bigEndian) { Data($0) })
        try write(data)
        if kind == .typeDirectory {
            for name in try files.contentsOfDirectory(atPath: url.path).sorted() {
                try append(url.appending(component: name), relative: relative.isEmpty ? name : relative + "/" + name)
            }
        } else if kind == .typeRegular {
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            while let bytes = try input.read(upToCount: 1024 * 1024), !bytes.isEmpty { try write(bytes) }
        }
    }
    try append(product, relative: "")
    guard remaining.isEmpty else { throw Failure("Missing signing targets: " + remaining.sorted().joined(separator: ", ")) }
    return hash.finalize().map { String(format: "%02x", $0) }.joined()
}

func connectToRunner(_ path: String?) throws -> FileHandle {
    func open<Address>(_ address: inout Address, domain: Int32) throws -> FileHandle {
        let fd = socket(domain, SOCK_STREAM, 0)
        guard fd >= 0 else { throw Failure("No XcodeHomeCloud runner available.") }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let status = withUnsafePointer(to: &address) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<Address>.size)) }
        }
        guard status == 0 else { throw Failure("Cannot connect to the XcodeHomeCloud signing service.") }
        return handle
    }
    if let path {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        guard path.utf8.count < MemoryLayout.size(ofValue: address.sun_path) else { throw Failure("Invalid signing socket.") }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: path.utf8) }
        return try open(&address, domain: AF_UNIX)
    }
    var address = sockaddr_vm()
    address.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
    address.svm_family = sa_family_t(AF_VSOCK)
    address.svm_cid = UInt32(VMADDR_CID_HOST)
    address.svm_port = 7408
    return try open(&address, domain: AF_VSOCK)
}

struct Frame: Codable {
    var team: String?
    var digest: String?
    var challenge: String?
    var token: String?
    var bytes: Data?
    var error: String?
    var done: Bool?
    var submissionID: UUID?
    var certificateSHA1: String?
}

func release() async throws {
    let args = CommandLine.arguments
    guard args.count >= 4 else { throw Failure("Usage: sign-release.swift TEAM PRODUCT OUTPUT [RELATIVE_SIGNING_TARGET ...]") }
    let env = ProcessInfo.processInfo.environment
    guard let base = env["ACTIONS_ID_TOKEN_REQUEST_URL"].flatMap(URL.init(string:)),
          base.scheme == "https", base.host?.hasSuffix(".actions.githubusercontent.com") == true,
          let bearer = env["ACTIONS_ID_TOKEN_REQUEST_TOKEN"] else { throw Failure("The release job needs id-token: write.") }
    let files = FileManager.default
    let input = URL.temporaryDirectory.appending(path: UUID().uuidString)
    defer { try? files.removeItem(at: input) }
    let team = args[1]
    let digest = try package(URL(filePath: args[2]).standardizedFileURL, targets: Set(args.dropFirst(4)), to: input)
    let path = env["XCODE_HOME_SIGNING_SOCKET"]
    let connection = try connectToRunner(path)
    defer { try? connection.close() }

    func exchange(_ frame: Frame) throws -> Frame {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        var message = try encoder.encode(frame)
        message.append(10)
        try connection.write(contentsOf: message)
        var reply = Data()
        var buffer = [UInt8](repeating: 0, count: 65536)
        while reply.last != 10 {
            let count = recv(connection.fileDescriptor, &buffer, buffer.count, 0)
            guard count > 0, reply.count < 32 * 1024 * 1024 else { throw Failure("Lost connection to the signing service.") }
            reply.append(contentsOf: buffer.prefix(count))
        }
        let response = try JSONDecoder().decode(Frame.self, from: reply)
        if let error = response.error { throw Failure(error) }
        return response
    }
    let configuration = URLSessionConfiguration.ephemeral
    if path == nil { configuration.connectionProxyDictionary = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 8744] }
    let session = URLSession(configuration: configuration)
    defer { session.invalidateAndCancel() }
    func token(for audience: String?) async throws -> Frame {
        guard let audience, audience.hasPrefix("urn:xcodehomecloud:sign:"), audience.hasSuffix(":\(team):\(digest)") else {
            throw Failure("Invalid signing challenge.")
        }
        var request = URLRequest(url: base.appending(queryItems: [.init(name: "audience", value: audience)]))
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        struct Token: Decodable { let value: String }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw Failure("GitHub declined the OIDC request.") }
        return Frame(token: try JSONDecoder().decode(Token.self, from: data).value)
    }
    let challenge = try exchange(Frame(team: team, digest: digest)).challenge
    _ = try await exchange(token(for: challenge))
    let source = try FileHandle(forReadingFrom: input)
    try files.removeItem(at: input)
    while let bytes = try source.read(upToCount: 1024 * 1024), !bytes.isEmpty { _ = try exchange(Frame(bytes: bytes)) }
    try source.close()
    var frame = try exchange(Frame(bytes: Data()))
    let output = URL(filePath: args[3])
    let pending = output.deletingLastPathComponent().appending(path: UUID().uuidString)
    guard files.createFile(atPath: pending.path, contents: nil) else { throw Failure("Cannot create output.") }
    defer { try? files.removeItem(at: pending) }
    let file = try FileHandle(forWritingTo: pending)
    while let bytes = frame.bytes {
        try file.write(contentsOf: bytes)
        if let challenge = frame.challenge { frame = try await exchange(token(for: challenge)) }
        else { frame = try exchange(Frame()) }
    }
    try file.close()
    guard frame.done == true else { throw Failure("Incomplete release.") }
    guard let id = frame.submissionID, let certificate = frame.certificateSHA1 else {
        throw Failure("Missing signing receipt. Update the XcodeHomeCloud coordinator and runners.")
    }
    let receipt = ["notary_submission_id": id.uuidString.lowercased(), "signing_certificate_sha1": certificate]
    let json = try JSONEncoder().encode(receipt)
    try files.moveItem(at: pending, to: output)
    print(String(decoding: json, as: UTF8.self))
}

do { try await release() }
catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
