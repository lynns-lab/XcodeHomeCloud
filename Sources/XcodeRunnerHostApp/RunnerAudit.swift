import Foundation
import OSLog
import XcodeRunnerHostSupport

/// One admission on one Mac. Keep the original destination even if the pairing changes mid-job.
@MainActor final class RunnerAudit {
    private let dispatch: UUID
    private let repository: String
    private let source: AuditObservation.Source
    private let fields: [String: String]
    private let installation: HostInstallation
    private let coordinator: UUID?
    private let settings: HostSettingsModel?
    private let received = ProcessInfo.processInfo.systemUptime
    private var sequence = 0
    private var launchedAt: TimeInterval?
    private var workerAt: TimeInterval?
    private var exitedAt: TimeInterval?
    private var withdrawalObserved = false
    var statusDescriptor: Int32?
    var exitStatus: Int32?
    var signal: Int32?
    var guestStatus: Int32?
    var helperSignal: Int32?
    var helperStatus: Int32?
    var guestError = false
    var cleanupFailed = false

    init(job: GitHubRunnerJob, slot: Int, workload: String? = nil, coordinator: UUID?,
         installation: HostInstallation, settings: HostSettingsModel?) {
        dispatch = job.id
        repository = String(job.repositoryID)
        source = workload == nil ? .vm : .runner
        fields = ["dispatchID": job.id.uuidString, "attemptID": job.id.uuidString, "runnerID": String(job.runnerID),
                  "slot": String(slot), "workload": workload ?? "publicVM"]
        self.coordinator = coordinator
        self.installation = installation
        self.settings = settings
        record("received", "pending")
    }

    private func milliseconds(_ start: TimeInterval, _ end: TimeInterval) -> String {
        String(Int((end - start) * 1000))
    }

    func launched(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        launchedAt = now
        record("launched", "pending", details: ["launchMS": milliseconds(received, now)],
               occurredAt: Date.now.addingTimeInterval(now - ProcessInfo.processInfo.systemUptime))
    }

    func workerObserved(at now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        workerAt = now
        record("workerObserved", "running", details: ["startupMS": milliseconds(received, now)],
               occurredAt: Date.now.addingTimeInterval(now - ProcessInfo.processInfo.systemUptime))
    }

    func withdrew() { withdrawalObserved = true }

    func listenerStopped(at time: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if exitedAt == nil { exitedAt = time }
    }

    func ended(failed: Bool, withdrawn: Bool, cancelled: Bool) {
        let now = exitedAt ?? ProcessInfo.processInfo.systemUptime
        exitedAt = now
        var details = ["elapsedMS": milliseconds(received, now), "workerObserved": String(workerAt != nil)]
        let status = exitStatus ?? guestStatus
        if status != nil || signal != nil {
            details["listenerMS"] = launchedAt.map { milliseconds($0, now) }
            if let workerAt, workerAt <= now { details["executionMS"] = milliseconds(workerAt, now) }
        }
        if source == .runner {
            details["process"] = "runsvc.sh"
            details["serviceExitStatus"] = exitStatus.map(String.init)
            details["serviceSignal"] = signal.map(String.init)
            details["listenerStatus"] = "unknown"
        } else {
            details["process"] = "Runner.Listener"
            details["exitStatus"] = exitStatus.map(String.init)
            details["signal"] = signal.map(String.init)
        }
        details["guestStatus"] = guestStatus.map(String.init)
        details["helperSignal"] = helperSignal.map(String.init)
        details["helperStatus"] = helperStatus.map(String.init)
        let confirmedExit = status == 0 && (source == .vm || workerAt != nil)
        let result: (String, String?)
        if (withdrawalObserved || withdrawn) && workerAt == nil { result = ("cancelled", "withdrawn") }
        else if cancelled { result = ("cancelled", "cancelled") }
        else if source == .vm && launchedAt != nil && !guestError && exitStatus == nil && signal == nil && guestStatus == nil {
            result = ("unknown", "guestStatusMissing")
        } else if guestError || signal != nil || (status ?? 0) != 0 || (failed && !confirmedExit) {
            result = ("failed", workerAt == nil ? "startupFailed" : source == .runner ? "serviceFailed" : "listenerFailed")
        } else if workerAt == nil { result = ("unknown", "workerNotObserved") }
        else if exitStatus == nil && guestStatus == nil { result = ("unknown", "listenerStatusMissing") }
        else { result = ("finished", nil) }
        let occurredAt = Date.now.addingTimeInterval(now - ProcessInfo.processInfo.systemUptime)
        record("listenerExit", result.0, reason: result.1, details: details, occurredAt: occurredAt)
    }

    func cleanedUp(confirmed: Bool = true) {
        let now = ProcessInfo.processInfo.systemUptime
        var details = [String: String]()
        details["cleanupMS"] = exitedAt.map { milliseconds($0, now) }
        let outcome = cleanupFailed ? "failed" : confirmed ? "succeeded" : "unknown"
        let reason = cleanupFailed ? "cleanupFailed" : confirmed ? nil : "cleanupUnconfirmed"
        record("cleanup", outcome, reason: reason, details: details)
    }

    private func record(_ stage: String, _ outcome: String, reason: String? = nil, details: [String: String] = [:],
                        occurredAt: Date = .now) {
        sequence += 1
        var values = fields.merging(details) { _, new in new }
        values["stage"] = stage
        values["sequence"] = String(sequence)
        let observation = AuditObservation(operation: dispatch, occurredAt: occurredAt, name: "runner." + stage, outcome: outcome, source: source,
                                           details: values, reason: reason, repository: repository)
        if let coordinator {
            do { try installation.auditQueue.enqueue(observation, for: coordinator) }
            catch {
                settings?.auditDeliveryError = true
                Logger(subsystem: "lynnpd.xcodehomerunner", category: "Audit").error("Could not queue a runner observation.")
            }
        } else if let settings {
            settings.audit.record(observation.event(from: nil, localName: settings.management.name))
        }
    }
}
