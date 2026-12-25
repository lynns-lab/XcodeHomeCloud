import Foundation
import ParameterStoreKit

extension HostInstallation {
    package var parameters: ParameterStore { ParameterStore(hostRoot: hostRoot) }

    package static func hostedConfiguration(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        overridesBuildService: Bool = false
    ) throws -> (storage: Storage, cacheStorage: Storage, poolDirectory: URL, buildServiceExecutableURL: URL?, developerDirectory: URL?, hostRoot: URL, jobOptions: ParameterStore.Snapshot, isWorkflow: Bool, usesPackageAccess: Bool)? {
        guard let hosted = try hostedLocations(environment) else { return nil }
        let storage = Storage(directory: hosted.storageDirectory, volumeUUID: environment["XCODE_RUNNER_HOST_STORAGE_UUID"])
        let cacheStorage = environment["XCODE_RUNNER_HOST_CACHE_STORAGE_DIRECTORY"].map {
            Storage(directory: URL(filePath: $0), volumeUUID: environment["XCODE_RUNNER_HOST_CACHE_STORAGE_UUID"])
        } ?? storage
        return (
            storage, cacheStorage,
            hosted.poolDirectory,
            // A managed job already inherited its service. Keep explicit workflow and CLI choices ahead of it.
            overridesBuildService || environment["XCODE_RUNNER_SWIFT_BUILD"] != nil ? nil : try buildServiceExecutableURL(hostRoot: hosted.hostRoot),
            try developerDirectory(hostRoot: hosted.hostRoot),
            hosted.hostRoot, try ParameterStore(hostRoot: hosted.hostRoot).read(),
            hosted.isWorkflow,
            FileManager.default.fileExists(atPath: hosted.hostRoot.appending(path: "github-packages.gitconfig").path)
        )
    }
}
