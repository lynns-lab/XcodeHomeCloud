import ArgumentParser
import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport
import XcodeRunnerKit

extension HostControl {
    struct Runtimes: AsyncParsableCommand {
        static let configuration = CommandConfiguration(abstract: "Manage Simulator runtimes on a runner Mac.",
                                                       subcommands: [List.self, Install.self])

        struct List: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "List installed builds and runtime installations.")
            @OptionGroup var target: MacOption
            @Flag(help: "Include OS versions from Apple’s download catalog.") var available = false
            @Flag(help: "Print the runner’s inventory as JSON.") var json = false

            @MainActor func run() async throws {
                let host = try target.destination()
                let id = if let mac = target.mac { try await managedID(mac, on: host) } else { nil as UUID? }
                let reply = try await HostControl.reply(to: .simulatorRuntimes(.list(available: available), mac: id), on: host)
                guard case .list(let inventory) = try reply.runtimeReply() else { throw HostLinkError.unexpectedReply }
                if json { try write(inventory) }
                else {
                    print("\(inventory.mac) — Xcode \(inventory.xcode) (\(inventory.developerDirectory))")
                    print("Installed runtimes")
                    if inventory.installed.isEmpty { print("No installed runtimes.") }
                    for runtime in inventory.installed {
                        print("\(runtime.displayName) (\(runtime.buildVersion))\t" + (runtime.isAvailable ? "Installed" : runtime.availabilityError ?? "Unavailable"))
                    }
                    if !inventory.installations.isEmpty { print("Installations") }
                    for operation in inventory.installations {
                        print("\(operation.release.name)\t\(operation.statusDescription)")
                    }
                    if inventory.available != nil { print("Download catalog") }
                    for item in inventory.available ?? [] {
                        print("\(item.release.name)\t\(item.minimumBytes.formatted(.byteCount(style: .file))) or more")
                    }
                }
                if let error = inventory.catalogError { throw HostSettingsError(error) }
            }
        }

        struct Install: AsyncParsableCommand {
            static let configuration = CommandConfiguration(abstract: "Install an OS version and wait until the runner can use it.")
            @OptionGroup var target: MacOption
            @Argument(help: "iOS, watchOS, tvOS, or visionOS.") var platform: String
            @Argument(help: "The OS version, such as 26.5.") var version: String
            @Flag(help: "Print the installation result as JSON.") var json = false

            @MainActor func run() async throws {
                guard let platform = SimulatorRuntimeVersion.Platform.allCases.first(where: {
                    $0.rawValue.caseInsensitiveCompare(platform) == .orderedSame
                }) else { throw ValidationError("Choose iOS, watchOS, tvOS, or visionOS.") }
                let host = try target.destination()
                let id = if let mac = target.mac { try await managedID(mac, on: host) } else { nil as UUID? }
                func perform(_ request: SimulatorRuntimeRequest) async throws -> RuntimeInstallation {
                    let reply = try await HostControl.reply(to: .simulatorRuntimes(request, mac: id), on: host)
                    guard case .installation(let result) = try reply.runtimeReply() else { throw HostLinkError.unexpectedReply }
                    return result
                }
                var result = try await perform(.install(.init(platform: platform, version: version)))
                if !json { print("Using \(result.developerDirectory)") }
                var previous: String?
                while !result.finished {
                    if !json, previous != result.statusDescription {
                        print("\(result.release.name) — \(result.statusDescription)")
                        previous = result.statusDescription
                    }
                    try await Task.sleep(for: .seconds(1))
                    result = try await perform(.status(result.id))
                }
                if json { try write(result) }
                if let error = result.error { throw HostSettingsError(error) }
                if !json { print("\(result.release.name) is installed.") }
            }
        }
    }
}

extension RuntimeInstallation {
    var statusDescription: String { error ?? (finished ? "Completed" : progress ?? "Installing…") }
}
