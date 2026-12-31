# Maintain XcodeHomeRunner

## Update and verify a rollout

**Upgrading to the `.noindex` layout requires a coordinated stop.** After draining jobs, stop the host service, clients and component downloads, including tools linked to XcodeRunnerKit. Update the tools together so they share the Simulator registry and the download lock.

Before installing, rename the `XcodeRunnerKit` folders under `~/Library/Application Support`, `~/Library` and `~/Library/Caches` to `XcodeRunnerKit.noindex`. Update saved absolute paths in storage selections, runner registrations and hooks. As the runner account, create `Archives.noindex` on the job disk with mode `0700` and move retained ZIPs there from `Distribution`. Keep `Distribution.json` in place. The installer starts with an empty configuration if the new root is missing. Keychain accounts stay the same.

1. Turn off **Take new jobs** and wait for running jobs and cleanup to finish.
2. On runners that execute submitted workflows, install the [engine matching the new app](Development.md#install-the-workflow-engine). Repeat the [service installation](NativeHost.md#install) with an app signed by the same team. Update the coordinator first, then its runners and clients. The installer keeps `XcodeHomeRunner.previous.app`. On a paired Mac, replace the app in Applications.
3. Compare the paired Mac CLI’s `--version` with `.buildProvenance` in `host status` and `host status --mac NAME`. A null value means the build is unknown. A dirty build includes uncommitted changes beyond its reported commit.
4. Turn **Take new jobs** back on for each Mac you drained.

If the XcodeHomeRunner service fails to start, check `launchctl print "gui/$(id -u)/lynnpd.xcodehomerunner"`. Service logs are under `~/Library/Application Support/XcodeRunnerKit.noindex/logs`. Check `runner-host.stderr.log` for startup failures, `runners/<runner-name>.log` for service output, and the runner installation’s `_diag` folder for GitHub diagnostics.

## Replace the host app from the CLI

Run this management command from an independent terminal outside a running hosted job, local build or submitted workflow. A command cannot wait for an updater that needs that same execution reservation, coordinator assignment or operation cleanup to finish. For both local and SSH updates, the command checks the actual GitHub reservation or local build context in the inherited host pool and any live submitted-operation lease, including when a job overrides `HOME`. Environment labels alone, expired execution tokens and unlocked or removed operation leases do not restrict it. Reading status and submitting ordinary jobs are unchanged.

Use the new signed app's bundled CLI. Supply a local app chosen by the administrator and SSH destinations for the runner accounts:

```sh
runner=/path/to/XcodeHomeRunner.app/Contents/Helpers/xcode-runner
"$runner" host update /path/to/XcodeHomeRunner.app runner@mac-a.local runner@mac-b.local
```

To replace the service on this Mac, omit the destinations or use `--local`:

```sh
"$runner" host update --local /path/to/XcodeHomeRunner.app
```

Before pausing or stopping the service, the updater stages the candidate and prepares the actual LaunchAgent files and stable CLI link. It keeps unchanged files as they are. If preparation fails or is cancelled, it restores only changed configuration and keeps the running process and saved pause preferences. A missing or invalid original host LaunchAgent must be repaired through the existing installer first, because startup recovery needs that file. The installer exchanges the installed and staged filesystem entries atomically, including relative or multi-step app aliases. It keeps the previous-bundle path unchanged until startup verification succeeds. If startup fails, exchanging the entries back restores the original alias and its references. A failure before exchange keeps an already-loaded original service running; if activation had stopped it, recovery starts that original service again. After verification, the old app is retained as the previous bundle; an old real bundle already inside that path stays in place. If retaining the backup fails or is cancelled after verification, the new service keeps running, the update pause is released, and the staging folder is kept with an error identifying the remaining work. The stable CLI link is prepared against the installed app path so it follows the replacement. Preparation does not initialize or change storage. If preparation cannot be confirmed stopped, or its configuration cannot be restored, the command reports that recovery is needed without stopping the running service.

The command updates one destination at a time. If a destination fails, it stops before pausing the next Mac. Check that destination before continuing. If the selected signature is already running, it skips installation. It receives and verifies the complete candidate before pausing execution.

The running service decides when to pause. On the first upgrade from a version that pauses before remote work finishes, local execution can still pause for the entire wait. Once upgraded, the coordinator keeps its local slots available while other Macs handle assigned GitHub jobs or accepted client runs, including the return of results. If another Mac takes work during the pause, the updater releases its temporary pause and waits again. A continuous stream of remote work can delay replacement. Other runner Macs keep working.

After pausing, the updater waits for local execution leases, GitHub reservations, checkout and result transfers, worker cleanup and compiler-cache contributions. Every runner queue must first restore its saved registry successfully; a read failure stops the update before pausing instead of treating that queue as empty. External CLI submissions that are still queued do not block the update. An archive already waiting at a busy worker keeps waiting through its temporary disconnection before acceptance, within the existing client keepalive window. Each authenticated busy response renews that window, so an acknowledged queue wait can continue; a worker that stays unreachable eventually fails the archive. Accepted archives are never replayed. Jobs submitted from this Mac’s own host window and signing authorization workflows must finish before it pauses, because closing that window process would lose its submissions and an authorization may still need this Mac’s execution slots. If another window submission arrives during draining, the command removes its update pause and waits again. Pairing confirmations and removals finish saving before replacement; an empty pairing window does not hold the update.

The command verifies an Apple certificate signature from the installed app's team. It keeps the existing storage and pairings and preserves the normal pause setting, including changes made during the update. The app toggle and settings API edit this saved preference; the API’s active value and service status also include the temporary update pause. The update’s separate `host-update-pause` marker contains its operation UUID; an uncertain response can be reconciled with that same identifier. The receiver first holds a preparing handoff lock. In one actor turn, the service checks remaining work and the saved storage selection and commits that same lock; only a committed handoff blocks new coordinator transfers. A raced-in operation keeps the handoff preparing and continues normally. The lock is released when the updater exits. The receiver starts handoff confirmation only after existing work has drained, so running jobs can still request signing and archive services. Queued reply probes do not count as active forwards; sending a new forwarding request does. Standalone `--local` commands using the configured host pool remain queued during the update. A queued submission receives a temporary busy response during the committed handoff after its hold and overlapping-dispatch checks. This acknowledged wait does not consume the client’s reconnection deadline. Job-default synchronization also reports temporary busy for retry. Steps of already-running GitHub and workflow jobs can still request the slots they need to finish; normal pause settings continue to allow standalone local commands. After startup, the service must report the selected app’s signature identifier and finish preparing its storage. A responding replacement may continue preparing storage without a fixed startup deadline while the same service instance remains alive. Repeated process restarts cannot keep extending that wait; an explicit storage failure triggers restoration. An interrupt cancels this wait and restores the previous app. If the old service also cannot become healthy, verification is bounded and the command reports the remaining recovery state instead of stopping that old service again. Runtime installations, native storage preparation, host configuration changes, and VM storage moves also drain before replacement. A failed guest-file cleanup remains visible for its image and slot until it is recovered, including verification and a failure before the public VM service attaches; an ended worker alone does not prove cleanup completed. A VM storage request whose removal could not be saved must also be resolved before replacement. Apply a saved native storage selection through the existing host restart procedure before replacing the app. Restored local VM registrations need their previous slots enabled, their repositories selected and VM execution resumed so the service can reconcile them. If idle guests occupy all shared Simulator capacity, make capacity available for the restored slots; registrations from removed pairings need reconciliation before updating. The initial repository read and first VM plan remain pending until their results are known; an uninitialized empty list is not a disabled selection. Paused native services can retire their restored registrations through their normal reports without resuming execution. A native registration on a Mac now running a dedicated VM service needs that Mac’s native service restored to retire the registration. A coordinator also checks current reports for pending remote assignments, including those delivered since its last restart, that cannot run because slots, VM execution, repositories or shared Simulator capacity are disabled. It identifies the Mac and slots to reconcile. If an online worker has no VM report, a settings read distinguishes a confirmed image or storage failure from preparation still in progress. Native capacity reports include the shared Simulator limit even for the older single-pool configuration. Status and final handoff requests allow the existing remote probes to finish; a timer never authorizes replacement. If outstanding assignments cannot be matched because the pairing store is unreadable, or this Mac is now managed by another coordinator while retaining registrations from its former coordinator role, reconcile those pairings and registrations first. Before pausing and while draining, the updater retries failed guest cleanup after VM preparation and workers finish. It resolves the original image bookmark across renames, matches its filesystem identity and uses the attached image’s existing lock or acquires the lock for another image, including an abandoned storage-copy candidate; an image already in use remains protected. A missing or replaced image keeps the failure visible because a missing path alone does not prove deletion. Inspect the original image and restart the host if it was removed manually. Cleanup records that still need manual cleanup or a Mac restart fail with an actionable error instead of waiting indefinitely. If installation or startup fails, the command restores the previous app, LaunchAgent and CLI link, restores the awake agent’s prior loaded state, verifies the old service and reports failure. If restoration also fails, it reports both failures and leaves this Mac’s execution paused for recovery. Once the receiver exits and its lock is released, an authenticated, responsive coordinator can continue forwarding; the update pause does not indefinitely stop the other Macs. Check the service logs and the retained `XcodeHomeRunner.previous.app` before resuming.

Private compiler-cache offers from native jobs wait for the coordinator’s first runner inventory from the authenticated worker. VM jobs use the paired Mac’s VM listener name and the GitHub job record for verification, so their uploads can proceed without a native inventory. Acknowledged compiler-cache contributions drain before replacement. Between batches and while the replacement completes its initial repository read, an uploader reconnects only pre-acknowledgment connection failures within its existing 120-second transfer window; refusal, cancellation and any failure after acknowledgment remain final. Private package exchanges that have been acknowledged drain before the coordinator is replaced. A new exchange reaching a committed handoff closes before acknowledgment, and the runner reconnects within the existing 120-second package idle window. It retries only temporary connection failures before acknowledgment; authentication failures, explicit refusals and cancellation remain final. Once acknowledged, request input and response output are never replayed.

Both the running and candidate app must support this update API, use the same pairing protocol and read the same saved settings format. For the first rollout of this API, or a protocol change, use the installation procedure above. Deploy queued-client reconnection support before relying on queued commands surviving a coordinator restart. Keep the workflow engine matching the app installed on runners that execute submitted workflows. This command replaces the physical Mac's host app; it does not change Xcode or the trusted public VM template. Update and verify those components through their own setup procedures before enabling incompatible workloads. Before verification commits the replacement, an SSH disconnect or a normal interrupt attempts to restore the host’s prior state. Cancelling candidate verification or archiving stops preparation before the update pauses a Mac. Existing LaunchAgent symlinks are preserved, with rollback restoring the contents at their original targets. SSH authentication first uses the caller’s terminal, including existing password, passphrase and host-confirmation prompts. A temporary private OpenSSH control socket then keeps the authenticated connection separate from terminal signals during replacement and recovery; the command closes it when finished. The SSH receiver acknowledges the complete archive before the CLI activates the update. Cancellation during upload stops the transfer before activation; after activation it travels over the same SSH input channel, which stays open until recovery ends. Cancellation also prevents the next destination from starting. The receiver monitors a silent SSH channel too, and waits for installer subprocesses to stop before restoring files. Rollback and pause release defer further interrupts until recovery finishes. If the CLI cannot write progress, it continues draining the receiver and reports the output error after the receiver exits. During each receiver’s lifetime the CLI keeps broken input/output pipes throwable instead of terminating with SIGPIPE, then restores its previous process signal disposition. If their shutdown cannot be confirmed after replacement has begun, it leaves local execution paused and reports any remaining candidate’s actual location for recovery instead of racing them. Unconfirmed configuration preparation keeps the existing service running and reports the retained candidate instead. Mutating installer commands inherit the installation and handoff locks, so another update cannot begin while those commands still hold them. After verification, the command keeps the replacement and releases its update pause even if writing the success message fails. If releasing the update pause fails, or after a forced process kill, re-run the same command: under the installer lock it first verifies that the running service is healthy and removes the previous update pause, leaving normal pause settings intact. If a forced kill or power loss interrupted installation itself, restore a healthy service with the existing installation procedure before re-running the command.

If a pending native or public-VM GitHub completion report receives a pairing rejection or protocol mismatch, the command reports that confirmed failure and releases its own pause. Restore a compatible coordinator pairing so the existing completion retry can finish, then run the update again. Temporary connection failures continue to drain normally.

Each staging folder keeps an `installation.json` receipt with the original LaunchAgent bytes and modes, CLI binding (link or executable bytes and mode), and app entry identities. Its permissions are `0600`. Successful completion or verified restoration removes the receipt with the staging folder. If configuration recovery or backup retention fails, keep that folder: the receipt preserves the original configuration after the updater exits. Once the original app entry has been restored and filesystem errors are resolved, the bundled `host-app-exchange.py restore-prepared-configuration RECEIPT` can restore that configuration; it leaves configuration alone while the replacement remains selected. The full manual installer restores configuration before restarting the original service when a final storage check fails. Its caller-owned candidate remains available after a recovered pre-exchange failure; an exchanged app and its receipt remain available after a later failure.

The manual installer and `host update` share `host-update-install.lock`. A concurrent installer fails before stopping the service or replacing the app. Administrative automation that already holds this lock can pass its open descriptor with `XCODE_RUNNER_HOST_INSTALL_LOCK_FD` and inherit that descriptor into the installer process; the installer checks that it refers to this host’s lock. Signature-only verification does not acquire this lock. The existing manual interface remains `APP [STORAGE_DIRECTORY]` and `--verify-app APP`. The updater owns a new staging directory before copying the signed app; copying does not initialize or change the storage selection. Internally, `host update` uses `--prepare-install STAGED_APP` for live configuration preparation and `--activate-staged STAGED_APP` only after the atomic handoff. Both inherit the same installation-lock descriptor; activation writes no LaunchAgent or CLI-link configuration and retains the updater-owned staging slot for verification or reverse exchange. The manual installer copies its input into a separate staging slot, leaving the input bundle and its sibling files untouched. It retains its own slot on activation/startup or backup-finalization failure, reports its path and exits unsuccessfully; a preparation failure leaves the previous running process untouched. Manual installation can replace a dangling installed-app alias when no previous backup exists, retaining its unchanged link entry as the previous bundle and reporting that it was dangling. If a previous backup already exists, repair or remove the dangling installed alias first to preserve that backup.

Requests sent from this Mac's window also finish before replacement, including signing, archive preparation and uploads that do not create a local run. A coordinator retains a completed authorization reply until its transport send succeeds; a failed send keeps the result available within the existing 15-minute retry window. Disconnected clients cannot keep a completed reply pending beyond that window. New commands without a live GitHub reservation, submitted-operation lease or inherited reserved slot use fresh admission, so stale hosted environment values cannot bypass the update pause.

## Service status JSON

`host status` and `host status --mac NAME` report the target’s fields at the top level, including `.runners`, `.runnerSlots` and `.activeStorageDirectory`. Check `.status` and `.readAt` on a managed runner because an offline Mac may have a cached report. Missing `.runners` means the count is unknown. An empty array means the Mac reported no services. Scripts that support older clients can read `(.settings // .)` in jq.

`host runners` requests current capacity. `host macs status` returns the last samples in `.runnerMacs[].slots`. A slot count may be absent if the pool could not be read.

## Set job limits

On runners with combined limits, the four counts save together. By default, zero stops new work of that kind and native availability excludes guest capacity. A runner without a verified guest image rejects a positive VM count before changing any limits.

~~~sh
xcode-runner host configure --mac "Runner" --simulator-jobs 3 --macos-jobs 2 --check-jobs 3 --vm-count 0
~~~

To share three slots between Simulator jobs and up to two VMs, run `xcode-runner host configure --mac "Runner" --simulator-jobs 3 --vm-count 2 --share-simulator-slots true`. Use `--share-simulator-slots false` to restore independent limits. The pool setting for the settings CLI and MCP is `shareSimulatorSlots`. While sharing is on, available slots exclude VM jobs and include idle VMs that can yield to a Simulator. A Simulator limit of zero pauses both queues.

Older dedicated VM services accept only a separate VM count of one or two. In the XcodeHomeRunner settings MCP, use the pool scope and vmCount. VM changes require the service to be running.

Use **Actions VMs** or the commands below to pause VM jobs for both private and public repositories. Resuming the whole Mac preserves a separate VM pause.

```sh
xcode-runner host pause --mac "Runner" --scope public
xcode-runner host resume --mac "Runner" --scope public
```

## Move storage

On Macs with an attached VM image, use `--native-storage` for native jobs and `--vm-storage` for the VM template. Request each move separately. See [VM setup and migration](NativeHost.md#accept-vm-jobs).

Choose a dedicated APFS volume for large job data. On shared volumes, use a folder ending in `.noindex` to keep the job data out of Spotlight. Setup uses `XcodeRunnerKit.noindex` when you select an external disk. It leaves the volume’s indexing settings unchanged.

The service keeps its settings and distribution history in Application Support. The coordinator stores retained archive ZIPs in `Archives.noindex` on the job disk. When changing disks, move this directory with the service stopped to keep pending uploads and expiry working.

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

When Xcode can’t read external storage, the runner keeps macOS workspaces and build products in `Build/XcodeHomeRunner.asif` on the selected disk. The image grows as jobs write data. The runner mounts it at `~/Library/XcodeRunnerKit.noindex/JobVolume` and passes its `Jobs` folder to macOS jobs and submitted workflows as `XCODE_RUNNER_HOST_STORAGE_DIRECTORY`. Existing files outside the image stay in place. The shared compiler cache and runner installations keep their original locations.

The runner reuses the image on subsequent launches, even if Xcode later gains access to the disk. When you move storage to a larger disk, the runner increases the image’s capacity at the next mount. The runner ejects the image at shutdown. If another process keeps it open, the runner can reuse it at startup. Close tools using the image before moving storage.

When the storage path contains whitespace, installations use `~/Library/XcodeRunnerKit.noindex/runners`. Read `runnersRoot` from local `host storage status --json` before working on a runner installation.

The service stages obsolete compiler cache generations under `.obsolete-generations` for background deletion. For cleanup failures, check the `Compilation cache` category of the `lynnpd.xcodehomerunner` subsystem in Console.

## Diagnose a queued GitHub job

Check the job’s `runs-on` labels against the runner’s current environment and workload limit. A paused Mac or a limit of zero accepts no new jobs for that queue. Check **GitHub** for sign-in errors and select **Repositories → Private** or **Repositories → Public** for repository permissions. The coordinator uses **Actions: read** for run history and job durations.

If the macOS limit is above zero and Xcode can’t read job storage, the Mac’s status shows the volume name and `host status` reports it in `xcodeStorageAccessDeniedOnVolume`. The runner retries automatically. While it cannot prepare a readable job folder, it skips macOS jobs from GitHub and direct macOS tests but still accepts direct builds. Check that the disk is connected and has free space.

Timeline paths are relative to `~/Library/Application Support/XcodeRunnerKit.noindex`. Entries use UTC. Read `github-job-timeline.previous.jsonl` first if the period crosses a rotation.

### VM jobs

1. On the coordinator, open `logs/github-job-timeline.jsonl`. Each selected repository has its own listener. All listeners on that coordinator use the name `xhr-public-manager-<hostID>`, where `hostID` is the coordinator's lowercase UUID. Filter by `repositoryID` and use `listener.sessionID` to distinguish sessions. Match `pollSent.capacity` to `pollResponded.assignedJobs` by `pollID`. Capacity includes runners already reserved for this repository and idle VMs that can take its jobs.
2. Compare `assignmentReceived`, `slotAcquired` and `runnerDispatched` to see when the coordinator received work, chose a Mac (`macID`, `vmSlot`) and confirmed delivery. For demand reported only as a count, use `pollResponded` or `sessionOpened` and look for `source: assignmentCount`.
3. On that Mac, including when the coordinator runs a VM, open `logs/runners/github-job-timeline.jsonl`. Match `dispatchID` to `runnerLaunched` (JIT sent to the VM), `workerObserved` (job start hook) and `admissionEnded` (listener exit).
4. GitHub can give the runner a different job. Match `repositoryID` and `runnerID` on the coordinator’s `jobStarted` to the dispatch, then use that event’s `jobID` to find the actual assignment. Compare the timestamps for the same assignment attempt, using `scaleSetAssignTime` to distinguish retries. A zero `runnerRequestID` does not identify a job.

### Native jobs

The coordinator opens one scale set per selected private repository and workload. Its name is `xhr-<workload>-manager-<hostID>`, where the workload is `simulator`, `macos` or `checks`. Each set advertises the workload label and the labels shared by all configured Macs for that repository and workload. A paused or sleeping Mac retains its labels but contributes no idle slots. A limit of zero removes that Mac from the label calculation.

1. In the coordinator’s `logs/github-job-timeline.jsonl`, filter by `repositoryID` and `workload`. Check `sessionOpened` and match `pollSent.capacity` to `pollResponded.assignedJobs` by `pollID`. Capacity counts active reservations for the set and idle slots with an available runner folder. Slots needed by earlier pool waiters are excluded.
2. Look for `assignmentReceived`, `slotAcquired` and `runnerDispatched`. The latter two share a `dispatchID` and identify the Mac by `macID`. A dispatch based on statistics alone has `source: assignmentCount`.
3. On that Mac, match the same `dispatchID` in `logs/github-job-timeline.jsonl` to `runnerLaunched`, `workerObserved` and `admissionEnded`. On the coordinator, use `repositoryID` and `runnerID` to find the actual job in `jobStarted` and `jobCompleted`. GitHub can give a runner any pending job in its set.
4. For `listenerUnavailable`, check the coordinator’s `logs/runner-host.stderr.log`. On the coordinator, `xcode-runner host status` lists failures under `nativeListenerErrors[workload][repositoryID]` even when the coordinator has no local runner folders. In `xcode-runner host status --mac NAME`, find the row in `runners` by `jobRepositoryID` and `jobWorkload`, then read `state` and `configurationError`.

Direct submissions still record `admissionQueued` and `slotAcquired` with `prioritySource: client`. Local CLI and direct submissions can reserve slots before a GitHub runner starts.

Use `repositoryID`, `listener.scaleSetID` and a nonzero `runnerRequestID` to follow a request across sessions. A workflow run can have several jobs. Use `jobID` when the request ID is missing, or `pollID` for an aggregate assignment. Client submissions use `submissionID`. For a stopped client run, `clientOperationStopped` records the reason. Check the `GitHub job timeline` category in Console for write failures.

## Local settings and MCP

`host settings get` lists each setting, available choices and when changes apply. `host settings update` changes the supplied fields in one scope on this Mac. To set the Simulator limit on this Mac to two, run

```sh
"$HOME/Library/Application Support/XcodeRunnerKit.noindex/bin/xcode-runner" host settings update '{"scope":"pool","maximumConcurrentJobs":2}'
```

If the result is `savedWithErrors`, inspect `errors` before retrying. The running app is required for `githubRepositories`, `runnerLabels` and `paused`. The stdio MCP server exposes `get_settings` and `update_settings`. To connect over SSH, configure the client to launch the bundled server.

```sh
ssh -T ci-host 'exec "$HOME/Library/Application Support/XcodeRunnerKit.noindex/bin/xcode-runner" mcp'
```

## Register a runner manually

Select the repository on the coordinator before using either registration method. The coordinator configures job delivery for selected repositories and normally registers runners through the GitHub App. The runner needs no GitHub CLI login.

For manual registration, install the same version of XcodeHomeRunner on both Macs. Download the [macOS ARM64 runner archive](https://github.com/actions/runner/releases/tag/v2.338.0) on the runner. Run the following on the operator's Mac with an authenticated `gh` session. Replace `ci-host`, `OWNER/REPO`, the runner name and the archive path. Adjust each app path for its Mac.

```sh
set -o pipefail
setup="/Applications/XcodeHomeRunner.app/Contents/Resources/HostSetup"
bash "$setup/install-github-runner.sh" --prepare OWNER/REPO |
  ssh -T ci-host 'bash "$HOME/Applications/XcodeHomeRunner.app/Contents/Resources/HostSetup/install-github-runner.sh" OWNER/REPO runner-name /path/to/runner.tar.gz'
```

The operator's Mac verifies the private repository and its fork workflow permissions before requesting a registration token. Pipe the output directly to the installer over SSH. It contains the repository name and a [short-lived registration token](https://docs.github.com/en/rest/actions/self-hosted-runners#create-a-registration-token-for-a-repository). Keep it out of files and logs.
