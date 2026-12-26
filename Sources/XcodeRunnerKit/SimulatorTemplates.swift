import Foundation

/// Clean, shutdown devices prepared before a public VM receives any job.
package struct SimulatorTemplates: Sendable {
    package static let variable = "XCODE_RUNNER_SIMULATOR_TEMPLATES"
    package static func directory(in home: URL) -> URL {
        home.appending(path: "Library/XcodeRunnerKit.noindex/SimulatorTemplates.noindex")
    }

    package struct Device: Codable, Sendable {
        package let runtimeIdentifier: String
        package let runtimeBuild: String
        package let deviceTypeIdentifier: String
        package let udid: String
    }

    package let directory: URL
    package var deviceSet: URL { directory.appending(path: "Devices") }

    package init(directory: URL) { self.directory = directory }

    package func devices() throws -> [Device]? {
        do {
            return try JSONDecoder().decode([Device].self, from: Data(contentsOf: directory.appending(path: "templates.json")))
        } catch CocoaError.fileReadNoSuchFile { return nil }
    }
}

package enum SimulatorCreation: Sendable {
    case created(String)
    case cloned(String, template: String)

    package var identifier: String {
        switch self {
        case .created(let identifier), .cloned(let identifier, _): identifier
        }
    }
}

extension SimulatorTool {
    package static func createSimulator(
        name: String, deviceType: String, runtime: String, templates: URL?,
        home: URL = .homeDirectory, developerDirectory: URL? = nil
    ) async throws -> SimulatorCreation {
        try await Self(developerDirectory: developerDirectory).createSimulator(
            name: name, deviceType: deviceType, runtime: runtime, templates: templates, home: home
        )
    }

    func createSimulator(
        name: String, deviceType: String, runtime: String, templates: URL?, home: URL
    ) async throws -> SimulatorCreation {
        if let templates {
            let source = SimulatorTemplates(directory: templates)
            var isDirectory: ObjCBool = false
            if let devices = try source.devices(),
               FileManager.default.fileExists(atPath: source.deviceSet.path, isDirectory: &isDirectory), isDirectory.boolValue {
                let matches = try await listRuntimes(TemplateRuntime.self).filter {
                    $0.identifier == runtime || $0.bundlePath == runtime
                }
                // Several builds can share an identifier. Let simctl resolve ambiguous requests itself.
                if matches.count == 1, let selected = matches.first, selected.isAvailable,
                   let template = devices.first(where: {
                       $0.runtimeIdentifier == selected.identifier && $0.runtimeBuild == selected.buildversion
                           && $0.deviceTypeIdentifier == deviceType
                   }) {
                    let listing = try await call(["--set", source.deviceSet.path, "list", "devices", "--json"])
                    let available = try JSONDecoder().decode(TemplateDeviceListing.self, from: Data(listing.utf8))
                    if available.devices[selected.identifier]?.contains(where: {
                        $0.udid == template.udid && $0.deviceTypeIdentifier == deviceType
                            && $0.isAvailable && $0.state == "Shutdown"
                    }) == true {
                        let destination = home.appending(path: "Library/Developer/CoreSimulator/Devices")
                        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
                        let output = try await call(["--set", source.deviceSet.path, "clone", template.udid, name, destination.path])
                        return .cloned(try Self.createdIdentifier(output, operation: "clone"), template: template.udid)
                    }
                }
            }
        }
        return .created(try await create(.init(runtimeIdentifier: runtime, deviceTypeIdentifier: deviceType), name: name))
    }

    private struct TemplateRuntime: Decodable {
        let identifier: String
        let bundlePath: String?
        let buildversion: String?
        let isAvailable: Bool
    }

    private struct TemplateDeviceListing: Decodable {
        struct Device: Decodable {
            let udid: String
            let deviceTypeIdentifier: String
            let isAvailable: Bool
            let state: String
        }
        let devices: [String: [Device]]
    }

    static func createdIdentifier(_ output: String, operation: String) throws -> String {
        let value = output.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let identifier = UUID(uuidString: value) else {
            throw NSError(domain: "XcodeRunnerKit.simctl", code: 0, userInfo: [
                NSLocalizedDescriptionKey: "simctl \(operation) returned an invalid device identifier: \(value)",
            ])
        }
        return identifier.uuidString
    }
}
