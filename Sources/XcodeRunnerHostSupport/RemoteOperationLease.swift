import Foundation
import Subprocess
import XcodeRunnerKit

private func inherit(_ descriptor: Int32, in actions: inout posix_spawn_file_actions_t?) throws {
    let code = posix_spawn_file_actions_addinherit_np(&actions, descriptor)
    guard code == 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(code)) }
}

extension PlatformOptions {
    package mutating func inheritHostDescriptors(_ descriptors: Int32?...) {
        preSpawnProcessConfigurator = { _, actions in
            for case let descriptor? in descriptors { try inherit(descriptor, in: &actions) }
        }
    }
}

extension Subprocess.Configuration {
    /// Only this launch can pass the slot. Keep it private again before streaming results or reporting failure.
    package nonisolated(nonsending) func run<Result, Input: InputProtocol, Output: OutputProtocol, Failure: ErrorOutputProtocol>(
        inheritingSlot slot: Int32?, input: Input, output: Output, error: Failure,
        body: (Execution<Input, Output, Failure>) async throws -> Result
    ) async throws -> ExecutionResult<Result, Output, Failure> {
        guard let slot else {
            return try await Subprocess.run(self, input: input, output: output, error: error, body: body)
        }
        var worker = self
        let prepare = platformOptions.preSpawnProcessConfigurator
        worker.platformOptions.preSpawnProcessConfigurator = { attributes, actions in
            try prepare?(&attributes, &actions)
            try inherit(slot, in: &actions)
            try HostExecutionPool.SlotInheritance.worker.apply(to: slot)
        }
        var started = false
        do {
            return try await Subprocess.run(worker, input: input, output: output, error: error) { execution in
                started = true
                try HostExecutionPool.SlotInheritance.localOnly.apply(to: slot)
                return try await body(execution)
            }
        } catch {
            if !started {
                do { try HostExecutionPool.SlotInheritance.localOnly.apply(to: slot) }
                catch let cleanup { throw HostExecutionCleanupFailure(operationError: error, cleanupError: cleanup) }
            }
            throw error
        }
    }
}
