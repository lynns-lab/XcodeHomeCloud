# Set up and manage a host

The dashboard runs on the Mac where you work. The host receives jobs and runs them itself or assigns them to paired runners. Runners need Apple silicon, macOS 26 or later, and Xcode 27.1 or later. Keep the runner account logged in and use trusted checkouts. Jobs have that account’s access to files and settings.

## Install

Copy the signed XcodeHomeRunner.app to the host. In the folder containing the app, run its installer as the runner account.

```sh
bash XcodeHomeRunner.app/Contents/Resources/HostSetup/install-runner-host.sh XcodeHomeRunner.app
```

The installer places the app in `~/Applications` and starts the host at login. Job data defaults to `~/Library/Application Support/XcodeRunnerKit/Storage`. To choose another folder on first install, pass its path as the last argument. On an existing host, use [Storage settings](HostOperations.md#move-storage).

## Show a host on another Mac

Put XcodeHomeRunner.app in `/Applications` on your dashboard Mac and open it. Both Macs need local network access for Bonjour.

1. On the host, open **Settings → Dashboards → Allow Dashboard…**.
2. Within five minutes, choose **File → Add Mac → Pair Host…** on the dashboard. Select the host and click **Continue**.
3. Compare the six-digit codes. If they match, choose **Pair** on the dashboard and **Allow** on the host.

A dashboard pairs with one host. To change hosts, disconnect the current one first. [Run a build or test](CLI.md#run-a-build-or-test) from your project checkout.

## Review GitHub Actions

Select **GitHub Actions** in the dashboard and choose a repository saved under **Repositories**. The managing host fetches the 30 most recent runs for the first repository when you open the page. Select another repository or refresh to load its latest runs. Select a run to inspect its attempt, jobs and steps. **View job log** opens the job on GitHub.

The host needs access to the repository with **Actions: Read**. Its GitHub token stays on the host. Jobs submitted through **New Run** use the current checkout and appear in **Runs**.

## Start a run from the dashboard

1. Select **Runs**. Click **+** in the toolbar or press **⌘N**, then choose **Build**, **Test** or **Workflow**.
2. Choose a workspace, project, `Package.swift` or workflow YAML file in a Git checkout on this Mac. Confirm the shared scheme and destination, or choose a workflow event.
3. Start the run. The dashboard sends uncommitted changes and unignored new files along with tracked sources. Closing the window keeps the job running. Quitting the app stops active dashboard jobs. It gives unfinished result transfers up to a minute and waits for downloaded archives to finish unpacking.

Press **⌘F** to search runs by project, scheme or Mac. Use the status filter next to the search field to narrow the list. In **Runs** and **GitHub Actions**, use the toolbar arrows or **⌘[** and **⌘]** to move between the list and a run. Press **⌘R** to refresh the current page.

Open a run to follow its progress. On the Mac that started a dashboard job, choose **Stop** to cancel it or **Run Again…** to review the options and submit the current contents of the checkout. Once the command exits, **Cancel Transfer…** discards an incomplete download after confirmation. Other paired Macs can see the status and timing. Logs, test results and workflow artifacts stay on the submitting Mac.

A workflow in which every job was skipped appears as **Skipped** when the runner and managing host both report workflow outcomes. Check the local workflow summary for results from older hosts.

The dashboard saves files under `XcodeRunnerOutput` at the checkout root. The CLI uses the output folder you specify. Both index returned files in the submitting Mac’s caches. If the cache is cleared, use Finder to open the original output.


## Pair other Macs

Install the app and its host service on each additional runner. In the runner’s **Settings → Roles**, turn off **Host**. Within five minutes, choose **Add Mac…** in the managing host’s settings, select the runner and click **Continue**. If the codes match, choose **Pair** on the managing host and **Allow** on the runner.

## Install the same Xcode on several runner Macs

### Authorize Xcode setup on a runner

To approve first-launch setup from your terminal, enroll the helper once per runner. During trusted provisioning, run these commands in the folder containing your verified XcodeHomeRunner.app.

```sh
setup=XcodeHomeRunner.app/Contents/Resources/HostSetup
sudo /bin/mkdir -p /Library/PrivilegedHelperTools
sudo /usr/bin/install -S -o root -g wheel -m 0755 "$setup/authorize-first-launch.sh" \
  /Library/PrivilegedHelperTools/lynnpd.xcodehomerunner.first-launch
```

### Distribute Xcode

From the Mac with the Xcode app, run the bundled CLI with the runners’ SSH destinations. Each account needs Remote Login, `python3` on its SSH path, and write access to `/Applications`.

```sh
/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner host install-xcode \
  /Applications/Xcode_27.3.app runner@mini.local runner@studio.local \
  --authorize-first-launch --platform iOS
```

If setup is pending, `sudo` prompts in this terminal. Approval installs Apple’s first-launch components and accepts the Xcode license. Each Mac saves **Xcode for jobs** after the requested runtimes are available. Repeat `--platform` for watchOS, tvOS or visionOS, or omit it for Xcode alone.

Rerun the command after a failure. It reuses the same build and continues with the remaining Macs. If another build has the same filename, rename the source app before retrying.

## Run a workflow from a dashboard

Each Mac that runs workflows needs the [matching workflow engine](Development.md#install-the-workflow-engine). From your project checkout, pass a workflow file it contains and an event it declares. The CLI uses `origin` for the GitHub repository name.

```sh
/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner workflow run \
  .github/workflows/ci.yml --event pull_request --base main --json
```

Jobs run serially on one Mac against the submitted checkout. Use GitHub Actions for workflows requiring repository secrets, a full GitHub webhook payload or cross-run concurrency. Results are in `XcodeRunnerOutput/<run ID>/`, including `summary.json`, `workflow.log` and uploaded artifacts.

## Connect GitHub

Only private repositories can run Actions jobs directly on a Mac. Disable fork PR workflows or require approval and review the code before approving a run. Restrict `pull_request_target` jobs to trusted code. Public repositories remain available in the Actions browser. They require an isolated VM for self-hosted execution.

Upgrade the manager and its managed runners together. Native listeners cannot accept work through a peer that predates the private-repository check. Stop any separately installed runner services before making a repository public.

1. In the host or paired dashboard’s **Settings → GitHub**, choose **Connect GitHub…**. Enter the code from the app on GitHub’s device page.
2. Choose **Add Organization…** in Settings for an organization. For a personal account, open **Repositories → Private** or **Repositories → Public** in the sidebar and choose **Add Repositories on GitHub…**. Install the [XcodeHomeRunner GitHub App](https://github.com/apps/xcodehomerunner) and select the repositories. An organization owner may need to approve the installation.
3. Click the **Repositories → Private** or **Repositories → Public**, reload the list, select repositories and choose **Save**. Each list saves its own changes. Select a Mac under **Runners** to change that Mac’s settings. Managing runners requires repository administration access.

### Configure a workflow

Set **Simulator jobs**, **macOS builds and tests**, and **Short checks** in each runner’s settings. Limits apply across repositories. Zero stops new jobs in that queue. Turn off **Take new jobs** to drain all queues on a Mac.

| Job | `runs-on` workload label |
| --- | --- |
| Simulator build or test | `xcode-runnerkit-simulator` (also `xcode-runnerkit`) |
| Native macOS build or test | `xcode-runnerkit-macos` |
| Short macOS check | `xcode-runnerkit-checks` |

For example, use `runs-on: [self-hosted, macOS, ARM64, xcode-runnerkit-simulator, ios-simulator-27.3]`. Use `xcode-27.3` to require the selected Xcode, or `xcode-installed-27.3` for a job that selects its own developer directory. Labels update when the managing host synchronizes. In workflow steps, invoke `exec "$XCODE_RUNNER_HOST_ROOT/bin/xcode-runner" …` to use the reserved slot and forward cancellation.

### Select repositories from the CLI

Use the same account and selection as the dashboard. List the repositories in one group, then add or remove a single repository by name. Replace PUBLIC_OWNER/PROJECT with an installed repository.

~~~sh
xcode-runner host repositories list --visibility private
xcode-runner host repositories list --visibility public
xcode-runner host repositories add PUBLIC_OWNER/PROJECT --visibility public
xcode-runner host repositories remove PUBLIC_OWNER/PROJECT --visibility public
~~~

If a repository changes visibility, deselect it and save, then select it again in its new group. A change in another group does not authorize it.

### Private SwiftPM dependencies

Grant the GitHub App **Contents: read** on the dependency repositories, sign in on the managing host with an account that can read them, and use HTTPS package URLs. Jobs can fetch any repository both grants cover. Select **Only select repositories** in the GitHub App installation to limit access.

## Verify an isolated public runner

Use a dedicated Apple silicon Mac with macOS 27 or later. The host and guest need the same build of XcodeHomeRunner. Keep the image on a private local APFS volume. Anyone who can change the template can change every subsequent job.

The host keeps one macOS guest ready after a trusted Xcode build. Each job gets a fresh system disk overlay, auxiliary storage, machine identity and compiler cache overlay. The host stops the VM and discards these writes after one job. The next job waits until the replacement guest has warmed up. No job can publish a cache. The template and cache must contain only material you would publish.

### Prepare the guest

Run these commands from a trusted checkout. Use a macOS 27 or later restore image from Apple, an installed Xcode, the signed app and the [macOS arm64 runner archive](https://github.com/actions/runner/releases/tag/v2.339.0). The script checks the archive against the pinned release digest. The Xcode installation must include everything needed to run macOS tests offline.

```sh
umask 077
app="$HOME/Applications/XcodeHomeRunner.app"
runner="$app/Contents/Helpers/xcode-runner"
image="$HOME/PublicRunner"
tools="$HOME/Tools.asif"
mkdir "$image"
"$runner" host vm install --image "$image" --restore-image "$HOME/Downloads/Restore.ipsw"
Scripts/make-public-tools.sh /Applications/Xcode.app "$tools"
```

The following step **accepts the Xcode license in the guest**. Run it only if you are authorized to do so. Provisioning uses temporary SSH access over a NAT adapter, copies Xcode from the read-only tools disk and installs the guest agent. Jobs have no network adapter or shared folders. If provisioning fails, start again with a new image directory. macOS processes the initial user settings only on first boot.

```sh
Scripts/provision-public-vm.sh "$image" "$tools" "$app" \
    "$HOME/Downloads/actions-runner-osx-arm64-2.339.0.tar.gz" --accept-guest-xcode-license
"$runner" host vm seed --image "$image"
"$runner" host vm verify --image "$image"
```

`seed` tests the bundled Swift and C package offline and checks reuse from a second clean guest before publishing the cache. `verify` runs two guests. The first writes to the home and cache directories and edits a source file. The second checks for those markers before building the original source. Each test uses a different checkout and DerivedData directory. Compare the preflight and job hit counts. The denominator includes only tasks that Xcode reports as cacheable.

With an updated guest agent, the host pauses each guest after preflight and resumes it before the check. Both guests check HTTPS access to GitHub and rejection of a loopback tunnel. Verification requires no pairing or GitHub registration. It can run while a native host is paused.

### Accept public jobs

This step registers a live scale set. Until you intend to accept work, stop after verification.

1. Update the manager and the dedicated Mac, then pair them. Click **Repositories → Public** on the manager or dashboard, select the public repositories and choose **Save**. Require approval for all external contributors in the repository's Actions settings. Review the workflow **and** the code before approval. Keep signing, deployment, private dependencies and credentials off this runner. Use a read-only workflow token and avoid privileged triggers that check out untrusted code.
2. Remove independent native services. On the dedicated Mac, set all three native job limits to zero and let existing jobs finish. If the Mac is paused, resume it only after disabling those queues. Disable the native login service with `launchctl disable "gui/$(id -u)/lynnpd.xcodehomerunner"` and stop it with `launchctl bootout "gui/$(id -u)/lynnpd.xcodehomerunner"`. The VM command requires exclusive ownership. When paused, it stays connected to the manager and waits for you to resume. Keep the managing host running.
3. Run `"$runner" host vm serve --image "$image" --selected-repositories` in the foreground. The terminal reports preflight cache hits and the repositories awaiting work. Each selected repository has its own listener. The VM count is shared across all of them. The next status exchange picks up saved changes. A guest that has received a job is never offered to a second repository. Use `runs-on: [self-hosted, macOS, ARM64, xcode-runnerkit-public]`. The manager checks visibility and fork approval when granting access and again before dispatch. Only the single-job configuration enters the VM. Use Control-C to stop the service, including any current job. A failed VM retries independently so that another VM can finish its job. Let the service finish removing its scale set before unpairing or deselecting the repository. If cleanup fails, restore access under the same pairing and restart the service before stopping it again.

The host listens for jobs while the guest is paused. Once a repository claims the guest, the host resumes it and waits for the guest to synchronize its clock before sending job credentials. Images with older agents stay running while idle. Update the app in the trusted image to enable idle suspension.

Use `--repository-id ID` instead of `--selected-repositories` to pin the service to one repository. Find its numeric ID with `xcode-runner host github status`. Existing pinned commands keep serving only that repository. The two modes have separate storage and VM count settings. When switching modes, start from the active image folder and check the VM count.

The guest proxy permits HTTPS CONNECT to selected GitHub endpoints and Actions storage on public IPv4 addresses. Tools must honor the proxy environment. SSH, arbitrary package hosts and direct network access are unavailable. GitHub and Azure storage can still carry job data outside the VM. Treat every file and credential in the guest as accessible to the workflow. See [GitHub's security guidance](https://docs.github.com/en/actions/reference/security/secure-use).

For a build inside a public workflow, pass `--compilation-cache "$XCODE_RUNNER_PUBLIC_CACHE" --map-source-directory --cache-diagnostics` to `xcode-runner`. The seed warms shared toolchain work. Project-specific changes last only for the current job. See [source mapping](CLI.md) for how remapping affects tests that use file paths.

## Manage a runner

Open **Runners** on the dashboard. Turn off **Take new jobs** to let current work finish. The runner confirms the change on its next status update and remembers it across restarts. Turn the switch on to resume.

**All Runners** shows the repository and VM status for each dedicated Mac running `host vm serve`. Select a Mac to see CPU load, memory pressure and available storage on the physical Mac. The VM settings show the guest OS, Xcode version, virtual CPUs and allocated memory. Preflight cache hits measure the trusted build that runs before the VM accepts a job. Workflow builds have their own cache results. The Mac stays in this group as **Offline** if the host stops receiving updates. Macs waiting for a service report stay in the same list.

**Concurrent VMs** defaults to one. Choose **2** to run two public jobs together, or use `xcode-runner host configure --mac "Runner" --vm-count 2`. Each VM has its own runner identity, GitHub session and writable disks. Both use the same read-only template and compiler cache. Check **Host Activity** under build load. Reducing the count lets the second guest finish its job. Pausing or moving storage drains both.

To move a public runner, enter an absolute path in **Storage folder** and save, or use `xcode-runner host configure --mac "Runner" --storage /Volumes/Builds/PublicVM`. Choose a new folder under a private directory on a local APFS volume with ownership enabled. Check that no other users have write access through sharing or ACLs. The command confirms the saved request. Check **Storage** for progress or errors. Once jobs finish, the runner copies the trusted template and cache and verifies two guests before switching. The original stays in place. Keep the same `serve --image` argument on restart. It identifies the saved selection for this pairing and repository. Mount the selected disk before starting the service. Use the active folder for maintenance commands such as `seed`.

**All Runners** shows available slots and waiting jobs for native builds, tests and private Actions jobs. A disabled queue has a limit of zero. Choose **Runner Settings…** on that Mac to change its Xcode, storage, labels or job limits. To run your first macOS build, give **macOS builds and tests** at least one slot and save the change. Set shared **Build Settings** and **Environment Variables** on the managing host. Hosted `xcode-runner` commands use these defaults. Override them with `--setting` or `--environment`. Use `--developer-directory` or `DEVELOPER_DIR` to override the runner’s Xcode for a job.

Use `host runners --text` for a workload summary. The default `host runners` output is JSON with names, IDs, free slots and workload counts when the runner reports them. Use `"$runner" host status --mac NAME` for one managed runner, or omit `--mac` for the paired host. Use `--local` for the service on the current Mac.

[Update a host, move storage or diagnose a queued job](HostOperations.md).
