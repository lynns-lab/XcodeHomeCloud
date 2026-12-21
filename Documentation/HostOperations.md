# Maintain XcodeHomeRunner

## Update and verify a rollout

1. Turn off **Take new jobs** and wait for running jobs and cleanup to finish.
2. On runners that execute dashboard workflows, install the [engine matching the new app](Development.md#install-the-workflow-engine). Repeat the [service installation](NativeHost.md#install) with an app signed by the same team. Update the manager first, then its runners and dashboards. The installer keeps `XcodeHomeRunner.previous.app`. On a dashboard, replace the app in Applications.
3. Compare the dashboard CLI’s `--version` with `.buildProvenance` in `host status` and `host status --mac NAME`. A null value means the build is unknown. A dirty build includes uncommitted changes beyond its reported commit.
4. Turn **Take new jobs** back on for each Mac you drained.

If the XcodeHomeRunner service fails to start, check `launchctl print "gui/$(id -u)/lynnpd.xcodehomerunner"`. Service logs are under `~/Library/Application Support/XcodeRunnerKit/logs`. Check `runner-host.stderr.log` for startup failures, `runners/<runner-name>.log` for service output, and the runner installation’s `_diag` folder for GitHub diagnostics.

## Service status JSON

`host status` and `host status --mac NAME` report the target’s fields at the top level, including `.runners`, `.runnerSlots` and `.activeStorageDirectory`. Check `.status` and `.readAt` on a managed runner because an offline Mac may have a cached report. Missing `.runners` means the count is unknown. An empty array means the Mac reported no services. Scripts that support older clients can read `(.settings // .)` in jq.

`host runners` requests current capacity. `host macs status` returns the last samples in `.runnerMacs[].slots`. A slot count may be absent if the pool could not be read.

## Set job limits

On runners with combined limits, the four counts save together. By default, zero stops new work of that kind and native availability excludes guest capacity. A runner without a verified guest image rejects a positive VM count before changing any limits.

~~~sh
xcode-runner host configure --mac "Runner" --simulator-jobs 3 --macos-jobs 2 --check-jobs 3 --vm-count 0
~~~

To share three slots between Simulator jobs and up to two public VMs, run `xcode-runner host configure --mac "Runner" --simulator-jobs 3 --vm-count 2 --share-simulator-slots true`. Use `--share-simulator-slots false` to restore independent limits. The pool setting for the settings CLI and MCP is `shareSimulatorSlots`. While sharing is on, available slots exclude VM jobs and include idle VMs that can yield to a Simulator. A Simulator limit of zero pauses both queues.

Older dedicated VM services accept only a separate VM count of one or two. In the XcodeHomeRunner settings MCP, use the pool scope and vmCount. VM changes require the service to be running.

To pause only public jobs, use the switch in **Public VMs** or the commands below. Resuming the whole Mac preserves a separate public pause.

```sh
xcode-runner host pause --mac "Runner" --scope public
xcode-runner host resume --mac "Runner" --scope public
```

## Move storage

On Macs with an attached VM image, use `--native-storage` for native jobs and `--vm-storage` for the VM template. Request each move separately. See [VM setup and migration](NativeHost.md#accept-public-jobs).

In the runner’s **Storage** settings, choose an existing folder outside `Work`, `CompilationCache` and `Build`, including any linked runner work folders. Leave those three names free in the destination. If the move changes where runners are installed, the new runner folder must be free of registrations from earlier storage.

XcodeHomeRunner checks the destination when you save and again at startup. If the check fails when you save, the app keeps your previous selection. Save the current storage path to cancel a pending move.

Drain jobs and stop other tools using the files, then choose **Restart to Apply…**. XcodeHomeRunner copies job data, preserves the originals and registers new runners. If the volume is unavailable, restore access and restart.

| Job data folder | Contents |
| --- | --- |
| `Work` | Runner workspaces and temporary files |
| `Build` | Per-job DerivedData, logs and results |
| `CompilationCache` | Compiler output by repository or remote namespace |
| `RemotePackages` | Swift package seeds and writable working copies |
| `Runners` | GitHub runner installations and credentials |

When Xcode can’t read external storage, the runner keeps macOS workspaces and build products in `Build/XcodeHomeRunner.asif` on the selected disk. The image grows as jobs write data. The runner mounts it at `~/Library/XcodeRunnerKit/JobVolume` and passes its `Jobs` folder to macOS jobs and dashboard workflows as `XCODE_RUNNER_HOST_STORAGE_DIRECTORY`. Existing files outside the image stay in place. The shared compiler cache and runner installations keep their original locations.

The runner reuses the image on subsequent launches, even if Xcode later gains access to the disk. When you move storage to a larger disk, the runner increases the image’s capacity at the next mount. The runner ejects the image at shutdown. If another process keeps it open, the runner can reuse it at startup. Close tools using the image before moving storage.

When the storage path contains whitespace, installations use `~/Library/XcodeRunnerKit/runners`. Read `runnersRoot` from local `host storage status --json` before working on a runner installation.

The service stages obsolete compiler cache generations under `.obsolete-generations` for background deletion. For cleanup failures, check the `Compilation cache` category of the `lynnpd.xcodehomerunner` subsystem in Console.

## Diagnose a queued GitHub job

Check the job’s `runs-on` labels against the runner’s current environment and workload limit. A paused Mac or a limit of zero accepts no new jobs for that queue. Check **General → GitHub** for sign-in errors and select **Repositories → Private** or **Repositories → Public** for repository permissions. The manager uses **Actions: read** for run history and job durations.

If the macOS limit is above zero and Xcode can’t read job storage, the Mac’s status shows the volume name and `host status` reports it in `xcodeStorageAccessDeniedOnVolume`. The runner retries automatically. While it cannot prepare a readable job folder, it skips macOS jobs from GitHub and direct macOS tests but still accepts direct builds. Check that the disk is connected and has free space.

Timeline paths are relative to `~/Library/Application Support/XcodeRunnerKit`. Entries use UTC. Read `github-job-timeline.previous.jsonl` first if the period crosses a rotation.

### Public VM jobs

1. On the manager, open `logs/github-job-timeline.jsonl`. Each selected repository has its own listener. All listeners on that manager use the name `xhr-public-manager-<hostID>`, where `hostID` is the manager's lowercase UUID. Filter by `repositoryID` and use `listener.sessionID` to distinguish sessions. Match `pollSent.capacity` to `pollResponded.assignedJobs` by `pollID`. Capacity includes runners already reserved for this repository and idle VMs that can take its jobs.
2. Compare `assignmentReceived`, `slotAcquired` and `runnerDispatched` to see when the manager received work, chose a Mac (`macID`, `vmSlot`) and confirmed delivery. For demand reported only as a count, use `pollResponded` or `sessionOpened` and look for `source: assignmentCount`.
3. On that Mac, including when the manager runs a VM, open `logs/runners/github-job-timeline.jsonl`. Match `dispatchID` to `runnerLaunched` (JIT sent to the VM), `workerObserved` (job start hook) and `admissionEnded` (listener exit).
4. GitHub can give the runner a different job. Match `repositoryID` and `runnerID` on the manager’s `jobStarted` to the dispatch, then use that event’s `jobID` to find the actual assignment. Compare the timestamps for the same assignment attempt, using `scaleSetAssignTime` to distinguish retries. A zero `runnerRequestID` does not identify a job.

### Private jobs

The manager opens one scale set per selected private repository and workload. Its name is `xhr-<workload>-manager-<hostID>`, where the workload is `simulator`, `macos` or `checks`. Each set advertises the workload label and the labels shared by all configured Macs for that repository and workload. A paused or sleeping Mac retains its labels but contributes no idle slots. A limit of zero removes that Mac from the label calculation.

1. In the manager’s `logs/github-job-timeline.jsonl`, filter by `repositoryID` and `workload`. Check `sessionOpened` and match `pollSent.capacity` to `pollResponded.assignedJobs` by `pollID`. Capacity counts active reservations for the set and idle slots with an available runner folder. Slots needed by earlier pool waiters are excluded.
2. Look for `assignmentReceived`, `slotAcquired` and `runnerDispatched`. The latter two share a `dispatchID` and identify the Mac by `macID`. A dispatch based on statistics alone has `source: assignmentCount`.
3. On that Mac, match the same `dispatchID` in `logs/github-job-timeline.jsonl` to `runnerLaunched`, `workerObserved` and `admissionEnded`. On the manager, use `repositoryID` and `runnerID` to find the actual job in `jobStarted` and `jobCompleted`. GitHub can give a runner any pending job in its set.
4. For `listenerUnavailable`, check the manager’s `logs/runner-host.stderr.log`. On the manager, `xcode-runner host status` lists failures under `nativeListenerErrors[workload][repositoryID]` even when the manager has no local runner folders. In `xcode-runner host status --mac NAME`, find the row in `runners` by `jobRepositoryID` and `jobWorkload`, then read `state` and `configurationError`.

Direct submissions still record `admissionQueued` and `slotAcquired` with `prioritySource: dashboard`. Local CLI and direct submissions can reserve slots before a GitHub runner starts.

Use `repositoryID`, `listener.scaleSetID` and a nonzero `runnerRequestID` to follow a request across sessions. A workflow run can have several jobs. Use `jobID` when the request ID is missing, or `pollID` for an aggregate assignment. Dashboard submissions use `submissionID`. For a stopped dashboard run, `dashboardOperationStopped` records the reason. Check the `GitHub job timeline` category in Console for write failures.

## Local settings and MCP

`host settings get` lists each setting, available choices and when changes apply. `host settings update` changes the supplied fields in one scope on this Mac. To set the Simulator limit on this Mac to two, run

```sh
"$HOME/Library/Application Support/XcodeRunnerKit/bin/xcode-runner" host settings update '{"scope":"pool","maximumConcurrentJobs":2}'
```

If the result is `savedWithErrors`, inspect `errors` before retrying. The running app is required for `githubRepositories`, `runnerLabels` and `paused`. The stdio MCP server exposes `get_settings` and `update_settings`. To connect over SSH, configure the client to launch the bundled server.

```sh
ssh -T ci-host 'exec "$HOME/Library/Application Support/XcodeRunnerKit/bin/xcode-runner" mcp'
```

## Migrate an existing runner

When upgrading from XcodeRunnerHost or a separate GitHub App for each manager, sign in again and grant the shared GitHub App access to the same repositories. Existing registrations and job data are preserved.

To have XcodeHomeRunner manage an individually registered runner, drain its jobs. Its installation must already be under `runnersRoot` and its physical work path must be `<job-data>/Work/<runner-name>`. Run the migration script from the installed app.

```sh
bash "$HOME/Applications/XcodeHomeRunner.app/Contents/Resources/HostSetup/enable-hosted-runner.sh" \
  "<runnersRoot>/runner-name"
```

Select the repository on the manager to accept jobs. For a manual registration, download the [macOS ARM64 runner archive](https://github.com/actions/runner/releases/tag/v2.338.0) and run the following from an authenticated `gh` session on the runner.

```sh
setup="$HOME/Applications/XcodeHomeRunner.app/Contents/Resources/HostSetup"
gh api --hostname github.com -X POST repos/OWNER/REPO/actions/runners/registration-token --jq .token |
  bash "$setup/install-github-runner.sh" OWNER/REPO runner-name /path/to/runner.tar.gz
```
