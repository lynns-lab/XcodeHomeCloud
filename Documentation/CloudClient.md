# Run Xcode builds on paired Macs from Swift

Use XcodeHomeCloudKit in a macOS tool to read runner capacity, submit builds and tests, and list private repository secret names. For builds on the Mac running your code, use [XcodeRunnerKit](../Sources/XcodeRunnerKit/README.md).

## Install the client

[Pair the paired Mac](NativeHost.md#install) with the coordinator. The client starts the signed client for each request. The app reads its pairing from the Keychain and submits the run to the coordinator, which selects a runner. If the coordinator is unavailable, the request fails.

Use Swift 6.4 or later and macOS 26 or later. Add this dependency to `Package.swift`.

```swift
.package(url: "https://github.com/lynns-lab/XcodeHomeCloud.git", branch: "main")
```

Add the library product to your target.

```swift
.product(name: "XcodeHomeCloudKit", package: "XcodeHomeCloud")
```

## Check capacity and run a test

This example assumes your working directory contains a Git checkout with `Package.swift` and a shared scheme called `App`. For an Xcode project or workspace, pass the URL of the `.xcodeproj` or `.xcworkspace` file instead. If the app is installed elsewhere, pass its URL to `XcodeHomeCloud(applicationURL:)`.

```swift
import Foundation
import XcodeHomeCloudKit

let cloud = try XcodeHomeCloud()
let inventory = try await cloud.compute.runners()
if let warning = inventory.warning { print(warning) }
for runner in inventory.runners {
    print(runner.name, runner.slots.summary)
    if let vm = runner.publicVM { print("Actions VMs", vm.state) }
}

let request = CloudBuildRequest(
    source: URL.currentDirectory().appending(path: "Package.swift"),
    scheme: "App",
    action: .test
)
do {
    let id = UUID()
    print("Submission", id)
    let results = try await cloud.builds.run(request, outputDirectory: .temporaryDirectory, submissionID: id) { data in
        try FileHandle.standardOutput.write(contentsOf: data)
    }
    print(results.path)
} catch let failure as CloudBuilds.Failure {
    print(failure.outputDirectory.path)
    throw failure
}
```

Use a fresh UUID for each run. Follow it with `xcode-runner host audit trace --submission ID --json`. If you omit `submissionID`, the paired Mac generates one and reports it in the output stream.

Capacity is a snapshot. Each submission waits for a suitable native slot. The paired Mac sends the checkout, including uncommitted edits, and returns results to a unique subdirectory. A failed test can still produce logs and a result bundle. Cancel the Swift task to interrupt the request.

## Use a private repository environment

`try await cloud.repository("owner/App").secrets.list()` returns names from the coordinator’s Keychain. This requires a paired Mac with the [`host secrets` command](CLI.md). GitHub Actions secrets are managed separately.

Builds omit repository secrets and variables by default. For a trusted checkout, pass `repositoryEnvironment: "owner/App"` to `cloud.builds.run`. The coordinator checks the private repository selection and the paired Mac checks the checkout’s GitHub remote. Jobs that use secrets return masked logs and omit result bundles. See [repository secrets and variables](NativeHost.md#repository-secrets-and-variables).
