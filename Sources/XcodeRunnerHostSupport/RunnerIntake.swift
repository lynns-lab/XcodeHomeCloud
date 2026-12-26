import Foundation
import XcodeRunnerKit

extension HostInstallation {
    package var intake: RunnerIntake { RunnerIntake(hostRoot: hostRoot) }

    package func isPaused() -> Bool { intake.isPaused }
    package var savedPaused: Bool { intake.savedPaused }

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

    package var updatePauseRecord: URL { intake.updatePauseRecord }

    package func updatePauseID() throws -> UUID? {
        let data: Data
        do { data = try Data(contentsOf: updatePauseRecord) }
        catch CocoaError.fileReadNoSuchFile { return nil }
        guard let value = String(data: data, encoding: .utf8), let id = UUID(uuidString: value) else {
            throw ConfigurationError.hostUpdate("The host update pause record is unreadable. Inspect \(updatePauseRecord.path).")
        }
        return id
    }

    /// The local service serializes acquisition and release on its actor.
    package func pauseForUpdate(_ id: UUID) throws {
        if let owner = try updatePauseID() {
            guard owner == id else {
                throw ConfigurationError.hostUpdate("Another host update owns the execution pause. Finish or recover that update before starting a new one.")
            }
            return
        }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try Data(id.uuidString.utf8).write(to: updatePauseRecord, options: .atomic)
    }

    package func finishUpdate(_ id: UUID) throws {
        guard try updatePauseID() == id else { return }
        try FileManager.default.removeItem(at: updatePauseRecord)
    }
}
