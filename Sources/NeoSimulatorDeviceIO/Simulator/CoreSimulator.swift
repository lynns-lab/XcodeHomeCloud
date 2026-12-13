import ABIBridge
import Foundation
import NeoSimulatorNative

/// Keep blocking service calls and the shared Objective-C contexts on one worker.
/// Callers receive only the values used to route jobs.
package final class CoreSimulatorInterface: @unchecked Sendable {
    @MainActor private static var preparation: Task<CoreSimulatorInterface, any Error>?

    @MainActor
    package static func load() async throws -> CoreSimulatorInterface {
        try Task.checkCancellation()
        if let preparation { return try await preparation.value }
        let task = Task {
            do {
                try await NativeFrameworks.loadCoreSimulator()
                return try await ABIRuntime.shared.prepare { try await CoreSimulatorInterface(runtime: $0) }
            } catch {
                preparation = nil
                throw error
            }
        }
        preparation = task
        return try await task.value
    }

    private let queue = DispatchQueue(label: "dev.lynnswap.NeoSimulator.runtime-catalog")
    private let serviceClass: AnyClass
    private let sharedContext: NativeObjCMethod<AnyObject, String>
    private let supportedRuntimes: NativeObjCMethod<[AnyObject]>
    private let runtimeIdentifier: NativeObjCMethod<String?>
    private let systemRuntime: NativeObjCMethod<AnyObject?, String>
    private let runtimeAvailable: NativeObjCMethod<Bool>
    private let runtimeVersion: NativeObjCMethod<String?>

    @MainActor
    private init(runtime: ABIRuntime) async throws {
        guard let service = NSClassFromString("SimServiceContext"), let simRuntime = NSClassFromString("SimRuntime") else {
            throw CocoaError(.executableNotLoadable)
        }
        serviceClass = service
        sharedContext = try await runtime.resolve(
            .objc(.method("sharedServiceContextForDeveloperDir:error:", as: ((String) throws -> AnyObject).self)),
            on: service, classMethod: true)
        supportedRuntimes = try await runtime.resolve(
            .objc(.method("supportedRuntimes", as: (() -> [AnyObject]).self)), on: service)
        systemRuntime = try await runtime.resolve(
            .objc(.method("_runtimeMatchingSystemPolicyForIdentifier:", as: ((String) -> AnyObject?).self)), on: service)
        runtimeIdentifier = try await runtime.resolve(
            .objc(.method("identifier", as: (() -> String?).self)), on: simRuntime)
        runtimeAvailable = try await runtime.resolve(
            .objc(.method("available", as: (() -> Bool).self)), on: simRuntime)
        runtimeVersion = try await runtime.resolve(
            .objc(.method("versionString", as: (() -> String?).self)), on: simRuntime)
    }

    package func availableRuntimes(in developerDirectory: String) async throws -> [(identifier: String, version: String)] {
        try Task.checkCancellation()
        return try await withCheckedThrowingContinuation { continuation in
            queue.async {
                continuation.resume(with: Result { try self.readCatalog(in: developerDirectory) })
            }
        }
    }

    private func readCatalog(in developerDirectory: String) throws -> [(identifier: String, version: String)] {
        // CoreSimulator also lists system runtimes for directories that cannot run simctl.
        guard XcodeInstallationInspector.hasTool("simctl", in: URL(filePath: developerDirectory)) else {
            throw CocoaError(.fileNoSuchFile, userInfo: [NSFilePathErrorKey: developerDirectory + "/usr/bin/simctl"])
        }
        let context = try unsafe sharedContext.unsafeInvoke(on: serviceClass as AnyObject, developerDirectory)
        var seen: Set<String> = []
        var result: [(String, String)] = []
        for runtime in try unsafe supportedRuntimes.unsafeInvoke(on: context) {
            // Several builds may share an identifier. Device creation uses the system's choice.
            guard let identifier = try unsafe runtimeIdentifier.unsafeInvoke(on: runtime),
                  seen.insert(identifier).inserted,
                  let selected = try unsafe systemRuntime.unsafeInvoke(on: context, identifier),
                  try unsafe runtimeAvailable.unsafeInvoke(on: selected),
                  let version = try unsafe runtimeVersion.unsafeInvoke(on: selected) else { continue }
            result.append((identifier, version))
        }
        return result
    }
}
