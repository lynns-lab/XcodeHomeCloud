#if arch(arm64)
import CompilerCacheKit
import Darwin
import Foundation
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerKit

package enum VMGuest {
    package static let home = URL.homeDirectory
    package static let cache = URL(filePath: "/Volumes/XHRBuildSeed")
    package static let runner = "/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner"

    package static func connect(to port: UInt32) throws -> FileHandle {
        var server = sockaddr_vm()
        server.svm_len = UInt8(MemoryLayout<sockaddr_vm>.size)
        server.svm_family = sa_family_t(AF_VSOCK)
        server.svm_cid = UInt32(VMADDR_CID_HOST)
        server.svm_port = port
        let fd = socket(AF_VSOCK, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        let result = withUnsafePointer(to: &server) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_vm>.size))
            }
        }
        guard result == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        return handle
    }

    private static func openPort(_ port: UInt32) async throws -> FileHandle {
        let deadline = ContinuousClock.now + .seconds(60)
        while true {
            do { return try connect(to: port) }
            catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// An offline macOS image otherwise boots with its previous wall clock.
    package static func syncTime() async throws {
        guard getuid() == 0, isGuest else { throw HostSettingsError("Expected the guest launch daemon.") }
        let handle = try await openPort(VMWire.clock)
        defer { try? handle.close() }
        let wire = try VMWire(handle.fileDescriptor)
        let clock = GuestClock(notifications: .default, sample: { (.now, .now) }) { value in
            var time = value
            guard settimeofday(&time, nil) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        let boot = try await wire.receive(Int.self, timeout: .seconds(10))
        try await clock.maintain(boot) {
            try Data().write(to: URL(filePath: "/var/run/xhr-clock-ready"), options: .atomic)
            try await serveHost(on: wire, clock: clock)
        }
    }

    // Only the VM supervisor can send times and native Apple routes over this connection.
    // Clock updates must also work while the job is using the routes.
    private static func serveHost(on wire: VMWire, clock: GuestClock) async throws {
        var routes: [any DispatchSourceRead] = []
        defer { for route in routes { route.cancel() } }
        while true {
            switch try await wire.receive(VMClockCommand.self, timeout: nil) {
            case .synchronize(let time):
                try await clock.synchronize(to: time)
                try await wire.send(time, clock: .suspending)
            case .install(let services):
                guard routes.isEmpty else { throw HostSettingsError("The guest already has native connections.") }
                try install(services, routes: &routes)
                try await wire.send(true, clock: .suspending)
            }
        }
    }

    private static func install(_ services: [VMEgress.Service], routes: inout [any DispatchSourceRead]) throws {
        var hosts = "\n"
        var addresses = [String: String]()
        for (index, service) in services.enumerated() {
            let address: String
            if let existing = addresses[service.host] {
                address = existing
            } else {
                let number = addresses.count + 2
                address = "127.\(number >> 16).\((number >> 8) & 255).\(number & 255)"
                try execute("/sbin/ifconfig", ["lo0", "alias", address, "netmask", "255.255.255.255"])
                addresses[service.host] = address
                hosts += "\(address) \(service.host)\n"
            }
            routes.append(try VMEgress.startProxy(address: address, localPort: service.port, destination: VMWire.appleBase + UInt32(index)))
        }
        let file = try FileHandle(forWritingTo: URL(filePath: "/etc/hosts"))
        try file.seekToEnd()
        try file.write(contentsOf: Data(hosts.utf8))
        try file.close()
    }

    package static func authorizeRelease(signing: Bool) async throws {
        let environment = ProcessInfo.processInfo.environment
        guard isGuest, let url = environment["ACTIONS_ID_TOKEN_REQUEST_URL"].flatMap(URL.init(string:)),
              url.scheme == "https", url.host?.hasSuffix(".actions.githubusercontent.com") == true,
              let bearer = environment["ACTIONS_ID_TOKEN_REQUEST_TOKEN"] else {
            throw HostSettingsError("Run in a release VM with id-token: write.")
        }
        let handle = try connect(to: VMWire.authorization)
        defer { try? handle.close() }
        let wire = try VMWire(handle.fileDescriptor)
        let audience = try await wire.receive(String.self, timeout: .seconds(10))
        var request = URLRequest(url: url.appending(queryItems: [.init(name: "audience", value: audience)]))
        request.setValue("Bearer " + bearer, forHTTPHeaderField: "Authorization")
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = ["HTTPSEnable": 1, "HTTPSProxy": "127.0.0.1", "HTTPSPort": 8744]
        let session = URLSession(configuration: configuration)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        struct Token: Decodable { let value: String }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw HostSettingsError("GitHub declined the OIDC request.") }
        try await wire.send(VMReleaseRequest(token: JSONDecoder().decode(Token.self, from: data).value, signing: signing))
        guard try await wire.receive(String.self, timeout: .seconds(90)) == (signing ? "sign" : "publish") else {
            throw HostSettingsError("The job does not match the requested release role.")
        }
    }
    package static var isGuest: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_vmm_present", &value, &size, nil, 0) == 0 && value != 0
    }

    package static func run() async throws {
        guard getuid() != 0, isGuest else { throw HostSettingsError("Expected the unprivileged VM agent.") }
        let handle = try await openPort(VMWire.control)
        defer { try? handle.close() }
        let wire = try VMWire(handle.fileDescriptor)
        do {
            let files = FileManager.default
            let deadline = ContinuousClock.now + .seconds(90)
            while !files.fileExists(atPath: cache.path) || !files.fileExists(atPath: "/var/run/xhr-clock-ready") {
                guard ContinuousClock.now < deadline else { throw HostSettingsError("Guest clock or compiler cache unavailable.") }
                try await Task.sleep(for: .seconds(1))
            }
            let cas = cache.appending(path: "CAS")
            try files.createDirectory(at: cas, withIntermediateDirectories: true)
            let markers = [home, cas].map { $0.appending(path: ".xhr-verification") }
            for file in markers where files.fileExists(atPath: file.path) {
                throw HostSettingsError("A previous job modified the guest or compiler cache.")
            }
            // macOS can list scoped routes for built-in tunnel interfaces even without a network adapter.
            // Query the route the kernel would actually use. The route utility exits 0 for a missing route.
            for family in ["-inet", "-inet6"] {
                let route = try execute("/sbin/route", ["-n", "get"] + (family == "-inet" ? [] : [family]) + ["default"])
                guard String(decoding: route, as: UTF8.self).contains("not in table") else {
                    throw HostSettingsError("Unexpected \(family) route: \(String(decoding: route.prefix(240), as: UTF8.self))")
                }
            }
            let mounts = try execute("/sbin/mount", [])
            guard !String(decoding: mounts, as: UTF8.self).contains("virtiofs") else {
                throw HostSettingsError("The guest has a shared directory.")
            }
            try execute(runner, ["pool", "configure", "--pool-directory", home.appending(path: "pool").path, "--maximum-concurrent-jobs", "1"])
            let warm = try await probeCache(changed: false)
            let version = ProcessInfo.processInfo.operatingSystemVersion
            let xcode = Bundle(url: URL(filePath: "/Applications/Xcode.app"))?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            let simulators = try await installedSimulators()
            var report = VMReport(usage: warm, macOS: "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)", xcode: xcode,
                                         iOSRuntimes: simulators.map { "\($0.version) (\($0.buildversion))" }, supportsClockResync: true)
            report.supportsWakeClock = true
            report.supportsReleaseRoutes = true
            report.supportsSwiftBuild = true
            try await wire.send(report)
            let job = try await wire.receive(VMTask.self, timeout: nil, limit: VMWire.jobLimit)
            switch job {
            case .sealCache:
                // Also warm Xcode's built-in backend for workflows with no coordinator connection.
                _ = try build(changed: false, socket: nil)
                try execute("/usr/sbin/diskutil", ["unmount", cache.path])
                try await wire.send(VMReport(usage: warm))
            case .networkJob: throw HostSettingsError("Only the physical Mac can configure the network.")
            case .run(let jit, let access, let swiftBatchCount, let swiftBuild):
                try await swiftBuild?.prepare(in: home)
                let proxy = try VMEgress.startProxy()
                defer { proxy.cancel() }
                let compiler = access == true ? await GuestCompilerCache.start() : nil
                let measurements = GitHubBuildCache()
                let status = try runListener(jit: jit, service: compiler?.service, measurements: measurements, swiftBatchCount: swiftBatchCount, swiftBuild: swiftBuild?.release)
                if status.code == 0 { await compiler?.bridge.finish() }
                var result = VMReport(usage: measurements?.usage(), exitStatus: status.code)
                result.signaled = status.signaled
                try await wire.send(result)
            case .writeMarkers, .checkIsolation:
                let proxy = try VMEgress.startProxy()
                defer { proxy.cancel() }
                try verifyNetwork()
                if case .writeMarkers = job {
                    for marker in markers { try Data("changed".utf8).write(to: marker) }
                    try await wire.send(VMReport(usage: try await probeCache(changed: true)))
                } else {
                    for runtime in simulators { try verifySimulator(runtime) }
                    try await verifySimulatorTemplates(simulators)
                    try await wire.send(VMReport(usage: try await probeCache(changed: false)))
                }
            }
        } catch {
            try await wire.send(VMReport(error: String(error.localizedDescription.prefix(1024))))
        }
    }

    private struct Runtime: Decodable {
        struct Device: Decodable {
            let productFamily: String
            let identifier: String
        }
        let identifier: String
        let bundlePath: String
        let version: String
        let buildversion: String
        let isAvailable: Bool
        let supportedDeviceTypes: [Device]
    }

    private static func installedSimulators() async throws -> [Runtime] {
        let builds: [Substring]
        do {
            builds = try String(contentsOf: home.appending(path: "ios-runtime-builds"), encoding: .utf8)
                .split(whereSeparator: \.isNewline)
        } catch CocoaError.fileReadNoSuchFile { return [] }

        // A cold boot can report a ready disk before CoreSimulator finishes mounting its runtime.
        let deadline = ContinuousClock.now + .seconds(300)
        while true {
            let listing = try listedSimulatorRuntimes()
            let installed = builds.compactMap { build in
                listing.first { $0.buildversion == build && $0.isAvailable }
            }
            if installed.count == builds.count { return installed }
            guard ContinuousClock.now < deadline else {
                let missing = builds.filter { build in !installed.contains { $0.buildversion == build } }
                throw HostSettingsError("Timed out waiting for iOS Simulator builds \(missing.joined(separator: ", ")) to mount in the guest.")
            }
            try await Task.sleep(for: .seconds(2))
        }
    }

    private static func listedSimulatorRuntimes() throws -> [Runtime] {
        struct Listing: Decodable { let runtimes: [Runtime] }
        // Keep JSON separate from any diagnostics on the command's combined output pipe.
        let output = URL.temporaryDirectory.appending(path: "ios-runtimes.json")
        try execute("/usr/bin/xcrun", ["simctl", "list", "runtimes", "--json", "--json-output=\(output.path)"])
        return try JSONDecoder().decode(Listing.self, from: Data(contentsOf: output)).runtimes
    }

    // Test on a fresh machine identity after the provisioning network has been removed.
    private static func verifySimulator(_ runtime: Runtime) throws {
        guard let device = runtime.supportedDeviceTypes.first(where: { $0.productFamily == "iPhone" }) else {
            throw HostSettingsError("No iPhone is available for iOS build \(runtime.buildversion).")
        }
        do {
            try execute(runner, [
                "test", "--local", "--package", home.appending(path: "BuildProbe").path, "--scheme", "BuildProbe",
                "--pool-directory", home.appending(path: "pool").path, "--fresh-simulator",
                // Several builds can share one runtime identifier. simctl accepts the exact bundle path.
                "--simulator-runtime", runtime.bundlePath, "--simulator-device-type", device.identifier,
                "--output-directory", home.appending(path: "SimulatorResults").path,
                "--", "-parallel-testing-enabled", "NO", "-jobs", "3"
            ])
        } catch {
            throw HostSettingsError("iOS build \(runtime.buildversion) failed in the guest. \(error.localizedDescription)")
        }
    }

    private struct SimulatorDevices: Decodable {
        struct Device: Decodable {
            let udid: String
            let deviceTypeIdentifier: String
            let isAvailable: Bool
        }
        let devices: [String: [Device]]
    }

    private static func verifySimulatorTemplates(_ runtimes: [Runtime]) async throws {
        let templates = SimulatorTemplates(directory: SimulatorTemplates.directory(in: home))
        guard let entries = try templates.devices() else { return }
        let installed = try listedSimulatorRuntimes()
        let output = home.appending(path: "verified-simulators.json")
        func requireDevice(_ identifier: String, type: String, runtime: Runtime) async throws {
            try execute("/usr/bin/xcrun", ["simctl", "list", "devices", "--json", "--json-output=\(output.path)"])
            let listing = try JSONDecoder().decode(SimulatorDevices.self, from: Data(contentsOf: output))
            guard !listing.devices.values.joined().contains(where: { device in entries.contains { $0.udid == device.udid } }),
                  listing.devices[runtime.identifier]?.contains(where: {
                      $0.udid == identifier && $0.deviceTypeIdentifier == type && $0.isAvailable
                  }) == true else { throw HostSettingsError("Simulator templates escaped their separate device set or a clone has the wrong device type.") }
            let candidates = installed.filter { $0.identifier == runtime.identifier }
            let actual: String
            if candidates.count == 1, let unique = candidates.first {
                actual = unique.buildversion
            } else {
                // The device list groups builds under one identifier. Read the running device when that identifier is ambiguous.
                try execute("/usr/bin/xcrun", ["simctl", "bootstatus", identifier, "-b"])
                actual = try await SimulatorTool(managingRuntimesAt: URL(filePath: "/Applications/Xcode.app/Contents/Developer"))
                    .runtimeBuild(of: identifier)
            }
            guard actual == runtime.buildversion else {
                throw HostSettingsError("Simulator \(identifier) resolves to iOS build \(actual), expected \(runtime.buildversion).")
            }
        }
        func withDevice(_ identifier: String, operation: () async throws -> Void) async throws {
            do { try await operation() }
            catch {
                let original = error
                do { try execute("/usr/bin/xcrun", ["simctl", "delete", identifier]) }
                catch { throw HostSettingsError("\(original.localizedDescription) Cleanup of \(identifier) also failed: \(error.localizedDescription)") }
                throw original
            }
            try execute("/usr/bin/xcrun", ["simctl", "delete", identifier])
        }
        var verified = 0
        var testedCLI = false
        for runtime in runtimes {
            let supported = runtime.supportedDeviceTypes.filter { $0.productFamily == "iPhone" }.map(\.identifier)
            guard let first = supported.first else { throw HostSettingsError("No iPhone is available for iOS build \(runtime.buildversion).") }
            let preferred = ["iPhone-17", "iPhone-16"].map { "com.apple.CoreSimulator.SimDeviceType." + $0 }.first(where: supported.contains)
            var types = [first]
            if let preferred, preferred != first { types.append(preferred) }
            for type in types {
                let created = try await SimulatorTool.createSimulator(
                    name: "Template verification", deviceType: type, runtime: runtime.bundlePath,
                    templates: templates.directory, home: home,
                    developerDirectory: URL(filePath: "/Applications/Xcode.app/Contents/Developer")
                )
                try await withDevice(created.identifier) {
                    guard case .cloned(let identifier, let source) = created, identifier != source else {
                        throw HostSettingsError("No exact clean Simulator template for iOS \(runtime.buildversion), \(type).")
                    }
                    try await requireDevice(identifier, type: type, runtime: runtime)
                }
                verified += 1
                if !testedCLI {
                    let cli = try await createVerificationSimulator(type: type, runtime: runtime, templates: templates.directory)
                    try await withDevice(cli.identifier) {
                        guard cli.diagnostics.split(whereSeparator: \.isNewline).filter({ $0 == "Cloned a clean Simulator template." }).count == 1 else {
                            throw HostSettingsError("pool create-simulator did not report cloning the prepared Simulator.")
                        }
                        try await requireDevice(cli.identifier, type: type, runtime: runtime)
                        try execute(runner, [
                            "test", "--local", "--package", home.appending(path: "BuildProbe").path, "--scheme", "BuildProbe",
                            "--pool-directory", home.appending(path: "pool").path,
                            "--destination", "platform=iOS Simulator,id=\(cli.identifier),arch=arm64",
                            "--output-directory", home.appending(path: "SimulatorTemplateResults").path,
                            "--", "-parallel-testing-enabled", "NO", "-jobs", "3", "ARCHS=arm64"
                        ])
                    }
                    testedCLI = true
                }
            }
        }
        print("Verified \(verified) exact Simulator templates, separate device sets and the create-simulator CLI test.")
    }

    private static func createVerificationSimulator(
        type: String, runtime: Runtime, templates: URL
    ) async throws -> (identifier: String, diagnostics: String) {
        var environment = executionEnvironment
        environment[SimulatorTemplates.variable] = templates.path
        var options = Subprocess.PlatformOptions()
        options.createSession = true
        options.teardownSequence = [.send(signal: .kill, toProcessGroup: true, allowedDurationToNextStep: .zero)]
        let result = try await Subprocess.run(
            .path(.init(runner)),
            arguments: ["pool", "create-simulator", "Template CLI verification", type, runtime.bundlePath],
            environment: .custom(Dictionary(uniqueKeysWithValues: environment.map { (Environment.Key(stringLiteral: $0.key), $0.value) })),
            platformOptions: options, output: .string(limit: 1024), error: .string(limit: 8192)
        )
        guard result.terminationStatus.isSuccess else {
            throw HostSettingsError("pool create-simulator failed. \(result.standardError)")
        }
        let value = result.standardOutput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let identifier = UUID(uuidString: value)?.uuidString else {
            throw HostSettingsError("pool create-simulator did not return a device identifier: \(value)")
        }
        return (identifier, result.standardError)
    }

    private static func verifyNetwork() throws {
        let curl = ["-q", "--proxy", VMEgress.proxy, "--noproxy", "", "--max-time", "20", "-sS", "-o", "/dev/null"]
        try execute("/usr/bin/curl", curl + ["-fI", "https://github.com/"])
        try execute("/bin/bash", ["-ec", """
            result=$(/usr/bin/curl -q --proxy \(VMEgress.proxy) --noproxy '' --max-time 10 -s -o /dev/null -w '%{http_connect}' https://127.0.0.1/) || true
            test "$result" = 403
            """])
        try execute(home.appending(path: "actions-runner/bin/Runner.Listener").path, ["--version"])
    }

    private static func runListener(jit: String, service: CompilerService?, measurements: GitHubBuildCache?, swiftBatchCount: Int?, swiftBuild: SwiftBuildRelease?) throws -> (code: Int32, signaled: Bool) {
        let process = Process()
        let directory = home.appending(path: "actions-runner")
        process.currentDirectoryURL = directory
        process.executableURL = directory.appending(path: "bin/Runner.Listener")
        process.arguments = ["run"]
        let hook = home.appending(path: "started.sh")
        let pickup = service.map { "\($0.startHook.path) || true\n" } ?? ""
        let script = "#!/bin/bash\n\(pickup)exec /Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner host vm agent --worker-started\n"
        try script.write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: hook.path)
        process.environment = [
            "HOME": home.path, "USER": NSUserName(), "LOGNAME": NSUserName(), "TMPDIR": NSTemporaryDirectory(),
            "PATH": "/Applications/XcodeHomeRunner.app/Contents/Helpers:/usr/bin:/bin:/usr/sbin:/sbin",
            "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer", "ACTIONS_RUNNER_INPUT_JITCONFIG": jit,
            "https_proxy": VMEgress.proxy, "http_proxy": VMEgress.proxy, "no_proxy": "localhost,127.0.0.1",
            "ACTIONS_RUNNER_HOOK_JOB_STARTED": hook.path,
            "XCODE_RUNNER_PUBLIC_CACHE": cache.appending(path: "CAS").path
        ]
        let templates = SimulatorTemplates.directory(in: home)
        if FileManager.default.fileExists(atPath: templates.appending(path: "templates.json").path) {
            process.environment?[SimulatorTemplates.variable] = templates.path
        }
        if let service {
            let config = home.appending(component: "CompilationCache.xcconfig")
            let contents = """
            COMPILATION_CACHE_ENABLE_CACHING = YES
            COMPILATION_CACHE_CAS_PATH = \(cache.appending(component: "CAS").path)
            COMPILATION_CACHE_ENABLE_PLUGIN = YES
            COMPILATION_CACHE_REMOTE_SERVICE_PATH = \(service.socket.path)
            """
            do {
                try contents.write(to: config, atomically: true, encoding: .utf8)
                process.environment?["XCODE_RUNNER_CACHE_CONFIG"] = config.path
            } catch {
                NSLog("Cannot prepare the optional compiler configuration: %@", error.localizedDescription)
            }
            process.environment?[CompilerService.variable] = service.socket.path
            process.environment?["XCODE_RUNNER_HOST_EXECUTABLE"] = Bundle.main.executableURL?.path
        }
        if var environment = process.environment {
            try swiftBuild?.configure(&environment, in: home)
            measurements?.configure(&environment, cache: cache.appending(path: "CAS"), socket: service?.socket,
                                    swiftBatchCount: swiftBatchCount)
            process.environment = environment
        }
        defer { withExtendedLifetime(service) {} }
        try process.run()
        process.waitUntilExit()
        return (process.terminationStatus, process.terminationReason == .uncaughtSignal)
    }

    private static func probeCache(changed: Bool) async throws -> CompilationCacheUsage {
        // The verified seed must hit the same local backend as a real job, with no help from the coordinator.
        let local: CompilerService
        do {
            local = try await CompilerService.start(root: cache.appending(component: "CAS")) { _ in nil }
        } catch {
            NSLog("Cannot start the optional compiler cache service. Using the built-in cache.")
            return try build(changed: changed, socket: nil)
        }
        defer { withExtendedLifetime(local) {} }
        return try build(changed: changed, socket: local.socket)
    }

    private static func build(changed: Bool, socket: URL?) throws -> CompilationCacheUsage {
        let root = home.appending(path: UUID().uuidString)
        let package = root.appending(path: "BuildProbe")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: home.appending(path: "BuildProbe"), to: package)
        if changed {
            let file = package.appending(path: "Sources/BuildProbe/Counter.swift")
            var source = try String(contentsOf: file, encoding: .utf8)
            source += "\npublic func extraWork() -> Int { 17 }\n"
            try source.write(to: file, atomically: true, encoding: .utf8)
        }
        let plugin = socket.map {
            ["COMPILATION_CACHE_ENABLE_PLUGIN=YES", "COMPILATION_CACHE_REMOTE_SERVICE_PATH=\($0.path)"]
        } ?? []
        let log = try execute(runner, [
            "test", "--local", "--package", package.path, "--scheme", "BuildProbe",
            "--pool-directory", home.appending(path: "pool").path,
            "--developer-directory", "/Applications/Xcode.app/Contents/Developer",
            "--destination", "platform=macOS,arch=arm64", "--derived-data", root.appending(path: "DerivedData").path,
            "--compilation-cache", cache.appending(path: "CAS").path, "--map-source-directory", "--cache-diagnostics",
            "--output-directory", root.appending(path: "results").path, "--", "-parallel-testing-enabled", "NO", "-jobs", "3"
        ] + plugin)
        var notes = CompilationCacheNotes()
        notes.append(log)
        guard let usage = notes.finish() else { throw HostSettingsError("Xcode did not report cacheable tasks.") }
        return usage
    }

    private static var executionEnvironment: [String: String] {
        [
            "HOME": home.path, "USER": NSUserName(), "LOGNAME": NSUserName(), "TMPDIR": NSTemporaryDirectory(),
            "LC_ALL": "C", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "DEVELOPER_DIR": "/Applications/Xcode.app/Contents/Developer"
        ]
    }

    @discardableResult
    private static func execute(_ command: String, _ arguments: [String]) throws -> Data {
        let process = Process()
        process.executableURL = URL(filePath: command)
        process.arguments = arguments
        process.environment = executionEnvironment
        process.currentDirectoryURL = home
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else {
            throw HostSettingsError("\(command) failed. \(String(decoding: data.suffix(720), as: UTF8.self))")
        }
        return data
    }
}

/// The cache socket is a request/reply stream. Keep the turn until the reply has arrived,
/// even when the Swift actor is re-entered by another compiler task.
package actor GuestCompilerCache {
    let wire: VMWire
    private let connection: FileHandle
    private var closed = false
    private var acceptsWrites = true
    private var accessCheck: Task<Data?, Never>?

    private struct Waiter {
        let message: CacheMessage
        let deadline: ContinuousClock.Instant
        let timeout: Duration
        let reply: CheckedContinuation<Data?, Never>
        var admittedAt: ContinuousClock.Instant?
    }

    private var groupsReads = false
    private var pendingReplies: [Int] = []
    private var draining: Task<Void, Never>?
    private var finishing = false
    private var waiting: [Int: Waiter] = [:]
    private var firstTicket = 0
    private var nextTicket = 0
    private var waitingBytes = 0
    private let byteLimit = CacheKey.maxBytes * ProcessInfo.processInfo.activeProcessorCount

    package init(connection: FileHandle) throws {
        self.connection = connection
        wire = try VMWire(connection.fileDescriptor)
    }

    static func start() async -> (service: CompilerService, bridge: GuestCompilerCache)? {
        do {
            let bridge = try GuestCompilerCache(connection: VMGuest.connect(to: VMWire.compiler))
            let service = try await CompilerService.start(root: VMGuest.cache.appending(component: "CAS"), github: true, acceptsWrites: {
                await bridge.canStage
            }) {
                await bridge.request($0)
            }
            return (service, bridge)
        } catch {
            NSLog("The shared compiler cache is unavailable. Compiling locally.")
            return nil
        }
    }

    private var canStage: Bool { !closed && acceptsWrites }

    private func send(_ message: CacheMessage, timeout: Duration) async -> Data? {
        guard !closed, !finishing, !Task.isCancelled, timeout > .zero else { return nil }
        // Keep room for one full-size output per vCPU. Lookups only retain a key
        // and must still get through while a batch of writes is waiting.
        let bytes = if case .stage(_, let data) = message.operation { data.count } else { 0 }
        guard waiting.count < CacheKey.maxEntries, bytes <= byteLimit - waitingBytes else { return nil }
        let ticket = nextTicket
        nextTicket += 1
        waitingBytes += bytes
        let deadline = ContinuousClock.now + timeout
        let timer = Task {
            do {
                try await Task.sleep(until: deadline, clock: .continuous)
                if let start = waiting[ticket]?.admittedAt {
                    try await Task.sleep(until: start + timeout, clock: .continuous)
                }
            } catch { return }
            complete(ticket, with: nil)
        }
        defer { timer.cancel() }
        let result = await withTaskCancellationHandler {
            await withCheckedContinuation { reply in
                waiting[ticket] = Waiter(message: message, deadline: deadline, timeout: timeout, reply: reply)
                if draining == nil { draining = Task { await drain() } }
            }
        } onCancel: {
            Task { await self.complete(ticket, with: nil) }
        }
        return Task.isCancelled ? nil : result
    }

    private func complete(_ ticket: Int, with result: Data?) {
        guard let waiter = waiting.removeValue(forKey: ticket) else { return }
        if ticket >= firstTicket, case .stage(_, let data) = waiter.message.operation { waitingBytes -= data.count }
        waiter.reply.resume(returning: result)
    }

    private func drain() async {
        defer { draining = nil }
        // One task owns the socket. A caller can expire or cancel while the
        // worker drains an in-flight frame for the next caller or finish().
        while firstTicket < nextTicket {
            let ticket = firstTicket
            firstTicket += 1
            guard let waiter = waiting[ticket] else { continue }
            if case .stage(_, let data) = waiter.message.operation {
                waitingBytes -= data.count
                if !canStage { complete(ticket, with: nil); continue }
            }
            let now = ContinuousClock.now
            // A split reply can arrive after the queue deadline but before
            // the end of the caller's original transfer budget.
            let start = now < waiter.deadline ? now : waiter.admittedAt
            guard !closed, let start, now < start + waiter.timeout else {
                complete(ticket, with: nil)
                continue
            }
            waiting[ticket]?.admittedAt = start
            do {
                let value = try await exchange(waiter.message, ticket: ticket, until: now + waiter.timeout)
                complete(ticket, with: value)
            } catch is VMWire.UnsentTimeout {
                complete(ticket, with: nil)
            } catch {
                closed = true
                shutdown(wire.fd, SHUT_RDWR)
                NSLog("Lost the shared compiler cache connection. Compiling locally.")
                complete(ticket, with: nil)
            }
        }
    }

    package func finish() async {
        guard !closed, !finishing else { return }
        finishing = true
        // The host retires a completed guest after ten seconds. Drain and
        // submit within the same budget so the job report can still follow.
        let deadline = ContinuousClock.now + CompilerService.guestRequestTimeout
        if let draining {
            let timer = Task {
                do { try await Task.sleep(until: deadline, clock: .continuous) } catch { return }
                draining.cancel()
            }
            defer { timer.cancel() }
            await draining.value
        }
        guard !closed else { return }
        closed = true
        do {
            try await wire.send(VMCacheRequest.finish, deadline: deadline)
            _ = try await wire.receive(VMCacheReply.self, timeout: ContinuousClock.now.duration(to: deadline), limit: VMWire.cacheLimit)
        } catch {
            NSLog("Could not confirm the compiler cache submission.")
        }
    }

    private func exchange(_ message: CacheMessage, ticket: Int, until deadline: ContinuousClock.Instant) async throws -> Data? {
        var request = VMCacheRequest.exchange(message)
        var tickets: [Int] = []
        let offset = pendingReplies.firstIndex(of: ticket)
        if let offset {
            // The host already read these objects. Skip any callers that left
            // the queue before their results could fit in a frame.
            request = .next(skipping: offset)
            tickets = Array(pendingReplies.dropFirst(offset + 1))
        } else if groupsReads, case .read(let first) = message.operation {
            // Never group across a write or an access check. Keep the tickets so
            // cancellation cannot shift another caller onto the wrong reply.
            var keys = [first]
            let admittedAt = ContinuousClock.now
            for ticket in firstTicket..<nextTicket {
                guard let waiter = waiting[ticket] else { continue }
                guard case .read(let key) = waiter.message.operation, waiter.message.runID == message.runID else { break }
                guard admittedAt < waiter.deadline else { continue }
                waiting[ticket]?.admittedAt = admittedAt
                keys.append(key)
                tickets.append(ticket)
                if keys.count == VMCacheRequest.readLimit { break }
            }
            if !tickets.isEmpty { request = .read(keys, runID: message.runID) }
        }
        let started = ContinuousClock.now
        try await wire.send(request, limit: VMWire.cacheLimit, deadline: deadline)
        let reply = try await wire.receive(VMCacheReply.self, timeout: ContinuousClock.now.duration(to: deadline), limit: VMWire.cacheLimit)
        closed = !reply.available
        acceptsWrites = reply.acceptsWrites
        // A serialized store needs enough time for the whole group. A
        // continuation only transfers bytes the host has already fetched.
        if offset == nil, case .read = message.operation {
            let latency = started.duration(to: .now)
            groupsReads = reply.additionalValues != nil && latency * VMCacheRequest.readLimit < CompilerService.coordinatorTimeout
        }
        let additional = reply.additionalValues ?? []
        pendingReplies = Array(tickets.dropFirst(additional.count))
        for (ticket, value) in zip(tickets, additional) {
            complete(ticket, with: value)
        }
        return reply.value
    }

    package func request(_ operation: CacheMessage, timeout: Duration = CompilerService.guestRequestTimeout) async -> Data? {
        guard !closed else { return nil }
        guard case .checkAccess = operation.operation else { return await send(operation, timeout: timeout) }
        // A slow admission can occupy the whole stream. Share the check across
        // concurrent warm-ups so a queued caller cannot time out mid-reply.
        if let accessCheck { return await accessCheck.value }
        let check = Task { await send(operation, timeout: timeout) }
        accessCheck = check
        defer { accessCheck = nil }
        return await check.value
    }
}
#endif
