# Build XcodeHomeRunner from source

Open `XcodeRunnerKit.xcworkspace` with Swift 6.4 or later on macOS 26 or later. Keep the workspace and package copies of `Package.resolved` in sync. Local signing overrides belong in `App/Configurations/Signing.local.xcconfig`.

To build the distribution app, sign in to Xcode with the team’s Developer ID Application certificate and run the build script.

```sh
bash Scripts/build-runner-host.sh TEAM_ID .build/RunnerHost
```

Distribute `.build/RunnerHost/XcodeHomeRunner.app`. It includes the CLI, service installer and first-launch helper.

## Tests

[CI](../.github/workflows/native-ci.yml) runs the package tests and checks the CLI and XcodeHomeRunner. For changes to Simulator leasing, cleanup or iOS destinations, also run the device checks.

```sh
swift build -c release --product xcode-runner
DEVELOPER_DIR="$(xcode-select -p)" python3 Scripts/check-simulators.py .build/release/xcode-runner
```

## Install the workflow engine

On each Mac that executes dashboard workflows, run the installer from a checkout matching the app version.

```sh
bash Scripts/install-workflow-engine.sh
```

It builds the patched Actions engine and installs its JavaScript runtime for that runner account.
