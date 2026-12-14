import Foundation

/// A submission, its dispatch and background cleanup can outlive one another.
/// The last owner ends the activity for this run.
@MainActor final class RunActivity {
    typealias Begin = @Sendable () -> () -> Void

    nonisolated static func begin() -> () -> Void {
        let token = ProcessInfo.processInfo.beginActivity(
            options: .idleSystemSleepDisabled, reason: "XcodeHomeRunner is handling a run."
        )
        return { ProcessInfo.processInfo.endActivity(token) }
    }

    private let end: () -> Void

    init(_ begin: Begin) { end = begin() }

    isolated deinit { end() }
}
