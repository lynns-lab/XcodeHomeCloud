#!/bin/bash
set -euo pipefail
umask 077

usage="Usage: install-runner-host.sh APP [STORAGE_DIRECTORY]; drain jobs before updating"
verify_only=0
if [[ $# -gt 0 && "$1" == --verify-app ]]; then verify_only=1; shift; fi
source_app=${1:?$usage}
if [[ $# -gt 2 ]]; then echo "$usage" >&2; exit 2; fi
identifier=lynnpd.xcodehomerunner
# Versions installed before the XcodeHomeRunner rename used this label and app name.
legacy_identifier=dev.lynnswap.XcodeRunnerHost
script_directory="$(cd "$(dirname "$0")" && pwd)"
codesign --verify --strict "$source_app"
signature=$(codesign -dv "$source_app" 2>&1)
if [[ "$signature" == *Signature=adhoc* ]]; then
    echo "Use a certificate signing identity for persistent macOS privacy permissions." >&2
    exit 1
fi
python3 - "$source_app" <<'PY'
from pathlib import Path
import plistlib, sys
d=plistlib.loads((Path(sys.argv[1])/"Contents/Info.plist").read_bytes())
if d["CFBundleIdentifier"] != "lynnpd.xcodehomerunner" or d["CFBundleExecutable"] != "XcodeHomeRunner":
    raise RuntimeError("The app is not an XcodeHomeRunner bundle")
PY
if [[ "$verify_only" -eq 1 ]]; then exit 0; fi
validate_storage() {
    python3 - "$source_cli" "$1" <<'PYTHON'
import subprocess
import sys

# Resolving a storage alias can wait on the filesystem. The CLI only reads the saved configuration.
probe = subprocess.Popen([sys.argv[1], "host", "storage", "status", "--require-directory", sys.argv[2], "--json"],
                         stdout=subprocess.DEVNULL)
try:
    sys.exit(probe.wait(timeout=10))
except subprocess.TimeoutExpired:
    probe.kill()
    sys.exit("Could not compare the requested and saved storage folders within ten seconds.")
PYTHON
}
source_cli="$source_app/Contents/Helpers/xcode-runner"
# Read the saved layout without taking the lock that the old service may still hold.
layout=$("$source_cli" host storage status --json)
has_saved_storage=$(python3 -c 'import json,sys; print(int(json.load(sys.stdin).get("storageDirectory") is not None))' <<< "$layout")
configuration=(host storage configure --json)
if [[ $# -eq 2 ]]; then configuration+=(--directory "$2"); fi
if [[ "$has_saved_storage" -eq 0 ]]; then
    layout=$("$source_cli" "${configuration[@]}")
elif [[ $# -eq 2 ]]; then
    validate_storage "$2"
fi
host_root=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["hostRoot"])' <<< "$layout")
applications=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["applicationsDirectory"])' <<< "$layout")
# XcodeHomeRunner creates the runner folder in storage, which can be on a volume that is not mounted yet.
mkdir -p "$applications" "$host_root/bin" "$host_root/logs/runners" "$HOME/Library/LaunchAgents"
host_root="$(cd "$host_root" && pwd -P)"
ownership_locks=(--ownership-lock "$host_root/runner-host.lock")
applications="$(cd "$applications" && pwd -P)"
domain="gui/$(id -u)"
bootstrap_host() {
    local plist=$1 retry=$2 status
    if launchctl bootstrap "$domain" "$plist"; then return; else status=$?; fi
    if [[ "$retry" -ne 1 || "$status" -ne 5 ]]; then return "$status"; fi
    # launchd can briefly return EIO after removing an active service.
    sleep 1
    launchctl bootstrap "$domain" "$plist"
}
reloaded=0
reloaded_legacy=0
app="$applications/XcodeHomeRunner.app"
staging=$(mktemp -d "$applications/.runner-host.XXXXXX")
trap 'rm -rf "$staging"' EXIT
ditto "$source_app" "$staging/XcodeHomeRunner.app"
codesign --verify --strict "$staging/XcodeHomeRunner.app"
if launchctl print "$domain/$identifier" >/dev/null 2>&1; then
    python3 "$script_directory/stop-runner-service.py" "$domain/$identifier" "${ownership_locks[@]}"
    reloaded=1
fi
if launchctl print "$domain/$legacy_identifier" >/dev/null 2>&1; then
    python3 "$script_directory/stop-runner-service.py" "$domain/$legacy_identifier" "${ownership_locks[@]}"
    reloaded_legacy=1
fi
if [[ "$has_saved_storage" -eq 1 && $# -eq 2 ]]; then
    # A migration may have committed right before the old service stopped.
    if validate_storage "$2"; then
        :
    else
        status=$?
        if [[ "$reloaded" -eq 1 ]]; then
            bootstrap_host "$HOME/Library/LaunchAgents/$identifier.plist" 1 ||
                echo "Storage validation failed and the previous service could not be restarted." >&2
        fi
        if [[ "$reloaded_legacy" -eq 1 ]]; then
            bootstrap_host "$HOME/Library/LaunchAgents/$legacy_identifier.plist" 1 ||
                echo "Storage validation failed and the legacy service could not be restarted." >&2
        fi
        exit "$status"
    fi
fi
rm -f "$HOME/Library/LaunchAgents/$legacy_identifier.plist"
if [[ -d "$applications/XcodeRunnerHost.app" ]]; then
    rm -rf "$applications/XcodeRunnerHost.previous.app"
    mv "$applications/XcodeRunnerHost.app" "$applications/XcodeRunnerHost.previous.app"
fi
if [[ -d "$app" ]]; then
    rm -rf "$applications/XcodeHomeRunner.previous.app"
    mv "$app" "$applications/XcodeHomeRunner.previous.app"
fi
mv "$staging/XcodeHomeRunner.app" "$app"
# Jobs, runner setup, and SSH sessions run bin/xcode-runner, so it always resolves to the installed app's CLI.
cli="$host_root/bin/xcode-runner"
if [[ -f "$cli" && ! -L "$cli" ]]; then
    # Earlier versions installed a separate CLI; keep it so the previous app can be restored with it.
    cp -p "$cli" "$cli.previous"
    if [[ -f "$cli.commit" ]]; then mv "$cli.commit" "$cli.commit.previous"; else rm -f "$cli.commit.previous"; fi
fi
rm -f "$cli.new"
ln -s "$app/Contents/Helpers/xcode-runner" "$cli.new"
mv -f "$cli.new" "$cli"
python3 - "$app" "$host_root" <<'PY'
from pathlib import Path
import os, plistlib, sys
app, root=map(Path, sys.argv[1:])
# CI needs the Mac awake while the user is logged in.
awake=Path.home()/"Library/LaunchAgents/dev.lynnswap.XcodeRunnerKit.awake.plist"
awake.write_bytes(plistlib.dumps({
    "Label": "dev.lynnswap.XcodeRunnerKit.awake",
    "ProgramArguments": ["/usr/bin/caffeinate", "-i", "-s"],
    "RunAtLoad": True,
    "KeepAlive": True,
    "StandardOutPath": str(root/"logs/awake.stdout.log"),
    "StandardErrorPath": str(root/"logs/awake.stderr.log"),
}))
os.chmod(awake, 0o600)
identifier="lynnpd.xcodehomerunner"
plist=Path.home()/"Library/LaunchAgents"/(identifier+".plist")
plist.write_bytes(plistlib.dumps({
    "Label": identifier,
    "ProgramArguments": [str(app/"Contents/MacOS/XcodeHomeRunner"), "--host", "--settings-service"],
    "MachServices": {"lynnpd.xcodehomerunner.settings": True},
    "AssociatedBundleIdentifiers": [identifier],
    "RunAtLoad": True,
    "KeepAlive": {"SuccessfulExit": False},
    # launchd limits the CPU and I/O of a job that names no type, and of what the job starts: the runners and their
    # builds. Jobs are this Mac's work, so they run with an app's limits.
    "ProcessType": "Interactive",
    "ThrottleInterval": 5,
    "ExitTimeOut": 60,
    "StandardOutPath": str(root/"logs/runner-host.stdout.log"),
    "StandardErrorPath": str(root/"logs/runner-host.stderr.log"),
}))
PY
awake="$domain/dev.lynnswap.XcodeRunnerKit.awake"
if ! launchctl print "$awake" >/dev/null 2>&1; then
    launchctl bootstrap "$domain" "$HOME/Library/LaunchAgents/dev.lynnswap.XcodeRunnerKit.awake.plist"
fi
plist="$HOME/Library/LaunchAgents/$identifier.plist"
if bootstrap_host "$plist" "$reloaded"; then
    :
else
    status=$?
    echo "Installed $app and $plist, but service startup failed." >&2
    exit "$status"
fi
printf 'Installed %s; service %s/%s\n' "$app" "$domain" "$identifier"
