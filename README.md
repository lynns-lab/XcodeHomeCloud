# XcodeHomeCloud

XcodeHomeCloud turns your Macs into a shared pool for Xcode builds, tests and TestFlight releases. Use the XcodeHomeRunner app or its bundled `xcode-runner` CLI to submit a checkout, including uncommitted edits. Run private GitHub Actions jobs on the Macs and public jobs in disposable macOS VMs.

- **Manager** signs in to GitHub, registers runners, accepts runs and assigns them to runners.
- **Runner** runs jobs. The manager’s Mac can also be a runner.
- **Dashboard** shows the manager and its runners and submits runs. It runs no jobs.

[Set up a manager and pair a dashboard](Documentation/NativeHost.md#install), then use the CLI bundled with XcodeHomeRunner.app to [run your first build or test](Documentation/CLI.md#run-a-build-or-test).

Open **Runs** in XcodeHomeRunner to [review runs and GitHub Actions jobs](Documentation/NativeHost.md#review-github-actions). Select a run in the middle column to see its details on the right.

- [Install Xcode and Simulator runtimes on your runners](Documentation/NativeHost.md#install-the-same-xcode-on-several-runners)
- [Run a GitHub Actions workflow before pushing](Documentation/NativeHost.md#run-a-workflow-from-a-dashboard)
- [Connect the manager to GitHub Actions](Documentation/NativeHost.md#connect-github)

[Paired builds in Swift](Documentation/CloudClient.md) · [Local Swift SDK](Sources/XcodeRunnerKit/README.md) · [Build from source](Documentation/Development.md) · [MIT license](LICENSE)
