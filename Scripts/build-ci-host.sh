#!/bin/bash
set -euo pipefail

# Keep the same DerivedData and package checkout paths in warm builds and pull requests.
if [[ -n "${XCODE_RUNNER_CACHE_CONFIG:-}" ]]; then
  config=$XCODE_RUNNER_CACHE_CONFIG
else
  config=$RUNNER_TEMP/Cache.xcconfig
  if [[ ! -d "$RUNNER_TEMP/PackageCAS" && -d "${XCODE_RUNNER_PUBLIC_CACHE:-}" ]]; then
    ditto "$XCODE_RUNNER_PUBLIC_CACHE" "$RUNNER_TEMP/PackageCAS"
  fi
  cat > "$config" <<CONFIG
COMPILATION_CACHE_ENABLE_CACHING = YES
COMPILATION_CACHE_CAS_PATH = $RUNNER_TEMP/PackageCAS
CONFIG
fi
if ! XCODE_XCCONFIG_FILE="$config" bash Scripts/build-runner-host.sh - "$RUNNER_TEMP/RunnerHost" 2>&1 |
    tee "$RUNNER_TEMP/host-build.log" | awk -f Scripts/build-progress.awk; then
  sed 's/^/[build log] /' "$RUNNER_TEMP/host-build.log"
  exit 1
fi
