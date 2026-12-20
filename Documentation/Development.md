# Build XcodeHomeRunner from source

Open `XcodeRunnerKit.xcworkspace` with Swift 6.4 or later on macOS 26 or later. Local signing overrides belong in `App/Configurations/Signing.local.xcconfig`.

To build a signed app for a manager or runner, sign in to Xcode with your team's Developer ID Application certificate. Replace `TEAM_ID` with your team ID and run the script from the repository root.

```sh
bash Scripts/build-runner-host.sh TEAM_ID .build/RunnerHost
```

Follow the [installation steps](NativeHost.md#install) with `.build/RunnerHost/XcodeHomeRunner.app`. The app includes the CLI, service installer and first-launch helper.

For a local build with ad hoc signing, pass `-` in place of `TEAM_ID`.

## Install the workflow engine

On each Mac that executes dashboard workflows, run the installer from a checkout matching the app version.

```sh
bash Scripts/install-workflow-engine.sh
```

It builds the patched Actions engine and installs its JavaScript runtime for that runner account.
