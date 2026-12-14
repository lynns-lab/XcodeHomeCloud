import Network
import Testing

/// The endpoint of a listener in this process. The tests connect to it directly, because they do not advertise with
/// Bonjour.
///
/// The address names the loopback interface. For some seconds after a process accepts a connection from a loopback
/// address and port, Network.framework binds that process's new connections to the same address and port to the
/// listener's port. The system can give a port that a client released to the next listener, and a request to that
/// listener then fails with `EADDRINUSE`. With the interface in the address, the connection gets a port of its own.
func local(_ port: NWEndpoint.Port?) throws -> NWEndpoint {
    .hostPort(host: "127.0.0.1%lo0", port: try #require(port))
}
