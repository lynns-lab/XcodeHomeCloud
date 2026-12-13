import Darwin
import Foundation

package enum NativeFrameworks {
    private static let queue = DispatchQueue(label: "dev.lynnswap.NeoSimulator.native-frameworks")
    package static let coreSimulatorPath = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework"

    package static func loadCoreSimulator() async throws {
        guard let executable = Bundle(path: coreSimulatorPath)?.executablePath else {
            throw CocoaError(.executableNotLoadable)
        }
        try await load(executable)
    }

    package static func load(_ path: String) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            queue.async {
                // The prepared methods and Objective-C classes live for the life of this process.
                guard dlopen(path, RTLD_NOW | RTLD_LOCAL) != nil else {
                    let detail = dlerror().map { String(cString: $0) } ?? "Could not load \(path)"
                    continuation.resume(throwing: CocoaError(.executableNotLoadable, userInfo: [NSLocalizedDescriptionKey: detail]))
                    return
                }
                continuation.resume()
            }
        }
    }
}
