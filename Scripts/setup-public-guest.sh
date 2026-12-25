#!/bin/bash
# Run this inside the newly installed guest, over the provisioning-only SSH connection.
set -euo pipefail
cd /Users/builder
test "$(id -u)" = 0
test "$(sysctl -n kern.hv_vmm_present)" = 1
test -d /Volumes/XHRTrustedTools/Xcode.app
test ! -e /Applications/Xcode.app
# This runs inside the dedicated builder VM before installing Xcode and the runtimes.
if ! /usr/bin/mdutil -d /System/Volumes/Data; then
    echo "Could not disable Spotlight on the guest data volume." >&2
fi
ditto /Volumes/XHRTrustedTools/Xcode.app /Applications/Xcode.app
codesign --verify --strict /Applications/Xcode.app
xcode-select --switch /Applications/Xcode.app/Contents/Developer
xcodebuild -license accept
xcodebuild -runFirstLaunch
xcodebuild -checkFirstLaunchStatus
xcodebuild -version
ditto XcodeHomeRunner.app /Applications/XcodeHomeRunner.app
chown -R root:wheel /Applications/XcodeHomeRunner.app
chmod -R go-w /Applications/XcodeHomeRunner.app
codesign --verify --strict /Applications/XcodeHomeRunner.app
install -m 644 -o root -g wheel clock.plist /Library/LaunchDaemons/lynnpd.xhr.guest-clock.plist
install -d -o builder -g staff Library/LaunchAgents
install -m 644 -o builder -g staff agent.plist Library/LaunchAgents/lynnpd.xhr.guest.plist
plutil -lint /Library/LaunchDaemons/lynnpd.xhr.guest-clock.plist Library/LaunchAgents/lynnpd.xhr.guest.plist
