import ComputeKit
import Foundation
import XcodeRunnerHostProtocol

struct IdleWorkflow: Codable, Equatable, Sendable {
    var repository: Int
    var file: String
    var ref: String
    var inputs: [String: String]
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

    func next(after last: IdleWorkflow?, available: (IdleWorkflow) -> Bool) -> IdleWorkflow? {
        let start = last.flatMap { workflows.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        return workflows[start...].first(where: available) ?? workflows[..<start].first(where: available)
    }
}

struct IdleJobState: Codable, Equatable, Sendable {
    struct Dispatch: Codable, Equatable, Sendable {
        var id = UUID()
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
    let schedule: IdleSchedule
    var acknowledge: UUID?
}

struct IdleJobReport: Codable, Equatable, Sendable {
    let state: IdleJobState
    let status: String
}

/// Short jobs may start and finish between two capacity samples.
@MainActor final class IdleActivity {
    private(set) var lastWork = Date.now
    var backgroundRun: Int64?

    func busy(at date: Date) { lastWork = max(lastWork, date) }

    func observe(_ event: AuditEvent) {
        switch event.category {
        case "dispatch":
            guard ["dispatch.assigned", "dispatch.reserved", "dispatch.jobStarted", "dispatch.jobCompleted",
                   "dispatch.released"].contains(event.event) else { return }
            let run = event.details["githubRunID"] ?? event.details["demandRunID"]
            // Count-only reservations get their actual identity at pickup.
            if let backgroundRun, run == nil || run == String(backgroundRun) { return }
        case "submission": break
        case "distribution" where event.source != "system": break
        default: return
        }
        busy(at: event.occurredAt)
    }
}

extension RunnerMacStatus {
    var hasIdleJobConflict: Bool {
        if (slots.active ?? 0) > 0 || (slots.waiting ?? 0) > 0 { return true }
        if !isDedicatedVM {
            switch slots.status {
            case .unknown, .stale, .refreshing, .unrecognized: return true
            default: break
            }
        }
        guard let publicVM else { return false }
        let occupied: Set<RunnerServiceState> = [.startingJob, .running, .finishing]
        return occupied.contains(publicVM.state) || publicVM.details?.slots?.contains { occupied.contains($0.state) } == true
    }
}

extension HostSettingsModel {
    var hasClientWork: Bool {
        let report = activeRuns
        return !report.runs.isEmpty || report.distributions?.isEmpty == false ||
            operations.activeOperations > 0 || operations.activeForwardings > 0 || operations.activeCleanup > 0 ||
            management.outboundSubmissionsForUpdate > 0 || !runsFromCoordinator.isEmpty ||
            distribution.activeRequestCount > 0 || archivesFromCoordinator > 0 || distribution.preparingArchiveCount() > 0 ||
            keyJobs.activeCount > 0 || keyJobs.pendingRequestCount > 0
    }

    var hasPoolDemand: Bool {
        hasClientWork || github.reservations.count > 0 || nativeFinishReports > 0 ||
            (vmControls?.pendingFinishReports ?? 0) > 0 || github.jobQueues.contains(where: \.hasJobDemand)
    }

    func poolHasWork() async -> Bool {
        async let local = readRunnerSlots()
        let remote = await managedMacs.readRunnerSlots(for: Set(managedMacs.macs.map(\.id)))
        let own = RunnerMacStatus(name: management.name, slots: await local, publicVM: publicVM)
        return own.hasIdleJobConflict || remote.contains(where: \.hasIdleJobConflict) || hasPoolDemand
    }
}
