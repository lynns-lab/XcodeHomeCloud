#!/bin/bash
set -euo pipefail
umask 077

usage="Usage: install-runner-host.sh APP [STORAGE_DIRECTORY]; drain jobs before updating"
original_arguments=("$@")
mode=install
if [[ $# -gt 0 ]]; then
    case "$1" in
        --verify-app) mode=verify; shift ;;
        --stage-only) mode=stage; shift ;;
        --install-staged) mode=prepared; shift ;;
        --prepare-install) mode=prepare; shift ;;
        --activate-staged) mode=activate; shift ;;
    esac
fi
source_app=${1:?$usage}
if [[ $# -gt 2 || ( ( "$mode" == prepare || "$mode" == activate ) && $# -ne 1 ) ]]; then echo "$usage" >&2; exit 2; fi
identifier=lynnpd.xcodehomerunner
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
if [[ "$mode" == verify ]]; then exit 0; fi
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
host_root=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["hostRoot"])' <<< "$layout")
if [[ "$mode" != stage ]]; then
    if [[ -z "${XCODE_RUNNER_HOST_INSTALL_LOCK_FD:-}" ]]; then
        exec python3 - "$host_root" "$0" "${original_arguments[@]}" <<'PYLOCK'
import fcntl, os, sys
from pathlib import Path

root = Path(sys.argv[1])
root.mkdir(parents=True, exist_ok=True)
try:
    fd = os.open(root / "host-update-install.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    os.set_inheritable(fd, True)
    environment = {**os.environ, "XCODE_RUNNER_HOST_INSTALL_LOCK_FD": str(fd)}
    os.execve("/bin/bash", ["/bin/bash", *sys.argv[2:]], environment)
except OSError as error:
    sys.exit(f"Could not acquire the host installation lock: {error}")
PYLOCK
    fi
    python3 - "$host_root" "$XCODE_RUNNER_HOST_INSTALL_LOCK_FD" <<'PYLOCK'
import fcntl, os, sys
from pathlib import Path

try:
    fd = int(sys.argv[2])
    received, expected = os.fstat(fd), (Path(sys.argv[1]) / "host-update-install.lock").stat()
    if (received.st_dev, received.st_ino) != (expected.st_dev, expected.st_ino):
        raise ValueError("The inherited host installation lock does not match this host.")
    fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
except (OSError, ValueError) as error:
    sys.exit(f"Could not acquire the host installation lock: {error}")
PYLOCK
fi

has_saved_storage=$(python3 -c 'import json,sys; print(int(json.load(sys.stdin).get("storageDirectory") is not None))' <<< "$layout")
applications=$(python3 -c 'import json,sys; print(json.load(sys.stdin)["applicationsDirectory"])' <<< "$layout")
if [[ "$mode" == prepared || "$mode" == prepare || "$mode" == activate ]]; then
    staging="$(cd "$(dirname "$source_app")" && pwd -P)"
    staged_applications=$(python3 -c 'from pathlib import Path; import sys; print(Path(sys.argv[1]).resolve())' "$applications")
    if [[ "$(dirname "$staging")" != "$staged_applications" || "$(basename "$staging")" != .runner-host.* || "$(basename "$source_app")" != XcodeHomeRunner.app ]]; then
        echo "Install a staged bundle created by --stage-only in $staged_applications." >&2
        exit 1
    fi
fi
resolved_app=$(python3 - "$applications/XcodeHomeRunner.app" "$mode" <<'PYTARGET'
from pathlib import Path
import json, os, sys
app = Path(sys.argv[1])
if sys.argv[2] != "stage" and app.is_symlink() and not app.exists() and os.path.lexists(app.with_name("XcodeHomeRunner.previous.app")):
    sys.exit(f"Repair or remove the dangling installed app alias before installing; keep the existing previous bundle: {app}")
print(json.dumps(str(app.resolve()) if app.exists() else None))
PYTARGET
)
configuration=(host storage configure --json)
if [[ $# -eq 2 ]]; then configuration+=(--directory "$2"); fi
if [[ "$mode" == install || "$mode" == prepared ]]; then
    if [[ "$has_saved_storage" -eq 0 ]]; then
        layout=$("$source_cli" "${configuration[@]}")
    elif [[ $# -eq 2 ]]; then
        validate_storage "$2"
    fi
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
app="$applications/XcodeHomeRunner.app"
if [[ "$mode" == install || "$mode" == stage ]]; then
    staging=$(mktemp -d "$applications/.runner-host.XXXXXX")
    trap 'rm -rf "$staging"' EXIT
fi
if [[ "$mode" == install || "$mode" == stage ]]; then ditto "$source_app" "$staging/XcodeHomeRunner.app"; fi
codesign --verify --strict "$staging/XcodeHomeRunner.app"
if [[ "$mode" == stage ]]; then
    trap - EXIT
    printf '%s\n' "$staging/XcodeHomeRunner.app"
    exit 0
fi
# Prepare actual settings while the current service and app are still in place.
# --stage-only and the existing --install-staged retain their initial-rollout behavior.
app_exchange_script=$(cat "$script_directory/host-app-exchange.py")
if [[ "$mode" == install || "$mode" == prepared ]]; then
    receipt="$staging/installation.json"
    python3 -c "$app_exchange_script" snapshot "$app" "$staging/XcodeHomeRunner.app" "$host_root"
    finish_installation() {
        local status=$? outcome
        trap - EXIT
        trap '' INT TERM HUP
        if [[ "$status" -ne 0 ]]; then
            if outcome=$(python3 -c "$app_exchange_script" restore-prepared-configuration "$receipt"); then
                case "$outcome" in
                    prepared)
                        if [[ "$reloaded" -eq 1 ]]; then
                            if ! launchctl print "$domain/$identifier" >/dev/null 2>&1; then
                                if python3 "$script_directory/stop-runner-service.py" "$domain/$identifier" "${ownership_locks[@]}" &&
                                   bootstrap_host "$HOME/Library/LaunchAgents/$identifier.plist" 1; then :; else
                                    echo "Installation failed (exit $status), and the original service could not restart. Keep $staging and $receipt for recovery." >&2
                                    exit 1
                                fi
                            fi
                        fi
                        if ! rm "$receipt"; then
                            echo "The original configuration was restored, but $receipt could not be removed." >&2
                            exit 1
                        fi
                        if [[ "$mode" == install ]]; then rm -rf "$staging"; fi
                        ;;
                    exchanged)
                        echo "The replacement app is selected; keep $staging and its original configuration at $receipt. Inspect the service before retrying." >&2
                        ;;
                    *)
                        echo "Installation recovery returned an unknown state. Keep $staging and $receipt." >&2
                        exit 1
                        ;;
                esac
            else
                echo "Installation failed (exit $status), and configuration recovery also failed. Keep $staging and $receipt." >&2
                exit 1
            fi
        fi
        exit "$status"
    }
    trap finish_installation EXIT
fi
if [[ "$mode" != activate ]]; then
python3 - "$app" "$host_root" <<'PY'
from pathlib import Path
import os, plistlib, signal, sys, uuid
from xml.parsers.expat import ExpatError
app, root=map(Path, sys.argv[1:])

def interrupted(number, _):
    raise InterruptedError(f"Host configuration preparation cancelled by signal {number}")

for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(number, interrupted)

def write_agent(path, configuration, mode=None):
    try:
        current = plistlib.loads(path.read_bytes())
    except FileNotFoundError:
        current = None
    except (plistlib.InvalidFileException, ValueError, ExpatError):
        current = None
    if current != configuration:
        path.write_bytes(plistlib.dumps(configuration))
    if mode is not None and path.stat().st_mode & 0o777 != mode:
        os.chmod(path, mode)

# CI needs the Mac awake while the user is logged in.
awake=Path.home()/"Library/LaunchAgents/dev.lynnswap.XcodeRunnerKit.awake.plist"
write_agent(awake, {
    "Label": "dev.lynnswap.XcodeRunnerKit.awake",
    "ProgramArguments": ["/usr/bin/caffeinate", "-i", "-s"],
    "RunAtLoad": True,
    "KeepAlive": True,
    "StandardOutPath": str(root/"logs/awake.stdout.log"),
    "StandardErrorPath": str(root/"logs/awake.stderr.log"),
}, mode=0o600)
identifier="lynnpd.xcodehomerunner"
plist=Path.home()/"Library/LaunchAgents"/(identifier+".plist")
write_agent(plist, {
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
})
# The stable CLI path already resolves to the old app until activation swaps that app.
cli = root / "bin/xcode-runner"
target = app / "Contents/Helpers/xcode-runner"
if not cli.is_symlink() or os.readlink(cli) != str(target):
    pending = cli.with_name(".host-cli-" + str(uuid.uuid4()))
    pending.symlink_to(target)
    try:
        os.replace(pending, cli)
    except BaseException as error:
        try:
            pending.unlink(missing_ok=True)
        except OSError as cleanup:
            raise RuntimeError(f"Preparing {cli} failed: {error}. Removing {pending} also failed: {cleanup}") from error
        raise
PY
fi
if [[ "$mode" == prepare ]]; then exit 0; fi
if launchctl print "$domain/$identifier" >/dev/null 2>&1; then
    reloaded=1
    python3 "$script_directory/stop-runner-service.py" "$domain/$identifier" "${ownership_locks[@]}"
fi
if [[ "$has_saved_storage" -eq 1 && $# -eq 2 ]]; then
    # A migration may have committed right before the old service stopped.
    if validate_storage "$2"; then
        :
    else
        status=$?
        exit "$status"
    fi
fi
# Keep both entries until startup is verified. In update mode the receiver owns this staging slot.
python3 -c "$app_exchange_script" exchange "$staging/XcodeHomeRunner.app" "$app"

awake="$domain/dev.lynnswap.XcodeRunnerKit.awake"
if ! launchctl print "$awake" >/dev/null 2>&1; then
    launchctl bootstrap "$domain" "$HOME/Library/LaunchAgents/dev.lynnswap.XcodeRunnerKit.awake.plist"
fi
plist="$HOME/Library/LaunchAgents/$identifier.plist"
if bootstrap_host "$plist" "$reloaded"; then
    :
else
    status=$?
    echo "Installed $app and $plist, but service startup failed; the previous app entry remains at $staging/XcodeHomeRunner.app." >&2
    exit "$status"
fi
if [[ "$mode" != activate ]]; then
    if [[ -e "$staging/XcodeHomeRunner.app" || -L "$staging/XcodeHomeRunner.app" ]]; then
        if ! python3 -c "$app_exchange_script" retain "$staging/XcodeHomeRunner.app" "$applications/XcodeHomeRunner.previous.app" "$resolved_app" >/dev/null; then
            echo "The replacement service started, but its previous app entry remains at $staging/XcodeHomeRunner.app; finish retaining that backup before removing this folder." >&2
            exit 1
        fi
    fi
    rm -rf "$staging"
fi
trap - EXIT
printf 'Installed %s; service %s/%s\n'  "$app" "$domain" "$identifier"
