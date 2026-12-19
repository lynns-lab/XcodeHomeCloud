import Foundation
import Observation
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// Sets up the dashboard as a runner, starts the local service and pairs it with the manager.
@MainActor @Observable
final class ThisMacSetup {
    enum Phase: Equatable {
        /// The sheet offers to install the service.
        case offered
        case installing
        /// The sheet lists this Mac while it waits for a manager.
        case waiting
        /// The wait ended before a manager paired with this Mac.
        case ended
        /// This Mac is paired with its manager.
        case managed
        case failed(String)
    }

    /// Settings and the Add Runner sheet share the installation and the service's current pairing state.
    private static var started: ThisMacSetup?
    /// Whether this setup installed the service.
    private var isInstalled = false

    private(set) var phase: Phase
    private let updates = RefreshTask()
    @ObservationIgnored private var visibleSections = 0
    private let install: @MainActor () async throws -> Void
    private let pairing: @MainActor (HostPairingRequest) async throws -> HostPairingReport
    private let hasHost: @MainActor () -> Bool

    /// - Parameters:
    ///   - install: Installs the service on this Mac and starts it.
    ///   - pairing: Asks the local service about its pairings, or to change them.
    ///   - hasHost: Whether the service is installed, including installations made while the sheet was open.
    init(
        install: @escaping @MainActor () async throws -> Void = ThisMacSetup.runInstaller,
        pairing: @escaping @MainActor (HostPairingRequest) async throws -> HostPairingReport = { try await HostControl.pairing($0) },
        hasHost: @escaping @MainActor () -> Bool = { HostControl.runsHost }
    ) {
        self.install = install
        self.pairing = pairing
        self.hasHost = hasHost
        phase = .offered
    }

    /// Offers setup in Add Runner only on a dashboard. Macs with the service already installed pair in Settings.
    static func forSheet(role: PairingRole) -> ThisMacSetup? {
        guard role == .manager else { return nil }
        if let started { return started }
        guard !HostControl.runsHost, installer != nil else { return nil }
        let setup = ThisMacSetup()
        started = setup
        return setup
    }

    /// The installer in this app.
    private static var installer: URL? {
        let script = Bundle.main.resourceURL?.appending(path: "HostSetup/install-runner-host.sh")
        return script.flatMap { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) ? $0 : nil }
    }

    /// Installs the service and has it wait for a manager.
    func start() {
        switch phase {
        case .installing, .waiting, .managed: return
        case .offered, .failed, .ended: break
        }
        phase = .installing
        updates.stop()
        Task {
            do {
                // Reinstalling would stop the service and its active jobs.
                if !isInstalled, !hasHost() { try await install() }
                isInstalled = true
                try await waitForManager()
                phase = .waiting
                watchPairing()
            } catch {
                phase = .failed(error.localizedDescription)
            }
        }
    }

    /// The sheet can open over Settings. Closing it must not stop updates to the section underneath.
    func sectionAppeared() {
        visibleSections += 1
        if isInstalled, phase != .installing { watchPairing() }
    }

    func sectionDisappeared() {
        visibleSections -= 1
        stopIfHidden()
    }

    private func stopIfHidden() {
        // The sheet hides the section while it confirms the code. Follow that wait to its end.
        if visibleSections == 0, phase != .waiting { updates.stop() }
    }

    private func watchPairing() {
        if updates.isRunning { return updates.refresh() }
        updates.poll(every: .seconds(2)) { [weak self] in
            await self?.refresh()
        }
    }

    private func refresh() async {
        guard let report = try? await pairing(.read), !Task.isCancelled else { return }
        let current: Phase
        if report.manager != nil { current = .managed }
        else if report.window?.role == .manager { current = .waiting }
        else { current = .ended }
        if phase != current { phase = current }
        stopIfHidden()
    }

    /// Has the service wait for a manager. The service that launchd just started takes a moment to answer.
    private func waitForManager() async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            do {
                _ = try await pairing(.allow(.manager))
                return
            } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The local service compares the manager’s code with its own because both appear on this Mac.
    func allowPairing(showing code: String) async throws {
        guard phase == .waiting else { return }
        // The service shows its code a moment after the sheet shows the other one.
        let deadline = ContinuousClock.now + .seconds(15)
        while try await pairing(.read).window?.code == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(300))
        }
        do {
            _ = try await pairing(.confirm(code: code))
        } catch {
            // The service stops waiting when it refuses, and the sheet offers to have it wait again.
            await refresh()
            throw error
        }
    }

    /// Runs the installer in this app, which copies the app to the person's Applications folder, writes the service's
    /// LaunchAgent, and starts the service. It needs no administrator.
    static func runInstaller() async throws {
        guard let installer else { throw HostSettingsError("This copy of XcodeHomeRunner has no installer.") }
        let result = try await Subprocess.run(
            .path("/bin/bash"),
            arguments: [installer.path(percentEncoded: false), Bundle.main.bundleURL.path(percentEncoded: false)],
            output: .discarded, error: .string(limit: 8192)
        )
        guard result.terminationStatus.isSuccess else {
            let reason = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
            throw HostSettingsError("The installer failed\(reason.isEmpty ? "." : ": \(reason)")")
        }
        DashboardLogin.retireLoginItemForHost()
    }
}
