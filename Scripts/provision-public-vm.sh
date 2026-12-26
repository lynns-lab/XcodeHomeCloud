#!/bin/bash
# Provision a fresh macOS installation. No account, source checkout or credential from the physical Mac is copied.
set -euo pipefail
umask 077

# The checksum is from the actions/runner v2.339.0 release for macOS arm64.
matches_release() {
    [[ $(shasum -a 256 <"$1") == "663c02b9a236af59c56083952e19e0e8a92db6118f6dd6bb57f65bb40085d1a0  -" ]]
}
download_runner() {
    local runner=$1 archive=actions-runner-osx-arm64-2.339.0.tar.gz
    local cached="$HOME/Library/Application Support/XcodeRunnerKit.noindex/Downloads/$archive"
    if [[ ! -f "$cached" ]] || ! cp "$cached" "$runner" || ! matches_release "$runner"; then
        curl -q --connect-timeout 30 --max-time 900 --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            --output "$runner" "https://github.com/actions/runner/releases/download/v2.339.0/$archive"
    fi
}
require_runner() {
    matches_release "$1" || {
        echo "The Actions runner archive does not match the pinned release." >&2
        return 1
    }
}
# The host can download and verify this input before borrowing a shared VM slot.
if [[ ${1:-} == --prepare-runner ]]; then
    if [[ $# -ne 2 ]]; then echo "Usage: $0 --prepare-runner NEW_ARCHIVE" >&2; exit 2; fi
    if [[ -e $2 || -L $2 ]]; then echo "Choose a new runner archive file." >&2; exit 2; fi
    download_runner "$2"
    require_runner "$2"
    exit
fi

# Resolve only CoreSimulator's installed images on this Mac. The paired Mac supplies build IDs, never file paths.
runtime_images() {
    python3 - "$@" <<'PYTHON'
import json
from pathlib import Path
import subprocess
import sys

def simctl(*args):
    return json.loads(subprocess.check_output(["/usr/bin/xcrun", "simctl", *args, "--json"]))

available = {item["buildversion"]: item["version"] for item in simctl("list", "runtimes")["runtimes"]
             if item["isAvailable"] and item["platform"] == "iOS"}
images = simctl("runtime", "list").values()
size = 0
for build in dict.fromkeys(sys.argv[2:]):
    if build not in available:
        sys.exit(f"iOS Simulator build {build} is unavailable with the selected Xcode.")
    if int(available[build].split(".")[0]) < 17:
        sys.exit(f"BuildProbe requires iOS 17 or later. Build {build} is iOS {available[build]}.")
    for image in images:
        if image.get("state") != "Ready" or image.get("build") != build:
            continue
        path = Path(image["path"])
        # Patchable runtimes can point at the asset directory rather than its disk image.
        if path.is_dir():
            candidates = list((path / "Restore").glob("*.dmg"))
            if len(candidates) != 1:
                continue
            path = candidates[0]
        if path.is_file() and path.suffix == ".dmg":
            path = path.resolve()
            size += path.stat().st_size
            if sys.argv[1] == "--paths":
                print(build, path, sep="\t")
            break
    else:
        sys.exit(f"CoreSimulator has no readable disk image for iOS build {build}.")
if sys.argv[1] == "--check-runtimes":
    print(size)
PYTHON
}
if [[ ${1:-} == --check-runtimes ]]; then
    runtime_images "$@"
    exit
fi
prepare_inputs() {
    local app=$1
    runner=$2
    shift 2
    if (( $# )); then runtime_images --paths "$@" >"$temporary/runtimes"; fi
    if [[ $runner == --download-runner ]]; then
        runner="$temporary/actions-runner-osx-arm64-2.339.0.tar.gz"
        download_runner "$runner"
    fi
    require_runner "$runner"
    ditto "$app" "$temporary/XcodeHomeRunner.app"
    codesign --verify --strict "$temporary/XcodeHomeRunner.app"
}
if [[ ${1:-} == --prepare-provision ]]; then
    if [[ $# -lt 4 ]]; then echo "Usage: $0 --prepare-provision NEW_STAGING APP RUNNER [IOS_BUILD ...]" >&2; exit 2; fi
    temporary=$2
    if [[ -e "$temporary" || -L "$temporary" ]]; then echo "Choose a new provisioning directory." >&2; exit 2; fi
    mkdir -m 700 "$temporary"
    shift 2
    prepare_inputs "$@"
    exit
fi
app=
if [[ ${1:-} == --use-prepared ]]; then
    if [[ $# -lt 6 || $6 != --accept-guest-xcode-license ]]; then
        echo "Usage: $0 --use-prepared STAGING IMAGE_DIR TOOLS.asif RUNNER.tar.gz --accept-guest-xcode-license [--accept-guest-macos-license] [IOS_BUILD ...]" >&2
        exit 2
    fi
    inputs=$2
    image=$(cd "$3" && pwd)
    tools=$4
    runner=$5
    shift 6
else
    if [[ $# -lt 5 || $5 != --accept-guest-xcode-license ]]; then
        echo "Usage: $0 IMAGE_DIR TOOLS.asif XcodeHomeRunner.app RUNNER.tar.gz|--download-runner --accept-guest-xcode-license [--accept-guest-macos-license] [IOS_BUILD ...]" >&2
        exit 2
    fi
    image=$(cd "$1" && pwd)
    tools=$2
    app=$(cd "$3" && pwd)
    runner=$4
    shift 5
    # The positional interface prepares inputs and launches the guest in the same invocation.
    # Hosted setup invokes these phases separately so only the latter holds shared guest capacity.
fi
temporary=$(mktemp -d)
if [[ -n "$app" ]]; then inputs=$temporary; fi
scripts=$(cd "$(dirname "$0")" && pwd)
guest_pid=
cleanup() {
    trap '' TERM
    if [[ -n "$guest_pid" ]]; then
        kill "$guest_pid" 2>/dev/null || true
        wait "$guest_pid" || true
    fi
    rm -rf "$temporary"
}
trap cleanup EXIT
trap 'exit 143' TERM
macos_license=
if [[ ${1:-} == --accept-guest-macos-license ]]; then
    macos_license=$1
    shift
fi
if [[ -n ${app:-} ]]; then
    prepare_inputs "$app" "$runner" "$@"
else
    require_runner "$runner"
    codesign --verify --strict "$inputs/XcodeHomeRunner.app"
    if (( $# )); then
        cp "$inputs/runtimes" "$temporary/runtimes"
        if [[ ! -s "$temporary/runtimes" ]] || ! cmp -s <(cut -f1 "$temporary/runtimes" | sort -u) <(printf '%s\n' "$@" | sort -u); then
            echo "The prepared iOS Simulator builds do not match the requested builds." >&2
            exit 1
        fi
    fi
fi
fixtures="$scripts/../Tests/Fixtures"
if [[ -d "$scripts/BuildProbe" ]]; then fixtures="$scripts"; fi
cli="$inputs/XcodeHomeRunner.app/Contents/Helpers/xcode-runner"
openssl rand -hex 24 >"$temporary/password"
cat >"$temporary/ask" <<'ASK'
#!/bin/bash
cat "$(dirname "$0")/password"
ASK
chmod 700 "$temporary/ask"
rm -f "$image/BootstrapMAC"
"$cli" host vm provision --image "$image" --password-file "$temporary/password" --tools "$tools" ${macos_license:+"$macos_license"} &
guest_pid=$!
for ((i=0;i<480;i++)); do
    if [[ -s "$image/BootstrapMAC" ]]; then break; fi
    kill -0 "$guest_pid" 2>/dev/null || { wait "$guest_pid"; exit 1; }
    sleep 1
done
if [[ ! -s "$image/BootstrapMAC" ]]; then
    echo "The guest did not finish initial setup within eight minutes." >&2
    exit 1
fi
address=$(python3 "$scripts/public-guest-address.py" "$image/BootstrapMAC")
guest() {
    SSH_ASKPASS="$temporary/ask" SSH_ASKPASS_REQUIRE=force DISPLAY=local \
        ssh -F /dev/null -T -o IdentityAgent=none -o PubkeyAuthentication=no -o ForwardAgent=no \
        -o StrictHostKeyChecking=accept-new -o "UserKnownHostsFile=\"$temporary/known_hosts\"" \
        -o NumberOfPasswordPrompts=1 -o ConnectTimeout=12 -o ServerAliveInterval=30 -o LogLevel=ERROR "builder@$address" "$@"
}
guest 'test "$(id -un)" = builder && test "$(sysctl -n kern.hv_vmm_present)" = 1 && test -d /Volumes/XHRTrustedTools/Xcode.app' </dev/null
if [[ -f "$image/SetupAssistant" ]]; then
    # sysadminctl needs the console login session. Read both sudo and builder passwords from stdin.
    cat "$temporary/password" "$temporary/password" | guest '
        set -e
        sudo -k -S -p "" /bin/launchctl asuser "$(id -u)" /usr/sbin/sysadminctl -autologin set -userName builder -password -
        /usr/sbin/sysadminctl -autologin status 2>&1 | grep -F "Automatic login user: builder"
        # Each job boots with a new machine identifier. Keep the update prompt out of those logins.
        defaults write com.apple.loginwindow MiniBuddyLaunch -bool false
        test "$(defaults read com.apple.loginwindow MiniBuddyLaunch)" = 0
    '
fi
for role in agent clock; do
    label=lynnpd.xhr.guest
    option=
    if [[ "$role" == clock ]]; then label=$label-clock; option='<string>--clock</string>'; fi
    cat >"$temporary/$role.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0"><dict>
<key>Label</key><string>$label</string>
<key>ProgramArguments</key><array>
<string>/Applications/XcodeHomeRunner.app/Contents/MacOS/XcodeHomeRunner</string>
<string>--control</string><string>--</string><string>vm</string><string>agent</string>$option
</array>
<key>RunAtLoad</key><true/>
</dict></plist>
PLIST
done
guest 'mkdir actions-runner && tar -xzf - -C actions-runner' <"$runner"
COPYFILE_DISABLE=1 tar -cf - -C "$temporary" agent.plist clock.plist \
    -C "$scripts" setup-public-guest.sh \
    -C "$fixtures" BuildProbe/Package.swift BuildProbe/Sources BuildProbe/Tests \
    -C "$inputs" XcodeHomeRunner.app | guest 'tar -xf -'
guest 'sudo -k -S -p "" /bin/bash setup-public-guest.sh' <"$temporary/password"
if [[ -s "$temporary/runtimes" ]]; then
    while IFS=$'\t' read -r build dmg; do
        echo "Installing iOS Simulator build $build"
        guest 'set -e; cat > runtime.dmg; xcrun simctl runtime add /Users/builder/runtime.dmg --move' <"$dmg"
    done <"$temporary/runtimes"
    cut -f1 "$temporary/runtimes" | guest 'cat > ios-runtime-builds'
    # These devices have never received a workflow. Keep them outside the job's default device set.
    guest 'umask 077; python3 -' <<'PYTHON'
import json
from pathlib import Path
import subprocess
import sys
import uuid

home = Path.home()
directory = home / "Library/XcodeRunnerKit.noindex/SimulatorTemplates.noindex"
devices = directory / "Devices"
devices.mkdir(parents=True)

def simctl(*args):
    return subprocess.check_output(["/usr/bin/xcrun", "simctl", "--set", str(devices), *args],
                                   text=True, timeout=300)

runtimes = json.loads(simctl("list", "runtimes", "--json"))["runtimes"]
templates = []
for build in (home / "ios-runtime-builds").read_text().splitlines():
    runtime = next(item for item in runtimes if item["buildversion"] == build and item["isAvailable"])
    supported = [item["identifier"] for item in runtime["supportedDeviceTypes"] if item["productFamily"] == "iPhone"]
    if not supported:
        sys.exit(f"No iPhone is available for iOS build {build}.")
    # The first model follows Xcode's metadata. The CI model follows device support, including future runtimes.
    preferred = next(("com.apple.CoreSimulator.SimDeviceType." + model for model in ("iPhone-17", "iPhone-16")
                      if "com.apple.CoreSimulator.SimDeviceType." + model in supported), None)
    for device_type in dict.fromkeys([supported[0]] + ([preferred] if preferred else [])):
        print(f"Preparing clean Simulator: iOS {runtime['version']} ({build}), {device_type}", flush=True)
        identifier = str(uuid.UUID(simctl("create", f"XcodeHomeRunner {build} {device_type.rsplit('.', 1)[-1]}",
                                         device_type, runtime["bundlePath"]).strip())).upper()
        try:
            simctl("bootstatus", identifier, "-b")
            actual = simctl("getenv", identifier, "SIMULATOR_RUNTIME_BUILD_VERSION").strip()
            if actual != build:
                raise RuntimeError(f"Simulator {identifier} booted iOS build {actual}, expected {build}.")
            simctl("shutdown", identifier)
        except BaseException:
            try:
                simctl("delete", identifier)
            except Exception as cleanup_error:
                print(f"Could not delete failed Simulator {identifier}: {cleanup_error}", file=sys.stderr)
            raise
        templates.append(dict(runtimeIdentifier=runtime["identifier"], runtimeBuild=build,
                              deviceTypeIdentifier=device_type, udid=identifier))
manifest = directory / "templates.pending"
manifest.write_text(json.dumps(templates, indent=2) + "\n")
manifest.replace(directory / "templates.json")
print(f"Prepared {len(templates)} clean Simulator templates.", flush=True)
PYTHON
fi
guest 'rm -rf XcodeHomeRunner.app agent.plist clock.plist setup-public-guest.sh' </dev/null
guest 'sudo -k -S -p "" /sbin/shutdown -h now' <"$temporary/password" || { code=$?; [[ $code == 255 ]] || exit "$code"; }
# SSH can also return 255 if the connection drops before shutdown reaches the guest.
for ((i=0;i<120;i++)); do
    if ! kill -0 "$guest_pid" 2>/dev/null; then break; fi
    sleep 1
done
if kill -0 "$guest_pid" 2>/dev/null; then
    echo "The provisioning guest did not shut down within two minutes." >&2
    exit 1
fi
wait "$guest_pid"
guest_pid=
