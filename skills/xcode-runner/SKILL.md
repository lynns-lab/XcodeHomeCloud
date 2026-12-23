---
name: xcode-runner
description: Run Xcode tests or a GitHub Actions workflow file from the current Git working tree on an XcodeHomeRunner runner, without a commit or push. Use for requests like "run this test on the runner" or "run the CI workflow on my changes".
---

# Xcode Runner

Run the app helper on the paired Mac. The paired coordinator assigns the run to an available runner. Staged, unstaged, and unignored untracked files are included without a commit or push.

The standalone CLI runs builds and tests locally. Use the app helper for paired execution. Adjust it if the app is installed elsewhere.

## Run selected tests

Work from the Git checkout. Pass exactly one of `--package .`, `--workspace`, or `--project` as a relative path, plus a scheme and destination. Use the destination the repository specifies, and `platform=macOS` when it specifies none.

```sh
log=$(mktemp)
/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner test \
  --package . --scheme MyLibrary --destination 'platform=macOS' \
  -- '-only-testing:MyLibraryTests/ParserTests/parsesEmptyInput()' \
  >"$log" 2>&1
```

- Quote Swift Testing names, which keep their `()`. Add `-testPlan` after `--` if needed.
- `test` streams the whole build log, so the example redirects it to a file outside the working tree.
- Run the command on its own so that the exit status you see is its own. A nonzero exit means the run failed or was interrupted.
- Exit 0 is a pass only if tests ran, because a selector that matches nothing also exits 0.

If the paired Mac has Xcode, read the result bundle named in the log.

```sh
xcrun xcresulttool get test-results summary --path "/path/from/the/log/Results.xcresult"
```

In the summary, check that the selected tests ran, `passedTests` is above zero and `failedTests` is zero. On failure, inspect `testFailures`. If the summary is unavailable or does not explain the result (including a build failure before any test runs), read the selected tests’ outcomes, executed count and first failure from the transferred log. Report an unverified selection if the log has no evidence that those tests ran.

## Send generated inputs

If Xcode cannot find a local package on the runner, check the path in the paired Mac checkout and run `git check-ignore -- <path>`. Run the repository's generation step if the package is missing locally. If Git ignores the package, rerun with `--include-path path/to/generated/package`.

You can repeat `--include-path` on client `build`, `build-for-testing`, and `test` commands. Use existing paths relative to the current directory and inside the checkout. Select only the files or directories the job needs, and keep the results directory separate from those paths. Directory selections include their contents except for `.git` metadata.

Direct builds and tests have no Git metadata on the runner. If a build script needs a revision or version, resolve it in the paired Mac checkout and pass the input the script expects, for example `--environment "BUILD_REVISION=$(git rev-parse HEAD)"` for a script that reads `BUILD_REVISION`.

## Run tests that open source files

On a runner that recognizes the checkout's GitHub remote, client builds
and workflows share compiler results with GitHub Actions on that Mac. The
checkout path in `#filePath` and `__FILE__` is mapped to a stable prefix.

If a test reads a checkout-root variable in CI, pass its name without the
`TEST_RUNNER_` prefix. For example, add `--test-source-root-variable MY_SOURCE_ROOT`
to a paired Mac test whose code reads `MY_SOURCE_ROOT`. The runner supplies
the actual path on its Mac, including for jobs submitted from subdirectories.
If a test must open the path recorded by the compiler itself, use
`--no-map-source-directory` and omit explicit source prefix mappings.
`--map-source-directory` explicitly selects the original project-relative
mapping. Leave that flag out to use repository mapping and share with CI.

## Run a whole workflow

```sh
/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner workflow run .github/workflows/ci.yml --json
```

The checkout needs an `origin` remote. The event defaults to `workflow_dispatch`. Add `--event pull_request --base <base>` when needed.

The coordinator uses its GitHub App repository list to supply `github.repository_id` and `github.repository_owner_id` for job conditions and steps. If the run is `skipped`, report any missing IDs listed in `message`. Check the app’s access and run `xcode-runner host github reload` to refresh the coordinator’s repository list before retrying.

Workflow steps get the same `RUNNER_NAME` and `runner.name`, such as
`client-xcode-runnerkit-checks-slot-0`. Names differ across concurrent
slots and from GitHub runner registrations on that Mac. Use the name with
`GITHUB_REPOSITORY` for a persistent build directory under
`XCODE_RUNNER_HOST_STORAGE_DIRECTORY`. A later run can reuse that directory
when it gets the same slot on the same Mac.

The JSON gives the overall status (`passed`, `failed`, or `skipped`) and at most 12 jobs, failures first. The full summary, log, and local artifacts are saved under `XcodeRunnerOutput` at the paths the JSON lists. Read those files when you need a job or detail the JSON leaves out.

Report skipped jobs as skipped. If the run cannot start, report the error message. A `status` of `error` may have no job or artifact paths.

## Keep the defaults

- Leave out `--local`, Xcode version, and output directory options unless asked. The CLI sends the checkout to the paired coordinator, which waits for a free runner.
- Let queued runs finish. Report test failures with the failing test or step.
- If the requested destination cannot run, say so instead of substituting another.
- Follow the repository's test scope. Tests the repository runs directly on this Mac can stay there, and a full workflow is not needed after every edit.

## Read a Mac's status

When asked to inspect status, run `xcode-runner host status` for the coordinator or
`xcode-runner host status --mac RUNNER_ID` for a managed runner. Both return fields
such as `.hostState` and `.runners` at the top level. For a managed runner, use
`.status` and `.readAt` to check whether the report is current. Missing
`.runners` means the coordinator has no report. Older CLI versions put managed runners'
reports under `.settings`.

`xcode-runner host repositories add` and `remove` return a single JSON object
with the same fields as an entry in `host repositories list`. Read `.selected`
to confirm the saved selection. The coordinator updates runners after it replies.
Check `xcode-runner host github status` for registration errors.

If a private GitHub dependency fails to resolve, check the coordinator's
GitHub sign-in and the GitHub App installation's **Contents: read** permission
on the dependency.

## Investigate delays and failures

Start with `xcode-runner host audit summary --since 7d --group-by mac --json`. Check
`coverage.gaps` and each group's `denominator` and missing samples before comparing
failure rates, medians or p95. Repeat with `--since 14d --until 7d` and the same filters.
Use fixed UTC bounds for reproducible comparisons. Group by `repository` or `reason` to
narrow the search. A job may have multiple attempts. A failed launch can precede a
successful retry.

Take an example from `summary.groups[].examples`. Use `host audit trace --dispatch ID --json`
or `host audit trace --submission ID --json`. Check earlier attempts, worker observations
and the confirmed job result. Query `host audit list --mac ID --category configuration`
with time bounds around the delay. Cite event IDs and timestamps. A nearby change alone
does not establish the cause.

## Follow an incident

Run `xcode-runner host audit tail --mac RUNNER_ID --category runner --jsonl`
for new events. Add `--since 10m` for recent history first. Keep diagnostics on
standard error and process one complete JSON line at a time. Record the last
processed `eventID` and `resumeCursor`. Interrupt with Control-C. Resume with
the same filters and `--cursor CURSOR`. To switch from `host audit list --json`,
use the page's `resumeCursor`. A late report can have an earlier `occurredAt`.
Check reported gaps and restart with a new list if the cursor expired.

## Limits

Workflows run directly on the runner. GitHub-stored secrets and GitHub-generated pull request payloads are unavailable. When the user requests XcodeHomeRunner repository values for a trusted private checkout, pass `--repository-environment OWNER/REPO` to a remote build, test or workflow run. Runs with secrets return masked logs and omit result bundles and workflow artifacts. The runner keeps its files between jobs, so trust a pull request's source before sending it.
