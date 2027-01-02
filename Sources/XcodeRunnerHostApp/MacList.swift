import ComputeKit
import Foundation
import Observation
import XcodeRunnerKit

/// A Mac in a list of paired Macs.
struct ListedMac: Codable, Equatable, Identifiable, Sendable {
    let id: HostPairing.ID
    let name: String
}

/// A Mac that waits to pair.
struct WaitingMac: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let name: String
    /// Set when the Mac runs a version of the app that the Mac that would pair with it does not work with, so they
    /// cannot pair.
    var mismatch: VersionMismatch?
}

/// How a pane names the Mac it shows: this Mac in its own window, or another Mac by name.
struct MacReference {
    /// `nil` for this Mac.
    let name: String?

    static let thisMac = MacReference(name: nil)

    /// The Mac at the start of a sentence.
    var subject: String { name ?? "This Mac" }
    var object: String { name ?? "this Mac" }
    var possessive: String { name.map { $0 + "'s" } ?? "this Mac's" }
}

/// Lists paired Macs and the runners a paired Mac reaches through its coordinator.
@MainActor
protocol MacList: AnyObject, Observable {
    /// What the Mac that is paired with these Macs does with them.
    var role: PairingRole { get }
    /// The Mac that is paired with these Macs: this Mac, or the coordinator that a paired Mac reaches them through.
    var pairedWith: MacReference { get }
    var relayIsOnline: Bool { get }
    var listedMacs: [ListedMac] { get }
    /// A problem reading the list or its reports. Changes report their errors at the affected control.
    var paneMessage: String? { get }
    func nativeStatus(of id: HostPairing.ID) -> PairedMacs.Status
    func settings(of id: HostPairing.ID) -> PairedMacSettings?
    func runtimes(_ request: SimulatorRuntimeRequest, on id: HostPairing.ID) async throws -> SimulatorRuntimeReply
    func readActivity(of id: HostPairing.ID, after clock: RunnerMetricSample.SampleClock?) async throws -> [RunnerMetricSample]
    func refresh(_ id: HostPairing.ID) async
    /// - Returns: Whether the Mac saved a different job limit.
    @discardableResult func applyPoolConfiguration(of id: HostPairing.ID) async -> Bool
    func saveStorageDirectory(of id: HostPairing.ID) async
    /// Saves the Xcode selected for a Mac's jobs.
    func saveXcodeSelection(of id: HostPairing.ID) async
    /// Saves the build service entered for a Mac's jobs.
    func saveBuildService(of id: HostPairing.ID) async
    /// Saves the labels edited for a Mac's runners.
    ///
    /// - Returns: Whether the Mac saved a different list.
    @discardableResult func saveRunnerLabels(of id: HostPairing.ID) async -> Bool
    /// Pauses or resumes a Mac, which stops or starts its runner services without changing their registrations.
    func setPaused(_ isPaused: Bool, of id: HostPairing.ID) async
    func setWorkloadPaused(_ isPaused: Bool, workload: RunnerWorkload, of id: HostPairing.ID) async
    func prepareVM(_ setup: VMSetupRequest, on id: HostPairing.ID) async throws
    func changePublic(_ operation: PublicRunnerChange.Operation, target: PublicRunnerChange.Target, of id: HostPairing.ID) async throws
    /// Restarts the service on a Mac, which applies its saved storage folder.
    func restart(_ id: HostPairing.ID) async
    /// Checks what would stop if the pairing ended now.
    func removalImpact(of mac: ListedMac) async -> String?
    /// Ends the pairing with a Mac.
    func remove(_ id: HostPairing.ID) async

    var waitingMacs: [WaitingMac] { get }
    var hasDiscoveryTask: Bool { get }
    var discoveryMessage: String? { get }
    var codeConfirmation: PairedMacs.CodeConfirmation? { get }
    /// Lists Macs that wait to pair until `stopDiscoveringPairableMacs()`.
    func discoverPairableMacs()
    func stopDiscoveringPairableMacs()
    /// Pairs with a waiting Mac. The pairing finishes after the person confirms `codeConfirmation` with
    /// `confirmCode()` and allows the pairing on the Mac.
    func pair(with id: WaitingMac.ID, access: MacAccess) async throws -> ListedMac
    func confirmCode() async throws
}

extension MacList {
    var relayIsOnline: Bool { true }

    func status(of id: HostPairing.ID) -> PairedMacs.Status {
        if let vm = settings(of: id)?.publicVM, vm.state != .offline { return .online }
        return nativeStatus(of: id)
    }

    func setPublicPaused(_ paused: Bool, target: PublicRunnerChange.Target, of id: HostPairing.ID) async {
        guard let settings = settings(of: id), let mac = listedMacs.first(where: { $0.id == id }) else { return }
        await settings.setPaused(paused, on: mac.name) { value in
            try await changePublic(.setPaused(value), target: target, of: id)
        }
    }

    func runnerActivity(of id: HostPairing.ID, sample: RunnerMacStatus?) -> RunnerActivity {
        let connection = status(of: id)
        let report = connection == .online ? settings(of: id)?.report : nil
        return RunnerActivity(sample: sample, report: report, connection: connection, relayIsOnline: relayIsOnline)
    }

    func runnerStatus(of mac: ListedMac) -> RunnerMacStatus {
        if let vm = settings(of: mac.id)?.publicVM {
            return RunnerMacStatus(id: mac.id, name: mac.name,
                                   slots: RunnerSlots(state: .unavailable, reason: vm.state.rawValue), publicVM: vm)
        }
        let connection = status(of: mac.id)
        let report = settings(of: mac.id)?.report
        var slots: RunnerSlots
        if connection == .online {
            slots = report?.runnerSlots ?? RunnerSlots(state: .unknown, available: nil, reason: "No runner slot report.")
        } else {
            slots = RunnerSlots(state: .unavailable, reason: connection.title)
            slots.macFamily = report?.runnerSlots.macFamily
        }
        var vm = report?.publicVM
        if connection != .online { vm?.state = .offline }
        return RunnerMacStatus(id: mac.id, name: mac.name, slots: slots, publicVM: vm)
    }
}
