import Foundation

/// The `xcode-runner host runners` command includes its full VM details. Swift clients only decode the capacity fields.
package struct RunnerGroup<Mac: Codable & Sendable>: Codable, Sendable {
    package let host: String
    package let runnerMacs: [Mac]?
    package let error: String?

    package init(host: String, runnerMacs: [Mac]?, error: String?) {
        self.host = host
        self.runnerMacs = runnerMacs
        self.error = error
    }
}

/// A snapshot of the coordinator and the Macs paired to it.
public struct RunnerInventory: Sendable {
    public let host: String
    public let runners: [Runner]
    /// An incomplete report can still contain usable Macs.
    public let warning: String?

    /// Native capacity and the independent public VM service on one Mac.
    public struct Runner: Codable, Sendable, Identifiable {
        /// The coordinator has no peer ID.
        public let id: UUID?
        public let name: String
        public let slots: RunnerSlots
        public let publicVM: VirtualMachines?
    }

    public struct VirtualMachines: Codable, Sendable {
        public let state: String
        public let repository: String?
        public let details: Details?

        public struct Details: Codable, Sendable {
            public let vmCount: Int?
            public let isPaused: Bool?
            public let slots: [Slot]?
        }

        public struct Slot: Codable, Sendable {
            public let number: Int
            public let state: String
            public let repository: String?
        }
    }

    // A failed `host runners` command reports the connection error on stdout.
    package static func failureReason(_ data: Data) -> String? {
        try? JSONDecoder().decode([RunnerGroup<Runner>].self, from: data).first?.error
    }

    package init(report data: Data) throws {
        let groups = try JSONDecoder().decode([RunnerGroup<Runner>].self, from: data)
        guard let group = groups.first else { throw InventoryError("Pair with a coordinator in XcodeHomeRunner first.") }
        guard let macs = group.runnerMacs else { throw InventoryError(group.error ?? "The coordinator returned no runner inventory.") }
        host = group.host
        runners = macs
        warning = group.error
    }

    private struct InventoryError: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }
}
