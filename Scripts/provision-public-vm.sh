#!/bin/bash
# Provision a fresh macOS installation. No account, source checkout or host credential is copied.
set -euo pipefail
umask 077
if [[ $# != 5 || $5 != --accept-guest-xcode-license ]]; then
    echo "Usage: $0 IMAGE_DIR TOOLS.asif XcodeHomeRunner.app RUNNER.tar.gz|--download-runner --accept-guest-xcode-license" >&2
    exit 2
fi
scripts=$(cd "$(dirname "$0")" && pwd)
image=$(cd "$1" && pwd)
tools=$2
app=$(cd "$3" && pwd)
runner=$4
temporary=$(mktemp -d)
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
# The checksum is from the actions/runner v2.339.0 release for macOS arm64.
matches_release() {
    [[ $(shasum -a 256 <"$1") == "663c02b9a236af59c56083952e19e0e8a92db6118f6dd6bb57f65bb40085d1a0  -" ]]
}
if [[ $runner == --download-runner ]]; then
    archive=actions-runner-osx-arm64-2.339.0.tar.gz
    runner="$temporary/$archive"
    cached="$HOME/Library/Application Support/XcodeRunnerKit/Downloads/$archive"
    if [[ ! -f "$cached" ]] || ! cp "$cached" "$runner" || ! matches_release "$runner"; then
        curl -q --connect-timeout 30 --max-time 900 --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
            --output "$runner" "https://github.com/actions/runner/releases/download/v2.339.0/$archive"
    fi
fi
matches_release "$runner" || {
    echo "The Actions runner archive does not match the pinned release." >&2
    exit 1
}
fixtures="$scripts/../Tests/Fixtures"
if [[ -d "$scripts/BuildProbe" ]]; then fixtures="$scripts"; fi
ditto "$app" "$temporary/XcodeHomeRunner.app"
codesign --verify --strict "$temporary/XcodeHomeRunner.app"
cli="$temporary/XcodeHomeRunner.app/Contents/Helpers/xcode-runner"
openssl rand -hex 24 >"$temporary/password"
cat >"$temporary/ask" <<'ASK'
#!/bin/bash
cat "$(dirname "$0")/password"
ASK
chmod 700 "$temporary/ask"
rm -f "$image/BootstrapMAC"
"$cli" host vm provision --image "$image" --password-file "$temporary/password" --tools "$tools" &
guest_pid=$!
for ((i=0;i<90;i++)); do
    if [[ -s "$image/BootstrapMAC" ]]; then break; fi
    kill -0 "$guest_pid" || { wait "$guest_pid"; exit 1; }
    sleep 1
done
address=$(python3 "$scripts/public-guest-address.py" "$image/BootstrapMAC")
guest() {
    SSH_ASKPASS="$temporary/ask" SSH_ASKPASS_REQUIRE=force DISPLAY=local \
        ssh -F /dev/null -T -o IdentityAgent=none -o PubkeyAuthentication=no -o ForwardAgent=no \
        -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$temporary/known_hosts" \
        -o NumberOfPasswordPrompts=1 -o ConnectTimeout=12 -o ServerAliveInterval=30 -o LogLevel=ERROR "builder@$address" "$@"
}
guest 'test "$(id -un)" = builder && test "$(sysctl -n kern.hv_vmm_present)" = 1 && test -d /Volumes/XHRTrustedTools/Xcode.app' </dev/null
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
    -C "$temporary" XcodeHomeRunner.app | guest 'tar -xf -'
guest 'sudo -k -S -p "" /bin/bash setup-public-guest.sh' <"$temporary/password"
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
