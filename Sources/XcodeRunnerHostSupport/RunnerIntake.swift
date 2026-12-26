import Foundation
import XcodeRunnerKit

extension HostInstallation {
    package var intake: RunnerIntake { RunnerIntake(hostRoot: hostRoot) }

    package func isPaused() -> Bool { intake.isPaused }

    package func pausedWorkloads() -> Set<RunnerWorkload> { intake.pausedWorkloads }

    package func isPaused(for workload: RunnerWorkload) -> Bool { intake.isPaused(for: workload) }

    package func savePaused(_ isPaused: Bool) throws {
        try savePause(isPaused, at: intake.pausedRecord)
    }

    package func saveWorkloadPaused(_ isPaused: Bool, workload: RunnerWorkload) throws {
        try savePause(isPaused, at: intake.pausedRecord(for: workload))
    }

    private func savePause(_ isPaused: Bool, at pausedRecord: URL) throws {
        guard isPaused else {
            do { try FileManager.default.removeItem(at: pausedRecord) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return
        }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try Data().write(to: pausedRecord)
    }
}
