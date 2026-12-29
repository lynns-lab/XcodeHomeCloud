import Foundation
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// What a command asks of this Mac's pairings, as the This Mac and Paired Macs sections of its window do.
enum HostPairingRequest: Codable, Sendable {
    indirect case app(HostPairingRequest)
    case read
    /// Waits five minutes for a Mac to pair in this role.
    case allow(PairingRole)
    /// Allows the Mac that asks to pair if the code that it shows is `code`, and refuses it otherwise.
    case confirm(code: String, access: MacAccess = .developer)
    case refuse
    /// Stops waiting for a Mac to pair.
    case cancel
    case removeClient(HostPairing.ID)
    case stopManagement
}

/// This Mac's pairings and the Mac that asks to pair, without the pairings' keys.
struct HostPairingReport: Codable, Equatable, Sendable {
    struct Mac: Codable, Equatable, Sendable {
        let id: UUID
        let name: String

        init(_ pairing: HostPairing) {
            id = pairing.id
            name = pairing.name
        }
    }

    /// The wait for a Mac to pair, and the Mac that asks.
    struct Window: Codable, Equatable, Sendable {
        /// Tells this wait from a later one.
        let id: UUID
        let role: PairingRole
        let expiresAt: Date
        let requesterName: String?
        /// The code that both Macs show once they exchanged keys. The Macs pair once each was told the other's code.
        let code: String?
        /// Whether this Mac allowed the request and waits for the other Mac to allow it too.
        let isAllowed: Bool
        let access: MacAccess?
    }

    /// The last wait that is over.
    struct Ended: Codable, Equatable, Sendable {
        /// The `id` that the wait had in `window`.
        let id: UUID
        /// The ID of the Mac that paired, or `nil` when none did.
        let paired: UUID?
    }

    let coordinator: Mac?
    let clients: [Mac]
    let window: Window?
    let ended: Ended?
    /// Why the last wait ended without a pairing.
    let message: String?
    let errorMessage: String?
    let xcodeStorageAccessDeniedOnVolume: String?
    let xcodeStoragePreparationError: String?

    @MainActor init(_ management: HostManagement) {
        coordinator = management.coordinator.map(Mac.init)
        clients = management.clients.map(Mac.init)
        window = management.pairingWindow.map {
            Window(
                id: $0.id, role: $0.role, expiresAt: $0.expiresAt, requesterName: $0.request?.requesterName, code: $0.request?.code,
                isAllowed: $0.request?.isAllowed ?? false, access: $0.role == .client ? $0.request?.access : nil
            )
        }
        ended = management.endedPairing.map { Ended(id: $0.window, paired: $0.paired) }
        message = management.pairingMessage
        errorMessage = management.errorMessage
        xcodeStorageAccessDeniedOnVolume = management.settings?.xcodeStorageAccess.deniedVolume
        xcodeStoragePreparationError = management.settings?.xcodeStoragePreparationError
    }
}

/// The paired Mac's pairing without its key.
struct ClientPairingReport: Codable, Equatable, Sendable {
    let hosts: [HostPairingReport.Mac]
    /// What the last change left to do on a service, or why it failed.
    let message: String?

    @MainActor init(_ hosts: PairedMacs) {
        self.hosts = hosts.macs.map { HostPairingReport.Mac($0.pairing) }
        message = hosts.message
    }
}

extension HostSettingsModel {
    /// Does what a command asks of this Mac's pairings, under the conditions of the window's buttons.
    func answer(pairing request: HostPairingRequest) async throws(HostSettingsError) -> HostPairingReport {
        switch request {
        case .app(.read):
            // Setup needs a known role. The CLI's diagnostic read also returns unresolved pairing errors.
            do { try management.restorePairingsIfNeeded() }
            catch { throw HostSettingsError("Could not read this Mac's pairing: \(error.localizedDescription)") }
        case .app(let edit): return try await answer(pairing: edit)
        case .read:
            break
        case .allow(let role):
            if role == .coordinator, !canAllowManagement {
                throw HostSettingsError("Remove all runners managed by \(HostPane.macName) before pairing it with another coordinator.")
            }
            try management.waitToPair(as: role)
        case .confirm(let code, let access):
            guard let asking = management.pairingWindow?.request, let shown = asking.code else {
                throw HostSettingsError("No Mac asks to pair with \(HostPane.macName), or the Macs have not exchanged keys yet.")
            }
            guard shown == code else {
                // A code that differs means the request did not come from the Mac that showed `code`.
                management.refusePairing()
                throw HostSettingsError(
                    "\(asking.requesterName) shows the code \(shown) here, not \(code). The request was refused, and \(HostPane.macName) stopped waiting."
                )
            }
            guard asking.access == access else {
                throw HostSettingsError("The requested access is \(asking.access.title). Review it before confirming.")
            }
            management.allowPairing()
        case .refuse:
            guard management.pairingWindow?.request != nil else {
                throw HostSettingsError("No Mac asks to pair with \(HostPane.macName).")
            }
            management.refusePairing()
        case .cancel:
            management.cancelPairing()
        case .removeClient(let id):
            guard management.clients.contains(where: { $0.id == id }) else {
                throw HostSettingsError("\(HostPane.macName) is not paired with that client.")
            }
            management.removeClient(id)
            // The pairing stays, and the paired Mac still connects, when the Keychain did not take the change.
            guard !management.clients.contains(where: { $0.id == id }) else {
                throw HostSettingsError(management.errorMessage ?? "Could not remove the pairing.")
            }
        case .stopManagement:
            guard management.coordinator != nil else {
                throw HostSettingsError("\(HostPane.macName) has no paired coordinator.")
            }
            await management.stopManagement()
            guard management.coordinator == nil else {
                throw HostSettingsError(management.errorMessage ?? "Could not remove the pairing.")
            }
        }
        return HostPairingReport(management)
    }
}
