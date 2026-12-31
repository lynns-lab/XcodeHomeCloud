# Using xcode-runner

## Pair a Mac and manage access

To pair a Mac with Admin access, keep a terminal open on each Mac.

1. On the coordinator, run `xcode-runner host pairing allow mac`.
2. On the other Mac, run `xcode-runner host pairing request "Coordinator name" --access admin`. Leave this command running.
3. On the coordinator, run `xcode-runner host pairing status`. Compare its code with the code printed by `request`. If they match, type the coordinator’s code into the waiting `request` command and press Return.
4. On the coordinator, run `xcode-runner host pairing confirm CODE --access admin` using the code from the other Mac. Omit `--access admin` from both commands for Developer access.

To add a runner, run `xcode-runner host pairing allow coordinator` on the runner and `xcode-runner host macs pair "Runner name"` on the coordinator. Read the runner’s code with `xcode-runner host pairing status`. If the codes match, type the runner’s code into the waiting `macs pair` command, then run `xcode-runner host pairing confirm CODE` on the runner with the coordinator’s code.

Run `xcode-runner host pairing access` to see your access and the names, pairing IDs and access levels of all paired Macs. Use `--local` to address the coordinator service on this Mac. Only an Admin can change another Mac’s access by its pairing ID.

```sh
xcode-runner host pairing access --mac PAIRING_ID --set admin
xcode-runner host pairing access --mac PAIRING_ID --set developer
```

## Run a build or test

On the paired Mac, use the CLI bundled with the app. The examples below assume XcodeHomeRunner.app is in `/Applications` and you have [paired with a coordinator](NativeHost.md#show-the-coordinator-and-its-runners-on-another-mac).

For a macOS test, set **macOS builds and tests** to at least 1 on a runner and choose **Save**. From your checkout, pass the relative path to your workspace, project or package. Use paths relative to that same directory for `-xcconfig` and test lists such as `-only-testing @Tests.txt`. Paths after `--` go directly to Xcode and resolve beside the project.

```sh
runner=/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner
"$runner" -workspace App.xcworkspace -scheme App -destination 'platform=macOS' \
  test -only-testing:AppTests/ParserTests
```

Choose one source with `-workspace App.xcworkspace`, `-project App.xcodeproj` or `--package .`. The action can come first or last and defaults to `build`. Pass `-configuration Debug`, `-testPlan Smoke`, `-only-testing:AppTests`, `-skip-testing:AppTests/SlowTests` and build settings such as `CODE_SIGNING_ALLOWED=NO` directly. Put other Xcode options after `--`. Existing commands such as `xcode-runner test --package . --scheme App -- -only-testing:AppTests` still work.

For macOS app tests, an Admin can [set up development signing](NativeHost.md#sign-macos-app-tests) once for a private repository. The same permission applies to paired tests and native macOS jobs.

The coordinator waits for a free slot on a Mac with a matching Xcode and destination. The CLI streams output and returns the command’s exit status. Control-C cancels the job.

The paired Mac receives `xcodebuild.log` and any `Results.xcresult` in `XcodeRunnerOutput`. Set `--output-directory` to choose another location. A submitted job stays attached to the CLI connection. Closing the paired Mac window leaves the CLI running.

From a paired Mac, use `"$runner" host secrets --repository owner/App` to list secret names for a selected private repository. The JSON array contains names from the coordinator’s Keychain. GitHub Actions keeps its own secrets.

To use [XcodeHomeRunner secrets and variables](NativeHost.md#repository-secrets-and-variables) in a trusted private checkout, add `--repository-environment OWNER/REPO` before `--`. For example, run `"$runner" test --package . --scheme App --repository-environment owner/App`. When a run uses secrets, it returns masked logs and omits result bundles and workflow artifacts.

### Send generated inputs

The paired Mac sends tracked edits and unignored new files, including submodule contents. It skips untracked files under previous result folders identified by a UUID and a runner log, even if the output directory changes. If a build needs an ignored path, generate it first and pass `--include-path Generated/LocalPackage`. Repeat for additional paths inside the checkout. Explicit directory selections include ignored descendants and any previous results within the selection. They exclude Git metadata. Choose paths that do not overlap the current output directory. To send the contents behind a symlink, specify the target path.

### Pass a revision or version to the build

A direct build or test on a runner has no Git metadata. If a build script reads a revision from an environment variable, supply it from the paired Mac with `--environment "BUILD_REVISION=$(git rev-parse HEAD)"`. Use `--setting NAME=VALUE` for an Xcode build setting.

### Find a run

Open **Runs** on any Mac paired to the coordinator, or run `xcode-runner host runs`. Add `--json` to read the timestamps, exit code and submission ID in a script.

The coordinator keeps active runs and the latest 200 completed submissions in its own run history. It records the project, scheme or workflow, submitting Mac, runner, status and timing. Logs, result bundles, environment values and command lines stay out of the shared history. Jobs still in progress when the coordinator restarts appear as interrupted. Local jobs and GitHub Actions have separate execution paths. When all jobs in a workflow are skipped, updated runners report `workflowSkipped: true` alongside the successful process exit in JSON. The paired Mac and text report show **Skipped**.

### Find a pause or resume request

On the coordinator or a paired Mac, search the coordinator's audit log. Commands use the paired coordinator when available. Pass `--local` to `list` or `retention` to address this Mac’s service. Update the coordinator, runners and clients together because the pairing protocol changed.

```sh
xcode-runner host audit list --since 24h --category configuration --mac mini --json
xcode-runner host audit list --outcome refused --fields eventID,occurredAt,actor,event,reason
```

Use `--actor` for a pairing ID or name and `--mac` for the target. Filter by `--repository`, `--category`, `--event` or `--outcome`. The whole runner uses `runner.pause` and `runner.resume`. Public-only changes use `publicVM.pause` and `publicVM.resume`. A client pairing identifies a Mac. Several people may use the same client.

Native queue changes also use `runner.pause` and `runner.resume`, with `details.workload` set to `simulator`, `macos` or `checks`. Whole-Mac changes omit this field.

`--since` includes its start time and `--until` excludes its end. Use ISO 8601 timestamps for fixed bounds or an age in seconds, minutes, hours or days. Events appear newest first in the order the coordinator recorded them. Repeat the filters with `--cursor` set to `nextCursor` to continue. Pages default to 100 events. Set `--limit` to request up to 1,000 per page. Check `coverage` and `warnings` before interpreting an empty result.

The coordinator also accepts local changes reported by its runners. A runner keeps unsent events until the same coordinator acknowledges them. Check `coverage.gaps` for unavailable, unreadable or pending reports. The original event time can precede the recording time after reconnection. For a runner report, `actor` identifies the paired Mac. If a paired Mac contacted that Mac directly, `details.initiator` identifies the paired Mac on that Mac. A `runner.settingsAcknowledged` event shares the operation ID of the coordinator's request. After unpairing, `runnerRemoved` marks the interval between the last complete report and removal because the runner can no longer confirm delivery. A `beforeRunnerCollection` gap indicates that the query includes coordinator history from before runners began reporting. The coordinator records access to the log. By default it keeps events until you set a retention period. On the coordinator or a paired Mac authorized to manage keys, `host audit retention --days 90` deletes older events and keeps the latest 90 days. The service removes expired rows on writes, at startup and hourly while running. Use `host audit retention --unlimited` to stop expiry. It cannot restore deleted events.

### Follow events during a run

```sh
xcode-runner host audit tail --mac mini --category runner
xcode-runner host audit tail --since 10m --category dispatch --jsonl
xcode-runner host audit tail --category runner --fields event,occurredAt,details --jsonl
```

By default, `tail` starts with new records. Pass `--since` to replay matching history and keep following. The coordinator orders records by arrival, so an older observation can arrive after a new one. Time filters still apply to the observation time. With `--until`, the command exits once the coordinator has reached that time and the matching backlog has been delivered.

If the coordinator identifies the Mac for an earlier GitHub start or completion, it records a separate `dispatch.attributed` event with `details.originalEventID` and `details.originalEvent`. A Mac-filtered stream also returns that correction when filtering for the original start or completion. Follow the link to update the original observation without counting another job.

Save the last complete JSON line before interrupting with Control-C. Each line includes `schemaVersion`, `eventID` and `resumeCursor`, even with `--fields`. Keep standard error separate for gap diagnostics. Continue with the same filters and `--cursor`. The cursor retains the original time bounds. Use `eventID` to recognize a replay if the consumer stopped before saving its cursor.

```sh
page=$(xcode-runner host audit list --category runner --json)
cursor=$(printf '%s' "$page" | jq -r '.resumeCursor')
xcode-runner host audit tail --category runner --cursor "$cursor" --jsonl
```

`nextCursor` pages backward in stored history. Every page from the same search has the same `resumeCursor`, which starts after the newest visible record at the start of that search. Each stream record advances its own cursor. If the anchor expired or is no longer visible, start a new search and check coverage before combining results. The coordinator checks access on every batch and records the opening read. Reading the stream never triggers a new read for each event.

### Compare audit periods

```sh
xcode-runner host audit summary --since 7d --group-by mac --json
xcode-runner host audit summary --since 14d --until 7d --group-by repository --json
xcode-runner host audit summary --since 7d --group-by reason --json
```

The coordinator aggregates the full matching interval after applying the same access rules and event filters as `list`. Use fixed UTC bounds and the same filters to compare adjacent periods. Read `coverage.gaps` before comparing `summary.groups`. The event count includes candidate decisions. An excluded candidate does not create an attempt. The attempt belongs to the selected Mac and the reason on its result, or `(none)` if absent. A filter that omits the terminal event can leave an outcome unknown.

`jobs` counts distinct client submissions and one-job GitHub dispatches with observed pickup or a job result. `submissionAttempts` and `dispatchAttempts` include attempts that failed before startup. A retry counts again. `failureRate` divides failed attempts by `denominator` (successes plus failures). It is absent without a denominator. Cancelled, interrupted, skipped and unknown attempts stay outside it. Listener completion alone cannot establish GitHub success.

Each duration reports its sample count, missing count, median and nearest-rank p95 in milliseconds. Missing includes stages that do not apply. One attempt contributes at most one sample per stage. For execution, prefer a runner measurement to the Actions duration. Groups contain example event IDs and trace IDs. Follow a failed example with `host audit trace --dispatch ID --json` or `--submission ID`, then check configuration events on the same Mac around that time. Cite the event IDs and distinguish a coincident change from a demonstrated cause.

### Trace a settings change

Use `xcode-runner host audit list --category configuration --json` to find an `operationID`. Pass it to `xcode-runner host audit trace --operation ID --json` to read the events in recording order. Use `--local` on the coordinator when that Mac also has a paired Mac pairing.

Check each event’s outcome. A saved change can have a lost reply or a pending GitHub registration. The coordinator records pairing decisions, client grants, runner availability, GitHub account and repository changes and registration results. Configuration events show approved fields under `details`. Path settings show selection state or the Xcode release. Shared settings report counts. Neither includes local paths or the values passed to a build.

### Check repository access and release keys

The coordinator and Admins can read these events. Removing approval also hides earlier records from that Mac.

```sh
xcode-runner host audit list --category secrets --repository 101 --json
xcode-runner host audit list --category keys --since 7d --json
```

A `secrets.change` event identifies the item, operation, repository ID and store. The GitHub Actions editor reports edits made on its Mac and retries queued reports when it reconnects. A `secrets.refresh` failure can follow a successful edit. The `secrets.planningVariables` events identify candidate Macs that received workflow variables before job admission. The `secrets.values` events link a request to the submission and show refusal, confirmed delivery or a missing receipt. They omit secret and variable values.

Use `keys` events to check administrator changes, release key revisions, repository and account grants, recovery and rollback. Key IDs are local registry IDs. The log excludes credentials and key material.

### Explain a GitHub Actions assignment

```sh
xcode-runner host audit list --category dispatch --since 24h --json
xcode-runner host audit trace --dispatch 11111111-1111-1111-1111-111111111111 --json
xcode-runner host audit trace --github-run 123456 --attempt 2 --json
```

A reservation records either an assignment or count-only demand. Check the slots, labels and [runner ranking](#how-the-coordinator-ranks-macs) in `dispatch.candidate`. Follow pickup timeouts through `previousDispatchID`. The job that starts on a one-job runner can differ from the initial demand. Compare `demandRunID` and `demandJobID` with the actual `githubRunID` and `scaleSetJobID`. The numeric `actionsJobID` is a separate identifier.

The coordinator uses GitHub start messages and its existing Actions reads to resolve attempts. When GitHub has not confirmed the attempt, the filtered trace reports a gap. Omit `--attempt` to inspect all observed attempts. The absence of a match does not establish that no job ran.

For each dispatch, inspect `runner.received`, `runner.launched`, `runner.workerObserved`, `runner.listenerExit` and `runner.cleanup`. The coordinator can receive these events later or in a different order. The trace sorts the runner’s reports by their source sequence. Check `gaps` for missing exit or cleanup reports after release. A listener exit does not confirm the GitHub conclusion. On native Macs the observed process is GitHub’s `runsvc.sh` wrapper. Its `serviceExitStatus` or `serviceSignal` describes that service. The wrapper can restart the listener, so the individual listener’s status remains unknown. A VM launch means the job was sent to the guest. A missing guest status stays unknown. Older guests report an untyped `guestStatus`, while newer guests distinguish `exitStatus` and `signal`.

`startupMS` measures receipt to the first worker observation. `executionMS` on a listener exit measures the interval from worker observation until the host observes the exit of the native service or VM listener. For a VM this includes guest cache finalization and delivery of the exit report. Both use the executing Mac’s uptime. For pickup retries, inspect each dispatch and its predecessor separately.

### Explain a paired Mac run

Copy the submission ID from the Runs detail or the CLI's standard error. Run `xcode-runner host audit trace --submission ID --json`. If two Macs used the same ID, add `--client PAIRING_ID`. The summary describes the latest attempt. Earlier refusals, interrupted attempts and cleanup warnings remain in the event list.

Check `submission.candidate` for ranking, capacity and the reason for each exclusion or selection. Compare `submission.exit` with `submission.finished` before concluding that a successful process also returned its results.

### How the coordinator ranks Macs

For paired runs, archives and GitHub jobs, the coordinator tries the Mac with the lowest `weightedEstimate` first. A busy Mac can still win if its past runs were fast enough. The runner decides whether it can start the job.

In `submission.candidate` and `dispatch.candidate`, read the fields together.

- `estimate` uses recent successful runs. Check `unit` for seconds or a relative time. A Mac without an estimate uses the best candidate estimate as its `fallback`. If no candidate has an estimate, the fallback is 1.
- `activeOnMac` counts native and VM reservations from GitHub, paired jobs transferring their checkout or running, and archives assigned to the Mac. Waiting requests, result downloads and uploads do not count.
- `weightedEstimate` multiplies the estimate or fallback by `1 + activeOnMac`. With no estimates, this favors the Mac with fewer assignments. The `tieBreak` field identifies rotation or offer order when scores match.

### Trace an archive or TestFlight upload

Find an archive in `host audit list --category distribution --json`. Use `host audit trace --distribution ID --json` with its run ID. The archive, each upload attempt and subsequent App Store Connect checks share that ID. Check the actor on each event. A different client can request an upload or cancellation. Background checks use the system actor.

A failure before transfer can be retried. If a transfer is unconfirmed, check its status before acting. A confirmed upload may still be processing. Paired Macs see only repositories currently visible in distribution history. The coordinator retains audit events separately from archive files.

### Trace a signing request

On the coordinator or an Admin Mac, run `xcode-runner host audit list --category signing --json` and follow an `operationID` with `host audit trace --operation ID --json`. The actor identifies the requesting Mac. GitHub run checks supply the original and triggering accounts, commit, run ID and attempt. The trace separates authorization checks, input, signing, notarization, product transfer and the coordinator sending its receipt. Apple’s `notarizationID` remains visible if a later step fails. A sent receipt alone cannot confirm that a job saved the product.

### Use the shared cache in Xcode on this Mac

Update the coordinator, runners and paired Macs together. From a Git checkout, run the bundled CLI once, then build or test in Xcode as usual.

```sh
xcode-runner cache enable
xcode-runner cache status
```

`enable` adds an optional include to the project's existing configuration files. For configurations without a base file it adds a reference to `HomeCloud.xcconfig`. Review the project, configuration and `.gitignore` changes before committing them. Each developer runs `enable` in their own checkout to create the ignored `HomeCloud.local.xcconfig`. Run it again after adding a project or changing the GitHub remote.

Keep XcodeHomeRunner open for shared lookups. The app uses your pairing to read published results for the GitHub repository selected on the coordinator. The local compiler handles misses and keeps working offline. Local builds never publish results. Without a recognized GitHub remote, only the local cache is available.

`build --local`, `build-for-testing --local` and `test --local` use the same cache. For a standalone Swift package, use `--package` with the CLI. Opening `Package.swift` directly in Xcode doesn't load a project's configuration. [Source mapping](#shared-compilation-cache) affects paths in debugging information and tests that open files using `#filePath`.

Before working offline, warm the local cache for a scheme and destination. This builds the tests in fresh DerivedData, fetching cached results and compiling missing inputs on this Mac. It keeps the compiler cache, log and result bundle, then discards the test products.

```sh
xcode-runner cache warm --workspace App.xcworkspace --scheme App \
  --destination 'generic/platform=iOS Simulator'
```

`cache status` shows the local cache size and checks the coordinator connection. **Remote hits** counts requests sent to the coordinator since the local cache service started. Local hits skip the service. **Last CLI run** shows Xcode's latest measured hit rate for the local CLI, including local hits. **Not measured** means no counts are available. If you chose a custom compilation cache location in Xcode, local CLI builds use it too. The size then includes all projects using that location's compiler plugin.

Run `xcode-runner cache disable` to remove the settings that `enable` added in this checkout. This leaves cached compiler results on disk and preserves any configuration already present when you enabled the cache.

### Warm the compilation cache

A regular pull request build can fill the [shared compilation cache](#shared-compilation-cache). The coordinator publishes new results after it verifies the merge. No separate warm job is required.

Use `--warm-cache` to populate missing results explicitly, for example on a push to the repository’s configured cache branch. To build the test products once for all arm64 Simulator destinations, run the following command.

```sh
xcode-runner build-for-testing --warm-cache --workspace App.xcworkspace --scheme App \
  --destination 'generic/platform=iOS Simulator' --setting ARCHS=arm64
```

The runner starts with fresh DerivedData and removes it when the build ends. It keeps the log and result bundle, prints the cache counts and shows the build log on failure. This mode captures plain text from Xcode even if you pass `-quiet` or `-json`. It fails if Xcode reports no cacheable tasks and never retries without caching. Omit `--warm-cache` when you need the products for `test-without-building`. To warm a local cache, supply `--local --compilation-cache PATH`.

On native runners and VMs, `--warm-cache` asks the coordinator whether the job can contribute results. With write access, it uses an empty temporary compiler cache. With read-only access or no connection, it keeps the usual local cache. Explicit cache or plugin settings and custom xcconfig files retain control of the cache directory. Xcode skips the shared service for local hits, so an empty cache lets the coordinator serve existing results and collect missing ones. The runner removes the temporary cache when the job ends. Normal builds keep using the persistent repository cache on a Mac or a fresh copy of the verified seed in a VM. The coordinator still verifies the job and branch before publishing any results.

Cache preparation follows the [normal sharing rules](#shared-compilation-cache). The coordinator verifies a successful job before accepting any contributions.

### Run locally

Add `--local` to use Xcode on the current Mac. To reuse compiled tests, run `build-for-testing` and `test-without-building` locally with the same `--derived-data` directory. A test run removes DerivedData it created and keeps the log and result bundle.

## iOS Simulators

Use `--destination` for an existing device, or let the runner lease a Simulator.

```sh
"$runner" test --workspace App.xcworkspace --scheme App \
  --simulator-runtime com.apple.CoreSimulator.SimRuntime.iOS-27-3 \
  --simulator-device-type com.apple.CoreSimulator.SimDeviceType.iPhone-17-Pro
```

Find supported identifiers on the executing Mac with `xcrun simctl list runtimes --json`. The runner can download a missing runtime. Use `--fresh-simulator` for tests that change system data.

### Manage a runner’s Simulator runtimes

In the runner’s **Xcode → Simulator Runtimes** settings, choose **Add Runtime**, select a release and click **Install**. To do the same from the paired Mac, run the following commands.

```sh
"$runner" host runtimes list --available --mac mini
"$runner" host runtimes install iOS 27.3 --mac mini
```

Use a name or ID from `host runners`. Omit `--mac` for the paired coordinator or use `--local` for this Mac’s service. Installation continues if the client disconnects. Use `host runtimes list` to check progress. To install a runtime together with a new Xcode, use [Xcode distribution](NativeHost.md#install-the-same-xcode-on-several-runners).

## Shared execution limit

On a configured runner, local builds use the pool for their destination. To share a separate local pool across processes, run `"$runner" pool configure --pool-directory /path/to/pool --maximum-concurrent-jobs 4` and pass that directory to each build. Use `pool status` to inspect slots and `pool clean-simulators` to remove idle managed devices. Idle devices expire after 20 minutes by default.

## Shared compilation cache

Open **Runs** or use `xcode-runner host runs` to see how many cacheable compilation tasks were hits. For example, 243 hits out of 268 tasks is 91%. The JSON report includes `compilationCache.hits` and `compilationCache.cacheableTasks` when Xcode reports a summary. A missing measurement is different from zero hits. Quiet builds, runs without compilation, and older runners may omit it. Use `--cache-diagnostics` for individual compiler remarks.

A submitted workflow reports the counts for each measured job in its local summary. The run total divides all reported hits by all reported cacheable tasks, including jobs outside the short CLI listing. This measures compilation reuse. It does not measure package downloads or GitHub Actions cache restores.

Each runner keeps its own compiler cache. Submitted builds, submitted workflows and GitHub Actions jobs for the same recognized GitHub repository can reuse compiler output across checkouts on that Mac. For a repository without a recognized GitHub ID, the runner maps checkout paths inside a cache specific to the paired Mac and local Git repository. When a build moves to another Mac, the runner asks the coordinator for missing compiler results for that repository. A cache miss or an unavailable coordinator leaves the local compiler in charge. The runner uses the storage selected during setup. No shared folder or cache path is required.

The coordinator separates public and private entries by GitHub owner and repository ID. When the cache volume is more than 70% full, each runner reclaims idle compiler caches, oldest first. If disk usage is still above 50%, the coordinator continues with idle shared repository caches. Cleanup stops at 50% usage or when no eligible cache remains. Cleanup skips active builds and caches used in the last 24 hours, checks available capacity again before each deletion and leaves build outputs, workspaces and VM images intact. The coordinator also pauses new shared writes and reclaims idle shared caches below 16 GB free.

Client runs and manual workflow dispatches can read shared results. The coordinator checks the GitHub repository, run and registered runner before accepting results from a successful Actions job.

- A `pull_request` build can contribute new results when GitHub links the workflow attempt to exactly one matching PR. When the link is missing at startup, the runner can collect results locally and `--warm-cache` can still use an empty temporary cache. The coordinator checks the specific attempt at upload and rejects a missing or ambiguous association. Until the pull request merges, they remain hidden in the repository database. No job can read them. The coordinator resumes checking after a restart. It publishes results only if the workflow attempt that ran the job succeeded, the tested commit was the final PR head and the selected branch contains the merge commit. Closing without merging, replacing the head or changing the destination discards the old results. The coordinator backs off on temporary errors. It discards unverifiable results if GitHub denies access or the run or pull request no longer exists.
- A successful `push` job on the selected branch can populate the cache directly. Tag and release dispatches cannot contribute.
- Public repositories require a protected destination branch. The [branch setting](NativeHost.md#compiler-cache) follows GitHub’s current default unless an administrator selects another branch.

Simulator jobs, native macOS jobs and VMs use the same coordinator cache for a given repository. During a private job, a dedicated VM host can read that repository’s cache without a native client grant. The coordinator checks the paired Mac’s VM runner name, runner ID and GitHub job result before accepting compiler output, even when it arrives after the VM shuts down. Each VM discards its writable disk overlays after the job.

For public repositories, after the coordinator grants read access, a paired Mac can serve results it previously fetched from the coordinator for the same pairing, owner and repository. The guest never mounts the Mac’s cache. Writes from the guest stay out of this local copy. Pull request jobs can reuse these local copies while collecting newly compiled results for the coordinator. A trusted push that can contribute checks the coordinator for missing entries. The Mac also keeps the results that the coordinator returns during these jobs for the next guest. The Mac reclaims idle copies under the same storage limits as the shared cache.

Each runner stages up to 2 GiB of results across jobs. After 128 MiB it uses temporary files, provided the temporary volume has at least 16 GB free. The files are unlinked immediately and released with the last reference to their contents. If staging fills up or temporary storage is unavailable, the build continues locally.

Paired Macs compress compiler results with LZFSE for transmission in either direction when it reduces the payload size. Cache keys, the on-disk format and the size limits still use the original bytes.

The runner sends only entries missing from the coordinator, in batches of up to 256 MiB. When checking a verified PR upload, the coordinator counts entries it already holds for the same workflow attempt. If it has an action, it skips direct outputs used only by that action. The runner still offers shared and nested outputs because later batches can need them. Staged results remain unavailable to builds until the coordinator verifies the merge. It keeps each action with the outputs it first uses and sends the batches in order. Uploads start in the background when a job ends, even for a single result. The coordinator verifies the completed job before publishing its results. If GitHub still shows that runner’s job as in progress, the coordinator checks again after ten seconds. It skips results without a confirmed success. Jobs that finish during a transfer can share the next batch. Restarting a runner loses any unsent results. Use the cache hit counts above to measure reuse.

Source mapping changes the paths in debug information, coverage, `#filePath` and `__FILE__`. For a test that opens a source fixture, pass `--test-source-root-variable MY_SOURCE_ROOT` and read that variable in the test. To preserve real paths, use `--no-map-source-directory` and omit explicit prefix mappings. For a standalone local operation, select a cache with `--compilation-cache <directory>`.

## Inspect storage

`"$runner" host storage status --json` reads storage on **this Mac**. For another Mac, read `.activeStorageDirectory` from `host status` (paired coordinator) or `host status --mac NAME` (managed runner). See [service status and storage](HostOperations.md#service-status-json) for freshness and migration.

## Install the agent skill

Run `"$runner" init --client claude` or `"$runner" init --client agents`. Use `--dest "$HOME/.codex/skills"` for Codex, or `--print` to inspect the bundled skill.

## Update the installed host

Run `xcode-runner host update /path/to/XcodeHomeRunner.app [SSH_DESTINATIONS...]` from the selected signed app's bundled CLI in an independent management terminal, outside a running hosted job, local build or submitted workflow. Omit destinations, or use `--local`, to update this Mac. Destinations update sequentially after their existing work and cleanup finish. See [host replacement and recovery](HostOperations.md#replace-the-host-app-from-the-cli) for signature, compatibility and first-rollout requirements.
