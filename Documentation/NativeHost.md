# Set up XcodeHomeRunner

[Choose the roles for each Mac](../README.md). Runners need Apple silicon, macOS 26 or later, and Xcode 27.1 or later. Update the paired Mac, coordinator and runners together. Pairing and requests require matching protocol versions. Keep the runner account logged in and use trusted checkouts. Jobs have that account’s access to files and settings.

## Install

Use a copy of XcodeHomeRunner.app signed with a certificate. You can [build it from source](Development.md). Open it on the Mac you want to add. In the welcome window, choose **Set Up a Coordinator** to manage a group or **Add This Mac as a Runner** to join one. Choose **Runner storage** and confirm setup. If you already paired this Mac, open **Settings…** (⌘,) to set it up as a runner. Leave **Internal Storage** selected to use your Library folder or choose a connected, writable APFS volume. Setup creates a private XcodeRunnerKit folder at the root of the selected volume. If necessary, macOS asks for administrator access to enable ownership across that volume and protect its top-level folders from replacement by other accounts.

The selected location holds job files, Xcode builds, the compilation cache and new VM images. You can specify a different image folder during VM setup. Existing installations keep their saved locations. Keep an external disk connected while the runner is in use.

If Xcode can’t read the external disk, XcodeHomeRunner creates an APFS disk image on that disk and checks that Xcode can read it. You don’t need to change Xcode’s permissions in System Settings. macOS may still ask you to let XcodeHomeRunner use the disk.

To install from Terminal, run the installer as the runner account in the folder containing the app.

```sh
bash XcodeHomeRunner.app/Contents/Resources/HostSetup/install-runner-host.sh XcodeHomeRunner.app
```

The installer places the app in `~/Applications` and starts the XcodeHomeRunner service at login. Job data defaults to `~/Library/Application Support/XcodeRunnerKit.noindex/Storage`. To choose another folder on first install, pass its path as the last argument. To change an existing installation, use [Storage settings](HostOperations.md#move-storage).

## Show the coordinator and its runners on another Mac

On a managed native runner, open XcodeHomeRunner to see the coordinator and its runners. The group appears the first time the coordinator connects after both Macs update. You don't need to pair again or approve another Mac. You can still change **Take new jobs** on the runner while the coordinator is offline.

If the runner was already paired directly, the window uses that pairing to keep previous results available. Choosing **Disconnect Coordinator…** in **Settings → This Mac** leaves the group available through the runner’s own pairing. Each pairing has its own access level. The CLI keeps its existing destination.

Removing the runner from the coordinator’s list revokes automatic access. If you choose **Stop Management** on the runner, it asks the coordinator to revoke that access and deletes its local pairing even if the coordinator is offline. The runner stays in the coordinator’s list until you remove it there. If the coordinator was unreachable, it still accepts the old credential until you remove the runner.

### Pair a Mac and choose access

Put XcodeHomeRunner.app in `/Applications` on the Mac you want to pair. Both Macs need local network access for Bonjour.

1. On the coordinator, open **Macs & Access → Paired Macs → Allow Pairing…**.
2. Within five minutes, choose **File → Pairing → Pair Coordinator…** on the other Mac. Select the coordinator, choose **Developer** or **Admin** and click **Continue**.
3. Enter the six-digit code shown on the coordinator. Check the Mac name and requested access on the coordinator, then click **Allow** or **Allow Admin Access**.

A **Developer** can submit builds and tests and review run history. New pairings default to Developer. An **Admin** can also manage keys, change runner and repository settings, and grant or revoke Admin access for other Macs. TestFlight requests still require the app’s **Allowed Macs** selection and the GitHub permissions on each key.

On the coordinator or any paired Mac, open **Macs & Access** to see each Mac’s access level. Use the pairing ID to tell Macs with the same name apart. An Admin can choose a new access level next to another Mac. Check your own access in **Settings → This Mac**. Pairing again requires fresh approval.

When upgrading, review each paired Mac under **Macs & Access**. Previous key-only approvals do not grant Admin access. Approve the Macs that should also manage runners and other Macs. You can do this on the coordinator with `xcode-runner host pairing access --local --mac PAIRING_ID --set admin`.

A Mac pairs with one coordinator at a time. To switch coordinators, disconnect the current one first. [Run a build or test](CLI.md#run-a-build-or-test) from your project checkout.

## Review GitHub Actions

Open **Runs** to see app and CLI submissions alongside the 30 most recent GitHub Actions runs for each selected repository. Filter by source or status, or search by title, repository, branch, commit, event or duration. A branch symbol marks a GitHub run. Select it to see the workflow, trigger, branch and status. The overview shows the triggering account, linked pull requests and branch. Scheduled runs omit the account. Reruns show the new trigger and attempt number. The list shows the duration of each completed run next to its title. **Total duration** in the details shows the same interval, from the start of the latest attempt to GitHub’s last update. Both views omit the duration for skipped runs or when either time is missing or unreadable.

Open a completed run to see its artifact count and **Compilation cache hits** for the selected attempt. Expand a job or select it in the graph to see its counts when available. The attempt’s hit rate divides total hits by total cacheable tasks across measured jobs.

Each runner sends Xcode’s counts to the coordinator when the job ends. The coordinator saves them by repository and single-use runner ID, so they survive restarts, VM disposal and log expiration. For jobs without a report, the coordinator reads GitHub logs. If no runner reported, it reads the attempt archive for a combined total. Only counts reach the paired Mac.

**Not measured** means Xcode reported no cacheable tasks in the available records. **Partial** means some logs were unavailable. **Unavailable** means the coordinator could not retrieve the requested data. Choose **Retry Summary** to check again.

When you open a run, the paired Mac selects the first failed job, if any. If another job fails while the run is open, the paired Mac keeps your selection. Expand a job to see its steps. In a dependency graph, select a job to see its steps under the job’s name below the graph. The job shows the Mac’s name when the paired Mac can identify it. Control-click the job and choose **Copy Runner Name** for the registration name or **View job log** to read the log on GitHub. To open the workflow run, choose **Open run on GitHub** in the detail toolbar.

While the list is open, the paired Mac refreshes the selected repositories together. The coordinator sets a check time for each repository. The paired Mac schedules the next refresh for the latest of those times. Results appear together unless a reply takes more than two seconds longer than the first. Late results appear as they arrive. If a request is still pending when the next refresh starts, the paired Mac skips that repository for that round.

If a request for a repository’s runs fails, the paired Mac keeps the previous runs and retries that repository on the next refresh. If all requests fail, it retries after 30 seconds. Older coordinators that send no refresh interval require a manual refresh. Click **GitHub errors** below the list for details. Choose **Try Again** or **View → Refresh** (**⌘R**) to check now.

When you open a run, the paired Mac shows the status from the list until the coordinator reports the status of that attempt. While the details are open, the paired Mac checks for job and step updates on the coordinator’s schedule, even if all visible jobs have finished. If the coordinator hasn’t scheduled another check, the paired Mac checks again when the list shows a new attempt or a change in status or conclusion. Press **⌘R** to check right away.

If a check for job updates fails, the run summary and any previous jobs stay visible. The paired Mac retries at the next scheduled check or after 30 seconds if the coordinator hasn’t set a time. Choose **Try Again** below the jobs to retry immediately.

The coordinator needs access to the repository with **Actions: Read**. The GitHub token stays on the coordinator. Runs submitted through **New Run** use the current checkout and appear in **Runs**.

Macs paired with the same coordinator share GitHub results. When you refresh **Runs**, the coordinator reuses each repository’s list for at least 30 seconds. With more than five selected repositories, it waits six seconds per repository between checks (one minute for ten repositories). The coordinator checks an attempt and its jobs at most once every 10 seconds while the attempt runs and once every 30 seconds while it waits. An attempt can still be running after all visible jobs finish.

The coordinator keeps jobs for up to 30 recently checked attempts across all paired Macs. When a paired Mac requests a completed attempt by number, the coordinator reuses its cached jobs without contacting GitHub. If the request omits the number, the coordinator checks for a rerun when you reopen the run 30 seconds or more after the last check.

The coordinator uses conditional requests to check for changes. If GitHub asks it to wait or the account has 10% or less of its API quota left, the coordinator pauses these checks to reserve capacity for runner registration. It returns the last results with the time it checked them, or tells you when to try again if it has no results yet.

## Start a run from the paired Mac

1. Select **Runs**. Click **+** above the run list or press **⌘N**, then choose **Build**, **Test** or **Workflow**.
2. Choose a workspace, project, `Package.swift` or workflow YAML file in a Git checkout on this Mac. Confirm the shared scheme and destination, or choose a workflow event.
3. Start the run. The paired Mac sends uncommitted changes and unignored new files along with tracked sources. The run continues when you close the window.

If runs you started in the paired Mac are still active when you quit, XcodeHomeRunner asks for confirmation. **Cancel** is the default. Choose **Quit** to stop pending and active runs you started in the paired Mac. The app gives downloads up to a minute to finish and waits for downloaded results to finish unpacking. Runs started from the command line, GitHub Actions jobs and archives the coordinator has accepted keep going.

XcodeHomeRunner prevents idle sleep on each Mac while it handles a paired Mac or CLI run, including the wait for a runner. It also keeps the Mac running a GitHub Actions job awake. The display can still turn off. Closing the lid can put a Mac laptop to sleep and interrupt the run.

A run you submit from this Mac appears at the top of the list until the coordinator reports it. Select a run in the middle column to see its details on the right. Use the filter beside **+** to narrow the list by status or source. Press **⌘F** to search by project, scheme or Mac in the toolbar above the list. The terminal symbol marks a Mac run.

To give a Mac run or GitHub Actions workflow more room, double-click it, press Return or choose **Open Run** from its shortcut menu. Use the toolbar arrows or **⌘[** and **⌘]** to go back and forward.

When you return to **Runs** on the same coordinator, the paired Mac keeps your search, filters and selection. If the selected run no longer matches, its details stay open and a message appears below the list. If the coordinator stops responding, the window keeps the last results. Click the warning at the bottom of the sidebar to read the full error, or choose **Try Again**. If the sidebar is hidden, click the warning in the toolbar to show it.

Select a Mac run to see the submitting Mac, submission time, status, duration and runner. After the run ends, **Exit code** appears if the code is known and the status is neither **Success** nor **Skipped**. If **Failure** or **Could not complete run** appears with exit code 0, the command succeeded. Check **Results** on the submitting Mac for details. On the Mac where you started the run in the paired Mac, choose **Stop** in the detail toolbar to cancel it. Once the command exits, **Cancel Transfer…** beside the download discards the incomplete results after confirmation. **Results** then shows **Transfer stopped**. The command keeps its original status.

When the run and any transfer have ended, choose **Run Again…** in the detail toolbar to review the saved options and submit the current contents of the checkout. Other paired Macs can see the status and timing. Logs, test results and workflow artifacts stay on the submitting Mac.

If you started a run on another Mac, use that Mac to stop it. For a run you started outside the app on this Mac, cancel the CLI command or Swift task that started it. To rerun a CLI command, repeat it in Terminal.

For a local workflow, **Results** lists every job, including skipped jobs and allowed failures. A failed job shows the step and its last few lines of output when available. A workflow in which every job was skipped appears as **Skipped**.

The paired Mac saves files under `XcodeRunnerOutput` at the checkout root. The CLI uses the output folder you specify.

The paired Mac and CLI index returned files in the submitting Mac’s caches. If the cache is cleared, use Finder to open the original output. If the results folder is missing, **Results** shows its original path. After you restore the folder or fix its permissions, click **Check Again**.


## Repository secrets and variables

In **Repositories**, select a saved repository in the middle column and open **Secrets & Variables**. The detail pane shows the repository name. In the toolbar above the table, choose the storage destination and **Secrets** or **Variables**. Click **+** to add an entry. Use the pencil on a row to replace a secret or edit a variable, or the trash button to delete it. Saving in the sheet updates the selected store immediately. You can see variable values, but you can’t read back a secret.

The table refreshes when you select a repository or return to the app. Choose **View → Refresh** (⌘R) to check for changes at any time.

- **GitHub Actions** uses the GitHub CLI signed in on the Mac where you edit the value. Install `gh` in `/opt/homebrew/bin` or `/usr/local/bin` and run `gh auth login` with access to the repository. Choose **Repository** under **GitHub Actions** in the storage menu. To use an existing GitHub environment, open the menu again and choose its name. Public repositories use GitHub Actions only.
- **XcodeHomeRunner** stores a private repository’s values in the coordinator’s Keychain. Admins can edit them. Private runs that opt into this repository’s environment receive them. The stores are independent. Enter a value in each store if both need it.

For a trusted private checkout, select **Repository environment** in **New Run** or pass `--repository-environment OWNER/REPO` to a remote build, test or `workflow run`. Candidate native runners can use variables to evaluate workflow conditions and labels. The coordinator verifies the selected repository’s identity and private visibility with GitHub before providing secrets to the assigned runner. The option defaults to off. GitHub Actions jobs and archives never receive these values through this option.

Builds and tests get environment variables, including the corresponding `TEST_RUNNER_` entries for Xcode tests. Repository values take precedence over shared variables. Use distinct names for secrets and variables. Client workflows use `${{ secrets.NAME }}` and `${{ vars.NAME }}`.

Trust the paired Mac, native runners and the entire checkout, including local edits and dependencies. The checkout can read the values. Matching the Git remote helps catch mistakes but cannot prove that the code is trustworthy. Logs mask literal secret lines. Transformed values can still appear in output. Runs with secrets omit result bundles and workflow artifacts because those files can contain credentials. Nested workflow builds use temporary output by default. A workflow that writes files elsewhere, including with an explicit `--output-directory`, is responsible for protecting and removing them.

Each managed native runner starts with Developer access. An Admin can change its access under **Macs & Access**. This includes a native runner that also runs VMs. VM isolation keeps the credential on the physical Mac, out of reach of guests and VM jobs. The dedicated VM service clears this credential before starting guests. If it cannot read or update the pairing, startup stops and reports the error.

## Manage release keys

On the coordinator or a Mac with Admin access, open **Release Keys** and click **Add Key…**. Give the key a name and choose a source.

- **Coordinator Keychain** lists Developer ID Application identities already on the coordinator. Use the fingerprint to distinguish certificates with the same name.
- **Developer ID on This Mac** lets an Admin Mac send a selected identity to the coordinator over its paired connection. You do not need to export a file. macOS may ask you to allow access to the private key.
- **Developer ID Application (.p12)** installs a signing identity on the coordinator. Select the file and enter its password.
- **Apple Development (Automatic)** lets the coordinator obtain and renew a signing identity and profiles for [macOS app tests](#sign-macos-app-tests). **Apple Development on This Mac** and **Apple Development (.p12)** let you supply them yourself.
- **Apple Distribution (.p12)** installs a TestFlight signing identity on the coordinator.
- **App Store Connect (.p8)** registers a team API key for notarization, TestFlight or development provisioning. Select the private key file and enter the issuer ID and key ID. Choose each use separately.
- **Shared Secret** stores a token or UTF-8 file locally on the coordinator. Jobs receive the value. Use the dedicated Apple key types for signing and distribution.

Keys added in Coordinator Keychain start without permissions. **Configured In** shows which settings reference the key. To set up releases or TestFlight, choose **Set Up in Repository** and select the repository. For individual permissions, choose **Custom Permission…** or **Add Permission…** and select the repository and operation. You can revoke a permission even if the repository leaves the selection.

For GitHub OIDC permissions, select the GitHub account, workflow, branch and environment. The coordinator resolves the account to its numeric ID. **Sign macOS App Tests** and **Private XcodeHomeRunner Runs** apply across the private repository without those restrictions.

A shared secret uses the name you give it in each repository. Grant **GitHub Actions** for a push or manual dispatch on the selected branch. Give the job `id-token: write` and the selected GitHub Environment. Run `"$XCODE_RUNNER_HOST_ROOT/bin/xcode-runner" host shared-secret DEPLOY_TOKEN --output "$RUNNER_TEMP/token"` in the job. The command creates a new file accessible only to the current user. Remove the file when finished. Avoid printing or uploading it. In VMs, use `/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner` from an updated VM template.

Choose **Private XcodeHomeRunner Runs** only if you trust private jobs that use this repository’s environment to receive the secret without OIDC. The coordinator keeps shared secrets, TestFlight imports and Apple Distribution references local.

Use **Edit Key…** to replace a key for all its repositories. After replacing an App Store Connect key or distribution certificate, open each app under **TestFlight → Edit Signing…**, review the updated IDs and save. For a new certificate, select matching provisioning profiles for every bundle. **Remove Key…** clears its permissions and deletes the stored key material. Signing identities stay installed because other apps may use them. Keep the original .p8 safe until you verify recovery.

The coordinator returns only key details and permissions. Registration leaves GitHub secrets, release workflows and TestFlight settings unchanged.

### Sign macOS app tests

An Admin can grant a private repository access to an Apple Development identity. Only grant access if you trust the paired Macs, the native runners and all code they run, including uncommitted edits. A paired Mac can submit arbitrary code with a matching Git remote. The grant covers paired runs and native GitHub Actions jobs without GitHub OIDC. Other processes running under the same macOS account may be able to use the identity during a test.

[Register each runner Mac](https://developer.apple.com/help/account/devices/register-a-single-device/) using its provisioning UDID from System Information. Choose how to manage the certificate and profiles in **Release Keys**.

#### Let the coordinator manage development signing

1. Select an existing Apple Development identity and choose **Edit Key…**, or choose **Add Key…**. Select **Apple Development (Automatic)**.
2. Select a registered [App Store Connect team API key](https://developer.apple.com/documentation/appstoreconnectapi/creating-api-keys-for-app-store-connect-api) with access to certificates, devices, App IDs and profiles. If you need to add the key, choose **Add Key… → App Store Connect (.p8)** first. Individual API keys can't use provisioning endpoints.
3. Enter the Apple Developer team ID and the exact bundle IDs of the test host and its extensions, one per line. Each must match a registered App ID. The coordinator prefers an explicit ID over a wildcard. Select every Mac that can run the tests, including the coordinator if it accepts jobs, and click **Save**. Xcode resolves the signing settings after job assignment. A signed test assigned to a Mac outside your selection will fail.

The coordinator checks the registered devices, App IDs and signing assets with Apple. It reuses the saved identity and matching Mac development profiles when possible. If it needs a new certificate, it creates the private key locally and sends Apple a certificate signing request. The API key keeps its existing iCloud Keychain sync settings. It stays out of the checkout, signing job and build environment. The coordinator never revokes certificates or registers devices.

When a test requests signing within 30 days of certificate or profile expiration, the coordinator attempts renewal. Concurrent requests share the same operation. Use **Check Now** to check immediately. The coordinator verifies the requesting Mac against your selection before sending the signing identity.

If renewal fails, **Release Keys** shows the problem. Tests can keep using a valid set during an outage until it expires. The coordinator stops sending credentials when Apple reports a missing certificate, an inactive profile or a disabled Mac. [Disabling a Mac](https://developer.apple.com/help/account/devices/disable-or-enable-a-device/) invalidates profiles that include it. In **Edit Key…**, remove Macs you no longer use or choose a replacement API key if the old one changed.

Profiles issued through the [App Store Connect API](https://developer.apple.com/documentation/appstoreconnectapi/profiles) use manual signing in Xcode. The runner sets the signing style and profile for the configured macOS bundle IDs and team only for that build. In Xcode, use **Apple Development** for **Code Signing Identity**. A certificate name or SHA-1 fingerprint can stop matching after renewal. XcodeHomeRunner preserves explicit identity selections.

#### Supply your own identity and profiles

1. Choose Mac App Development profiles for the test host and its extensions. Include the development certificate and each runner Mac.
   - **Automatic signing:** Build the test configuration in Xcode on your development Mac. In Xcode 27.3, the Xcode-managed profiles are in `~/Library/Developer/Xcode/UserData/Provisioning Profiles/`. If Xcode reuses a profile that omits a new Mac, [move the matching profile out of the cache and build again](https://developer.apple.com/help/account/provisioning-profiles/edit-download-or-delete-profiles/).
   - **Manual signing:** [Create and download the profiles](https://developer.apple.com/help/account/provisioning-profiles/create-a-development-provisioning-profile/) specified by the targets’ signing settings.
2. In **Release Keys → Add Key…**, select **Apple Development on This Mac** and choose the certificate, or select **Apple Development (.p12)** and enter the file password. Select the matching `.provisionprofile` files together. Save and allow Keychain access if macOS asks.

When adding a Mac or renewing a profile, open **Edit Key…** and replace all the profiles together. Keep the certificate field empty to reuse the saved identity.

#### Grant test access

Select the identity, choose **Add Permission…**, select the private repository and confirm **Sign macOS App Tests**. Editing an identity preserves its grants. Check that the checkout’s GitHub remote uses the current owner and repository name.

Run `xcode-runner test` or `build-for-testing` with a macOS destination and a project or workspace. In GitHub Actions, use a native `xcode-runnerkit-macos` job. Xcode selects the profiles for each target. Package tests, Simulator-only builds and explicitly unsigned or ad hoc builds skip this identity.

The coordinator stores the identity and profiles in its local Keychain. It checks for a grant at dispatch and verifies the repository, grant and assignment when a build requests signing. The runner receives the identity over its paired connection and adds it to a temporary keychain. The CLI receives the signing status and, for automatic provisioning, the team, bundle IDs and profile UUIDs. Revoking the permission stops new signing requests.

Each command has its own temporary keychain, which the runner removes when the command exits. Concurrent builds on one Mac share a single copy of each identical profile. The runner removes it when the last build using it finishes. After an interruption, the service cleans up leftover signing files on startup. To check whether the coordinator authorized a request, look for `signing.development` in `xcode-runner host audit trace --submission ID` for a paired run or `xcode-runner host audit trace --dispatch ID` for a GitHub job.

If Xcode reports a missing profile, check the bundle ID in the error, including any extensions, and confirm that the profile includes this runner and the selected certificate.

### Recover release keys with iCloud Keychain

On the coordinator, open **Release Keys → iCloud Keychain…**. Choose **Enable iCloud Keychain** to move the release registry to the coordinator's iCloud Keychain. Existing installations stay local until you enable this. Use the signed, provisioned build and turn on **Passwords & Keychain** in iCloud settings.

This includes notarization keys, key and issuer IDs, repository grants, automatic signing settings and allowed GitHub accounts. For each registered or automatically selected Developer ID Application identity, XcodeHomeRunner saves the certificate and exportable private key in the same app-only Keychain item. macOS can ask for permission. If an identity is missing or does not allow export, its registration alone cannot restore a signing key. Check the warnings and use **Update Signing Identities** after changing certificates in Keychain Access.

Changes and removals sync to other devices using the same Apple Account. Delivery can take time. Before erasing the coordinator, open **iCloud Keychain…** on an Admin Mac using that Apple Account and confirm it has received the latest change. A successful save on the coordinator alone does not confirm delivery.

To restore after a clean install:

1. Stop the old coordinator, if available. Start the service on the replacement coordinator, sign in to the same Apple Account and turn on iCloud Keychain.
2. Open **iCloud Keychain…** on the replacement coordinator. Refresh, expand the previous coordinator's entry and check the date, keys and grants. Choose **Restore on This Mac**. This installs the identities in the login keychain and preserves the selected certificate. Run a signing test separately if needed. Other Macs do not install keys automatically.
3. Reconnect GitHub and select the matching repositories. Review the restored grants before running a release. Pair Macs again as needed and approve each one under **Macs & Access**.

If the previous registry has not arrived, check your Apple Account and refresh. To start over, choose the option shown on this Mac. You can still restore a registry that arrives later while the new registry is empty.

- On a clean installation, **Enable iCloud Keychain** creates a registry from the current local settings.
- If this Mac was already enrolled and its iCloud item is missing, **Start a New Release Keychain** creates an empty registry and clears Admin grants. It leaves the previous iCloud item intact.

Restoring changes which coordinator owns the registry. The previous coordinator loses access through XcodeHomeRunner once it receives the change. iCloud cannot invalidate an offline copy immediately. Restoring does not remove installed identities from the old Mac. Client approvals, pairing credentials, GitHub credentials, repository secrets and TestFlight settings stay local.

### Automatically sign and notarize macOS releases

1. On an Admin Mac, open **Repositories**, select a repository and choose **Distribution → Distribute a Mac App Directly → Set Up…**.
2. Choose an exportable Developer ID Application identity and an App Store Connect team API key from the same team. You can add either key here. Install the matching [Apple intermediate certificate](https://www.apple.com/certificateauthority/) on the coordinator. If the team already uses a different identity, review **Automatic Signing** in **Release Keys → Apple Services** before changing it for the whole team.
3. Choose the personal GitHub account that runs the release. Click **Review Permissions**, check the repository, account and keys, then click **Allow Distribution**. The coordinator registers any new keys and adds only the missing signing and notarization permissions. Allow export if macOS prompts. Repeat for other accounts.

   To sign the coordinator's fixed test sample, grant **Test Signing** and install [test-signing.yml](Workflows/test-signing.yml). The GitHub App and connected account need [Actions write access](https://docs.github.com/en/rest/actions/workflows#create-a-workflow-dispatch-event) to dispatch signing tests. For a VM job use `xcode-runnerkit-public` and the VM CLI path above. An Admin can explicitly allow local sample tests on a Developer ID identity.
4. Give the coordinator’s GitHub App [Actions read access](https://docs.github.com/en/rest/actions/workflow-jobs#list-jobs-for-a-workflow-run-attempt) on selected repositories and [Contents read access](https://docs.github.com/en/rest/commits/commits#compare-two-commits) for tag releases. Protect the default branch and the **release-signing** environment. Review who can change the workflow, inputs, dependencies and artifacts. Restrict deployment branches and tags, and require approval for releases. Grant `id-token: write` only to the signing job in `.github/workflows/release.yml`. Run it on a private native runner or an XcodeHomeCloud VM. Use a manual dispatch on the default branch or push a tag at a commit in that branch’s history. **Check on GitHub** checks branch protection and whether GitHub has enabled the workflow. It does not run a job or verify the environment rules.
5. Make [sign-release.swift](../Scripts/sign-release.swift) from a reviewed XcodeHomeCloud revision available to the job. Run it after building the product. Pass the team ID, product path, a new output path and any nested signing targets relative to the product.

```sh
swift Scripts/sign-release.swift "$TEAM_ID" Build/Example.app Example.zip Contents/Frameworks/Helper.framework
swift Scripts/sign-release.swift "$TEAM_ID" Build/Tools Tools.zip libexec/tool libexec/libSupport.dylib
swift Scripts/sign-release.swift "$TEAM_ID" Build/Example.dmg Signed.dmg
```

The script sends files and relative links within the product. The coordinator uses its build storage and removes the upload after extracting it to make room for the signed product. Use the actual file path for each nested target. The coordinator signs nested targets first and preserves signing identifiers and entitlements from existing code signatures. An app, standalone executable or disk image is itself a target. A plain directory needs explicit targets. The coordinator submits the result to Apple and returns a ZIP, or a disk image for DMG input. Apps and disk images get stapled tickets. To distribute a disk image, use the signed app from the ZIP to build the image before signing the image. The coordinator never mounts it. When signing a disk image, the coordinator preserves its staged identifier and verifies the SHA-256 of the signed image against Apple’s log before stapling. The client prints a JSON receipt with `notary_submission_id` and `signing_certificate_sha1` for the returned product. Use the disk image’s receipt for the final release metadata.

The coordinator checks a single-use GitHub OIDC audience bound to the team and package digest. It compares the repository, visibility, workflow, commit, current attempt and running job with GitHub and its own runner assignment. Both the original actor and the person starting a rerun must be allowed. Revoking access during transfer or notarization prevents delivery. The coordinator passes the API key to notarytool through a private file descriptor. Jobs receive only the product. The existing VM network authorization command remains independent.

The coordinator reuses the identity stored in iCloud Keychain. With local storage, it saves the prepared identity alongside the team’s notarization key in Coordinator Keychain. Each authorized job imports the selected identity into a temporary file-based keychain restricted to codesign. The coordinator deletes the keychain before notarization. If the current identity is missing, the job asks you to prepare it instead of exporting a private key during the run.

These checks govern the signing service. Native jobs under the coordinator’s macOS account can use installed signing identities independently of the service. Run only trusted native jobs on that Mac and keep its VM limit at zero.

### Upgrade an existing coordinator

Stop older coordinators and update the app, clients and runners together. Update [sign-release.swift](../Scripts/sign-release.swift) in each release workflow. Custom clients must answer a new OIDC challenge if the previous token is about to expire during a long signing or notarization job.

Open **Release Keys** on the active coordinator. Existing automatic signing registrations keep their prepared certificate fingerprint. An unregistered prepared certificate becomes a signing identity. When a registered identity has narrower repository access, review the missing permissions on both keys. A missing certificate needs setup. Restoring a keychain never runs a signing test.

The coordinator matches existing TestFlight registrations by issuer, key ID and key material. It retains signing profiles, build history, archives and unconfirmed uploads. It removes the old local credential only after reading back the matching key and saved configuration. If cleanup fails, the coordinator shows a warning and retries. If the original key is unavailable, or the ID belongs to different material, review the affected repository and select the correct key. Migrating a key grants no TestFlight access. Complete the GitHub setup below before your next release. Keep the old coordinator stopped. GitHub secrets are independent copies. Register the original files and retire any workflow access to the old copies after verifying the new setup.

## Archive a private iOS app for TestFlight

Update XcodeHomeRunner on the paired Mac, coordinator and private runners. The GitHub App and connected user need **Contents** read and **Actions** write access on the selected private repository. Give at least one private runner an iOS slot under **Simulator jobs**. VM slots never take archive requests. Use compatible Xcode versions on the runner and the coordinator.

### Set up authorization

Copy [testflight-read.yml](Workflows/testflight-read.yml) and [testflight-upload.yml](Workflows/testflight-upload.yml) to `.github/workflows` on the protected default branch of the app repository. Each job uses a private runner without checking out the app. It answers a one-time GitHub OIDC challenge. The coordinator checks the dispatch receipt, workflow, commit, actor, original attempt and live runner before using either key.

Create the **testflight-read** and **testflight-upload** GitHub Environments and restrict them to the default branch. To require a human decision before distribution, configure required reviewers on **testflight-upload**. Leave reads unattended for automatic status checks. OIDC verifies a job. GitHub enforces the environment’s approval rules separately.

### Set up signing

1. Save the repository under **Repositories → Private**. In **Repositories**, select the repository, choose **Distribution → Distribute with TestFlight → Set Up…**, then **Set Up Signing…**. Use the coordinator or a Mac with Admin access.
2. Enter a trusted branch, the path to the project or workspace from the repository root, the shared scheme and the marketing version. The scheme must archive an iOS app in Release. Leave the build number blank to allocate the next integer. The app and its extensions must use the supplied `CURRENT_PROJECT_VERSION`.
3. Enter the team ID, bundle ID and numeric Apple ID. Click **Choose Signing Keys**. Select the registered Apple Distribution identity or import a password-protected .p12. Select the App Store provisioning profiles for all bundles together. Replacing a certificate requires matching profiles.
4. Select a registered App Store Connect key, or import the .p8 with its issuer and key IDs. Click **Review Mac Access**, select the **Allowed Macs** and click **Save Signing Settings**. If you pair a Mac again, approve its new pairing.
5. Review the permissions for the coordinator’s connected GitHub account and click **Allow TestFlight**. The read workflow can view builds. The upload workflow can sign and upload the app in the same job. If you cancel this step, the signing settings remain saved. Choose **Review TestFlight Permissions…** to finish later.

Removing the distribution settings leaves the registered keys and installed profiles available to other apps. Treat all native jobs on the coordinator and its runners as trusted. A process running as the same macOS user can access that user’s files and may be able to use installed signing identities. Repository settings select a key for a build and do not isolate processes running under the same user.

### Archive and upload

Choose **Runs → + → Archive**, select the repository, choose **Get Build Number** and review the branch, commit, team and build number. Starting the archive checks the number again. Follow pending authorizations in **Runs**. Each upload and each batch of status checks requests fresh authorization. The coordinator downloads the pinned GitHub source archive. Local edits, Git history and submodule contents are absent. The selected private runner must be able to resolve the app’s dependencies.

On a paired Mac, open the run in **Runs**. On the coordinator, select the repository in **Repositories**, choose **Distribution → Distribute with TestFlight → View Settings…** and open the run under **Archives**. **Waiting for a runner** changes to **Archiving** when a runner accepts the job. The details show which Mac took it. Choose **Cancel Archive** while waiting or building. During **Preparing upload**, choose **Cancel Upload** to keep the archive for a later retry. Once **Uploading** appears, you can no longer cancel.

If an archive command fails, choose **View Output** in the run details. The coordinator keeps up to the last 64 KiB of that command’s output for the archive retention period. Anyone who can view the run can read this output, so keep secrets out of build scripts’ messages. Signing, export and upload logs are excluded.

**Archive Only** keeps an unsigned archive on the coordinator for the configured retention period. Open the run and choose **Upload to TestFlight** to sign and send it later. **TestFlight** starts both steps after confirmation. **Internal testing only** permanently limits that build to internal testing. With [automatic distribution](https://developer.apple.com/help/app-store-connect/test-a-beta-version/add-internal-testers/), an internal group may receive the upload. The paired Mac does not add testers or submit the app for review.

The coordinator verifies the archive digest, exports a signed IPA and checks the signing team, bundle IDs, versions and build numbers before submitting it to Apple. Closing the paired Mac does not stop an accepted release. A failure before transfer allows **Retry Upload**. If delivery is uncertain, use **Check Status** to look for the original build. Apple may still be [processing the upload](https://developer.apple.com/help/app-store-connect/manage-builds/upload-builds/). Resolve export compliance requests in App Store Connect.

## Pair additional runners

Follow the [installation steps](#install) on each additional runner. If the runner isn’t already waiting to pair, open **Settings…** on the runner and turn off **Coordinator**. Within five minutes, open **Runners** on the coordinator or a Mac with Admin access and click **+** (**Add Runner…**) in the toolbar. Select the runner and click **Continue**. Enter the six-digit code shown on the runner, then choose **Allow** on the runner.

If you use **Set Up as a Runner…** to add the Mac you’re using, choose **Pair**. The local service checks the code automatically.

## Install the same Xcode on several runners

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

## Run a workflow from a paired Mac

Each Mac that runs workflows needs the [matching workflow engine](Development.md#install-the-workflow-engine). From your project checkout, pass a workflow file it contains and an event it declares. The CLI uses `origin` for the GitHub repository name.

```sh
/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner workflow run \
  .github/workflows/ci.yml --event pull_request --base main --json
```

The coordinator looks up the checkout in the latest repository list from its GitHub App. Job conditions and steps can use `github.repository_id` and `github.repository_owner_id` as strings. Steps also receive `GITHUB_REPOSITORY_ID` and `GITHUB_REPOSITORY_OWNER_ID`. This lookup requires no `--repository-environment` option.

The simulated `github.event.repository` includes `full_name`, `name`, `owner.login` and `default_branch`. The coordinator adds numeric `id` and `owner.id` and the boolean `private` flag when available. For `pull_request`, the head and base refer to the same repository. The simulation has no PR number.

If the coordinator cannot find an ID, the corresponding context value is empty. Other jobs can still run. If all jobs skip, the command exits with status 0 and reports `skipped`. The text result and the `message` field in `--json` and `summary.json` identify any missing IDs. Check the app’s access and [refresh the repository list](#connect-github) with ⌘R or `xcode-runner host github reload`. Update the coordinator and runners together and install the matching engine on each runner. Older runners can skip jobs without this message.

Jobs run serially on one Mac against the submitted checkout. For local workflow inputs, see [Repository secrets and variables](#repository-secrets-and-variables). Use GitHub Actions for the `xcode-runnerkit-public` VM label, GitHub-stored secrets, a full GitHub webhook payload or cross-run concurrency. Results are in `XcodeRunnerOutput/<run ID>.noindex/`, including `summary.json`, `workflow.log` and uploaded artifacts.

## Connect GitHub

For a private repository, choose a native Mac or an isolated VM with each job’s `runs-on` label. Public repositories can use only VMs. Select each repository once under its GitHub visibility. If its visibility changes, deselect it and save, then select it again and save to approve the change.

For private repositories, disable fork PR workflows or require approval. For public repositories, require approval for all external contributors. Review the workflow and code before approval. Restrict `pull_request_target` jobs to trusted code.

Upgrade the coordinator and its managed runners together. The coordinator listens for GitHub jobs and hands them to Macs with a free slot. Stop any separately installed runner services before making a repository public.

1. On the coordinator or a Mac with Admin access, open **GitHub** and choose **Connect GitHub…**. Enter the code from the app on GitHub’s device page.
2. Open **Repositories** in the sidebar and choose **Private** or **Public**. Click **+** in the toolbar and choose **Add Repositories on GitHub…** or **Add Organization…**. Install the [XcodeHomeRunner GitHub App](https://github.com/apps/xcodehomerunner) and select the repositories. An organization owner may need to approve the installation.
3. When you return from GitHub, the list refreshes automatically. Open each repository you want, turn on **Selected**, then choose **Save**. Each list saves its own changes. Managing runners requires repository administration access.

The list also refreshes when you open it or choose **View → Refresh** (⌘R). Press **⌘F** to search by owner or repository name. If the list has more than one owner, use the filter beside **+** to choose one.

**Other** appears for internal repositories, repositories with unverified visibility and runner registrations whose repositories are no longer listed. If the repository is still listed, its registration stays in that repository’s pane. Click a warning in the toolbar for problems that affect the list, or a message on a row for details about that repository.

### Run workflows during quiet hours

An administrator can open **Administration → Idle Jobs** on the coordinator or an updated paired Mac. Choose **Add Workflow**, select a repository and enter a workflow filename and Git ref. Expand **Runs-on labels and inputs** to enter inputs as a JSON object with string values. Use a workflow with `workflow_dispatch`. For private repositories, copy the job’s `runs-on` labels into **Runs-on labels**, separated by commas. In JSON, use a `runsOn` array such as `["xcode-runnerkit-simulator", "xcode-27.3"]`. Enter `xcode-runnerkit-public` for a private VM job. Public jobs use the VM queue automatically. The [GitHub App and connected account need Actions write access](https://docs.github.com/en/rest/actions/workflows#create-a-workflow-dispatch-event). Inputs are stored in plain text. Keep secrets in GitHub.

Choose **Save** to apply the schedule. If another administrator saved changes first, their schedule stays in effect. Copy any edits you want to keep, then choose **Load Saved Schedule** to discard your draft and edit the latest schedule.

The default window runs from 02:00 until 08:00 Japan time. The coordinator waits for ten quiet minutes across the pool. It checks GitHub demand and reservations, client submissions, native slots and VM jobs. It skips workflows without a matching runner offer. The coordinator holds new dispatches when a configured queue disconnects or a native runner cannot report capacity. Updated runners report the latest local slot admission. On older runners, a direct `--local` build can start and finish between capacity checks without being observed.

The coordinator submits one workflow at a time and moves through the list repeatedly. An ordinary job restarts the quiet period. The current workflow can finish when ordinary work arrives, the window closes or you turn off idle jobs. After a restart, the coordinator checks the recorded run on GitHub before submitting more work.

To inspect the schedule, current run and last result, run `xcode-runner host github idle-jobs`. To replace the schedule, use the numeric repository ID from `xcode-runner host github status` and your workflow's inputs.

```sh
xcode-runner host github idle-jobs --apply - <<'JSON'
{
  "enabled": true,
  "startHour": 2,
  "endHour": 8,
  "quietMinutes": 10,
  "workflows": [
    {"repository": 123, "file": "checks.yml", "ref": "main", "inputs": {"scope": "idle"}}
  ]
}
JSON
```

If the dispatch response was lost, check GitHub Actions for a queued or running workflow. Once you have confirmed the workflow is no longer active, choose **Clear Dispatch** or run `xcode-runner host github idle-jobs --acknowledge UUID` with the dispatch ID from `state.active.id`. The coordinator waits for a new quiet period.

### Configure a workflow

For native jobs, set the limits for **Simulator jobs**, **macOS builds and tests**, and **Short checks** under **Status & Jobs**. For VM jobs, [enable VM slots](#accept-vm-jobs) under **Actions VMs**. Limits apply across repositories. Zero stops new jobs in that queue. Turn off **Take new jobs** to drain all queues on a Mac.

| Job | `runs-on` workload label |
| --- | --- |
| Native Simulator build or test (private) | `xcode-runnerkit-simulator` (also `xcode-runnerkit`) |
| Native macOS build or test (private) | `xcode-runnerkit-macos` |
| Short native macOS check (private) | `xcode-runnerkit-checks` |
| Disposable macOS VM (private or public) | `xcode-runnerkit-public` |

To run a private job in a VM, use `runs-on: xcode-runnerkit-public` on its own. The label selects the VM pool and leaves repository visibility unchanged. Other jobs in the same workflow can keep their native labels.

For a native job, use a label list such as `runs-on: [xcode-runnerkit-simulator, ios-simulator-27.3]`. Use `xcode-27.3` to require the selected Xcode, or `xcode-installed-27.3` for a job that selects its own developer directory. The coordinator advertises only labels shared by the Macs configured for this repository and workload. A job requiring a runtime installed on only some of those Macs stays queued on GitHub. Labels update when the coordinator synchronizes. In workflow steps, invoke `exec "$XCODE_RUNNER_HOST_ROOT/bin/xcode-runner" …` to use the reserved slot and forward cancellation.

### Select repositories from the CLI

Use the same account and selection as the paired Mac. List the repositories in one group, then add or remove a single repository by name. Replace PUBLIC_OWNER/PROJECT with an installed repository.

~~~sh
xcode-runner host repositories list --visibility private
xcode-runner host repositories list --visibility public
xcode-runner host repositories add PUBLIC_OWNER/PROJECT --visibility public
xcode-runner host repositories remove PUBLIC_OWNER/PROJECT --visibility public
~~~

`list` prints a JSON array. `add` and `remove` print one object with the same fields as a list entry (`id`, `fullName`, `selected` and `requiresReauthorization`). Check `selected` for the coordinator’s saved selection. If the coordinator refuses the change, the command prints the reason to standard error and exits with a nonzero status.

The coordinator registers or removes runners after it replies. Use `xcode-runner host github status` to check `runnerStatuses` and `errorMessage`.

If a repository changes visibility, deselect it and save, then select it again in its new group. A change in another group does not authorize it.

### Private SwiftPM dependencies

Grant the GitHub App **Contents: read** on the dependency repositories, sign in on the coordinator with an account that can read them, and use HTTPS package URLs. Jobs can fetch any repository both grants cover. Select **Only select repositories** in the GitHub App installation to limit access.

## Verify an isolated VM runner

Use an Apple silicon Mac with macOS 27 or later and a signed installation of XcodeHomeRunner. Keep the VM limit at zero on Macs that hold signing keys or sensitive data. A dedicated Mac reduces the impact of a failure in XcodeHomeRunner or the virtualization software. Keep the image on a private local APFS volume. Anyone who can change the template can change every subsequent job.

For each enabled VM slot, the service starts a sandboxed helper and gives it a bookmark to a disposable APFS copy of the template. The helper prepares one macOS guest with a trusted Xcode build. Each job gets a fresh system disk overlay, auxiliary storage, machine identity and compiler cache overlay. The service stops the VM and discards these writes after one job. The next job waits until the replacement guest has warmed up. Only setup can replace the template and its cache seed. Both must contain only public material. The coordinator keeps shared compiler results separate by repository, owner and visibility.

### Prepare the guest

In **Runners**, select the Mac and choose **Actions VMs → Set Up…**. Choose **Create New** and select Xcode on that Mac. Setup checks that its Swift toolchain can load the verification package before downloading macOS. Leave the restore image blank to download macOS from Apple. Leave the new image folder blank for managed storage, or name a new folder on a private APFS volume with ownership enabled. Use **Use Existing** to verify a trusted template you already prepared.

To run a different macOS version, enter the path to an Apple IPSW on the runner under **Restore image**. The guest needs macOS 26 or later, an image that supports the Mac, and a version of Xcode that runs on that guest. All VM slots on one Mac use the same template.

For macOS 26, also check the macOS license box if you are authorized to accept the agreement. The runner uses Vision and a temporary VNC console to complete Setup Assistant in English, create the builder account and turn on Remote Login. The console stops accepting connections before the runner attaches the VM and closes before SSH setup starts. This depends on private Virtualization APIs and the guest’s setup screens. If the runner cannot recognize a required screen, setup stops and reports the step. macOS 27 and later use Apple’s guest provisioning API.

To run iOS tests, select the installed builds under **iOS Simulator Runtimes**. The list shows iOS 17 and later builds available to the selected Xcode on the runner. The verification package requires iOS 17. Match the build number as well as the OS version if the Mac has more than one build. Leave the list empty for macOS-only jobs.

The CLI can start the same setup on the paired coordinator. Use `--mac NAME` for a managed runner or `--local` for this Mac’s running service. All paths refer to the target Mac. Creating an image downloads the Actions runner and **accepts the Xcode license in the guest**. Only proceed if authorized.

```sh
xcode-runner host vm setup --xcode /Applications/Xcode.app --accept-guest-xcode-license
xcode-runner host status
```

Use `xcode-runner host runtimes list` to find build numbers on the same Mac. Repeat `--ios-runtime-build` for each build you want in the image. For example, to include iOS 17.5, 18.6, 26.5 and 27.3 on a Mac with those builds installed, run

```sh
xcode-runner host vm setup --xcode /Applications/Xcode_27.3.app --accept-guest-xcode-license \
    --ios-runtime-build 21F79 --ios-runtime-build 22G86 --ios-runtime-build 23F77 --ios-runtime-build 24C64
```

Setup copies the selected Xcode and streams the installed runtime images into the trusted guest once. Allow space for one copy of each in the template. The VMs share the template's blocks and write to separate overlays. VM jobs have no access to the physical Mac's developer directories or Simulator data. Later changes on the Mac require a new image.

For example, to create a macOS 26.6 guest on a Mac running macOS 27.3, authorize both license agreements and supply the local IPSW.

```sh
xcode-runner host vm setup --xcode /Applications/Xcode_27.3.app \
    --restore-image /Volumes/Images/UniversalMac_26.6_25G72_Restore.ipsw \
    --accept-guest-macos-license --accept-guest-xcode-license
```

To register an existing template, run `xcode-runner host vm setup --existing --image /path/to/template`. Selecting the already attached folder keeps it in place and reports that verification was not repeated.

Setup continues after you disconnect. Check the selected Mac’s pane or `vmSetup` in `host status` with the same destination options. XcodeHomeRunner verifies isolation and compiler cache reuse before enabling a new image. Initial setup keeps VM jobs off. To replace an attached image, use the same setup commands while the service stays running. Setup borrows one VM slot after its current guest and cleanup finish; other slots can continue serving jobs during verification. Once verification succeeds, all remaining VM jobs and VM cleanup finish before the image changes. Native jobs keep running. The VM count, native limits and pause settings stay as configured, including changes made during setup. Failed or cancelled verification keeps the previous image. Shared Simulator slots must have a nonzero limit to run verification. If creation fails, check the reported folder before retrying with a new one. If only verification failed, retry with **Use Existing**. Keep XcodeHomeRunner running throughout setup.

### Prepare an image manually

Run these commands from a trusted checkout. Use a macOS 26 or later restore image from Apple, an installed Xcode, the signed app and the [macOS arm64 runner archive](https://github.com/actions/runner/releases/tag/v2.339.0). The script checks the archive against the pinned release digest. The Xcode installation must include everything needed to run macOS tests offline.

```sh
umask 077
app="$HOME/Applications/XcodeHomeRunner.app"
runner="$app/Contents/Helpers/xcode-runner"
image="$HOME/PublicRunner"
tools="$HOME/Tools.asif"
mkdir "$image"
export DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer
"$runner" host vm install --image "$image" --restore-image "$HOME/Downloads/Restore.ipsw"
Scripts/make-public-tools.sh /Applications/Xcode.app "$tools"
```

The following step **accepts the Xcode license in the guest**. For macOS 26, add `--accept-guest-macos-license` immediately after `--accept-guest-xcode-license` to authorize Setup Assistant to accept the macOS license. Run the script only if you are authorized to accept the applicable agreements. Provisioning uses temporary SSH access over a NAT adapter, copies Xcode from the read-only tools disk and installs the guest agent. Jobs have no network adapter or shared folders. If provisioning fails, start again with a new image directory. macOS processes the initial user settings only on first boot.

```sh
Scripts/provision-public-vm.sh "$image" "$tools" "$app" \
    "$HOME/Downloads/actions-runner-osx-arm64-2.339.0.tar.gz" --accept-guest-xcode-license
"$runner" host vm seed --image "$image"
"$runner" host vm verify --image "$image"
```

To include iOS runtimes, pass `--ios-runtime-build` for each installed build to `host vm install`. This adds space to the sparse disk for the selected images. Append the same build numbers as positional arguments after the license flags in the provisioning command, for example `21F79 22G86 23F77 24C64`. The second verification guest runs the bundled test package on an iPhone Simulator for each selected runtime. Check the reported builds before enabling jobs.

`seed` tests the bundled Swift and C package offline and checks reuse from a second clean guest before publishing the cache. `verify` runs two guests. The first writes to the home and cache directories and edits a source file. The second checks for those markers before building the original source. Each test uses a different checkout and DerivedData directory. Compare the preflight and job hit counts. The denominator includes only tasks that Xcode reports as cacheable.

With an updated guest agent, the service pauses each guest after preflight and resumes it before the check. Both guests check HTTPS access to GitHub and rejection of a loopback tunnel. Verification requires no pairing or GitHub registration. It can run while the native runner is paused.

### Accept VM jobs

1. Update the coordinator and VM hosts. Pair additional runners before attaching their images. [Connect GitHub](#connect-github) and save your selection under **Repositories → Private** or **Repositories → Public**. Previously selected private repositories can use VMs after the update. Use read-only tokens and avoid privileged triggers that check out untrusted code.
2. [Set up the image](#prepare-the-guest) if you have not registered one yet. To replace a registered template, run `"$runner" host vm setup --existing --image "$image"` through the running service, with `--mac NAME` for a managed runner. Setup verifies the candidate, waits for VM jobs and cleanup, then switches the image without stopping native jobs. The local-only `attach` command still requires a stopped service and resets VM admission to Off.
3. Under **Runners**, select the Mac and set **Actions VMs → Concurrent VMs** to 1 or 2. Choose **Save** to enable VM jobs. The CLI equivalent for one guest is `xcode-runner host configure --vm-count 1`. For a VM-only Mac, leave slot sharing off and set the three native limits to zero. Keep the coordinator running. Selecting **Off** keeps the image and lets running jobs finish.

Use `runs-on: xcode-runnerkit-public`. The coordinator checks visibility and fork approval before registration and dispatch. Selected private and public repositories share the same VM slots. Each guest starts from the same trusted template, so keep private files and credentials out of the image. The runner receives only the single-job configuration and retires its guest after one job.

### Share Simulator slots with VMs

In **Runners**, select the Mac, turn on **Actions VMs → Share Simulator slots with VMs** and choose **Save**. With **Simulator jobs** set to 3 and **Concurrent VMs** set to 2, the Mac can run three Simulator jobs, two Simulator jobs and one VM job, or one Simulator job and two VM jobs. The macOS and short check limits stay independent.

The service prepares VMs in spare slots. If a Simulator job or iOS archive needs a slot, the service stops an idle or starting VM before starting the native job. A VM that has claimed a job keeps its slot through cleanup. The service prepares a fresh VM when a slot opens.

Sharing is off by default. While sharing is on, setting **Simulator jobs** to zero stops both queues from taking new jobs. Set **Concurrent VMs** to **Off** to stop only VM jobs.

The service listens for jobs while the guest is paused. Once a repository claims the guest, the service resumes it and waits for the guest to synchronize its clock before sending job credentials. If the Mac wakes before the job transfer finishes, the service waits for the guest to confirm a fresh timestamp before it continues. The service sends the time again after each wake during a job. The guest also checks clock changes against the time elapsed since the last synchronization.

Update the app in the trusted image to enable these checks. An older guest that supports only a single synchronization still resumes before each job. If the Mac wakes before the transfer finishes, the service retires that guest without completing the job transfer. Images without resume support stay running while idle.

### Network and caching

The guest proxy permits HTTPS CONNECT to selected GitHub endpoints and Actions storage on public IPv4 addresses. Tools must honor the proxy environment. SSH, arbitrary package hosts and direct network access are unavailable. GitHub and Azure storage can still carry job data outside the VM. Treat every file and credential in the guest as accessible to the workflow. See [GitHub's security guidance](https://docs.github.com/en/actions/reference/security/secure-use).

### Opt in to package downloads and release jobs

Update the coordinator, paired Mac and runners together. For signing, provision the shared VM template with this version so that native Apple tools can use the destinations supplied by the host. All jobs use `runs-on: xcode-runnerkit-public` and get a fresh guest.

On **the coordinator only**, create `~/Library/Application Support/XcodeRunnerKit.noindex/PublicVM/Network/<repositoryID>.json` as the service account. Use the numeric repository ID as the filename and the numeric owner ID inside. Keep the file private to that account. Move any per-runner custom settings to the coordinator before updating. Runners ignore local copies when they have a coordinator.

```json
{
  "ownerID": 12345,
  "pypi": true,
  "release": {
    "workflow": "release.yml",
    "branch": "main",
    "environment": "release-signing"
  }
}
```

The coordinator reads the file for each admission and again before dispatch. Replace it atomically to apply changes to the next job without restarting any Mac. Removing it restores built-in defaults for subsequent jobs. A malformed file or an owner mismatch stops admission for that repository. Running jobs keep their original policy.

Add any of these optional objects alongside `ownerID`. Each list accepts exact DNS names, without a scheme, port, path or wildcard.

```json
{
  "ownerID": 12345,
  "jobs": { "allow": ["cache.example.org"], "deny": ["unused.example.org"] },
  "signing": { "allow": ["tickets.example.org"] },
  "publishing": { "deny": ["uploads.github.com"] }
}
```

- `jobs` applies to every job, including pull requests. A release job starts with these rules. After authorization, it also gets `signing` or `publishing` rules for new connections. Include the `release` settings above to enable authorization.
- A denial overrides built-in destinations and additions. Blocking GitHub or Actions hosts can prevent the job from starting or finishing. Each addition allows HTTPS on port 443 to public IPv4 addresses. For signing, the same rules cover native Apple tools, including the built-in HTTP timestamp endpoint. A denied hostname blocks both ports. The guest supports up to 128 native signing routes including built-in services. Each hostname and port pair uses one listening socket.
- For repositories without a `release` section, add `api.apple-cloudkit.com` to `jobs.allow` to run `xcrun stapler validate` in guests that support native routes. This permits all jobs in that repository, including pull requests, to connect to that host over HTTPS. With a `release` section, the guest receives its native routes after signing authorization.
- The built-in signing hosts include `notary-artifacts-prod.s3.amazonaws.com` for the notarization log. Changes to hostname rules do not require new app builds or VM images once the template supports these routes.
- Setting `pypi` to true adds HTTPS access to `pypi.org` and `files.pythonhosted.org`. All VM jobs for this repository can use these hosts, including PRs. Pin package hashes.
- The `release` section identifies the workflow that can request additional network access. Give only the release jobs `id-token: write`. Run `xcode-runner host vm authorize-release --signing` as the first step in the protected environment. Run `xcode-runner host vm authorize-release` in the separate upload job without an environment.

The VM runner checks GitHub’s signature, a one-use audience for this VM, both IDs and the configured workflow. By default, only `workflow_dispatch` on the configured branch can request release network access. An approved signing job can reach Apple’s timestamp, notarization and ticket services, including the S3 submission endpoint. The proxy checks the destination hostname and IP address. Other buckets on the same S3 infrastructure may be reachable through that connection. The guest forwards these connections over loopback so native tools can use them without a network adapter. The upload job gets `uploads.github.com` instead. The runner never stores release keys on the physical Mac.

To allow signing jobs on tag pushes, add `"signingTagPrefix": "v"` to `release` and allow matching tags in the protected signing environment. The prefix is literal. Omitting it keeps tag access off. Upload access still requires a manual run on the configured branch. Network access alone does not authorize the coordinator to sign a product.

Restrict the signing environment to the configured branch and any allowed tags and require approval in GitHub. Keep secrets on the signing step after authorization. GitHub grants environment secrets to the job independently of network authorization. Review every change to the release workflow and its dependencies.

### Compiler cache

Ordinary pull request builds collect missing compiler results automatically on both native runners and VMs. Give the coordinator’s GitHub App **Pull requests** read access and approve the permission for each installation. The coordinator checks the [pull request](https://docs.github.com/en/rest/pulls/pulls#get-a-pull-request) and the successful workflow before publishing. Until then, the results stay isolated. See [shared compilation cache](CLI.md#shared-compilation-cache) for how jobs qualify.

By default, the coordinator follows each repository’s current default branch on GitHub. To change it, sign in with Admin access and select **Repositories → your repository → Cache**. Set **Merge into** to the branch name and choose **Save**. Choose **Use Repository Default** and save to clear the override. Public repositories require a protected branch.

You can also set or clear the branch from a paired administrator Mac. Match `--visibility` to the selected repository.

```sh
xcode-runner host repositories cache-branch OWNER/REPO --visibility private --branch develop
xcode-runner host repositories cache-branch OWNER/REPO --visibility private --branch ""
```

GitHub Actions jobs on native runners and VMs enable compilation caching by default for `xcodebuild`, `xcrun xcodebuild` and `xcode-runner`. To disable it for a build, pass `COMPILATION_CACHE_ENABLE_CACHING=NO`. You can supply your own `XCODE_XCCONFIG_FILE` or cache path. When you pass `-xcconfig`, configure any remote plugin in that file because it can also change the cache directory. VM jobs start with the template’s cache seed. For missing results, they use the same [coordinator cache](CLI.md#shared-compilation-cache) as native macOS and Simulator jobs for that repository, including on dedicated VM hosts. The coordinator’s storage stays outside the guest. See [source mapping](CLI.md) for how remapping affects tests that use file paths.

Update the app inside the VM template as well as the host. Use the tool names on the job’s `PATH` so the runner can collect Xcode’s counts even when you redirect output. For `-quiet` and `-json`, it reads the build log from your result bundle or creates a temporary bundle. An absolute path such as `/usr/bin/xcodebuild` bypasses the collector and uses Xcode’s cache location. If a job mixes both forms, **Measured builds only** covers the builds the runner captured. The coordinator reads the GitHub log for a job only when the runner supplied no counts.

## Manage a runner

Open **Runners** and click a Mac’s card to open its settings. Use **Back** and **Forward** in the toolbar to move between the dashboard and the Mac. The dashboard keeps your search. Press ⌘R to refresh, or pull down on the cards in macOS 27 or later.

The icons below **Runners** show online Macs, running jobs, jobs waiting for a runner and ready VMs. Hover over an icon for details. The hourglass counts a submission once even when several Macs are holding its place. A dash means the count is unavailable, for example when older runners report overlapping queues without job IDs.

In **Status & Jobs**, turn off **Take new jobs** to let current work finish. The runner confirms the change on its next status update and remembers it across restarts. Turn the switch on to resume.

The coordinator can still queue builds, tests and workflows from paired Macs. If every eligible Mac is paused, the command waits for one to resume. Keep the command running to hold your place, or cancel it to withdraw. A disabled queue or an incompatible destination still makes a Mac ineligible.

If the coordinator restarts, the client retries the connection for up to a minute, even for commands started during the restart. It keeps the same submission ID and request time. When you use `--repository-environment`, the coordinator also confirms the repository ID. If the client loses its connection after sending the request and cannot confirm that ID, the client asks you to review the repository and start a new run. Once a runner accepts the checkout, the client no longer retries automatically.

Under **Status & Jobs**, pause Simulator jobs, macOS jobs or short checks separately with that queue’s **Take new jobs** switch. Its limit and running jobs stay unchanged. Pausing Simulator jobs leaves shared VM capacity available. **Take new jobs** pauses the whole Mac on top of these switches; resuming the Mac preserves each queue’s saved pause. The switches require an updated host. `xcode-runner test --local` and other local build commands can still use the pool.

The CLI offers the same controls: `xcode-runner host pause --mac "Runner" --scope simulator`, then `host resume --mac "Runner" --scope simulator`. Use `all` (the default), `public` (all VM jobs, including private repositories), `simulator`, `macos` or `checks`. Resuming one queue does not clear a whole-Mac pause. In the settings CLI or MCP, use `{"scope":"paused","paused":true,"workload":"simulator"}`; omit `workload` to change the whole Mac. The settings catalog shows each queue’s saved `value` and effective `activeValue`.

Use **Runners** to compare CPU load and memory pressure over the last two minutes, storage usage, slot usage and ready VMs across Macs. Hover over **CPU** for the latest percentage. The **Storage** bar shows usage on the job volume. On a dedicated VM runner or when the job volume reading is missing, it shows the VM volume if available. Hover over the bar to see which volume it represents and how much space is free.

Slot counts include GitHub Actions jobs. A queue with a limit of zero has a dimmed label and no bar. Hover over the label to see **Off** and any jobs still finishing. A pause icon marks a paused queue with a nonzero limit. Click a warning next to a Mac’s name for details. Cards stay on the dashboard if the coordinator stops receiving updates.

On the Mac’s pane, **Status & Jobs** shows the slots in use, the limit and the **Take new jobs** switch for each workload. **Actions VMs** shows each VM’s state, the repository it’s working on and any repository errors on that Mac. **VM Image** shows the guest’s macOS, Xcode and iOS Simulator versions and the space available on the volume that holds the image. Use `host status` to check preflight cache hits.

New runners start with VMs off. Set **Actions VMs → Concurrent VMs** to **2** to run two VM jobs together, or use `xcode-runner host configure --mac "Runner" --vm-count 2`. Each VM has its own runner identity, GitHub session and writable disks. Both use the same read-only template and compiler cache. Check CPU load and memory pressure in **Runners** during a build. Reducing the count lets the second guest finish its job. Pausing or moving storage drains both.

To move a VM template, enter an absolute path in **VM Image → New folder** and choose **Move VM Storage**, or use `xcode-runner host configure --mac "Runner" --vm-storage /Volumes/Builds/PublicVM`. For a dedicated VM service, edit **Active folder** in **VM Image** and choose **Save**. Choose a new folder under a private directory on a local APFS volume with ownership enabled. Check that no other users have write access through sharing or ACLs. The command confirms the saved request. Check **VM Image** for progress or errors. Once jobs finish, the runner copies the trusted template and cache and verifies two guests before switching. The original stays in place. Mount the selected disk before starting the service. Drain the jobs and stop the service before running `seed` or `verify` on the active folder. The service holds the image lock even while paused or configured for zero guests. Restart the service after maintenance.

If a GitHub runner needs attention, check **GitHub Runners** on that Mac’s pane. Expand **Environment labels** to copy the detected labels. To run your first macOS build, give **macOS builds and tests** at least one slot under **Jobs** and save the change.

In **Build Settings**, choose **Build Settings** or **Environment Variables**. Click **+** in the toolbar to add a row, the pencil to edit it or the trash button to delete it. Choose **Done** in the editor, then **Save** in the toolbar to apply your changes to both shared tables. The coordinator shares these values with runners. Keep secrets out of both tables.

Open **Administration → Swift Build** to choose the build service for new jobs. This pane saves separately from Build Settings. The release selection request changes the pairing protocol. [Update the coordinator, runners and clients together](HostOperations.md#update-and-verify-a-rollout) before choosing a release.

1. Choose **GitHub Release** and enter a public repository as `owner/repository`. Use a publisher you trust because the package runs on your Macs and VMs.
2. Choose **Latest at Save** or **Specific Tag**. Enter the asset name or click **Browse…** to select a file. Browsing pins the displayed tag in the form so you can review it before saving.
3. Click **Save**. The coordinator verifies the GitHub SHA-256 checksum before applying the release. It keeps the pinned version until you save another choice. Choose **Runner Defaults** and save to restore each Mac’s own settings.

The asset can have any name. The compressed archive and enabled job settings must fit together in a 64 MiB message. The gzip-compressed tar archive must contain `manifest.json` at its root with `architecture` set to `arm64` and `version` equal to the GitHub tag. The executable must be at `libexec/swift-build/SWBBuildService.bundle/SWBBuildServiceBundle`.

From a paired Admin Mac, specify the public repository and asset with a tag or `latest`. Replace the example repository and asset below with your own. Use `none` by itself to return to runner defaults.

```sh
xcode-runner host configure --swift-build latest \
  --swift-build-repository owner/repository --swift-build-asset service-arm64.tar.gz
xcode-runner host configure --swift-build v1.0.0 \
  --swift-build-repository owner/repository --swift-build-asset service-arm64.tar.gz
xcode-runner host configure --swift-build none
```

The coordinator downloads the arm64 package and sends it to paired runners. A disconnected runner receives the selection when it reconnects. A dedicated VM runner requests a missing package at job pickup. Each VM unpacks its own verified copy into its disposable home directory. Update the app on the coordinator, runners and guest templates before selecting a release.

The release applies to submitted builds and tests, local workflow runs, GitHub Actions and unsigned archive builds. It does not change the login session or Xcode installation. For a submitted build, pass `--environment SWBBUILDSERVICE_PATH=/path/on/the/runner`. In a workflow, set `SWBBUILDSERVICE_PATH` on the step. You can also use `--build-service-path` with a local `xcode-runner` command on the runner. Check `jobOptions.swiftBuild.version` and `swiftBuildInstalled` in `host status`. The coordinator also reports `jobOptions.swiftBuildSource` for newly saved releases. To check the version during a build, print `XCODE_RUNNER_SWIFT_BUILD` in a job.

Under **Build Settings → Compilation Cache**, leave **Swift batch count** on **Automatic** to let each Mac group Swift files for compilation. To reuse more results across Macs with different core counts, select **Fixed**, choose a count, then click **Save**. This sets the Swift driver's `-driver-batch-count` option for batch builds without changing how many jobs a Mac can run in parallel. This is an internal driver option. Switch back to **Automatic** if a toolchain no longer supports it.

The coordinator sends the count to runners for submitted builds, tests, workflows and GitHub Actions. VMs receive the count and the selected Swift Build package. They do not receive shared settings or environment rows. Update the coordinator, runners and guest images together. A job that supplies its own `XCODE_XCCONFIG_FILE` controls its own settings.

`xcode-runner` commands started by the service use these defaults. Override them with `--setting` or `--environment`. Use `--developer-directory` or `DEVELOPER_DIR` to override the runner’s Xcode for a job.

Use `host runners --text` for a workload summary. The default `host runners` output is JSON with names, IDs, free slots and workload counts when the runner reports them. Use `"$runner" host status --mac NAME` for one managed runner, or omit `--mac` for the paired coordinator. Use `--local` for the service on the current Mac.

[Update XcodeHomeRunner, move storage or diagnose a queued job](HostOperations.md).
