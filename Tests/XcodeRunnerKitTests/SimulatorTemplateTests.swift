import Foundation
import Testing
@testable import XcodeRunnerKit

@Suite(.timeLimit(.minutes(1)))
struct SimulatorTemplateTests {
    @Test(arguments: [Fixture.runtime, Fixture.runtimePath])
    func exactRuntimeBuildAndDeviceCloneIntoTheDefaultSet(_ runtime: String) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        let result = try await fixture.create(runtime: runtime)
        guard case .cloned(let identifier, let template) = result else {
            Issue.record("The exact template was not cloned.")
            return
        }
        #expect(identifier == Fixture.created)
        #expect(template == Fixture.source)
        #expect(identifier != template)
        #expect(FileManager.default.fileExists(atPath: fixture.home.appending(path: "Library/Developer/CoreSimulator/Devices").path))
        #expect(try fixture.calls().last == ["--set", fixture.templates.deviceSet.path, "clone", Fixture.source,
                                           "CI 日本語", fixture.home.appending(path: "Library/Developer/CoreSimulator/Devices").path])
    }

    enum Fallback: CaseIterable {
        case noTemplates, missingManifest, missingDeviceSet, differentBuild, unsupportedDevice, ambiguousRuntime, missingDevice, unavailableDevice, runningDevice
    }

    @Test(arguments: Fallback.allCases)
    func anInexactOrMissingTemplateUsesOrdinaryCreation(_ reason: Fallback) async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        var templates: URL? = fixture.templates.directory
        var device = Fixture.device
        switch reason {
        case .noTemplates: templates = nil
        case .missingManifest: try FileManager.default.removeItem(at: fixture.manifest)
        case .missingDeviceSet: try FileManager.default.removeItem(at: fixture.templates.deviceSet)
        case .differentBuild: try fixture.writeRuntimes([fixture.runtime(build: "24C65")])
        case .unsupportedDevice: device = "com.apple.CoreSimulator.SimDeviceType.iPad-Pro-13-inch-M5"
        case .ambiguousRuntime: try fixture.writeRuntimes([fixture.runtime(), fixture.runtime(build: "24C65", path: "/Other.simruntime")])
        case .missingDevice: try fixture.writeDevices([])
        case .unavailableDevice: try fixture.writeDevices([fixture.device(available: false)])
        case .runningDevice: try fixture.writeDevices([fixture.device(state: "Booted")])
        }
        let result = try await fixture.tool.createSimulator(name: "CI 日本語", deviceType: device,
            runtime: Fixture.runtime, templates: templates, home: fixture.home)
        guard case .created(let identifier) = result else {
            Issue.record("An inexact template was cloned.")
            return
        }
        #expect(identifier == Fixture.created)
        #expect(try fixture.calls().last == ["create", "CI 日本語", device, Fixture.runtime])
        #expect(try !fixture.calls().contains { $0.contains("clone") })
    }

    @Test func anExactBundlePathDisambiguatesBuildsWithTheSameIdentifier() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try fixture.writeRuntimes([fixture.runtime(), fixture.runtime(build: "24C65", path: "/Other.simruntime")])
        let result = try await fixture.create(runtime: Fixture.runtimePath)
        guard case .cloned = result else {
            Issue.record("The exact runtime bundle was not selected.")
            return
        }
        #expect(result.identifier == Fixture.created)
    }

    @Test func runtimeBuildExcludesWarningsFromSuccessfulToolOutput() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        #expect(try await fixture.tool.runtimeBuild(of: Fixture.created) == "24C64")
        #expect(try fixture.calls() == [["getenv", Fixture.created, "SIMULATOR_RUNTIME_BUILD_VERSION"]])
    }

    @Test func aCloneFailureDoesNotHideTheFailureByCreatingAnotherDevice() async throws {
        let fixture = try Fixture()
        defer { fixture.remove() }
        try Data().write(to: fixture.root.appending(path: "fail-clone"))
        await #expect(throws: (any Error).self) { try await fixture.create() }
        #expect(try !fixture.calls().contains { $0.first == "create" })
    }

    private struct Fixture {
        static let runtime = "com.apple.CoreSimulator.SimRuntime.iOS-27-3"
        static let runtimePath = "/Library/Developer/CoreSimulator/Volumes/iOS_24C64/Runtime.simruntime"
        static let device = "com.apple.CoreSimulator.SimDeviceType.iPhone-17"
        static let source = "01010101-0202-0303-0404-050505050505"
        static let created = "11111111-2222-3333-4444-555555555555"
        let root: URL
        let templates: SimulatorTemplates
        var home: URL { root.appending(path: "Home") }
        var manifest: URL { templates.directory.appending(path: "templates.json") }
        var tool: SimulatorTool { SimulatorTool(executableURL: root.appending(path: "xcrun")) }

        init() throws {
            root = URL.temporaryDirectory.appending(path: "Simulator templates 日本語 " + UUID().uuidString)
            templates = .init(directory: root.appending(path: "Templates.noindex"))
            try FileManager.default.createDirectory(at: templates.deviceSet, withIntermediateDirectories: true)
            try JSONEncoder().encode([SimulatorTemplates.Device(runtimeIdentifier: Self.runtime, runtimeBuild: "24C64",
                deviceTypeIdentifier: Self.device, udid: Self.source)]).write(to: manifest)
            try writeRuntimes([runtime()])
            try writeDevices([device()])
            try Data().write(to: root.appending(path: "calls"))
            let script = """
            #!/usr/bin/python3
            import json, sys
            from pathlib import Path
            root = Path(__file__).parent
            args = sys.argv[2:]
            with (root / 'calls').open('a') as log: log.write(json.dumps(args) + '\\n')
            if args[0] == 'getenv':
                assert args[1:] == ['\(Self.created)', 'SIMULATOR_RUNTIME_BUILD_VERSION'], args
                print('24C64')
                print('CoreSimulator diagnostic', file=sys.stderr)
            elif args[:2] == ['list', 'runtimes']:
                print((root / 'runtimes.json').read_text())
            elif args[:2] == ['--set', str(root / 'Templates.noindex/Devices')]:
                if not Path(args[1]).is_dir(): sys.exit('missing device set')
                if args[2] == 'clone':
                    if (root / 'fail-clone').exists(): sys.exit('clone fixture failed')
                    print('\(Self.created)')
                else:
                    assert args[2:] == ['list', 'devices', '--json'], args
                    print((root / 'devices.json').read_text())
            else:
                assert args[0] == 'create', args
                print('\(Self.created)')
            """
            let executable = root.appending(path: "xcrun")
            try script.write(to: executable, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        }

        func runtime(build: String = "24C64", path: String = Self.runtimePath) -> [String: Any] {
            ["identifier": Self.runtime, "bundlePath": path, "buildversion": build, "isAvailable": true]
        }
        func device(available: Bool = true, state: String = "Shutdown") -> [String: Any] {
            ["udid": Self.source, "deviceTypeIdentifier": Self.device, "isAvailable": available, "state": state]
        }
        func writeRuntimes(_ values: [[String: Any]]) throws {
            try JSONSerialization.data(withJSONObject: ["runtimes": values]).write(to: root.appending(path: "runtimes.json"))
        }
        func writeDevices(_ values: [[String: Any]]) throws {
            try JSONSerialization.data(withJSONObject: ["devices": [Self.runtime: values]]).write(to: root.appending(path: "devices.json"))
        }
        func create(runtime: String = Self.runtime) async throws -> SimulatorCreation {
            try await tool.createSimulator(name: "CI 日本語", deviceType: Self.device, runtime: runtime,
                                           templates: templates.directory, home: home)
        }
        func calls() throws -> [[String]] {
            try String(contentsOf: root.appending(path: "calls"), encoding: .utf8).split(separator: "\n").map {
                try JSONDecoder().decode([String].self, from: Data($0.utf8))
            }
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
    }
}
