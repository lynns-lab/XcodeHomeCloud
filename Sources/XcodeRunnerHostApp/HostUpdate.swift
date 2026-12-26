import Foundation
import Security
import XcodeRunnerHostProtocol
import XcodeRunnerHostSupport

extension HostUpdateIdentity {
    static func current() throws -> Self {
        let provenance = BuildProvenance.current
        var code: SecCode?
        var info: CFDictionary?
        let status = SecCodeCopySelf(SecCSFlags(), &code)
        guard status == errSecSuccess, let code else {
            throw HostSettingsError("Could not identify the running host signature (\(status)).")
        }
        var staticCode: SecStaticCode?
        let converted = SecCodeCopyStaticCode(code, SecCSFlags(), &staticCode)
        guard converted == errSecSuccess, let staticCode else {
            throw HostSettingsError("Could not identify the running host executable (\(converted)).")
        }
        let copied = SecCodeCopySigningInformation(staticCode, SecCSFlags(rawValue: kSecCSSigningInformation), &info)
        guard copied == errSecSuccess,
              let identity = (info as? [String: Any])?[kSecCodeInfoUnique as String] as? Data else {
            throw HostSettingsError("Could not read the running host signature (\(copied)).")
        }
        return Self(protocolVersion: HostLink.version,
                    executableIdentity: identity.map { String(format: "%02x", $0) }.joined(),
                    workflowEngine: HostInstallation.workflowEngineVersion,
                    sourceCommit: provenance?.sourceCommit, builtAt: provenance?.builtAt,
                    hasUncommittedChanges: provenance?.hasUncommittedChanges)
    }
}

extension HostSettingsModel {
    /// Reads leases rather than the last UI sample. A coordinator's routed work must finish too.
    func updateStatus() async throws -> HostUpdateStatus {
        let pools = try await pool.workloadStatuses()
        let cleanup = try await operations.pendingCleanupForUpdate(allowDeferred: operations.activeOperations != 0 || operations.activeCleanup != 0)
        var work = InterruptedWork()
        let report = activeRuns
        for run in report.runs { work.include(run) }
        for run in report.distributions ?? [] { work.include(run) }
        let pending: [String: Int] = [
            "nativeJobs": pools.values.reduce(0) { $0 + $1.activeJobCount },
            "githubReservations": github.reservations.count,
            "githubAssignments": github.jobQueues.reduce(0) { $0 + $1.activeAssignmentCount },
            "nativeFinishReports": nativeFinishReports,
            "clientOperations": operations.activeOperations,
            "outboundSubmissions": management.outboundSubmissionsForUpdate,
            "clientCleanup": operations.activeCleanup,
            "cleanupRecords": cleanup,
            "dispatches": operations.activeDispatches,
            "routedRuns": work.runs + work.transfers,
            "archives": work.archives + work.uploads + archivesFromCoordinator + distribution.preparingArchiveCount(),
            "signingRequests": signingRequests,
            "authorizations": keyJobs.activeCount + keyJobs.preparationCount,
            "vmWorkers": vmControls?.activeGuestWorkers ?? 0,
            "vmFinishReports": vmControls?.pendingFinishReports ?? 0,
            "vmSetup": vmSetup?.isRunning == true ? 1 : 0,
        ]
        return HostUpdateStatus(identity: try HostUpdateIdentity.current(), paused: isPaused, pending: pending, hostState: hostState.rawValue)
    }

    /// Both the old and replacement service observe the receiver's kernel-held handoff.
    func isUpdatingHost() throws -> Bool {
        try installation.isUpdatingHost()
    }
}
