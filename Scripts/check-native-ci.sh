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

app="$RUNNER_TEMP/RunnerHost/XcodeHomeRunner.app"
cli="$RUNNER_TEMP/bin/xcode-runner"

# The tests and the probe builds share two slots and a compiler store.
probe_temp="$RUNNER_TEMP"
"$cli" pool configure --pool-directory "$RUNNER_TEMP/Pool" --maximum-concurrent-jobs 2 &
# If setup fails, fail the tests but still run all six standalone checks.
wait "$!" || probe_temp=
(
    trap cancel_jobs TERM
    [[ -n "$probe_temp" ]] || exit 1
    cache=()
    if [[ -z "${XCODE_RUNNER_CACHE_CONFIG:-}" ]]; then
        cache=(--compilation-cache "$RUNNER_TEMP/PackageCAS")
    fi
    "$cli" test --local \
        --package "$GITHUB_WORKSPACE" --scheme XcodeRunnerKit-Package \
        --destination 'platform=macOS,arch=arm64' \
        --pool-directory "$RUNNER_TEMP/Pool" \
        ${cache[@]+"${cache[@]}"} --map-source-directory --cache-diagnostics \
        --output-directory "$RUNNER_TEMP/XcodeRunnerKit-macos" \
        -- -onlyUsePackageVersionsFromResolvedFile -skipMacroValidation \
        -parallel-testing-enabled NO -jobs 3 2>&1 | tee "$RUNNER_TEMP/test.log" &
    wait "$!"
    echo "- macOS library and CLI tests passed in ${SECONDS}s" >> "$GITHUB_STEP_SUMMARY"
    grep -Eo '[0-9]+ hits? / [0-9]+ cacheable tasks? \([0-9]+%\)' "$RUNNER_TEMP/test.log" >> "$GITHUB_STEP_SUMMARY" || true
) &
tests=$!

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
check check-runner-host.py "$app" "$app/Contents/Helpers/xcode-runner"

if ! wait "$tests"; then
    echo "tests_failed=true" >> "$GITHUB_OUTPUT"
    failed=1
fi
exit "$failed"
