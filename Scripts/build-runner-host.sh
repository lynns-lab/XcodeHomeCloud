#!/bin/bash
set -euo pipefail

# TEAM_ID exports a Developer ID app with Xcode-managed signing; "-" builds an ad-hoc app for local checks.
usage="Usage: build-runner-host.sh TEAM_ID|- [OUTPUT_DIRECTORY]"
team=${1:?$usage}
if [[ $# -gt 2 ]]; then echo "$usage" >&2; exit 2; fi
output=${2:-"$PWD/.build/RunnerHost"}
output="$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).expanduser().absolute())' "$output")"
script_directory="$(cd "$(dirname "$0")" && pwd)"
source_directory="$(cd "$script_directory/.." && pwd)"
workspace="$source_directory/XcodeRunnerKit.xcworkspace"
derived_data="$output/DerivedData"
app="$output/XcodeHomeRunner.app"

source_commit=""
dirty=""
if [[ -e "$source_directory/.git" ]]; then
    source_commit="$(git -C "$source_directory" rev-parse --verify HEAD)"
    changes="$(git -C "$source_directory" status --porcelain --untracked-files=normal)"
    dirty=false
    if [[ -n "$changes" ]]; then dirty=true; fi
fi
built_at="$(date -u +'%Y-%m-%dT%H:%M:%SZ')"
metadata_directory="$(mktemp -d)"
trap 'rm -rf "$metadata_directory"' EXIT
metadata="$metadata_directory/build-provenance.json"
python3 - "$metadata" "$source_commit" "$built_at" "$dirty" <<'PY'
import json
from pathlib import Path
import sys

path, source_commit, built_at, dirty = sys.argv[1:]
provenance = {"builtAt": built_at}
if source_commit:
    provenance.update(sourceCommit=source_commit, hasUncommittedChanges=dirty == "true")
Path(path).write_text(json.dumps(provenance))
PY
# Link identical metadata into the app and CLI before either is signed.
provenance_flags="XCODE_RUNNER_BUILD_PROVENANCE_LDFLAGS=-Xlinker -sectcreate -Xlinker __TEXT -Xlinker __xhr_build -Xlinker \"$metadata\""

mkdir -p "$output"
# Limit packages to arm64 because none of the three executables links x86_64 objects.
if [[ "$team" == "-" ]]; then
    # Disposable CI guests have no interactive macro approvals. Use the reviewed package revisions.
    build_options=(-quiet)
    if [[ "${GITHUB_ACTIONS:-}" == true ]]; then
        build_options=(-onlyUsePackageVersionsFromResolvedFile -skipMacroValidation -showBuildTimingSummary DEBUG_INFORMATION_FORMAT=dwarf)
    fi
    # Only the provisioned app can use the data protection keychain.
    plutil -remove keychain-access-groups -o "$metadata_directory/adhoc.entitlements" \
        "$source_directory/App/XcodeHomeRunner/XcodeHomeRunner.entitlements"
    # Xcode adds a debugging entitlement in plain builds; installed apps do not need it.
    xcodebuild build -workspace "$workspace" -scheme XcodeHomeRunner \
        "${build_options[@]}" \
        -configuration Release -destination 'generic/platform=macOS' -derivedDataPath "$derived_data" \
        ARCHS=arm64 "$provenance_flags" XCODE_HOME_RUNNER_ENTITLEMENTS="$metadata_directory/adhoc.entitlements" \
        CODE_SIGN_STYLE=Manual CODE_SIGN_IDENTITY=- CODE_SIGN_INJECT_BASE_ENTITLEMENTS=NO
    built="$derived_data/Build/Products/Release/XcodeHomeRunner.app"
else
    archive="$output/XcodeHomeRunner.xcarchive"
    export_options="$output/ExportOptions.plist"
    rm -rf "$archive" "$output/Export"
    xcodebuild archive -quiet -workspace "$workspace" -scheme XcodeHomeRunner \
        -configuration Release -destination 'generic/platform=macOS' -derivedDataPath "$derived_data" \
        -archivePath "$archive" -allowProvisioningUpdates ARCHS=arm64 "$provenance_flags" DEVELOPMENT_TEAM="$team"
    python3 - "$export_options" "$team" <<'PY'
from pathlib import Path
import plistlib, sys
Path(sys.argv[1]).write_bytes(plistlib.dumps({"method": "developer-id", "signingStyle": "automatic", "teamID": sys.argv[2]}))
PY
    xcodebuild -exportArchive -archivePath "$archive" -exportPath "$output/Export" \
        -exportOptionsPlist "$export_options" -allowProvisioningUpdates
    built="$output/Export/XcodeHomeRunner.app"
fi
rm -rf "$app"
ditto "$built" "$app"
codesign --verify --strict "$app"
printf 'Built %s\n' "$app"
