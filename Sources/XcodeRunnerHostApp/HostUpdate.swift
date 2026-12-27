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
    private static let updateServiceInstance = UUID()
    private enum UpdateStorageSelection {
        case busy
        case selected(URL?)
    }

    private struct VMReconciliation {
        let count: Int
        let paused: Bool
        let hasRepositories: Bool
        let sharedSimulatorLimit: Int?
        let idleGuests: Int

        func blockedSlots(_ assigned: Set<Int>, excluding active: Set<Int>) -> Set<Int> {
            let sharedCapacityUnavailable = sharedSimulatorLimit.map { $0 == 0 || idleGuests >= $0 } ?? false
            return assigned.subtracting(active).filter {
                $0 > count || paused || !hasRepositories || sharedCapacityUnavailable
            }
        }
    }

    func updateHealth() throws -> HostUpdateHealth {
        .init(identity: try HostUpdateIdentity.current(), serviceInstance: Self.updateServiceInstance,
              hostState: hostState.rawValue, updatePauseID: try installation.updatePauseID())
    }

    private static func nativeReconciliationFailure(hostState: HostState, storageError: String?,
                                                     runnerScanError: String?, poolError: String?) -> String? {
        let storageFailure = hostState == .needsAttention ? (storageError ?? "Storage preparation failed.") : nil
        return storageFailure ?? runnerScanError ?? poolError
    }

    /// Reads leases rather than the last UI sample. A coordinator's routed work must finish too.
    func updateStatus(confirming id: UUID? = nil) async throws -> HostUpdateStatus {
        try management.restorePairingsIfNeeded()
        try github.restoreJobQueuesForUpdate()
        let operationRevision = operations.updateActivityRevision
        let cleanup = try await operations.pendingCleanupForUpdate(allowDeferred: operations.activeOperations != 0 || operations.activeCleanup != 0)
        let assigned = try assignmentsForUpdate()
        let remoteCapacity = assigned.remoteMacs.isEmpty ? [] : await managedMacs.readRunnerSlotsForUpdate(
            native: assigned.native, publicVM: assigned.publicVM)
        let pools = try await pool.workloadStatusesForUpdate()
        let requestedStorage = try installation.withStorageLockIfAvailable {
            UpdateStorageSelection.selected(try installation.requestedStorageDirectory())
        } ?? .busy
        if hostState == .needsAttention {
            throw HostSettingsError("Resolve the native storage preparation failure before updating: " + (storageError ?? "Inspect the host service and retry storage preparation."))
        }
        if github.native.values.contains(where: { !$0.assignedSlots(on: management.hostID).isEmpty }),
           pools.values.allSatisfy({ $0.activeJobCount == 0 }),
           let error = Self.nativeReconciliationFailure(hostState: hostState, storageError: storageError,
                                                       runnerScanError: runnerScanError, poolError: poolError) {
            throw HostSettingsError("Local native GitHub assignments need reconciliation: \(error) Restore this Mac's native service before updating.")
        }
        if hostState == .running, case .selected(let selected) = requestedStorage,
           let selected, selected != activeStorageDirectory {
            throw HostSettingsError("Apply the saved native storage selection by restarting this Mac’s host before updating its app.")
        }
        let updatePauseID = try installation.updatePauseID()
        if updatePauseID != nil { recoverVMGuestCleanupForUpdate() }
        let failedCleanup = vmGuestCleanup.failures
        if !failedCleanup.isEmpty, canRecoverVMGuestCleanupForUpdate {
            let details = failedCleanup.values.sorted { $0.directory.path < $1.directory.path }.map { "\($0.directory.path): \($0.message)" }.joined(separator: "\n")
            throw HostSettingsError("Public VM cleanup needs recovery before updating. Retry the guest cleanup or inspect its files. " + details)
        }
        let vmStorage = vmControls?.storage
        if let controls = vmControls, controls.coordinatorChanged, controls.pendingFinishReports > 0 {
            throw HostSettingsError("VM completion reports still belong to the previous coordinator. Restore that pairing and reattach the VM image to reconcile its runner registrations before updating.")
        }
        if let error = vmStorage?.saveFailure {
            throw HostSettingsError("Resolve the unsaved VM storage request before updating: " + error)
        }
        if let status = vmStorage?.status(volumes: nil), status.pending != nil, !status.copying, let error = status.error {
            throw HostSettingsError("Complete or retry the pending VM storage move before updating: " + error)
        }
        for (sample, report) in remoteCapacity {
            guard let mac = sample.id else { continue }
            switch managedMacs.status(of: mac) {
            case .rejected:
                throw HostSettingsError("GitHub assignments on \(sample.name) need reconciliation because its pairing was rejected. Restore its pairing before updating.")
            case .incompatible:
                throw HostSettingsError("GitHub assignments on \(sample.name) need reconciliation because its app protocol is incompatible. Install a compatible app before updating.")
            case .online: break
            default: continue
            }
            let nativeQueues = github.native.compactMap { kind, jobs in jobs.assignedSlots(on: mac).isEmpty ? nil : kind.rawValue }.sorted()
            if !nativeQueues.isEmpty, sample.isDedicatedVM {
                throw HostSettingsError("Native GitHub assignments on \(sample.name) cannot finish while it runs a dedicated VM service (\(nativeQueues.joined(separator: ", "))). Restore its native service to reconcile those runner registrations before updating.")
            }
            if !nativeQueues.isEmpty, sample.slots.status != .refreshing, let report {
                if let error = Self.nativeReconciliationFailure(hostState: report.hostState, storageError: report.storageError,
                                                               runnerScanError: report.runnerScanError, poolError: report.poolError) {
                    if sample.slots.active == 0 {
                        throw HostSettingsError("Native GitHub assignments on \(sample.name) need reconciliation (\(nativeQueues.joined(separator: ", "))): \(error) Restore its native service before updating.")
                    }
                    if sample.slots.active == nil {
                        throw HostSettingsError("Native GitHub assignments on \(sample.name) could not be counted: \(error) Restore capacity reporting before updating.")
                    }
                }
            }
            let assigned = github.dispatch.assignedSlots(on: mac)
            guard !assigned.isEmpty else { continue }
            if sample.publicVM == nil, let report, let error = report.missingPublicVMDeploymentReason {
                throw HostSettingsError("Public VM assignments on \(sample.name), slots \(assigned.sorted().map(String.init).joined(separator: ", ")), cannot finish without their deployment: \(error) Restore its image or storage and reconcile its GitHub registrations before updating the coordinator.")
            }
            guard
                  let vm = sample.publicVM, vm.state != .offline,
                  let count = vm.details?.vmCount else { continue }
            let active = Set((vm.details?.slots ?? []).filter {
                $0.guest != nil || $0.state == .running || $0.state == .startingJob || $0.state == .finishing
            }.map(\.number))
            let idleGuests = (vm.details?.slots ?? []).filter {
                $0.guest != nil && $0.state != .running && $0.state != .startingJob && $0.state != .finishing
            }.count
            let capacity = VMReconciliation(count: count, paused: vm.details?.isPaused == true || vm.state == .paused || sample.slots.status == .paused,
                                            hasRepositories: vm.state != .waitingForRepositories && vm.details?.repositories?.isEmpty != true,
                                            sharedSimulatorLimit: sample.slots.sharedSimulatorLimit, idleGuests: idleGuests)
            let blocked = capacity.blockedSlots(assigned, excluding: active)
            if !blocked.isEmpty {
                throw HostSettingsError("Public VM assignments on \(sample.name), slots \(blocked.sorted().map(String.init).joined(separator: ", ")), need reconciliation. Resume public VMs, select their repositories, enable their previous slots and make shared Simulator capacity available before updating the coordinator.")
            }
        }
        // The coordinator can assign or finish work while fetching remote capacity.
        let current = try assignmentsForUpdate()
        if !current.remoteMacs.isSubset(of: managedMacs.macs.map(\.id)) {
            if let error = managedMacs.pairingMessage ?? management.errorMessage {
                throw HostSettingsError("Could not match outstanding GitHub assignments to paired Macs: \(error) Restore the pairings and reconcile their runner registrations before updating.")
            }
            throw HostSettingsError("GitHub assignments belong to removed pairings. Reconcile their runner registrations before updating.")
        }
        let publicSlots = github.dispatch.assignedSlots(on: current.localVM)
        let reconcilingSlots = (vmControls?.activeGuestSlots ?? []).union(vmControls?.finishingSlots ?? [])
        let unreconciledSlots = publicSlots.subtracting(reconcilingSlots)
        if !unreconciledSlots.isEmpty, let reason = Self.publicVMUnavailableReason {
            throw HostSettingsError("Local public VM assignments cannot finish on this Mac: \(reason) Restore a supported VM host and reconcile its GitHub registrations before updating.")
        }
        if !unreconciledSlots.isEmpty, vmControls != nil || vmError != nil || (vmSetup != nil && vmSetup?.isRunning != true) {
            let configuration = try pool.configuration()
            let idleGuests = (vmControls?.activeGuestSlots ?? []).subtracting(vmControls?.activeSlots ?? [])
            let capacity = VMReconciliation(count: min(vmControls?.vmCount ?? 0, configuration?.vmCount ?? 0),
                                            paused: installation.savedPaused || vmControls?.isPaused != false,
                                            hasRepositories: vmControls?.hasLoadedRepositories == false || vmControls?.repositories.isEmpty == false,
                                            sharedSimulatorLimit: configuration?.shareSimulatorSlots == true ? configuration?.maximumConcurrentJobs : nil,
                                            idleGuests: idleGuests.count)
            if !capacity.blockedSlots(publicSlots, excluding: reconcilingSlots).isEmpty {
                throw HostSettingsError("Local public VM assignments need reconciliation. Resume public VMs, select their repositories, enable their previous slots and make shared Simulator capacity available before updating.")
            }
        }
        let completionFailures = nativeFinishingJobs.values.compactMap(\.failure) +
            (vmControls?.finishingReports.values.compactMap(\.failure) ?? [])
        if !completionFailures.isEmpty {
            throw HostSettingsError("GitHub completion reports cannot reach their coordinator: " +
                                    Set(completionFailures).sorted().joined(separator: " ") +
                                    " Restore a compatible coordinator pairing and let completion reporting finish before updating.")
        }
        var work = InterruptedWork()
        let report = activeRuns
        for run in report.runs { work.include(run) }
        for run in report.distributions ?? [] { work.include(run) }
        var pending: [String: Int] = [
            "nativeJobs": pools.values.reduce(0) { $0 + $1.activeJobCount },
            "githubReservations": github.reservations.count,
            "githubAssignments": github.jobQueues.reduce(0) { $0 + $1.activeAssignmentCount },
            "restoredLocalAssignments": current.restoredLocal ? 1 : 0,
            "nativeFinishReports": nativeFinishReports,
            "clientOperations": operations.activeOperations,
            "outboundSubmissions": management.outboundSubmissionsForUpdate,
            "clientCleanup": operations.activeCleanup,
            "cleanupRecords": cleanup,
            "forwardings": operations.activeForwardings,
            "routedRuns": work.runs + work.transfers,
            "distributionRequests": distribution.activeRequestCount,
            "archives": work.archives + work.uploads + archivesFromCoordinator + distribution.preparingArchiveCount(),
            "signingRequests": signingRequests,
            "authorizations": keyJobs.activeCount + keyJobs.pendingRequestCount,
            "vmWorkers": vmControls?.activeGuestWorkers ?? 0,
            "vmFinishReports": vmControls?.pendingFinishReports ?? 0,
            "vmCleanup": vmGuestCleanup.failures.count,
            "vmSetup": vmSetup?.isRunning == true ? 1 : 0,
            "vmStorageMove": vmStorage?.pending != nil || vmStorage?.isCopying == true ? 1 : 0,
            "runtimeInstallations": simulatorRuntimes.activeCount,
            "nativeStorage": nativeStorageWorkForUpdate,
            "configuration": configurationWorkForUpdate + github.configurationWorkForUpdate,
            "restart": hasAcceptedRestart ? 1 : 0,
            "packageTransfers": github.activePackageTransfers,
            "compilerCacheContributions": sharedCompilerCache.workForHostUpdate,
        ]
        // A whole operation can begin and end while the filesystem scan is suspended.
        if operationRevision != operations.updateActivityRevision { pending["operationChanges"] = 1 }
        if case .busy = requestedStorage { pending["storageConfiguration"] = 1 }
        var readiness: HostUpdateReadiness = try updateNeedsExecution(current) ? .waitingForExecution
            : isPaused && pending.values.allSatisfy { $0 == 0 } ? .ready : .draining
        if let id, readiness == .ready, try !commitIdleHandoff(id) {
            pending["storageConfiguration"] = 1
            readiness = .draining
        }
        return HostUpdateStatus(identity: try HostUpdateIdentity.current(), paused: isPaused, pending: pending, hostState: hostState.rawValue, updatePauseID: updatePauseID, readiness: readiness)
    }

    // Stay synchronous: admission must close in the actor turn that decided the host was idle.
    private func commitIdleHandoff(_ id: UUID) throws -> Bool {
        try installation.withStorageLockIfAvailable {
            try requireActiveUpdate(id)
            if let requested = try installation.requestedStorageDirectory(), requested != activeStorageDirectory {
                throw HostSettingsError("The saved native storage selection changed during handoff. Apply it before updating.")
            }
            try installation.commitUpdateHandoff(id)
            return true
        } ?? false
    }

    func updateNeedsExecution() throws -> Bool {
        try management.restorePairingsIfNeeded()
        try github.restoreJobQueuesForUpdate()
        return try updateNeedsExecution(assignmentsForUpdate())
    }

    private func updateNeedsExecution(_ assignments: UpdateAssignments) throws -> Bool {
        // Pausing the coordinator cannot drain another Mac. A queued request has no assigned runner.
        if !assignments.remoteMacs.isEmpty || operations.history.unfinishedRuns.contains(where: { $0.runnerID != nil }) {
            return true
        }
        return try management.outboundSubmissionsForUpdate != 0 || archivesFromCoordinator != 0 || keyJobs.activeCount != 0 || keyJobs.pendingRequestCount != 0 ||
            distribution.activeRequestCount != 0 || distribution.preparingArchiveCount() != 0 || distribution.ledger.runs.contains { $0.stage == .building } ||
            assignments.restoredLocal || pool.hasLocalBuildsForUpdate()
    }

    private func publicVMPairingForUpdate() throws -> UUID {
        if let id = vmControls?.pairingID { return id }
        #if arch(arm64)
        if #available(macOS 27, *) {
            return try VMDeployment.load(in: installation)?.pairing ?? management.hostID
        }
        #endif
        return management.hostID
    }

    private struct UpdateAssignments {
        let localVM: UUID
        let restoredLocal: Bool
        let native: Set<UUID>
        let publicVM: Set<UUID>

        var remoteMacs: Set<UUID> { native.union(publicVM) }
    }

    private func assignmentsForUpdate() throws -> UpdateAssignments {
        let localVM = try publicVMPairingForUpdate()
        let local: Set<UUID> = [management.hostID, localVM]
        let native = github.native.values.reduce(into: Set<UUID>()) { $0.formUnion($1.assignedMacs) }
        let restoredLocal = github.native.values.contains { $0.hasRestoredAssignments(on: management.hostID) } ||
            github.dispatch.hasRestoredAssignments(on: localVM)
        return UpdateAssignments(localVM: localVM, restoredLocal: restoredLocal, native: native.subtracting(local),
                                 publicVM: github.dispatch.assignedMacs.subtracting(local))
    }

    private var canRecoverVMGuestCleanupForUpdate: Bool {
        vmSetup?.isRunning != true && vmControls?.storage?.isCopying != true && (vmControls?.activeGuestWorkers ?? 0) == 0
    }

    func recoverVMGuestCleanupForUpdate() {
        guard canRecoverVMGuestCleanupForUpdate else { return }
        if let recover = vmControls?.recoverGuestCleanup { recover() }
        else { vmGuestCleanup.recoverFailures() }
    }

    func requireConfigurationAdmission() throws {
        guard try !isUpdatingHost() else { throw HostSettingsError("Host configuration is being updated. Retry when it returns.") }
    }

    /// Both the old and replacement service observe the receiver's kernel-held handoff.
    func isUpdatingHost() throws -> Bool {
        try installation.isUpdatingHost()
    }
}
