import Foundation
import Observation

/// Pairs a coordinator with a runner or a paired Mac with a coordinator.
@MainActor @Observable
final class AddMacModel {
    private let macs: any MacList
    /// Called when the sheet is done, with the Mac that it paired with unless the person cancelled.
    @ObservationIgnored var onFinish: (@MainActor (ListedMac?) -> Void)?
    var access = MacAccess.developer
    private var chosenMac: WaitingMac.ID?
    /// The Mac selected in this sheet, until the pairing ends.
    private(set) var connectingMac: WaitingMac?
    private(set) var errorMessage: String?
    // A coordinator can accept the code before its reply reaches the paired Mac. Keep the
    // prompt closed even if the local service already reports that it is managed.
    private(set) var isConfirming = false
    private var confirmationError: String?
    @ObservationIgnored private var pairing: Task<Void, Never>?

    /// Sets up this Mac as a runner if the service isn’t installed.
    let thisMac: ThisMacSetup?

    /// - Parameters:
    ///   - macs: The list that the paired Mac joins.
    ///   - thisMac: Sets up this Mac for the sheet to pair, when it can be.
    init(macs: any MacList, thisMac: ThisMacSetup? = nil) {
        self.macs = macs
        self.thisMac = thisMac
    }

    /// What the Mac that pairs does with the Mac that it pairs with.
    var role: PairingRole { macs.role }

    // A client or command can be pairing through the same coordinator.
    var codeConfirmation: PairedMacs.CodeConfirmation? { connectingMac == nil ? nil : macs.codeConfirmation }

    var isPairingThisMac: Bool {
        thisMac?.phase == .waiting && codeConfirmation?.macName == HostPane.macName
    }

    var codeRequest: PairedMacs.CodeConfirmation? {
        guard !isConfirming, let codeConfirmation, !codeConfirmation.isConfirmed, !isPairingThisMac else { return nil }
        return codeConfirmation
    }

    var retryMessage: String? {
        codeConfirmation?.isConfirmed == false ? confirmationError : nil
    }

    var isLookingForMacs: Bool { macs.hasDiscoveryTask }
    /// Why no Macs can be listed.
    var discoveryMessage: String? { macs.discoveryMessage }
    /// The waiting Macs that run a version of the app that this Mac's version works with.
    var pairableMacs: [WaitingMac] { macs.waitingMacs.filter { $0.mismatch == nil } }

    /// Why each waiting Mac that runs too old a version of the app cannot pair until it is updated.
    var versionMismatches: [String] {
        macs.waitingMacs.compactMap { mac in mac.mismatch?.explanation(of: mac.name, for: macs.pairedWith) }
    }

    /// The Mac to pair with: the one that the person chose while it waits, or else the first one.
    var selection: WaitingMac.ID? {
        get { pairableMacs.contains { $0.id == chosenMac } ? chosenMac : pairableMacs.first?.id }
        set { chosenMac = newValue }
    }

    /// Whether the person chooses a Mac, which they do until a pairing starts.
    var isChoosingMac: Bool { connectingMac == nil }

    /// Lists the Macs that wait to pair until `stop()`.
    func start() { macs.discoverPairableMacs() }

    func stop() {
        pairing?.cancel()
        macs.stopDiscoveringPairableMacs()
    }

    /// Pairing needs both code verification here and permission on the selected Mac.
    func pair() {
        guard isChoosingMac, let mac = pairableMacs.first(where: { $0.id == selection }) else { return }
        errorMessage = nil
        connectingMac = mac
        pairing = Task {
            defer {
                connectingMac = nil
                isConfirming = false
                confirmationError = nil
            }
            do {
                let paired = try await macs.pair(with: mac.id, access: access)
                onFinish?(paired)
            } catch is CancellationError {
            } catch {
                errorMessage = "Could not pair with \(mac.name): \(error.localizedDescription)"
            }
        }
    }

    func verify(_ code: String) -> Bool {
        guard let request = codeRequest, code == request.code else { return false }
        confirm(request)
        return true
    }

    /// The service on this Mac checks the coordinator's code before the paired Mac confirms it.
    func pairThisMac() {
        guard !isConfirming, isPairingThisMac, let thisMac, let confirmation = codeConfirmation, !confirmation.isConfirmed else { return }
        confirm(confirmation, locally: thisMac)
    }

    func retryConfirmation() {
        guard retryMessage != nil, let confirmation = codeConfirmation else { return }
        confirm(confirmation)
    }

    private func confirm(_ confirmation: PairedMacs.CodeConfirmation, locally setup: ThisMacSetup? = nil) {
        isConfirming = true
        confirmationError = nil
        Task {
            if let setup {
                guard codeConfirmation == confirmation, pairing?.isCancelled == false else { return }
                do { try await setup.allowPairing(showing: confirmation.code) }
                catch {
                    if codeConfirmation == confirmation {
                        failPairing("XcodeHomeRunner on this Mac refused the pairing: \(error.localizedDescription)")
                    }
                    return
                }
            }
            guard codeConfirmation == confirmation, pairing?.isCancelled == false else { return }
            do { try await macs.confirmCode() }
            catch {
                if codeConfirmation == confirmation {
                    // Keep polling the coordinator for this attempt. Only resend the confirmation
                    // if the user asks and the coordinator still hasn't acknowledged it.
                    confirmationError = PairedMacSettings.changeFailure(error, on: macs.pairedWith.subject)
                }
            }
        }
    }

    func failPairing(_ message: String) {
        pairing?.cancel()
        errorMessage = message
    }

    func cancel() {
        pairing?.cancel()
        onFinish?(nil)
    }
}
