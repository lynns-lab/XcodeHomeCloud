import Foundation
import XcodeRunnerKit

extension HostInstallation {
    package var intake: RunnerIntake { RunnerIntake(hostRoot: hostRoot) }

    package func isPaused() -> Bool { intake.isPaused }

    package func savePaused(_ isPaused: Bool) throws {
        let pausedRecord = intake.pausedRecord
        guard isPaused else {
            do { try FileManager.default.removeItem(at: pausedRecord) }
            catch let error as CocoaError where error.code == .fileNoSuchFile { }
            return
        }
        try FileManager.default.createDirectory(at: hostRoot, withIntermediateDirectories: true)
        try Data().write(to: pausedRecord)
    }
}
