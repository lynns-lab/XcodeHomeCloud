#if arch(arm64)
import Darwin
import Foundation
import XcodeRunnerHostProtocol

/// No network adapter is present in a job VM. Parse CONNECT on the host, even if a guest bypasses its proxy.
package enum VMEgress {
    package static let port: UInt32 = 7404
    package static let proxy = "http://127.0.0.1:8744"

    package static func destination(_ request: String) -> String? {
        let fields = request.split(separator: " ", omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0] == "CONNECT", ["HTTP/1.1", "HTTP/1.0"].contains(fields[2]),
              fields[1].hasSuffix(":443"), fields[1].utf8.allSatisfy({ $0 < 128 }) else { return nil }
        let host = fields[1].dropLast(4).lowercased()
        if ["github.com", "api.github.com", "codeload.github.com", "objects.githubusercontent.com",
            "objects-origin.githubusercontent.com", "github-releases.githubusercontent.com",
            "github-registry-files.githubusercontent.com", "release-assets.githubusercontent.com",
            "raw.githubusercontent.com"].contains(host) { return host }
        guard host.utf8.count <= 253,
              host.hasSuffix(".actions.githubusercontent.com") || host.hasSuffix(".blob.core.windows.net"),
              host.split(separator: ".", omittingEmptySubsequences: false).allSatisfy({ label in
                  (1...63).contains(label.count) && label.first != "-" && label.last != "-" &&
                  label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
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

    private static func dial(_ host: String) throws -> FileHandle {
        var result: UnsafeMutablePointer<addrinfo>?
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        guard getaddrinfo(host + ".", "443", &hints, &result) == 0, let result else {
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

    package static func serve(_ fd: Int32) throws {
        try prepare(fd)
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
              let host = destination(line) else {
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

    /// Bind inside the guest only. The OS tears this listener down with the agent.
    package static func startProxy() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        let server = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        local.sin_port = UInt16(8744).bigEndian
        local.sin_addr = in_addr(s_addr: INADDR_LOOPBACK.bigEndian)
        let result = withUnsafePointer(to: &local) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard result == 0, listen(fd, 32) == 0 else { throw POSIXError(.EADDRINUSE) }
        DispatchQueue.global().async {
            let slots = DispatchSemaphore(value: 32)
            while true {
                slots.wait()
                let client = accept(server.fileDescriptor, nil, nil)
                guard client >= 0 else { return }
                DispatchQueue.global().async {
                    defer { close(client); slots.signal() }
                    do {
                        let socket = try VMGuest.connect(to: port)
                        defer { try? socket.close() }
                        try prepare(client)
                        try prepare(socket.fileDescriptor)
                        try forward(client, socket.fileDescriptor)
                    } catch { return }
                }
            }
        }
    }
}
#endif
