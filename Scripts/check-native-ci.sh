#!/bin/bash
set -euo pipefail

# Actions signals the step shell. Run the commands asynchronously so wait
# can be interrupted, and stop the producer of each pipeline before exiting.
# shellcheck disable=SC2329 # Called by the signal traps in both shells.
cancel_jobs() {
    trap '' INT TERM
    local pid
    for pid in $(jobs -pr); do
        kill -TERM "$pid" || true
    done
    wait
    exit 130
}
trap cancel_jobs INT TERM

# The Release host build has already checked out the packages for this job.
host="$RUNNER_TEMP/RunnerHost"
app="$host/XcodeHomeRunner.app"
derived="$host/DerivedData"
cli="$RUNNER_TEMP/bin/xcode-runner"

# The tests and the probe builds share two slots and a compiler store.
probe_temp="$RUNNER_TEMP"
"$cli" pool configure --pool-directory "$RUNNER_TEMP/Pool" --maximum-concurrent-jobs 2 &
# If setup fails, fail the tests but still run all six standalone checks.
wait "$!" || probe_temp=
package_test() {
    local action=$1 start=$SECONDS
    local -a options=() parallel=(-parallel-testing-enabled NO)
    trap cancel_jobs TERM
    [[ -n "$probe_temp" ]] || return 1
    if [[ -z "${XCODE_RUNNER_CACHE_CONFIG:-}" ]]; then
        options=(--compilation-cache "$RUNNER_TEMP/PackageCAS")
    fi
    if [[ "$action" == test-without-building ]]; then
        # Each host test can launch processes and local listeners. Limit Swift Testing
        # inside one worker so the CLI checks can still run alongside it.
        options+=(--environment TEST_RUNNER_SWT_EXPERIMENTAL_MAXIMUM_PARALLELIZATION_WIDTH=8)
        parallel=(-parallel-testing-enabled YES -parallel-testing-worker-count 1)
    fi
    echo "Running $action for XcodeRunnerKit-Package"
    "$cli" "$action" --local \
        --package "$GITHUB_WORKSPACE" --scheme XcodeRunnerKit-Package \
        --destination 'platform=macOS,arch=arm64' \
        --pool-directory "$RUNNER_TEMP/Pool" --derived-data "$derived" \
        ${options[@]+"${options[@]}"} --map-source-directory \
        --output-directory "$RUNNER_TEMP/XcodeRunnerKit-macos" \
        -- -onlyUsePackageVersionsFromResolvedFile -skipMacroValidation \
        "${parallel[@]}" -jobs 3 2>&1 | tee "$RUNNER_TEMP/$action.log" | awk -f Scripts/build-progress.awk &
    if ! wait "$!"; then
        sed 's/^/[build log] /' "$RUNNER_TEMP/$action.log"
        return 1
    fi
    echo "- $action passed in $((SECONDS - start))s" >> "$GITHUB_STEP_SUMMARY"
}

package_test build-for-testing &
build=$!

failed=0
check() {
    local script=$1 start=$SECONDS result=passed
    shift
    echo "Running $script"
    XCODE_RUNNER_CI_TEMP="$probe_temp" python3 "Scripts/$script" "$@" 2>&1 | LC_ALL=C sed -u "s/^/[$script] /" &
    if ! wait "$!"; then
        echo "::error::$script failed"
        result=failed
        failed=1
    fi
    echo "- $script $result in $((SECONDS - start))s" >> "$GITHUB_STEP_SUMMARY"
}

# The first three checks share the ExecutionPoolProbe build directory.
check check-host-setup.py "$cli"
check check-execution-pool.py
check check-pool-cli.py "$cli"
check check-settings-mcp.py "$cli"
check check-cancellation.py "$cli"

# The package scheme already links RunnerHostProbe. Wait for the completed
# build so the host checks can use it while the test bundles run.
if wait "$build"; then
    grep -Eo '[0-9]+ hits? / [0-9]+ cacheable tasks? \([0-9]+%\)' "$RUNNER_TEMP/build-for-testing.log" >> "$GITHUB_STEP_SUMMARY" || true
    package_test test-without-building &
    tests=$!
    check check-runner-host.py "$app" "$app/Contents/Helpers/xcode-runner" "$derived/Build/Products/Debug/RunnerHostProbe"
    if ! wait "$tests"; then
        echo "tests_failed=true" >> "$GITHUB_OUTPUT"
        failed=1
    fi
else
    echo "tests_failed=true" >> "$GITHUB_OUTPUT"
    failed=1
    check check-runner-host.py "$app" "$app/Contents/Helpers/xcode-runner"
fi
exit "$failed"
