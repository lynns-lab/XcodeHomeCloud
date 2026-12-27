import ComputeKit
import Foundation
import XcodeRunnerHostProtocol

struct IdleWorkflow: Codable, Equatable, Sendable {
    var repository: Int
    var file: String
    var ref: String
    var inputs: [String: String]
    var runsOn: [String]?
}

struct IdleSchedule: Codable, Equatable, Sendable {
    var enabled = false
    var startHour = 2
    var endHour = 8
    var quietMinutes = 10
    var workflows: [IdleWorkflow] = []

    func validate() throws {
        guard (0...23).contains(startHour), (0...24).contains(endHour), endHour != startHour, quietMinutes > 0 else {
            throw HostSettingsError("Choose different start and end hours and a positive quiet period in minutes.")
        }
        if enabled, workflows.isEmpty { throw HostSettingsError("Add a workflow or turn off idle jobs.") }
        for job in workflows {
            guard !job.file.contains("/"), job.file.hasSuffix(".yml") || job.file.hasSuffix(".yaml"), !job.ref.isEmpty else {
                throw HostSettingsError("Enter a workflow filename and a Git ref.")
            }
        }
    }

    func contains(_ date: Date) -> Bool {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Tokyo")!
        let hour = calendar.component(.hour, from: date)
        return startHour < endHour ? (startHour..<endHour).contains(hour) : hour >= startHour || hour < endHour
    }

    func next(after last: Int?, available: (IdleWorkflow) -> Bool) -> Int? {
        let start = last.flatMap { workflows.indices.contains($0) ? $0 + 1 : nil } ?? 0
        return workflows.indices[start...].first { available(workflows[$0]) }
            ?? workflows.indices[..<start].first { available(workflows[$0]) }
    }
}

struct IdleJobState: Codable, Equatable, Sendable {
    struct Dispatch: Codable, Equatable, Sendable {
        var id = UUID()
        var index: Int?
        let workflow: IdleWorkflow
        var runID: Int64?
    }

    var schedule = IdleSchedule()
    var accountID: Int?
    var active: Dispatch?
    var last: Dispatch?
    var result: String?
}

struct IdleJobEdit: Codable, Sendable {
    let login: String
    let schedule: IdleSchedule?
    var acknowledge: UUID?
    var original: IdleSchedule?
}

struct IdleJobReport: Codable, Equatable, Sendable {
    let state: IdleJobState
    let status: String
}

/// Short jobs may start and finish between two capacity samples.
@MainActor final class IdleActivity {
    private(set) var lastWork = Date.now
    var backgroundRun: Int64?
    private var admissions: [UUID: Date] = [:]

    func observeAdmission(_ date: Date?, on mac: UUID) {
        let value = date ?? .distantPast
        let previous = admissions.updateValue(value, forKey: mac)
        if previous != value, date != nil { busy(at: .now) }
    }

    func busy(at date: Date) { lastWork = max(lastWork, date) }

    func observe(_ event: AuditEvent) {
        switch event.category {
        case "dispatch":
            guard ["dispatch.assigned", "dispatch.reserved", "dispatch.jobStarted", "dispatch.jobCompleted",
                   "dispatch.released"].contains(event.event) else { return }
            let run = event.details["githubRunID"] ?? event.details["demandRunID"]
            if let backgroundRun, run == String(backgroundRun) { return }
        case "submission": break
        case "distribution" where event.source != "system": break
        default: return
        }
        busy(at: event.occurredAt)
    }
}

extension RunnerMacStatus {
    func hasIdleJobConflict(native: Int = 0, guests: Set<Int> = []) -> Bool {
        if slots.hasClientWork == true { return true }
        if !isDedicatedVM {
            guard slots.admissionReadError == nil, let active = slots.active, let waiting = slots.waiting,
                  active <= native, waiting == 0 else { return true }
            switch slots.status {
            case .unknown, .stale, .refreshing, .unrecognized: return true
            default: break
            }
        }
        guard let publicVM else { return false }
        let occupied: Set<RunnerServiceState> = [.startingJob, .running, .finishing]
        if let slots = publicVM.details?.slots, !slots.isEmpty {
            return slots.contains { occupied.contains($0.state) && !guests.contains($0.number) }
        }
        return occupied.contains(publicVM.state) && guests.isEmpty
    }
}

extension HostSettingsModel {
    var hasClientWork: Bool {
        let report = activeRuns
        return !report.runs.isEmpty || report.distributions?.isEmpty == false ||
            operations.hasPendingSubmissions || operations.activeOperations > 0 || operations.activeForwardings > 0 || operations.activeCleanup > 0 ||
            management.outboundSubmissionsForUpdate > 0 || !runsFromCoordinator.isEmpty ||
            distribution.activeRequestCount > 0 || archivesFromCoordinator > 0 || distribution.preparingArchiveCount() > 0 ||
            keyJobs.activeCount > 0 || keyJobs.pendingRequestCount > 0
    }

    var hasPoolDemand: Bool {
        hasClientWork || !github.idleQueuesReady || github.reservations.count > 0 || nativeFinishReports > 0 ||
            (vmControls?.pendingFinishReports ?? 0) > 0 || managedMacs.pairingsUnavailable ||
            github.jobQueues.contains { $0.hasJobDemand() }
    }

    func poolHasWork(excluding runID: Int64?) async -> Bool {
        let members = Set(managedMacs.macs.map(\.id))
        async let local = readRunnerSlots()
        let remote = await managedMacs.readRunnerSlots(for: members)
        let own = RunnerMacStatus(name: management.name, slots: await local, publicVM: publicVM)
        guard !managedMacs.pairingsUnavailable, Set(remote.compactMap(\.id)) == Set(managedMacs.macs.map(\.id)) else { return true }
        // A local CLI build can acquire and release its slot between these reads.
        for mac in [own] + remote {
            audit.idleActivity.observeAdmission(mac.slots.lastAdmission, on: mac.id ?? management.hostID)
        }
        if hasClientWork || !github.idleQueuesReady || github.jobQueues.contains(where: { $0.hasJobDemand(excluding: runID) }) { return true }
        guard let runID else { return hasPoolDemand || ([own] + remote).contains { $0.hasIdleJobConflict() } }
        for mac in [own] + remote {
            let id = mac.id ?? management.hostID
            let native = github.native.values.reduce(0) { $0 + $1.slots(for: runID, on: id).count }
            let deployment = mac.id ?? vmControls?.pairingID ?? management.hostID
            let guests = github.dispatch.slots(for: runID, on: deployment)
            if mac.id == nil, github.reservations.count > native { return true }
            if mac.hasIdleJobConflict(native: native, guests: guests) { return true }
        }
        return false
    }
}
