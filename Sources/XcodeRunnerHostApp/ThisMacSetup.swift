import Darwin
import Foundation
import Observation
import Subprocess
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

/// Sets up the paired Mac as a runner, starts the local service and pairs it with the coordinator.
@MainActor @Observable
final class ThisMacSetup {
    enum Phase: Equatable {
        /// The sheet offers to install the service.
        case offered
        case installing
        case coordinator
        /// The sheet lists this Mac while it waits for a coordinator.
        case waiting
        /// The wait ended before a coordinator paired with this Mac.
        case ended
        /// This Mac is paired with its coordinator.
        case managed
        case failed(String)
    }

    /// Whether this setup installed the service.
    private var isInstalled = false
    var selectedDisk: RunnerDisk?
    private(set) var disks: [RunnerDisk] = []
    private(set) var savedDirectory: URL?
    var canChooseDisk: Bool { !isInstalled && savedDirectory == nil && !hasHost() }

    func refreshDisks() async {
        do {
            let installation = HostInstallation()
            savedDirectory = try installation.requestedStorageDirectory() ?? installation.storage()?.directory
            if canChooseDisk { disks = await RunnerDisk.available() }
        } catch {
            phase = .failed(error.localizedDescription)
        }
    }

    private(set) var phase: Phase
    private(set) var xcodeStorageWarning: String?
    @ObservationIgnored var didInstall: (@MainActor () -> Void)?
    private let updates = RefreshTask()
    @ObservationIgnored private var visibleSections = 0
    private let install: @MainActor (RunnerDisk?) async throws -> Void
    private let pairing: @MainActor (HostPairingRequest) async throws -> HostPairingReport
    private let hasHost: @MainActor () -> Bool

    /// - Parameters:
    ///   - install: Installs the service on this Mac and starts it.
    ///   - pairing: Asks the local service about its pairings, or to change them.
    ///   - hasHost: Whether the service is installed, including installations made while the sheet was open.
    init(
        install: @escaping @MainActor (RunnerDisk?) async throws -> Void = ThisMacSetup.runInstaller,
        pairing: @escaping @MainActor (HostPairingRequest) async throws -> HostPairingReport = { try await HostControl.pairing(.app($0)) },
        hasHost: @escaping @MainActor () -> Bool = { HostControl.runsHost }
    ) {
        self.install = install
        self.pairing = pairing
        self.hasHost = hasHost
        phase = .offered
    }

    /// Settings and Add Runner share the paired Mac's setup and pairing state.
    static func forClient() -> ThisMacSetup? {
        guard !HostControl.runsHost, installer != nil else { return nil }
        return ThisMacSetup()
    }

    /// The installer in this app.
    private static var installer: URL? {
        let script = Bundle.main.resourceURL?.appending(path: "HostSetup/install-runner-host.sh")
        return script.flatMap { FileManager.default.fileExists(atPath: $0.path(percentEncoded: false)) ? $0 : nil }
    }

    /// A fresh service already acts as a coordinator. Only a runner needs to request management.
    func start(asCoordinator: Bool = false) {
        switch phase {
        case .installing, .managed: return
        case .coordinator where asCoordinator, .waiting where !asCoordinator: return
        case .offered, .failed, .ended, .coordinator, .waiting: break
        }
        let stopWaiting = phase == .waiting && asCoordinator
        phase = .installing
        updates.stop()
        Task {
            do {
                // Reinstalling would stop the service and its active jobs.
                if !isInstalled, !hasHost() {
                    try await install(canChooseDisk ? selectedDisk : nil)
                    didInstall?()
                }
                isInstalled = true
                // A reinstall can restore management from the Keychain.
                var report = try await readService()
                if stopWaiting, report.window?.role == .coordinator {
                    report = try await pairing(.cancel)
                }
                if !asCoordinator, report.coordinator == nil, report.window?.role != .coordinator {
                    report = try await pairing(.allow(.coordinator))
                }
                apply(report, asCoordinator: asCoordinator)
                if phase == .waiting || visibleSections > 0 { watchPairing() }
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
        apply(report, asCoordinator: phase == .coordinator)
        stopIfHidden()
    }

    private func apply(_ report: HostPairingReport, asCoordinator: Bool) {
        xcodeStorageWarning = XcodeStorageAccess.warning(volume: report.xcodeStorageAccessDeniedOnVolume,
                                                          error: report.xcodeStoragePreparationError)
        let current: Phase
        if report.coordinator != nil { current = .managed }
        else if report.window?.role == .coordinator { current = .waiting }
        else { current = asCoordinator ? .coordinator : .ended }
        if phase != current { phase = current }
    }

    /// The service that launchd just started takes a moment to answer.
    private func readService() async throws -> HostPairingReport {
        let deadline = ContinuousClock.now + .seconds(30)
        while true {
            do {
                return try await pairing(.read)
            } catch {
                guard ContinuousClock.now < deadline else { throw error }
                try await Task.sleep(for: .seconds(1))
            }
        }
    }

    /// The local service can check the coordinator’s code directly when adding this Mac.
    func allowPairing(showing code: String) async throws {
        guard phase == .waiting else { throw HostSettingsError("This Mac is no longer waiting for a coordinator.") }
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
    /// LaunchAgent, and starts the service.
    static func runInstaller(on disk: RunnerDisk?) async throws {
        guard let installer else { throw HostSettingsError("This copy of XcodeHomeRunner has no installer.") }
        func run(_ arguments: [String]) async throws {
            let result = try await Subprocess.run(
                .path("/bin/bash"),
                arguments: .init(arguments),
                output: .discarded, error: .string(limit: 8192)
            )
            guard result.terminationStatus.isSuccess else {
                let reason = result.standardError.trimmingCharacters(in: .whitespacesAndNewlines)
                throw HostSettingsError("The installer failed\(reason.isEmpty ? "." : ": \(reason)")")
            }
        }
        let app = Bundle.main.bundleURL.path
        try await run([installer.path, "--verify-app", app])
        let installation = HostInstallation()
        let directory = try await disk?.prepare()
        let created = try await installation.initializeStorage(on: disk?.uuid, at: directory)
        var arguments = [installer.path, app]
        if let directory { arguments.append(directory.path) }
        do {
            try await run(arguments)
        } catch {
            if let created, !HostControl.runsHost {
                let failure = error
                do { try installation.discardInitialSelection(created) }
                catch { throw HostSettingsError("\(failure.localizedDescription) Could not clear the storage selection: \(error.localizedDescription)") }
            }
            throw error
        }
        ClientLogin.retireLoginItemForHost()
    }
}

/// The volume identity must survive a disconnect while the confirmation dialog is open.
struct RunnerDisk: Hashable, Sendable {
    let mount: URL
    let uuid: String
    var directory: URL { mount.appending(component: "XcodeRunnerKit.noindex", directoryHint: .isDirectory) }

    static func mounted(at mount: URL) throws -> Self {
        let url = URL(filePath: mount.path, directoryHint: .isDirectory)
        let values = try url.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeURLKey, .volumeIsInternalKey])
        var fs = statfs()
        guard let uuid = values.volumeUUIDString, values.volume?.path == url.path, values.volumeIsInternal == false,
              statfs(url.path, &fs) == 0, fs.f_flags & UInt32(MNT_LOCAL | MNT_RDONLY) == UInt32(MNT_LOCAL),
              withUnsafeBytes(of: fs.f_fstypename, { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }) == "apfs" else {
            throw HostSettingsError("Choose a writable external APFS volume.")
        }
        return Self(mount: url, uuid: uuid)
    }

    @concurrent static func available() async -> [Self] {
        let volumes = await RunnerVolume.mountedExternalVolumes(storageDirectory: nil)
        return volumes?.compactMap { try? mounted(at: $0.mountPoint) } ?? []
    }

    @concurrent func prepare() async throws -> URL {
        guard try Self.mounted(at: mount) == self else { throw HostSettingsError("Reconnect the selected disk.") }
        var fs = statfs()
        var root = stat()
        guard statfs(mount.path, &fs) == 0, lstat(mount.path, &root) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let needsOwnership = fs.f_flags & UInt32(MNT_IGNORE_OWNERSHIP) != 0
        let needsProtection = root.st_mode & 0o022 != 0 && root.st_mode & 0o1000 == 0
        var folder = stat()
        let exists = lstat(directory.path, &folder) == 0
        if !exists, errno != ENOENT { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        if exists {
            guard folder.st_mode & S_IFMT == S_IFDIR, folder.st_dev == root.st_dev,
                  folder.st_mode & 0o022 == 0 || folder.st_mode & 0o1000 != 0,
                  needsOwnership || folder.st_uid == geteuid() else {
                throw HostSettingsError("Choose a different disk or move the existing item at \(directory.path).")
            }
            let storage = HostInstallation.Storage(directory: directory)
            try storage.checkJobFolders(on: root.st_dev, checkOwner: !needsOwnership)
        }
        let needsFolder = !exists && access(mount.path, W_OK) != 0
        if needsOwnership || needsProtection || needsFolder {
            // Hold the working directory on the selected volume across the privilege change.
            let script = #"""
            on run argv
                set target to quoted form of (item 1 of argv)
                set identity to quoted form of (item 2 of argv)
                set owner to quoted form of (item 3 of argv)
                set cmd to "set -eu; cd -P " & target & "; " & ¬
                    "check() { /usr/sbin/diskutil info -plist . | /usr/bin/plutil -extract \"$1\" raw -; }; " & ¬
                    "test \"$(check VolumeUUID)\" = " & identity & "; test \"$(check MountPoint)\" = \"$PWD\"; " & ¬
                    "if [ \"$(check GlobalPermissionsEnabled)\" = false ]; then /usr/sbin/diskutil enableOwnership \"$PWD\"; fi; " & ¬
                    "mode=$(/usr/bin/stat -f %Lp .); if [ $((0$mode & 022)) -gt 0 ] && [ $((0$mode & 01000)) -eq 0 ]; then /bin/chmod +t .; fi; " & ¬
                    "if [ ! -e XcodeRunnerKit.noindex ]; then /bin/mkdir -m 700 XcodeRunnerKit.noindex; /usr/sbin/chown -h " & owner & " XcodeRunnerKit.noindex; fi"
                do shell script cmd with administrator privileges with prompt "Prepare the selected volume for XcodeHomeRunner."
            end run
            """#
            let result = try await Subprocess.run(
                .path("/usr/bin/osascript"), arguments: .init(["-e", script, mount.path, uuid, String(geteuid())]),
                output: .discarded, error: .string(limit: 2048)
            )
            guard result.terminationStatus.isSuccess else {
                throw HostSettingsError("Setup couldn’t finish preparing \(mount.path). Check the disk’s ownership and permissions. \(result.standardError)")
            }
        }
        guard try Self.mounted(at: mount) == self else { throw HostSettingsError("Reconnect the selected disk.") }
        if mkdir(directory.path, 0o700) != 0, errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        guard lstat(directory.path, &folder) == 0, folder.st_mode & S_IFMT == S_IFDIR, folder.st_uid == geteuid(),
              folder.st_dev == root.st_dev else {
            throw HostSettingsError("Use a folder owned by this account at \(directory.path).")
        }
        return directory
    }
}
