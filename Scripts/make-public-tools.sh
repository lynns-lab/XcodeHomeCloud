#!/bin/bash
set -euo pipefail
umask 077
xcode=$1
image=$2
stage=$(mktemp -d)
cleanup() {
    local code=$?
    trap '' TERM
    if [[ -d "$stage/Tools" ]]; then
        diskutil eject "$stage/Tools" || { echo "Eject $stage/Tools before removing $image." >&2; exit 1; }
    fi
    rmdir "$stage" || exit 1
    exit "$code"
}
trap cleanup EXIT
trap 'exit 143' TERM
diskutil image create blank --format ASIF --size 40G --volumeName XHRTrustedTools "$image"
diskutil image attach --nobrowse --mountPoint "$stage/Tools" "$image"
touch "$stage/Tools/.metadata_never_index"
ditto --norsrc --noextattr --noacl "$xcode" "$stage/Tools/Xcode.app"
codesign --verify --strict -R='anchor apple and identifier "com.apple.dt.Xcode"' "$stage/Tools/Xcode.app"
