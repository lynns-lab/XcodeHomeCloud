import ArgumentParser
import Foundation
import XcodeRunnerHostSupport
import XcodeRunnerKit

struct Pool: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Manage a shared execution pool and its idle Simulators.",
        subcommands: [Status.self, Configure.self, CleanSimulators.self, CreateSimulator.self]
    )

    struct Status: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Show the maximum concurrent jobs, active jobs, and waiting jobs without initializing the pool."
        )

        @OptionGroup private var options: PoolOptions
        @Flag(help: "Write JSON; an unconfigured pool is null.")
        var json = false

        mutating func run() async throws {
            try report(await options.pool().status(), json: json)
        }
    }

    struct Configure: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Set the maximum concurrent jobs while existing jobs continue running."
        )

        @OptionGroup private var options: PoolOptions
        @Option(help: "Maximum number of concurrent jobs; must be positive.")
        var maximumConcurrentJobs: Int?
        @Option(help: "Idle Simulator retention: forever or idleTimeout.")
        var simulatorRetention: String?
        @Option(help: "Minutes before deleting idle Simulators; requires --simulator-retention idleTimeout.")
        var idleTimeoutMinutes: Int?
        @Flag(help: "Write the resulting status as JSON.")
        var json = false

        mutating func run() async throws {
            let pool = try options.pool()
            let retention: HostExecutionPool.SimulatorRetention?
            switch simulatorRetention {
            case "forever":
                guard idleTimeoutMinutes == nil else { throw ValidationError("--idle-timeout-minutes requires idleTimeout retention.") }
                retention = .forever
            case "idleTimeout":
                guard let idleTimeoutMinutes else { throw ValidationError("Specify --idle-timeout-minutes with idleTimeout retention.") }
                retention = .idleTimeout(minutes: idleTimeoutMinutes)
            case nil:
                guard idleTimeoutMinutes == nil else { throw ValidationError("Specify --simulator-retention idleTimeout.") }
                retention = nil
            default: throw ValidationError("Expected forever or idleTimeout for --simulator-retention.")
            }
            guard maximumConcurrentJobs != nil || retention != nil else { throw ValidationError("Specify a pool setting to configure.") }
            var audit = LocalSettingAudit(pool: pool)
            do {
                try await pool.configure(.init(maximumConcurrentJobs: maximumConcurrentJobs, simulatorRetention: retention)) { previous, saved in
                    audit?.saved(previous: LocalSettingAudit.auditValues(previous), current: LocalSettingAudit.auditValues(saved))
                }
            } catch {
                audit?.failed()
                if let warning = audit?.warning { throw ValidationError(error.localizedDescription + " " + warning) }
                throw error
            }
            if let warning = audit?.warning { throw ValidationError("Pool saved. " + warning) }
            try report(await pool.status(), json: json)
        }
    }

    struct CreateSimulator: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Create a Simulator, cloning an exact clean public VM template when available.",
            discussion: "Prints only the new UDID. Uses XCODE_RUNNER_SIMULATOR_TEMPLATES when supplied by a public VM; otherwise runs simctl create."
        )

        @Argument(help: "Name of the new Simulator.") var name: String
        @Argument(help: "Simulator device type, as accepted by simctl create.") var deviceType: String
        @Argument(help: "Simulator runtime identifier or bundle path, as accepted by simctl create.") var runtime: String

        mutating func run() async throws {
            let templates = ProcessInfo.processInfo.environment[SimulatorTemplates.variable].map {
                URL(filePath: $0, relativeTo: URL.currentDirectory()).standardizedFileURL
            }
            let created = try await SimulatorTool.createSimulator(
                name: name, deviceType: deviceType, runtime: runtime, templates: templates
            )
            if case .cloned = created {
                try? FileHandle.standardError.write(contentsOf: Data("Cloned a clean Simulator template.\n".utf8))
            }
            print(created.identifier)
        }
    }

    struct CleanSimulators: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            abstract: "Delete idle Simulators owned by this pool. Simulators in use continue running."
        )

        @OptionGroup private var options: PoolOptions
        @Option(help: "Only remove devices registered with this Xcode developer directory.")
        var developerDirectory: String?

        mutating func run() async throws {
            try await options.pool().simulatorPool.removeIdleSimulators(
                developerDirectory: developerDirectory.map {
                    URL(filePath: $0, relativeTo: URL.currentDirectory()).standardizedFileURL
                }
            )
        }
    }
}

private struct PoolOptions: ParsableArguments {
    @Option(help: "Local directory shared by every repository runner on this Mac. Defaults to the local XcodeHomeRunner pool.")
    var poolDirectory: String?

    func pool() throws -> HostExecutionPool {
        if let poolDirectory {
            return HostExecutionPool(directory: URL(filePath: poolDirectory, relativeTo: URL.currentDirectory()).standardizedFileURL)
        }
        return HostExecutionPool(directory: try HostInstallation.hostedPoolDirectory() ?? HostInstallation().poolDirectory)
    }
}

private func report(_ status: HostExecutionPool.Status?, json: Bool) throws {
    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(status)
        try FileHandle.standardOutput.write(contentsOf: data + Data("\n".utf8))
        return
    }
    guard let status else {
        print("Pool is not configured.")
        return
    }
    print("Maximum concurrent jobs: \(status.configuration.maximumConcurrentJobs)")
    switch status.configuration.simulatorRetention {
    case .forever: print("Simulator retention: forever")
    case .idleTimeout(let minutes): print("Simulator retention: \(minutes) idle minutes")
    }
    print("Active jobs: \(status.usedSlots)")
    if let count = status.sharedVMJobs { print("Public VM jobs: \(count)") }
    print("Waiting jobs: \(status.waitingJobCount)")
}
