#!/bin/bash
set -euo pipefail

app="$RUNNER_TEMP/RunnerHost/XcodeHomeRunner.app"
cli="$RUNNER_TEMP/bin/xcode-runner"

# The package tests have their own pool and DerivedData. Stream their output
# and print the other checks' logs together so the two logs don't interleave.
(
    "$cli" pool configure --pool-directory "$RUNNER_TEMP/Pool" --maximum-concurrent-jobs 2
    "$cli" test --local \
        --package "$GITHUB_WORKSPACE" --scheme XcodeRunnerKit-Package \
        --destination 'platform=macOS,arch=arm64' \
        --pool-directory "$RUNNER_TEMP/Pool" \
        --compilation-cache "$RUNNER_TEMP/PackageCAS" --map-source-directory --cache-diagnostics \
        --output-directory "$RUNNER_TEMP/XcodeRunnerKit-macos" \
        -- -parallel-testing-enabled NO -jobs 3 2>&1 | tee "$RUNNER_TEMP/test.log"
    echo "- macOS library and CLI tests passed in ${SECONDS}s" >> "$GITHUB_STEP_SUMMARY"
    grep -Eo '[0-9]+ hits? / [0-9]+ cacheable tasks? \([0-9]+%\)' "$RUNNER_TEMP/test.log" >> "$GITHUB_STEP_SUMMARY" || true
) &
tests=$!

failed=0
check() {
    local script=$1 start=$SECONDS result=passed
    shift
    echo "::group::$script"
    if ! python3 "Scripts/$script" "$@"; then
        echo "::error::$script failed"
        result=failed
        failed=1
    fi
    echo "::endgroup::"
    echo "- $script $result in $((SECONDS - start))s" >> "$GITHUB_STEP_SUMMARY"
}

# The first three checks share the ExecutionPoolProbe build directory.
{
    check check-host-setup.py "$cli"
    check check-execution-pool.py
    check check-pool-cli.py "$cli"
    check check-settings-mcp.py "$cli"
    check check-cancellation.py "$cli"
    check check-runner-host.py "$app" "$app/Contents/Helpers/xcode-runner"
} > "$RUNNER_TEMP/checks.log" 2>&1

if ! wait "$tests"; then
    echo "tests_failed=true" >> "$GITHUB_OUTPUT"
    failed=1
fi
cat "$RUNNER_TEMP/checks.log"
exit "$failed"
