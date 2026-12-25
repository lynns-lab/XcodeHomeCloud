@testable import CompilerCacheKit
import Darwin
import Foundation
import ParameterStoreKit
import SQLite3
import Synchronization
import Testing
import XcodeRunnerHostProtocol
import XcodeRunnerKit
@testable import XcodeRunnerHostApp
@testable import XcodeRunnerHostSupport

struct HostInstallationTests {
    @Test func githubBuildsKeepTheWorkflowOutputAndCollectCacheNotesForOneJob() throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let tool = root.appending(component: "xcodebuild")
        try #"""
        #!/bin/bash
        [[ $name == project && $dir == source && $arg == option ]] || exit 2
        if [[ $XCODE_XCCONFIG_FILE == custom ]]; then
            [[ $# == 1 ]] || exit 1
            echo 'note: 1 hit / 1 cacheable task (100%)'
            exit 65
        fi
        [[ -f $XCODE_XCCONFIG_FILE ]] || exit 1
        if [[ $2 == -xcconfig ]]; then
            [[ $* != *COMPILATION_CACHE_ENABLE_PLUGIN* && $* != *COMPILATION_CACHE_REMOTE_SERVICE_PATH* ]] || exit 1
            exit 0
        fi
        if [[ $2 == "COMPILATION_CACHE_CAS_PATH = custom" ]]; then
            [[ $# == 2 && $(grep -c ENABLE_PLUGIN "$XCODE_XCCONFIG_FILE") == 0 ]] || exit 1
            exit 0
        fi
        [[ $2 == "COMPILATION_CACHE_CAS_PATH=$XCODE_RUNNER_JOB_CAS" ]] || exit 1
        [[ $3 == COMPILATION_CACHE_ENABLE_PLUGIN=YES && $4 == "COMPILATION_CACHE_REMOTE_SERVICE_PATH=$XCODE_RUNNER_CACHE_SOCKET" ]] || exit 1
        printf 'binary\0data\nnote: 0 hits / 2 cacheable tasks (0%%)\n'
        """#.write(to: tool, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let runner = root.appending(component: "Disk: CI")
        let job = try #require(GitHubBuildCache(runnerDirectory: runner))
        defer { try? FileManager.default.removeItem(at: URL(filePath: job.path)) }
        var environment = ["PATH": root.path + ":/usr/bin:/bin", "name": "project", "dir": "source", "arg": "option",
                           "SHELLOPTS": "errexit:nounset:pipefail"]
        job.configure(&environment, cache: root.appending(component: "My Cache"), socket: root.appending(component: "cache.sock"), swiftBatchCount: 10)
        let config = try #require(environment["XCODE_XCCONFIG_FILE"])
        var request = XcodeBuildRequest(source: .package(root), scheme: "Package", outputDirectory: root)
        #expect(GitHubBuildCache.managesCache(for: request, environment: environment))
        request.buildSettings["COMPILATION_CACHE_ENABLE_PLUGIN"] = "NO"
        #expect(!GitHubBuildCache.managesCache(for: request, environment: environment))
        request.buildSettings = [:]
        request.arguments = ["COMPILATION_CACHE_REMOTE_SERVICE_PATH = other"]
        #expect(!GitHubBuildCache.managesCache(for: request, environment: environment))
        request.arguments = []
        request.environment["XCODE_XCCONFIG_FILE"] = "custom"
        #expect(!GitHubBuildCache.managesCache(for: request, environment: environment))
        #expect(try String(contentsOfFile: config, encoding: .utf8).contains("OTHER_SWIFT_FLAGS = -driver-batch-count 10 $(inherited)"))
        func build(_ settings: [String] = []) throws -> (Int32, String) {
            let child = Process()
            let pipe = Pipe()
            child.executableURL = URL(filePath: "/usr/bin/env")
            child.arguments = ["xcodebuild", "build"] + settings
            child.environment = environment
            child.standardOutput = pipe
            try child.run()
            let output = try pipe.fileHandleForReading.readToEnd() ?? Data()
            child.waitUntilExit()
            return (child.terminationStatus, String(decoding: output, as: UTF8.self))
        }
        #expect(try build(["-xcconfig", "Custom.xcconfig"]) == (0, ""))
        #expect(try build(["COMPILATION_CACHE_CAS_PATH = custom"]) == (0, ""))
        #expect(!job.usedManagedCache)
        #expect(try build() == (0, "binary\0data\nnote: 0 hits / 2 cacheable tasks (0%)\n"))
        #expect(job.usedManagedCache)
        environment["XCODE_XCCONFIG_FILE"] = "custom"
        #expect(try build() == (65, "note: 1 hit / 1 cacheable task (100%)\n"))
        #expect(job.usage() == CompilationCacheUsage(hits: 1, cacheableTasks: 3))
        let previousTool = URL(filePath: job.path).appending(component: "previous-job")
        try Data().write(to: previousTool)
        let next = try #require(GitHubBuildCache(runnerDirectory: runner))
        #expect(!FileManager.default.fileExists(atPath: previousTool.path))
        #expect(next.usage() == nil)
        var withoutCache = ["PATH": root.path + ":/usr/bin:/bin", "name": "project", "dir": "source", "arg": "option"]
        next.configure(&withoutCache, cache: nil, socket: nil, swiftBatchCount: 10)
        #expect(environment["PATH"] == withoutCache["PATH"])
        let batching = try #require(withoutCache["XCODE_XCCONFIG_FILE"])
        #expect(batching != config)
        #expect(!next.usedManagedCache)
        #expect(try String(contentsOfFile: batching, encoding: .utf8) == "OTHER_SWIFT_FLAGS = -driver-batch-count 10 $(inherited)")
        environment = withoutCache
        environment["XCODE_XCCONFIG_FILE"] = "custom"
        #expect(try build().0 == 65)
        #expect(next.usage() == CompilationCacheUsage(hits: 1, cacheableTasks: 1))
        #expect(job.usage() == CompilationCacheUsage(hits: 1, cacheableTasks: 3))
    }

    @Test func compilerServiceRecognizesEmbeddedResultsAndRemoteReferences() throws {
        var object = CompilerObject()
        object.blob.data = Data("output".utf8)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        #expect(key.accepts(bytes))
        object.blob.filePath = "/private/tmp/output"
        let external = try object.serializedData()
        #expect(!CacheKey(.object, hashing: external).accepts(external))

        let action = CacheKey(.action, hashing: Data("input".utf8))
        var lookup = CompilerActionValue()
        var primary = CompilerActionResult()
        primary.primary.reference.id = key.digest
        lookup.entries = ["value": try primary.serializedData()]
        #expect(try action.references(in: lookup.serializedData()) == [key])
        #expect(try action.accepts(lookup.serializedData()))
        #expect(!action.accepts(Data([0xff])))
        primary.primary = .init()
        lookup.entries = ["value": try primary.serializedData()]
        #expect(try !action.accepts(lookup.serializedData()))
        primary.primary.embedded = Data()
        lookup.entries = ["value": try primary.serializedData()]
        #expect(try action.accepts(lookup.serializedData()))
        primary.primary.embedded = Data(repeating: 1, count: 28)
        let embedded = try primary.serializedData()
        #expect(embedded.count == 32)
        lookup.entries = ["value": embedded]
        #expect(try action.references(in: lookup.serializedData()).isEmpty)
        lookup.entries = ["value": key.digest]
        #expect(try action.references(in: lookup.serializedData()) == [key])
    }

    @Test(arguments: [("workflow_dispatch", false), ("pull_request", true), ("push", false), ("push", true)])
    func compilerServiceKeepsItsJobSocketLocal(event: String, writable: Bool) async throws {
        let directory = URL.temporaryDirectory.appending(component: UUID().uuidString)
        let job = CompilerJobSession { run in
            #expect(run == 42)
            if writable { return CompilerSession(read: { _ in nil }, submit: { _ in }) }
            return CompilerSession(read: { _ in nil }, submit: nil)
        }
        let service = try await CompilerService.start(root: directory, github: true) { await job.handle($0) }
        defer { withExtendedLifetime(service) {} }
        let attributes = try FileManager.default.attributesOfItem(atPath: service.socket.deletingLastPathComponent().path)
        #expect((attributes[.posixPermissions] as? NSNumber)?.intValue == 0o700)
        #expect(FileManager.default.isExecutableFile(atPath: service.startHook.path))
        #expect(FileManager.default.fileExists(atPath: service.socket.path))

        let hook = Process()
        hook.executableURL = service.startHook
        hook.environment = ["GITHUB_EVENT_NAME": event, "GITHUB_REF": event == "pull_request" ? "refs/pull/42/merge" : "refs/heads/main", "GITHUB_RUN_ID": "42"]
        try hook.run()
        hook.waitUntilExit()
        #expect(hook.terminationStatus == 0)
        let pickup = service.socket.deletingLastPathComponent().appending(component: "job")
        #expect(try String(contentsOf: pickup, encoding: .utf8) == (event == "push" ? "42 branch" : event == "pull_request" ? "42 review" : "42 read"))
        let warm = try await CompilerService.warmCache(at: service.socket.path)
        #expect(warm == (writable ? pickup.deletingLastPathComponent().appending(component: "warm").path : nil))
        await job.finish()
    }

    @Test func sharedCompilerCacheIsolatesOwnersRepositoriesAndVisibility() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let storage = try installation.initializeStorage(at: root.appending(path: "Job data"))
        let store = CompilerStore(storage: storage) { _ in CacheVolume(available: 30_000_000_000, total: 100_000_000_000) }
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: true)
        var object = CompilerObject()
        object.blob.data = Data("compiler result".utf8)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        let action = CacheKey(.action, hashing: Data("inputs".utf8))
        var output = CompilerActionResult.Output()
        output.reference.id = key.digest
        var result = CompilerActionResult()
        result.outputs = [output]
        var lookup = CompilerActionValue()
        lookup.entries = ["value": try result.serializedData()]
        let value = try lookup.serializedData()
        let manifest: Set<CacheKey> = [key, action]
        #expect(try await store.missing(manifest, in: scope) == manifest)
        #expect(try await store.commit([:], jobs: [manifest], in: scope) == 1)
        var parent = object
        var reference = CompilerBlob()
        reference.data = key.digest
        parent.references = [reference]
        let parentData = try parent.serializedData()
        let parentKey = CacheKey(.object, hashing: parentData)
        await #expect(throws: (any Error).self) {
            try await store.commit([parentKey: parentData], expecting: [parentKey], in: scope)
        }
        #expect(try await store.read(parentKey, in: scope) == nil)
        await #expect(throws: (any Error).self) {
            try await store.commit([action: value], expecting: [action], in: scope)
        }
        #expect(try await store.read(action, in: scope) == nil)
        let review = CompilerReview(run: 47, attempt: 1, number: 2, head: "current", branch: "development")
        let unrelated = CompilerReview(run: 47, attempt: 2, number: 2, head: "current", branch: "development")
        try await store.commit([key: bytes], expecting: [key], in: scope, review: review)
        try await store.commit([action: value], expecting: [action], in: scope, review: review)
        await #expect(throws: (any Error).self) {
            try await store.commit([action: value], expecting: [action], in: scope, review: unrelated)
        }
        let reopened = CompilerStore(storage: storage) { _ in CacheVolume(available: 30_000_000_000, total: 100_000_000_000) }
        #expect(try await reopened.reviews(in: scope) == [review])
        #expect(try await reopened.missing(manifest, in: scope) == manifest)
        #expect(try await reopened.missing(manifest, in: scope, review: review).isEmpty)
        #expect(try await reopened.missing(manifest, in: scope, review: unrelated) == manifest)
        #expect(try await reopened.read(action, in: scope) == nil)
        #expect(try await reopened.read(key, in: scope) == nil)
        let full = CompilerStore(storage: storage) { _ in CacheVolume(available: 0, total: 100_000_000_000) }
        await #expect(throws: POSIXError(.ENOSPC)) { try await full.finish(review, in: scope, publish: true) }
        #expect(try await reopened.reviews(in: scope) == [review])
        try await full.finish(review, in: scope, publish: false)
        #expect(try await store.reviews(in: scope).isEmpty)
        #expect(try await store.missing(manifest, in: scope) == manifest)
        let invalid = CacheKey(.action, hashing: Data("incomplete".utf8))
        let skipped = try await store.commit([invalid: Data([1]), action: value, key: bytes], jobs: [[invalid], manifest], in: scope)
        #expect(skipped == 1)
        #expect(try await store.read(invalid, in: scope) == nil)
        #expect(try await store.missing(manifest, in: scope).isEmpty)
        #expect(try await store.commit([:], jobs: [manifest], in: scope) == 0)
        #expect(try await CompilerStore(storage: storage).read(key, in: scope) == bytes)
        let pairing = UUID()
        let first = store.publicReader(in: scope, from: pairing) { key, _ in try await store.read(key, in: scope) }
        #expect(try await first(action) == value)
        // A job can finish before it reads the output. An incomplete copy must take the new action.
        var embedded = CompilerActionResult()
        embedded.primary.embedded = bytes
        var update = CompilerActionValue()
        update.entries = ["value": try embedded.serializedData()]
        let replacement = try update.serializedData()
        let concurrent = CacheKey(.action, hashing: Data("concurrent".utf8))
        try await store.commit([concurrent: value], expecting: [concurrent], in: scope, review: review)
        try await store.commit([concurrent: replacement], expecting: [concurrent], in: scope, review: unrelated)
        try await store.finish(unrelated, in: scope, publish: true)
        #expect(try await store.read(concurrent, in: scope) == replacement)
        try await store.finish(review, in: scope, publish: true)
        #expect(try await store.read(concurrent, in: scope) == replacement)
        try await store.commit([concurrent: value], expecting: [concurrent], in: scope)
        #expect(try await store.read(concurrent, in: scope) == replacement)

        let refetch = store.publicReader(in: scope, from: pairing) { _, _ in replacement }
        #expect(try await refetch(action) == replacement)
        #expect(try await first(key) == bytes)
        let second = CompilerStore(storage: storage).publicReader(in: scope, from: pairing) { _, _ in throw POSIXError(.ENOTCONN) }
        // A guest can ask for the action and an output in the same exchange.
        async let localAction = second(action)
        async let localOutput = second(key)
        let (cachedAction, cachedOutput) = try await (localAction, localOutput)
        #expect(cachedAction == replacement)
        #expect(cachedOutput == bytes)

        // A warm-up must see the coordinator's current action and any missing outputs.
        let warm = store.publicReader(in: scope, from: pairing, canContribute: true) { requested, copy in
            #expect(copy == (requested == key ? bytes : nil))
            return requested == action ? value : nil
        }
        #expect(try await warm(key) == nil)
        #expect(try await warm(action) == value)
        #expect(try await second(action) == value)

        // Admission consumed the time reserved for local I/O.
        let late = try await CompilerStore.$lookupStartedAt.withValue(.now - .seconds(4)) {
            let lookup = store.publicReader(in: scope, from: pairing) { _, _ in nil }
            return try await lookup(key)
        }
        #expect(late == nil)
        let otherMac = UUID()
        let newPairing = store.publicReader(in: scope, from: otherMac) { _, _ in nil }
        #expect(try await newPairing(action) == nil)
        // A late reply can still be saved for the next guest.
        let slow = store.publicReader(in: scope, from: otherMac) { _, _ in bytes }
        _ = try await CompilerStore.$lookupStartedAt.withValue(.now - .seconds(1)) { try await slow(key) }
        #expect(try await newPairing(key) == bytes)
        let other = CompilerScope(repository: 3, owner: 2, isPublic: false)
        for isolated in [other, .init(repository: 5, owner: 2, isPublic: true), .init(repository: 3, owner: 4, isPublic: true)] {
            #expect(try await store.read(action, in: isolated) == nil)
            let lookup = store.publicReader(in: isolated, from: pairing) { _, _ in nil }
            #expect(try await lookup(action) == nil)
        }
        #expect(try await store.read(action, in: scope) == value)
        try FileManager.default.moveItem(at: storage.directory, to: root.appending(component: "Moved"))
        await #expect(throws: (any Error).self) {
            try await store.commit([key: bytes], expecting: [key], in: scope)
        }
        #expect(!FileManager.default.fileExists(atPath: storage.directory.path))
    }

    @Test func publicRunnerCopiesOnlyCoordinatorResultsAndReclaimsThemIndependently() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try HostInstallation(homeDirectory: root.appending(path: "Home"))
            .initializeStorage(at: root.appending(path: "Jobs"))
        let space = Mutex<Int64>(40_000_000_000)
        let store = CompilerStore(storage: storage) { _ in CacheVolume(available: space.withLock { $0 }, total: 100_000_000_000) }
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: true)
        let pairing = UUID()
        var object = CompilerObject()
        object.blob.data = Data("verified".utf8)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        let reader = store.publicReader(in: scope, from: pairing) { _, _ in bytes }
        let session = CompilerSession(read: reader, submit: nil)
        object.blob.data = Data("job output".utf8)
        let jobBytes = try object.serializedData()
        let unverified = CacheKey(.object, hashing: jobBytes)
        _ = await session.handle(.stage(unverified, jobBytes))
        #expect(await session.handle(.read(unverified)) == nil)
        #expect(await session.handle(.read(key)) == bytes)
        await session.finish()
        #expect(try await store.read(key, in: scope) == nil)
        try await store.commit([key: bytes], expecting: [key], in: scope)
        let folder = storage.compilationCacheDirectory.appending(path: "Shared/Public")
        let name = "\(pairing.uuidString).\(scope.filename)"
        let backup = folder.appending(component: "." + name)
        try FileManager.default.copyItem(at: folder.appending(component: name), to: backup)
        space.withLock { $0 = RunnerStorageSample.lowSpaceBytes - 1 }
        try await store.cleanIfNeeded(at: Date().addingTimeInterval(86_401), copiesOnly: true)
        #expect(FileManager.default.fileExists(atPath: backup.path))
        #expect(try await store.read(key, in: scope) == bytes)
        let miss = store.publicReader(in: scope, from: pairing) { _, _ in nil }
        #expect(try await miss(key) == nil)
        #expect(try await miss(unverified) == nil)
        #expect(try await reader(key) == bytes)
        #expect(try await miss(key) == nil)

        // Standalone public jobs can precede the selection of a native cache directory.
        let previous = CompilerStore(storage: .init(directory: root)) { _ in
            CacheVolume(available: 40_000_000_000, total: 100_000_000_000)
        }
        let standalone = previous.publicReader(in: scope, from: pairing) { _, _ in bytes }
        #expect(try await standalone(key) == bytes)
        let earlier = root.appending(path: "CompilationCache/Shared/Public/\(pairing.uuidString).\(scope.filename)")
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: earlier.path)
        let selected = CompilerStore(storage: storage) { _ in
            let free: Int64 = FileManager.default.fileExists(atPath: earlier.path) ? 40_000_000_000 : 50_000_000_000
            return CacheVolume(available: free, total: 100_000_000_000)
        }
        let fetch = selected.publicReader(in: scope, from: pairing) { _, _ in bytes }
        #expect(try await fetch(key) == bytes)
        try await selected.cleanIfNeeded(at: Date().addingTimeInterval(86_401), continuing: true,
                                         copiesOnly: true, standalone: .init(directory: root))
        #expect(try await previous.read(key, in: scope, from: pairing) == nil)
        #expect(try await selected.read(key, in: scope, from: pairing) == bytes)
    }

    @Test(.timeLimit(.minutes(1))) func publishingDoesNotBlockAnotherRepository() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try HostInstallation(homeDirectory: root.appending(path: "Home"))
            .initializeStorage(at: root.appending(path: "Jobs"))
        let available = CacheVolume(available: 40_000_000_000, total: 100_000_000_000)
        let setup = CompilerStore(storage: storage) { _ in available }
        let source = CompilerScope(repository: 3, owner: 2, isPublic: true)
        let other = CompilerScope(repository: 4, owner: 2, isPublic: true)
        let review = CompilerReview(run: 8, attempt: 1, number: 5, head: "current", branch: "main")
        var object = CompilerObject()
        object.blob.data = Data("output".utf8)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        try await setup.commit([key: bytes], expecting: [key], in: source, review: review)
        try await setup.commit([key: bytes], expecting: [key], in: other)

        let saving = AsyncStream<Void>.makeStream()
        let stalled = DispatchGroup()
        stalled.enter()
        let store = CompilerStore(storage: storage) { _ in
            saving.continuation.finish()
            if stalled.wait(timeout: .now() + 5) == .timedOut {
                Issue.record("The other repository waited for publication.")
            }
            return available
        }
        async let published: Void = store.finish(review, in: source, publish: true)
        do {
            defer { stalled.leave() }
            for await _ in saving.stream {}
            guard case .data(let value) = try await store.readForRunner(key, in: other, hasObject: false) else {
                Issue.record("Missing compiler result on the other repository.")
                return
            }
            #expect(value?.bytes == bytes)
        }
        try await published
        await #expect(throws: HostLinkError.rejected) {
            _ = try await store.commit([key: bytes], jobs: [[key]], in: source, authorized: { false })
        }
        #expect(try await store.read(key, in: source) == bytes)
        #expect(try await store.missing([key], in: source).isEmpty)
        let late = CompilerStore(storage: storage) { _ in available }
        var extra = CompilerObject()
        extra.blob.data = Data(repeating: 1, count: 1024 * 1024)
        let data = try extra.serializedData()
        let otherKey = CacheKey(.object, hashing: data)
        try await late.commit([otherKey: data], expecting: [otherKey], in: source, review: review)
        #expect(try await store.read(otherKey, in: source) == nil)
        #expect(try await store.reviews(in: source) == [review])
        let file = storage.compilationCacheDirectory.appending(path: "Shared/Public").appending(component: source.filename)
        func size() throws -> Int {
            let attributes = try FileManager.default.attributesOfItem(atPath: file.path)
            return try #require(attributes[.size] as? NSNumber).intValue
        }
        let stagedSize = try size()
        let current = Mutex(true)
        let changing = CompilerStore(storage: storage) { _ in
            current.withLock { $0 = false }
            return available
        }
        await #expect(throws: HostLinkError.rejected) {
            try await changing.finish(review, in: source, publish: true) { current.withLock { $0 } }
        }
        #expect(try await store.read(otherKey, in: source) == nil)
        #expect(try await late.reviews(in: source) == [review])
        try await late.finish(review, in: source, publish: false)
        #expect(try size() < stagedSize)
        #expect(try await store.read(key, in: source) == bytes)

        let second = CompilerReview(run: 9, attempt: 1, number: 6, head: "other", branch: "main")
        try await late.commit([otherKey: data], expecting: [otherKey], in: source, review: review)
        try await late.commit([otherKey: data], expecting: [otherKey], in: source, review: second)
        try await late.finish(second, in: source, publish: true)
        let duplicateSize = try size()
        try await late.finish(review, in: source, publish: true)
        #expect(try size() < duplicateSize)
        #expect(try await store.read(otherKey, in: source) == data)
    }

    @Test(.timeLimit(.minutes(1))) func aStalledPublicCacheDiskDoesNotBlockCoordinatorHits() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let storage = try HostInstallation(homeDirectory: root.appending(path: "Home"))
            .initializeStorage(at: root.appending(path: "Jobs"))
        let saving = AsyncStream<Void>.makeStream()
        let stalled = DispatchGroup()
        stalled.enter()
        let store = CompilerStore(storage: storage) { _ in
            saving.continuation.finish()
            if stalled.wait(timeout: .now() + 5) == .timedOut {
                Issue.record("The guest waited for a stalled disk instead of using the coordinator reply.")
            }
            return CacheVolume(available: 40_000_000_000, total: 100_000_000_000)
        }
        let scope = CompilerScope(repository: 3, owner: 2, isPublic: true)
        var object = CompilerObject()
        object.blob.data = Data("from the coordinator".utf8)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        let pairing = UUID()
        let lookup = store.publicReader(in: scope, from: pairing) { _, _ in bytes }
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            defer { stalled.leave() }
            // The first save holds the store actor. The next read must still reach the coordinator.
            let first = Task { try await lookup(key) }
            for await _ in saving.stream {}
            clock.advance(by: CompilerStore.diskTimeout)
            let result = try await first.value
            #expect(result == bytes)
            #expect(try await lookup(key) == bytes)
            let maintenance = Task {
                try await store.onDisk { try $0.cleanIfNeeded(copiesOnly: true) }
            }
            maintenance.cancel()
            await #expect(throws: CancellationError.self) { try await maintenance.value }
        }
        _ = try await store.read(key, in: scope, from: pairing)
        #expect(try await lookup(key) == bytes)
        let next = store.publicReader(in: scope, from: pairing) { _, _ in nil }
        #expect(try await next(key) == bytes)
    }

    @Test(arguments: [RunnerStorageSample.lowSpaceBytes - 1, Int64(29_999_999_999), Int64(40_000_000_000)])
    func lowSpaceReclaimsOnlyOldSharedRepositoriesUntilSpaceRecovers(available: Int64) async throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let storage = try HostInstallation(homeDirectory: root.appending(path: "Home"))
            .initializeStorage(at: root.appending(path: "Jobs"))
        let old = CompilerScope(repository: 1, owner: 2, isPublic: true)
        let recent = CompilerScope(repository: 1, owner: 2, isPublic: false)
        let directory = storage.compilationCacheDirectory
        let oldDatabase = directory.appending(path: "Shared/Public/\(old.filename)")
        let local = directory.appending(component: "1")
        let low = Mutex(false)
        let store = CompilerStore(storage: storage) { _ in
            let underPressure = low.withLock { $0 } && FileManager.default.fileExists(atPath: oldDatabase.path)
            if available < RunnerStorageSample.lowSpaceBytes {
                return CacheVolume(available: underPressure ? available : RunnerStorageSample.lowSpaceBytes, total: 40_000_000_000)
            }
            return CacheVolume(available: underPressure ? available : 50_000_000_000, total: 100_000_000_000)
        }
        var object = CompilerObject()
        object.blob.data = Data("compiler output".utf8)
        let data = try object.serializedData()
        let key = CacheKey(.object, hashing: data)
        for scope in [old, recent] {
            try await store.commit([key: data], expecting: [key], in: scope)
        }
        try files.createDirectory(at: local, withIntermediateDirectories: true)
        let unrelated = oldDatabase.deletingLastPathComponent().appending(component: "3-4.sqlite")
        try Data("unrelated".utf8).write(to: unrelated)
        try await store.cleanIfNeeded()
        #expect(try await store.read(key, in: old) == data)
        #expect(try await store.read(key, in: recent) == data)
        low.withLock { $0 = true }
        if available < RunnerStorageSample.lowSpaceBytes {
            await #expect(throws: POSIXError.self) { try await store.missing([key], in: recent) }
            await #expect(throws: POSIXError.self) {
                try await store.commit([key: data], expecting: [key], in: recent)
            }
        } else {
            #expect(try await store.missing([key], in: recent).isEmpty)
        }
        try await store.cleanIfNeeded()
        #expect(files.fileExists(atPath: oldDatabase.path))
        try await store.cleanIfNeeded(at: Date().addingTimeInterval(86_390), continuing: true)
        #expect(files.fileExists(atPath: oldDatabase.path))
        let next = Date().addingTimeInterval(86_401)
        try await store.cleanIfNeeded(at: next)
        if available == 40_000_000_000 {
            #expect(files.fileExists(atPath: oldDatabase.path))
            try await store.cleanIfNeeded(at: next, continuing: true)
        }
        #expect(try await store.read(key, in: old) == nil)
        #expect(try await store.read(key, in: recent) == data)
        #expect(files.fileExists(atPath: local.path))
        #expect(try Data(contentsOf: unrelated) == Data("unrelated".utf8))
        try await store.commit([key: data], expecting: [key], in: old)
        #expect(try await store.read(key, in: old) == data)
    }

    @Test func linkedCacheRootsCanRepairAnInvalidObject() async throws {
        let root = URL.temporaryDirectory.appending(component: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let storage = try installation.initializeStorage(at: root.appending(path: "Jobs"))
        let cache = root.appending(component: "Cache")
        try files.createDirectory(at: cache, withIntermediateDirectories: true)
        if files.fileExists(atPath: storage.compilationCacheDirectory.path) {
            try files.removeItem(at: storage.compilationCacheDirectory)
        }
        try files.createSymbolicLink(at: storage.compilationCacheDirectory, withDestinationURL: cache)
        let store = CompilerStore(storage: storage) { _ in CacheVolume(available: 30_000_000_000, total: 100_000_000_000) }
        let scope = CompilerScope(repository: 1, owner: 2, isPublic: true)
        var object = CompilerObject()
        object.blob.data = Data("object".utf8)
        let data = try object.serializedData()
        let key = CacheKey(.object, hashing: data)
        let action = CacheKey(.action, hashing: data)
        var lookup = CompilerActionValue()
        lookup.entries = ["value": key.digest]
        try await store.commit([key: data, action: try lookup.serializedData()], expecting: [key, action], in: scope)
        let pairing = UUID()
        let copy = store.publicReader(in: scope, from: pairing) { key, _ in try await store.read(key, in: scope) }
        #expect(try await copy(key) == data)
        let actionValue = try lookup.serializedData()
        #expect(try await copy(action) == actionValue)
        var connection: OpaquePointer?
        let local = cache.appending(path: "Shared/Public/\(pairing.uuidString).\(scope.filename)")
        try #require(sqlite3_open(local.path, &connection) == SQLITE_OK)
        // Still valid protobuf, but the object no longer matches the action's output ID.
        object.blob.data = Data("changed".utf8)
        let payload = try object.serializedData().map { String(format: "%02x", $0) }.joined()
        try #require(sqlite3_exec(connection, "UPDATE entries SET payload=X'\(payload)' WHERE kind=1", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(connection)
        let withoutUpstream = store.publicReader(in: scope, from: pairing) { _, _ in nil }
        #expect(try await withoutUpstream(action) == nil)
        let database = cache.appending(path: "Shared/Public/\(scope.filename)")
        try #require(sqlite3_open(database.path, &connection) == SQLITE_OK)
        try #require(sqlite3_exec(connection, "UPDATE entries SET payload=X'01' WHERE kind=1", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(connection)
        #expect(try await store.read(key, in: scope) == nil)
        #expect(try await store.read(action, in: scope) == nil)
        #expect(try await store.missing([key, action], in: scope) == [key, action])
        try await store.commit([key: data], expecting: [key], in: scope)
        #expect(try await store.read(key, in: scope) == data)
        // Locate the entries B-tree without assuming where SQLite places its pointer map.
        func tableOffset() throws -> UInt64 {
            var databaseHandle: OpaquePointer?
            try #require(sqlite3_open_v2(database.path, &databaseHandle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
            defer { sqlite3_close(databaseHandle) }
            let sql = "SELECT (rootpage-1)*page_size FROM sqlite_schema, pragma_page_size WHERE name='entries'"
            var query: OpaquePointer?
            try #require(sqlite3_prepare_v2(databaseHandle, sql, -1, &query, nil) == SQLITE_OK)
            defer { sqlite3_finalize(query) }
            try #require(sqlite3_step(query) == SQLITE_ROW)
            return try #require(UInt64(exactly: sqlite3_column_int64(query, 0)))
        }
        let offset = try tableOffset()
        let handle = try FileHandle(forWritingTo: database)
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: Data([0xff]))
        try handle.close()
        #expect(try await store.read(key, in: scope) == nil)
        try await store.commit([key: data], expecting: [key], in: scope)
        #expect(try await store.read(key, in: scope) == data)
    }

    @Test func compilerOffersStayWithinTheReceiversLimitsWhileAnotherUploadIsInFlight() {
        let job = CompilerJobID(run: 1, runner: 2, name: "runner")
        let manifest = CompilerManifest(job: job, keys: [CacheKey(.action, hashing: Data("task".utf8))])
        let waiting = Array(repeating: manifest, count: 64)
        #expect(CompilerManifest.fits(waiting))
        #expect(!CompilerManifest.fits([manifest, manifest], adding: CacheKey.maxEntries - 1))
        #expect(!CompilerManifest.fits(waiting, adding: 1))
        #expect(!CompilerManifest.fits([manifest], adding: CacheKey.maxEntries))
        #expect(CompilerManifest.fits([], adding: CacheKey.maxEntries))
    }

    @Test func compilerBufferCountsConcurrentAndInFlightPayloadsOnlyOnce() throws {
        let key = CacheKey(.action, hashing: Data("key".utf8))
        let value = Data("result".utf8)
        let buffer = CompilerBuffer(capacity: key.digest.count + value.count)
        do {
            let first = try #require(buffer.reserve(key, value))
            let second = try #require(buffer.reserve(key, value))
            var batch = SharedCompilerCache.Batch(coordinator: nil, scope: .init(repository: 1, owner: 2, isPublic: true))
            let a = CompilerJobID(run: 1, runner: 1, name: "first")
            let b = CompilerJobID(run: 2, runner: 2, name: "second")
            let accepted = batch.append(.init(entries: [key: first]), from: a, limit: first.size)
            let reused = batch.append(.init(entries: [key: second]), from: b, limit: first.size)
            #expect(accepted && reused)
            #expect(batch.manifests.map(\.job) == [a, b])
            #expect(batch.bytes == first.size)
            withExtendedLifetime((first, second)) {
                #expect(!first.reused && second.reused)
                #expect(buffer.canReserve(key, value))
                #expect(!buffer.canReserve(key, Data("new".utf8)))
                #expect(buffer.reserve(key, Data("new".utf8)) == nil)
            }
        }
        #expect(buffer.canReserve(key, Data("new".utf8)))
    }

    @Test func aFullTemporaryVolumeDoesNotBlockReuseOrRetryEverySave() throws {
        let writes = Mutex(0)
        let buffer = CompilerBuffer(memoryLimit: 0) { data in
            let attempt = writes.withLock { $0 += 1; return $0 }
            if attempt == 2 { throw POSIXError(.ENOSPC) }
            return data
        }
        let now = ContinuousClock.now
        let data = Data("result".utf8)
        let first = CacheKey(.action, hashing: Data("first".utf8))
        let second = CacheKey(.action, hashing: Data("second".utf8))
        let saved = try #require(buffer.reserve(first, data, now: now))
        withExtendedLifetime(saved) {
            #expect(buffer.reserve(second, data, now: now) == nil)
            #expect(buffer.reserve(first, data, now: now)?.reused == true)
            #expect(buffer.reserve(second, data, now: now) == nil)
            #expect(buffer.reserve(second, data, now: now + .seconds(1))?.data == data)
            #expect(writes.withLock { $0 } == 3)
        }
    }

    @Test func compilerOffersKeepOutputsWithTheirFirstActionAcrossBatches() async throws {
        var object = CompilerObject()
        object.blob.data = Data(repeating: 7, count: 4096)
        let bytes = try object.serializedData()
        let key = CacheKey(.object, hashing: bytes)
        var lookup = CompilerActionValue()
        lookup.entries = ["value": key.digest]
        let action = try lookup.serializedData()
        let first = CacheKey(.action, hashing: Data("first".utf8))
        let second = CacheKey(.action, hashing: Data("second".utf8))
        object.blob.data = Data(repeating: 8, count: 4096)
        let extra = try object.serializedData()
        let other = CacheKey(.object, hashing: extra)
        var result = CompilerActionResult()
        result.primary.reference.id = key.digest
        var output = CompilerActionResult.Output()
        output.reference.id = other.digest
        result.outputs = [output]
        lookup.entries = ["value": try result.serializedData()]
        let combined = try lookup.serializedData()
        let limit = extra.count + combined.count + 2 * key.digest.count
        let buffer = CompilerBuffer(capacity: 3 * limit, batchLimit: limit)
        let uploads = Mutex<[[CacheKey: Data]]>([])
        let job = CompilerSession(buffer: buffer, read: { _ in nil }) { offer in
            let manifest = CompilerManifest(job: CompilerJobID(run: 1, runner: 7, name: "test"),
                                            keys: Set(offer.entries.keys), soleConsumers: offer.soleConsumers)
            if offer.entries[first] != nil {
                // Both actions use this object. The first is cached, the next batch still needs it.
                #expect(manifest.requested(from: [key]) == [key])
            } else {
                #expect(manifest.requested(from: [other]).isEmpty)
                #expect(manifest.requested(from: [second, other]) == [second, other])
            }
            uploads.withLock { $0.append(offer.entries.mapValues(\.data)) }
        }
        _ = await job.handle(.stage(key, bytes))
        _ = await job.handle(.stage(other, extra))
        // The first attempt cannot fit both outputs in a single offer.
        _ = await job.handle(.stage(CacheKey(.action, hashing: Data("oversized".utf8)), combined))
        _ = await job.handle(.stage(first, action))
        _ = await job.handle(.stage(second, combined))

        // A rejected action must not make the second output look shared.
        object.blob.data.append(0)
        let larger = try object.serializedData()
        let third = CacheKey(.object, hashing: larger)
        result.primary.reference.id = third.digest
        lookup.entries = ["value": try result.serializedData()]
        _ = await job.handle(.stage(third, larger))
        _ = await job.handle(.stage(CacheKey(.action, hashing: Data("late".utf8)), try lookup.serializedData()))
        #expect(uploads.withLock { $0.isEmpty })
        await job.finish()
        #expect(uploads.withLock { $0 } == [[key: bytes, first: action], [other: extra, second: combined]])
        #expect(buffer.canReserve(key, Data(repeating: 0, count: limit)))
    }

    @Test(.timeLimit(.minutes(1))) func concurrentCompilerReadsUseTheSameGitHubCheck() async throws {
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let job = CompilerJobSession { _ in
            for await _ in waiting {}
            return CompilerSession(read: { $0.digest }, submit: nil)
        }
        let first = CacheKey(.action, hashing: Data("first".utf8))
        let next = CacheKey(.action, hashing: Data("next".utf8))
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            let a = Task { await job.handle(CacheMessage(.read(first), runID: 1)) }
            try await clock.waitForTimer(after: CompilerStore.lookupTimeout)
            clock.advance(by: .milliseconds(1))
            let b = Task { await job.handle(CacheMessage(.read(next), runID: 1)) }
            try await clock.waitForCurrentTimeRead()
            release.finish()
            #expect(await a.value == first.digest)
            #expect(await b.value == next.digest)
            #expect(await !job.acceptsWrites)
            await job.finish()
        }
    }

    @Test(.timeLimit(.minutes(1)), arguments: [false, true])
    func aStalledReadDisablesTheCacheOnlyAfterAFullTransferWindow(lateAdmission: Bool) async throws {
        let clock = ManualClock()
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let slow = CacheKey(.action, hashing: Data("slow".utf8))
        let next = CacheKey(.action, hashing: Data("next".utf8))
        let job = CompilerJobSession { _ in
            for await _ in waiting {}
            return CompilerSession(read: { key in
                if key == slow { try await clock.sleep(for: CompilerStore.lookupTimeout + .seconds(1)) }
                return key.digest
            }, submit: { _ in })
        }
        try await HostLink.$clock.withValue(clock) {
            let check = Task { await job.handle(CacheMessage(.checkAccess, runID: 1)) }
            try await clock.waitForTimer(after: CompilerStore.lookupTimeout)
            let remaining = lateAdmission ? Duration.milliseconds(50) : CompilerStore.lookupTimeout
            clock.advance(by: CompilerStore.lookupTimeout - remaining)
            let read = Task { await job.handle(CacheMessage(.read(slow), runID: 1)) }
            try await clock.waitForTimer(after: remaining, count: 2)
            release.finish()
            #expect(await check.value != nil)
            try await clock.waitForTimer(after: CompilerStore.lookupTimeout + .seconds(1))
            clock.advance(by: remaining)
            #expect(await read.value == nil)
            #expect(await job.handle(CacheMessage(.read(next), runID: 1)) == (lateAdmission ? next.digest : nil))
            #expect(await job.acceptsWrites == lateAdmission)
            await job.finish()
        }
    }

    @Test(.timeLimit(.minutes(1))) func aReadBehindOtherResultsKeepsTheCompilerSession() async throws {
        let clock = ManualClock()
        let slow = CacheKey(.action, hashing: Data("slow".utf8))
        let fast = CacheKey(.action, hashing: Data("fast".utf8))
        let job = CompilerJobSession { _ in
            CompilerSession(read: { key in
                if key == slow { try await clock.sleep(for: CompilerStore.lookupTimeout + .seconds(1)) }
                return key.digest
            }, submit: { _ in })
        }
        try await HostLink.$clock.withValue(clock) {
            let blocked = Task { await job.handle(CacheMessage(.read(slow), runID: 1)) }
            try await clock.waitForTimer(after: CompilerStore.lookupTimeout + .seconds(1))
            clock.advance(by: CompilerStore.coordinatorTimeout)
            #expect(await job.handle(CacheMessage(.read(fast), runID: 1)) == fast.digest)
            clock.advance(by: CompilerStore.lookupTimeout - CompilerStore.coordinatorTimeout)
            #expect(await blocked.value == nil)
            #expect(await job.acceptsWrites)
            #expect(await job.handle(CacheMessage(.read(fast), runID: 1)) == fast.digest)
            await job.finish()
        }
    }

    @Test(.timeLimit(.minutes(1))) func slowGitHubAdmissionOnlyMissesLookupsWhilePending() async throws {
        let (waiting, release) = AsyncStream<Void>.makeStream()
        defer { release.finish() }
        let value = Data("result".utf8)
        let message = CacheMessage(.read(CacheKey(.action, hashing: value)), runID: 1)
        let job = CompilerJobSession { _ in
            for await _ in waiting { }
            return CompilerSession(read: { _ in value }, submit: { _ in })
        }
        let clock = ManualClock()
        try await HostLink.$clock.withValue(clock) {
            let first = Task { await job.handle(message) }
            try await clock.waitForTimer(after: CompilerStore.lookupTimeout)
            clock.advance(by: .seconds(1))
            let concurrent = Task { await job.handle(message) }
            try await clock.waitForCurrentTimeRead()
            clock.advance(by: CompilerStore.lookupTimeout - .seconds(1))
            #expect(await first.value == nil)
            #expect(await concurrent.value == nil)
            try #require(await job.available)
            #expect(await !job.acceptsWrites)
            #expect(await job.handle(message) == nil)
            release.finish()
            #expect(await job.handle(CacheMessage(.checkAccess, runID: 1)) != nil)
            #expect(await job.handle(message) == value)
            #expect(await job.acceptsWrites)
            await job.finish()
        }
    }

    @Test func compilerSessionStagesOnlyCompleteJobsAndFallsBackOnDisconnect() async throws {
        var lookup = CompilerActionValue()
        var result = CompilerActionResult()
        result.primary.embedded = Data("inline".utf8)
        lookup.entries = ["value": try result.serializedData()]
        let value = try lookup.serializedData()
        let key = CacheKey(.action, hashing: Data("key".utf8))
        let uploads = Mutex<[[CacheKey: Data]]>([])
        let submit: @Sendable (CompilerSession.Offer) async -> Void = { offer in
            uploads.withLock { $0.append(offer.entries.mapValues(\.data)) }
        }
        let unavailable = CompilerJobSession { _ in nil }
        #expect(await unavailable.handle(CacheMessage(.read(key), runID: 1)) == nil)
        #expect(await !unavailable.available)
        let disconnected = CompilerSession(read: { _ in throw POSIXError(.ENOTCONN) }, submit: submit)
        _ = await disconnected.handle(.stage(key, value))
        #expect(await disconnected.handle(.read(key)) == nil)
        await disconnected.finish()
        let incomplete = CompilerSession(read: { _ in nil }, submit: submit)
        _ = await incomplete.handle(.stage(key, value))
        _ = await incomplete.handle(.discard)
        _ = await incomplete.handle(.stage(key, value))
        await incomplete.finish()
        let reader = CompilerSession(read: { _ in value }, submit: nil)
        _ = await reader.handle(.stage(key, value))
        #expect(await reader.handle(.read(key)) == value)
        await reader.finish()
        #expect(uploads.withLock { $0.isEmpty })
        var object = CompilerObject()
        object.blob.data = Data(repeating: 2, count: value.count + 1)
        let data = try object.serializedData()
        let orphan = CacheKey(.object, hashing: data)
        var saved = CompilerObject()
        saved.blob.data = Data("shared".utf8)
        let bytes = try saved.serializedData()
        let output = CacheKey(.object, hashing: bytes)
        let action = CacheKey(.action, hashing: Data("complete".utf8))
        lookup.entries = ["value": output.digest]
        let complete = try lookup.serializedData()
        let budget = CompilerBuffer(capacity: value.count + data.count + bytes.count + complete.count + 4 * 32 + 1)
        let writer = CompilerSession(buffer: budget, read: { _ in nil }, submit: submit)
        _ = await writer.handle(.stage(key, value))
        _ = await writer.handle(.stage(output, bytes))
        _ = await writer.handle(.stage(action, complete))
        lookup.entries = ["value": Data(repeating: 1, count: 32)]
        let missing = CacheKey(.action, hashing: Data("missing".utf8))
        _ = await writer.handle(.stage(missing, try lookup.serializedData()))
        _ = await writer.handle(.stage(orphan, data))
        let other = CacheKey(.action, hashing: Data("other".utf8))
        let concurrent = CompilerSession(buffer: budget, read: { _ in nil }, submit: submit)
        _ = await concurrent.handle(.stage(other, value))
        _ = await concurrent.handle(.stage(output, bytes))
        _ = await concurrent.handle(.stage(missing, value))
        #expect(await concurrent.acceptsWrites)
        _ = await writer.handle(.stage(other, value))
        #expect(budget.canReserve(other, value))
        await writer.finish()
        await writer.finish()
        _ = await concurrent.handle(.stage(other, value))
        await concurrent.finish()
        let small = CompilerSession(buffer: CompilerBuffer(capacity: key.digest.count + value.count),
                                    read: { _ in nil }, submit: submit)
        _ = await small.handle(.stage(orphan, data))
        _ = await small.handle(.stage(key, value))
        #expect(await !small.acceptsWrites)
        await small.finish()
        let shared = CompilerSession(read: { $0 == output ? bytes : nil }, submit: submit)
        #expect(await shared.handle(.read(output)) == bytes)
        _ = await shared.handle(.stage(action, complete))
        await shared.finish()
        #expect(uploads.withLock { $0 } == [[key: value, action: complete, output: bytes], [other: value], [key: value], [action: complete]])
        let replica = CompilerSession(usesReplica: true, read: { $0 == output ? bytes : nil }, submit: submit)
        #expect(await replica.handle(.read(output)) == bytes)
        _ = await replica.handle(.stage(action, complete))
        await replica.finish()
        #expect(uploads.withLock { $0.last } == [action: complete, output: bytes])
    }

    @Test func storageAboveSeventyPercentReclaimsOnlyIdleBuildCachesInAgeOrder() throws {
        let files = FileManager.default
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? files.removeItem(at: root) }
        let now = Date()
        let maintenance = CompilationCacheMaintenance(directory: root)
        func generation(_ name: String, age: TimeInterval, store: String = "builtin") throws -> URL {
            let folder = root.appending(path: name)
            let generation = folder.appending(path: "\(store)/v1.1")
            try files.createDirectory(at: generation, withIntermediateDirectories: true)
            for marker in store == "plugin" ? ["lock"] : ["lock", "v1.validation"] {
                try Data().write(to: folder.appending(path: "\(store)/\(marker)"))
            }
            for url in [generation, folder] {
                try files.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
            }
            return generation
        }
        let busy = try generation("remote", age: 95_000, store: "plugin")
        let idle = try #require(try maintenance.reserve(root.appending(path: "remote")))
        let modified = try root.appending(path: "remote").resourceValues(forKeys: [.contentModificationDateKey])
        let lastUse = try #require(modified.contentModificationDate)
        #expect(lastUse < now.addingTimeInterval(-86_400))
        try idle.handle.close()
        let lease = try #require(try maintenance.beginBuild(in: root.appending(path: "remote")))
        let old = try generation("101", age: 94_000)
        let plugin = try generation("101", age: 94_000, store: "plugin")
        let obsolete = plugin.deletingLastPathComponent().appending(path: "corrupt.0.v1.4")
        try files.createDirectory(at: obsolete, withIntermediateDirectories: false)
        maintenance.stage("101")
        #expect(!files.fileExists(atPath: obsolete.path))
        let newer = try generation("102", age: 93_000, store: "plugin")
        let sameNamespace = try generation("102", age: 93_000)
        let recent = try generation("103", age: 86_399)
        let unrelated = try generation("unknown", age: 95_000)
        let unmarked = try generation("104", age: 95_000)
        try files.removeItem(at: unmarked.deletingLastPathComponent().appending(path: "v1.validation"))
        let invalid = try generation("105", age: 95_000, store: "plugin")
        let malformed = invalid.deletingLastPathComponent()
        try files.createSymbolicLink(at: malformed.appending(path: "v1.validation"),
                                     withDestinationURL: malformed.appending(path: "lock"))
        let retired = malformed.appending(path: "corrupt.0.v1.1")
        try files.createDirectory(at: retired, withIntermediateDirectories: false)
        try files.setAttributes([.modificationDate: now.addingTimeInterval(-95_000)], ofItemAtPath: retired.path)
        maintenance.stage("105")
        #expect(files.fileExists(atPath: retired.path))
        let full = CacheVolume(available: 299_999_999_999, total: 1_000_000_000_000)
        let threshold = CacheVolume(available: 300_000_000_000, total: full.total)
        let recovered = CacheVolume(available: 500_000_000_000, total: full.total)
        try maintenance.deleteStaged(reclaimIfNeeded: true, volume: { _ in threshold }, now: now)
        #expect(files.fileExists(atPath: old.path))
        try maintenance.deleteStaged(reclaimIfNeeded: true, volume: { _ in
            files.fileExists(atPath: old.path) ? full : recovered
        }, now: now)
        #expect(!files.fileExists(atPath: old.path))
        #expect(files.fileExists(atPath: plugin.path))
        #expect(files.fileExists(atPath: newer.path))
        let staged = root.appending(path: "101/.obsolete-generations/\(UUID().uuidString)")
        try files.createDirectory(at: staged, withIntermediateDirectories: true)
        try files.setAttributes([.modificationDate: now.addingTimeInterval(-94_000)], ofItemAtPath: staged.path)
        let lock = newer.deletingLastPathComponent().appending(path: "lock")
        let reader = open(lock.path, O_RDONLY | O_SHLOCK | O_NONBLOCK)
        try #require(reader >= 0)
        defer { close(reader) }
        let moreNeeded = try maintenance.deleteStaged(reclaimIfNeeded: true, volume: { _ in
            files.fileExists(atPath: staged.path) ? full : threshold
        }, now: now)
        #expect(moreNeeded)
        #expect(!files.fileExists(atPath: plugin.path))
        #expect(files.fileExists(atPath: newer.path))
        #expect(!files.fileExists(atPath: sameNamespace.path))
        try #require(flock(reader, LOCK_UN) == 0)
        try maintenance.deleteStaged(reclaimIfNeeded: true, volume: { _ in full }, now: now)
        #expect(!files.fileExists(atPath: newer.path))
        #expect(files.fileExists(atPath: recent.path))
        try maintenance.deleteStaged(reclaimIfNeeded: true, volume: { _ in full }, now: now.addingTimeInterval(86_401))
        #expect(files.fileExists(atPath: busy.path))
        try files.setAttributes([.modificationDate: now.addingTimeInterval(-100_000)], ofItemAtPath: root.appending(path: "remote").path)
        lease.finish()
        try lease.handle.close()
        try maintenance.deleteStaged(reclaimIfNeeded: true, volume: { _ in full }, now: now)
        #expect(files.fileExists(atPath: busy.path))
        #expect(files.fileExists(atPath: unrelated.path))
        #expect(files.fileExists(atPath: unmarked.path))
        #expect(files.fileExists(atPath: invalid.path))
    }

    @Test func compilationCacheMaintenancePreservesLiveAndUnrecognizedGenerations() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = FileManager.default
        let obsolete = ["v1.8", "corrupt.0.v1.7"]
        let retained = ["v1.9", "v1.10", "v2.1", "corrupt.0.v2.1", "corrupt.01.v1.1", "custom"]
        let namespaces = ["remote", "101", "remote-0123456789abcdef"]
        for namespace in namespaces {
            for name in obsolete + retained {
                let generation = root.appending(path: "\(namespace)/builtin/\(name)")
                try files.createDirectory(at: generation, withIntermediateDirectories: true)
                try Data(name.utf8).write(to: generation.appending(path: "data"))
            }
            try files.createDirectory(at: root.appending(path: "\(namespace)/generic/corrupt.0.v1.7"),
                                      withIntermediateDirectories: true)
        }
        // Xcode's remote plugin uses the same generations but has no validation file.
        let plugin = root.appending(path: "remote/plugin")
        for name in ["v1.1", "v1.2", "v1.3", "unrecognized"] {
            let folder = plugin.appending(path: name)
            try files.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data("plugin-\(name)".utf8).write(to: folder.appending(path: "data"))
        }
        let rotating = open(plugin.appending(path: "lock").path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
        try #require(rotating >= 0)
        defer { close(rotating) }
        let validation = root.appending(path: "remote/builtin/v1.validation")
        let recovery = open(validation.path, O_CREAT | O_RDWR | O_EXLOCK | O_NONBLOCK, 0o600)
        try #require(recovery >= 0)
        defer { close(recovery) }
        let lock = root.appending(path: "101/builtin/lock")
        let reader = open(lock.path, O_CREAT | O_RDONLY | O_SHLOCK | O_NONBLOCK, 0o600)
        try #require(reader >= 0)
        defer { close(reader) }
        let maintenance = CompilationCacheMaintenance(directory: root) { _ in }
        #expect(!maintenance.stage("remote"))
        #expect(files.fileExists(atPath: root.appending(path: "remote/builtin/corrupt.0.v1.7").path))
        #expect(files.fileExists(atPath: plugin.appending(path: "v1.1/data").path))
        try #require(flock(recovery, LOCK_UN) == 0)
        // The first attempt can stage the builtin store. Once it reports completion,
        // allow the next attempt to stage the plugin alongside an active reader.
        let retry = CompilationCacheMaintenance(directory: root) { _ in
            _ = flock(rotating, LOCK_SH | LOCK_NB)
        }
        await retry.stageBeforeBuild(root.appending(path: "remote"))
        #expect(Set(try files.contentsOfDirectory(atPath: plugin.path)) == ["lock", "v1.2", "v1.3", "unrecognized"])
        #expect(!files.fileExists(atPath: root.appending(path: "remote/builtin/corrupt.0.v1.7").path))

        for namespace in namespaces where namespace != "remote" {
            maintenance.stage(namespace)
        }
        for namespace in namespaces {
            let location = root.appending(path: namespace)
            let queue = location.appending(path: ".obsolete-generations")
            let staged = try files.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil)
            let stagedNames = try staged.map { try String(contentsOf: $0.appending(path: "data"), encoding: .utf8) }
            #expect(Set(stagedNames) == Set(namespace == "remote" ? obsolete + ["plugin-v1.1"] : obsolete))
            let expected = Set(retained + ["lock", "v1.validation"])
            #expect(Set(try files.contentsOfDirectory(atPath: location.appending(path: "builtin").path)) == expected)
        }

        // Deletion resumes from disk and doesn't need to open even a CAS with an active reader.
        let deletion = CompilationCacheMaintenance(directory: root) { _ in }
        try deletion.deleteStaged()
        #expect(try !files.contentsOfDirectory(atPath: root.appending(path: "101/.obsolete-generations").path).isEmpty)
        try deletion.deleteStaged(now: Date().addingTimeInterval(86_401))
        for namespace in namespaces {
            let location = root.appending(path: namespace)
            #expect(try files.contentsOfDirectory(atPath: location.appending(path: ".obsolete-generations").path).isEmpty)
            #expect(try String(contentsOf: location.appending(path: "builtin/v1.9/data"), encoding: .utf8) == "v1.9")
            #expect(files.fileExists(atPath: location.appending(path: "generic/corrupt.0.v1.7").path))
        }
    }

    @Test func compilationCacheMaintenanceReportsFailuresAndRetriesRemainingData() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        let files = FileManager.default
        let obsolete = root.appending(path: "101/builtin/corrupt.0.v1.1")
        let queue = root.appending(path: "101/.obsolete-generations")
        try files.createDirectory(at: obsolete, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: root) }
        try Data().write(to: queue)
        let messages = Mutex<[String]>([])
        let maintenance = CompilationCacheMaintenance(directory: root) { line in messages.withLock { $0.append(line) } }
        await maintenance.stageBeforeBuild(root.appending(path: "101"))
        #expect(messages.withLock { $0.contains { $0.contains("Staging in 101 failed (1 error") } })
        #expect(files.fileExists(atPath: obsolete.path))

        try files.removeItem(at: queue)
        maintenance.stage("101")
        let staged = try #require(try files.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil).first)
        let folder = staged.appending(path: "nested")
        try files.createDirectory(at: folder.appending(path: "empty"), withIntermediateDirectories: true)
        let blocked = [folder.appending(path: "data"), folder.appending(path: "other-data")]
        defer { for entry in blocked { _ = chflags(entry.path, 0) } }
        for entry in blocked {
            try Data().write(to: entry)
            try #require(chflags(entry.path, UInt32(UF_IMMUTABLE)) == 0)
        }
        let unrelated = root.appending(path: "unrelated")
        try files.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let retained = unrelated.appending(path: "retained")
        try Data("retained".utf8).write(to: retained)
        let link = folder.appending(path: "link")
        try files.createSymbolicLink(at: link, withDestinationURL: unrelated)
        try maintenance.deleteStaged(now: Date().addingTimeInterval(86_401))
        #expect(messages.withLock { $0.contains { $0.contains("Deletion in 101 failed (2 error") } })
        let pending = try #require(try files.contentsOfDirectory(at: queue, includingPropertiesForKeys: nil).first)
        let remaining = pending.appending(path: "nested")
        #expect(Set(try files.contentsOfDirectory(atPath: remaining.path)) == Set(blocked.map(\.lastPathComponent)))
        for entry in blocked { try #require(chflags(remaining.appending(path: entry.lastPathComponent).path, 0) == 0) }
        try maintenance.deleteStaged()
        #expect(try files.contentsOfDirectory(atPath: queue.path).isEmpty)
        #expect(try String(contentsOf: retained, encoding: .utf8) == "retained")
    }

    @Test func parameterEditsAreAtomicAndKeepLocalSettingsAcrossManagementChanges() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "JobDefaults/options.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let record = #"{"local":{"environment":[],"buildSettings":[{"id":"664665C9-68F5-497E-970F-1B5449781710","isEnabled":true,"name":"MODE","value":"local"}]},"inherited":{"environment":[],"buildSettings":[]}}"#
        try Data(record.utf8).write(to: file)
        let store = ParameterStore(hostRoot: root)
        let coordinator = UUID()
        var inherited = HostJobOptions()
        inherited.environment = [.init(name: "REGION", value: "managed")]
        try store.inherit(inherited, from: coordinator)
        let snapshot = try store.read()
        #expect(snapshot.options(managedBy: coordinator) == inherited)
        #expect(snapshot.options(managedBy: UUID()) == HostJobOptions())
        #expect(snapshot.options(managedBy: nil).buildSettings.first?.value == "local")
        #expect(throws: (any Error).self) {
            try store.update(.init([.environment: [.init(name: "BAD=NAME", value: "wrong")]]))
        }
        #expect(try store.read().options(managedBy: coordinator) == inherited)
        #expect(snapshot.options(managedBy: nil).swiftBatchCount == nil)
        #expect(throws: HostSettingsError.self) { try store.update(.init(swiftBatching: .fixed(0))) }
        try store.update(.init(swiftBatching: .fixed(10)))
        let updated = try store.update(.init([.environment: [.init(name: "REGION", value: "local")]]))
        #expect(updated.swiftBatchCount == 10)
        try store.update(.init(swiftBatching: .automatic))
        #expect(try store.read().options(managedBy: nil).swiftBatchCount == nil)
        #expect(updated.buildSettings == snapshot.options(managedBy: nil).buildSettings)
        #expect(try store.read().options(managedBy: coordinator) == HostJobOptions())
    }

    @Test func runnerJobsUseEnabledDefaultsAndKeepExplicitOverrides() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let environment = installation.environment(for: .init(directory: root))
        #expect(try HostInstallation.hostedConfiguration(environment: environment)?.jobOptions.options(managedBy: nil) == HostJobOptions())
        let entries: [HostJobOptions.Entry] = [
            .init(name: "FIRST", value: "one = two"),
            .init(name: "SECOND", value: "host"),
            .init(name: "DISABLED", value: "unused", isEnabled: false),
        ]
        try installation.parameters.update(.init([
            .buildSettings: entries + [.init(name: "THIRD", value: "host")],
            .environment: entries,
        ]))
        var request = XcodeBuildRequest(source: .package(root), scheme: "Fixture", destination: .specifier("platform=macOS"), outputDirectory: root)
        request.arguments = ["THIRD=from command line"]
        request.buildSettings["FIRST"] = "job"
        request.environment["SECOND"] = ""
        let hosted = try #require(try HostInstallation.hostedConfiguration(environment: environment))
        try hosted.jobOptions.options(managedBy: nil).apply(to: &request)
        #expect(request.arguments == ["FIRST=one = two", "SECOND=host", "THIRD=host", "THIRD=from command line"])
        #expect(request.buildSettings == ["FIRST": "job"])
        #expect(request.environment == ["FIRST": "one = two", "SECOND": ""])
    }

    @Test func buildServiceConfigurationPreservesAnExecutableAliasAndCanBeCleared() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        #expect(try installation.buildServiceExecutableURL() == nil)
        #expect(try installation.saveBuildServiceExecutableURL(nil) == nil)
        let directory = root.appending(path: "Service version")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try Data().write(to: directory.appending(path: "BuildService"))
        let alias = root.appending(path: "Current service")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)
        let executable = alias.appending(path: "BuildService").standardizedFileURL

        #expect(try installation.saveBuildServiceExecutableURL(executable) == executable)
        #expect(try installation.buildServiceExecutableURL() == executable)
        #expect(try installation.buildServiceExecutableURL() != executable.resolvingSymlinksInPath())
        #expect(try installation.saveBuildServiceExecutableURL(nil) == nil)
        #expect(try installation.buildServiceExecutableURL() == nil)
    }

    @Test func runnerBuildServiceConfigurationUsesTheSuppliedRootAndReloadsItsRecord() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let storage = HostInstallation.Storage(directory: root.appending(path: "Active storage"))
        let environment = installation.environment(for: storage).merging(["HOME": "/different/home"]) { _, value in value }
        #expect(try HostInstallation.hostedConfiguration(environment: environment)?.buildServiceExecutableURL == nil)
        let executable = root.appending(path: "BuildService")
        try installation.saveBuildServiceExecutableURL(executable)

        let configured = try #require(try HostInstallation.hostedConfiguration(environment: environment))
        #expect(configured.buildServiceExecutableURL == executable)
        #expect(configured.storage.directory == storage.directory)
        #expect(configured.poolDirectory == installation.poolDirectory)
        try installation.saveBuildServiceExecutableURL(nil)
        #expect(try HostInstallation.hostedConfiguration(environment: environment)?.buildServiceExecutableURL == nil)
    }

    @Test func invalidOrUnreadableBuildServiceRecordsAreReported() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        try FileManager.default.createDirectory(at: installation.hostRoot, withIntermediateDirectories: true)
        let record = installation.hostRoot.appending(path: "build-service-path")
        let environment = installation.environment(for: .init(directory: root.appending(path: "Storage")))
        try Data("relative/service".utf8).write(to: record)
        #expect(throws: HostInstallation.ConfigurationError.self) {
            try HostInstallation.hostedConfiguration(environment: environment)
        }
        // Pool commands do not depend on the build service record.
        #expect(try HostInstallation.hostedPoolDirectory(environment: environment) == installation.poolDirectory)
        try FileManager.default.removeItem(at: record)
        try FileManager.default.createDirectory(at: record, withIntermediateDirectories: false)
        #expect(throws: (any Error).self) {
            try HostInstallation.hostedConfiguration(environment: environment)
        }
    }

    @Test func initializesOneParentAndPreservesExistingJobData() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        #expect(try installation.storage()?.directory == nil)
        #expect(!FileManager.default.fileExists(atPath: installation.hostRoot.path(percentEncoded: false)))
        let directory = root.appending(path: "Job data")
        let cache = directory.appending(path: "CompilationCache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let retained = cache.appending(path: "retained")
        try Data("cached result".utf8).write(to: retained)
        let storage = try installation.initializeStorage(at: directory)
        let physicalDirectory = try directory.compilerCanonicalURL()
        #expect(storage.directory.path(percentEncoded: false) == physicalDirectory.path(percentEncoded: false))
        #expect(FileManager.default.fileExists(atPath: storage.workDirectory.path(percentEncoded: false)))
        #expect(FileManager.default.fileExists(atPath: storage.buildDirectory.path(percentEncoded: false)))
        let repeated = try installation.initializeStorage()
        #expect(repeated.directory == storage.directory)
        #expect(try installation.initializeStorage(at: directory).directory == storage.directory)
        #expect(try Data(contentsOf: retained) == Data("cached result".utf8))
        #expect(try installation.storage()?.directory == storage.directory)
    }

    @Test func initialSetupDoesNotSwitchExistingStorage() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let storage = try installation.initializeStorage(at: root.appending(path: "First"))
        let retained = storage.workDirectory.appending(path: "retained")
        try Data("checkout".utf8).write(to: retained)
        #expect(throws: HostInstallation.ConfigurationError.self) {
            try installation.initializeStorage(at: root.appending(path: "Second"))
        }
        #expect(try installation.storage()?.directory == storage.directory)
        #expect(try Data(contentsOf: retained) == Data("checkout".utf8))
    }

    @Test func managedStorageChecksTheSelectedVolumeAtSetupAndLaunch() async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root)
        let directory = root.appending(path: "External Disk/XcodeRunnerKit")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let uuid = try #require(directory.resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString)
        let other = UUID().uuidString
        await #expect(throws: HostInstallation.ConfigurationError.self) {
            _ = try await installation.initializeStorage(on: other, at: directory)
        }
        #expect(try installation.storage() == nil)
        let work = directory.appending(path: "Work")
        try FileManager.default.createSymbolicLink(at: work, withDestinationURL: root)
        await #expect(throws: HostInstallation.ConfigurationError.self) { _ = try await installation.initializeStorage(on: uuid, at: directory) }
        try FileManager.default.removeItem(at: work)
        let pending = HostInstallation(homeDirectory: root.appending(path: "Pending"))
        _ = try await pending.requestStorageDirectory(root)
        await #expect(throws: HostInstallation.ConfigurationError.self) {
            _ = try await pending.initializeStorage(on: uuid, at: directory)
        }
        let internalSelection = try await installation.initializeStorage(on: nil, at: nil)
        try installation.discardInitialSelection(#require(internalSelection))
        #expect(try installation.storage() == nil)
        let initial = try await installation.initializeStorage(on: uuid, at: directory)
        try installation.discardInitialSelection(#require(initial))
        #expect(try installation.storage() == nil)
        try await installation.initializeStorage(on: uuid, at: directory)
        let saved = try await installation.prepareStorageForLaunch()
        #expect(try saved.directory == directory.compilerCanonicalURL())
        try await RemoteOperations.requireStorage(saved)
        let record = installation.hostRoot.appending(path: "storage-directory")
        let original = try String(contentsOf: record, encoding: .utf8)
        try Data(original.replacingOccurrences(of: uuid, with: other).utf8).write(to: record)
        let replaced = try #require(try installation.storage())
        try replaced.checkVolumeIfUsed(by: [root.appending(path: "Override Build"), root.appending(path: "Override Cache")])
        #expect(throws: HostInstallation.ConfigurationError.self) {
            try replaced.checkVolumeIfUsed(by: [root, replaced.compilationCacheDirectory])
        }
        let maintenance = CompilationCacheMaintenance(directory: replaced.compilationCacheDirectory, storage: replaced)
        #expect(throws: HostInstallation.ConfigurationError.self) { try maintenance.deleteStaged() }
        #expect(throws: HostInstallation.ConfigurationError.self) { try installation.runnerDirectories() }
        #expect(throws: HostInstallation.ConfigurationError.self) { try installation.runnerDirectories(for: replaced) }
        await #expect(throws: HostInstallation.ConfigurationError.self) {
            try await RemoteOperations.requireStorage(replaced)
        }
        await #expect(throws: HostInstallation.ConfigurationError.self) {
            _ = try await installation.prepareStorageForLaunch()
        }
    }

    @Test func initialSelectionStoresThePhysicalParentOfAnAlias() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let directory = root.appending(path: "Existing job data")
        let cache = directory.appending(path: "CompilationCache")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        let retained = cache.appending(path: "retained")
        try Data("cached result".utf8).write(to: retained)
        let alias = root.appending(path: "Chosen alias")
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: directory)

        let storage = try installation.initializeStorage(at: alias)
        let physicalDirectory = try directory.compilerCanonicalURL()
        #expect(storage.directory == physicalDirectory)
        #expect(try installation.storage()?.directory == physicalDirectory)
        #expect(installation.environment(for: storage)["XCODE_RUNNER_HOST_STORAGE_DIRECTORY"] == physicalDirectory.path(percentEncoded: false))
        #expect(storage.compilationCacheDirectory == physicalDirectory.appending(path: "CompilationCache"))
        #expect(try Data(contentsOf: retained) == Data("cached result".utf8))
    }

    @Test func runningServiceEnvironmentKeepsItsActualStorageSnapshot() throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let installation = HostInstallation(homeDirectory: root.appending(path: "Home"))
        let active = try installation.initializeStorage(at: root.appending(path: "Active"))
        let environment = installation.environment(for: active).merging(["HOME": "/different/home"]) { _, value in value }
        let laterDirectory = root.appending(path: "Later")
        #expect(throws: (any Error).self) { try installation.saveStorageDirectory(laterDirectory) }
        #expect(!FileManager.default.fileExists(atPath: laterDirectory.path(percentEncoded: false)))
        #expect(try installation.storage()?.directory == active.directory)
        try FileManager.default.createDirectory(at: laterDirectory, withIntermediateDirectories: false)
        let later = try installation.saveStorageDirectory(laterDirectory)
        let configuration = try HostInstallation.hostedConfiguration(environment: environment)
        let inherited = try #require(configuration)
        #expect(inherited.storage.directory == active.directory)
        #expect(inherited.poolDirectory == installation.poolDirectory)
        #expect(try installation.storage()?.directory == later.directory)
        #expect(try HostInstallation.hostedConfiguration(environment: [:])?.poolDirectory == nil)
    }
}
