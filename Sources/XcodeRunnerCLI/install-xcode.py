"""Receive the bundle on stdin and select it using the installed runner's settings service."""

import base64
import ctypes
import errno
import fcntl
import functools
import json
import os
from pathlib import Path
import plistlib
import stat
import subprocess
import sys
import tempfile
import time
from xml.parsers.expat import ExpatError


def verify(app, build):
    with (app / "Contents/version.plist").open("rb") as info:
        installed = plistlib.load(info)["ProductBuildVersion"]
    if installed != build:
        raise ValueError(f"{app} contains build {installed}. Choose a different app name for build {build}.")
    subprocess.run(["/usr/bin/codesign", "--verify", "--deep", "--strict",
                    "-R=anchor apple and identifier \"com.apple.dt.Xcode\"", app], check=True)


def publish(staged, app):
    # renamex_np(RENAME_EXCL) keeps an app installed concurrently, even an empty directory.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(os.fsencode(staged), os.fsencode(app), 0x00000004) == 0:
        return True
    code = ctypes.get_errno()
    if code == errno.EEXIST:
        return False
    raise OSError(code, os.strerror(code), str(app))


@functools.lru_cache(maxsize=1)
def catalog_mappings():
    url = "https://devimages-cdn.apple.com/downloads/xcode/simulators/index2.dvtdownloadableindex"
    cache = Path.home() / "Library/Caches/XcodeRunnerKit.noindex/SimulatorRuntimeMappings.plist"

    def decode(data):
        # Index only complete SDK/build mappings. A damaged response must not replace the working cache.
        mappings = {}
        for row in plistlib.loads(data)["sdkToSimulatorMappings"]:
            key = (row["sdkIdentifier"], row["sdkBuildUpdate"])
            build = row["simulatorBuildUpdate"]
            if row.get("affinity") != "unavailable":
                mappings.setdefault(key, []).append((build, row.get("affinity")))
        return mappings

    errors = (OSError, subprocess.CalledProcessError, plistlib.InvalidFileException, ExpatError, KeyError, TypeError, ValueError)
    try:
        data = subprocess.check_output(["/usr/bin/curl", "--fail", "--silent", "--show-error", "--location",
                                        "--max-time", "30", url])
        mappings = decode(data)
    except errors as error:
        print(f"Could not refresh Apple’s runtime mappings ({error}).", file=sys.stderr)
        try:
            return decode(cache.read_bytes())
        except FileNotFoundError:
            return {}
        except errors as cached_error:
            print(f"Could not read cached runtime mappings ({cached_error}).", file=sys.stderr)
            return {}
    try:
        cache.parent.mkdir(parents=True, exist_ok=True)
        with tempfile.TemporaryDirectory(dir=cache.parent) as scratch:
            staged = Path(scratch) / cache.name
            staged.write_bytes(data)
            staged.replace(cache)
    except OSError as error:
        print(f"Could not cache Apple’s runtime mappings ({error}).", file=sys.stderr)
    return mappings


def install_platform(platform, environment):
    sdk, identifier = {
        "iOS": ("iphoneos", "iOS"), "watchOS": ("watchos", "watchOS"),
        "tvOS": ("appletvos", "tvOS"), "visionOS": ("xros", "xrOS"),
    }[platform]
    sdk_version = subprocess.check_output(["/usr/bin/xcrun", "--sdk", sdk, "--show-sdk-version"],
                                          env=environment, text=True).strip()
    sdk_id = sdk + sdk_version
    sdk_build = subprocess.check_output(["/usr/bin/xcrun", "--sdk", sdk, "--show-sdk-build-version"],
                                        env=environment, text=True).strip()
    rows = catalog_mappings().get((sdk_id, sdk_build), ())
    catalog_builds = {build for build, affinity in rows if affinity == "preferred"} or {build for build, _ in rows}

    prefix = f"com.apple.CoreSimulator.SimRuntime.{identifier}-"

    def simctl(*args):
        return json.loads(subprocess.check_output(["/usr/bin/xcrun", "simctl", *args, "-j"], env=environment))

    def matches(name, build, version, targets, allow_release_match=False):
        generic = name.startswith(prefix) and all(part.isdigit() for part in name[len(prefix):].split("-"))
        # An unmounted image may not participate in the local mapping until the scan completes.
        if allow_release_match and not catalog_builds:
            # CoreSimulator may only resolve the build after mounting the image.
            same_release = version and version.split(".")[:2] == sdk_version.split(".")[:2]
            return generic and (build in targets or same_release)
        return generic and build in targets

    def selected_builds():
        if catalog_builds:
            return catalog_builds
        # Without a catalog entry, use CoreSimulator's current selection. Installing or mounting can change it.
        chosen = simctl("runtime", "match", "list").get(sdk_id, {}).get("chosenRuntimeBuild")
        return {chosen} if chosen else set()

    def available():
        targets = selected_builds()
        return next((item["version"] for item in simctl("list", "runtimes")["runtimes"]
                     if item["isAvailable"] and matches(item["identifier"], item["buildversion"], item["version"], targets)), None)

    # Share XcodeComponentTool's per-user lock with builds and runtime installs on this Mac.
    lock_path = Path.home() / "Library/Caches/XcodeRunnerKit.noindex/ComponentDownloads.lock"
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    with lock_path.open("a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        installed = available()
        if not installed:
            arguments = ["/usr/bin/xcodebuild", "-downloadPlatform", platform]
            if len(catalog_builds) == 1:
                arguments.extend(["-buildVersion", next(iter(catalog_builds))])
            download = subprocess.run(arguments,
                                      env=environment, pass_fds=(lock.fileno(),))
            installed = available()
            if not installed:
                # Xcode can report "already downloaded" when CoreSimulator has a ready, unmounted disk image.
                targets = selected_builds()
                ready = [image for image in simctl("runtime", "list").values() if image.get("state") == "Ready"
                         and matches(image.get("runtimeIdentifier", ""), image.get("build"),
                                     image.get("version"), targets, allow_release_match=not image.get("mountPath")
                                     or (download.returncode == 0 and not targets))]
                if not ready:
                    if not catalog_builds:
                        print(f"No verified {platform} runtime for SDK {sdk_version}. If the local build mapping "
                              "is incomplete, retry when Apple’s simulator catalog is reachable.", file=sys.stderr)
                    download.check_returncode()
                    raise ValueError(f"No matching {platform} runtime is available for SDK {sdk_version} after download.")
                if any(not image.get("mountPath") for image in ready):
                    subprocess.run(["/usr/bin/xcrun", "simctl", "runtime", "scan-and-mount"], env=environment, check=True)
                # Mounting can take several minutes, including when simctl already reports a mount path.
                deadline = time.monotonic() + 300
                while not (installed := available()):
                    if time.monotonic() >= deadline:
                        detail = f" Download exited with status {download.returncode}." if download.returncode else ""
                        raise ValueError(f"Timed out waiting for the {platform} runtime for SDK {sdk_version} to mount.{detail}")
                    time.sleep(2)
    print(f"{platform} {installed} Simulator runtime is available.", flush=True)


def main(mode, name, build, first_launch, *platforms):
    app = Path("/Applications") / name
    runner = Path.home() / "Library/Application Support/XcodeRunnerKit.noindex/bin/xcode-runner"
    if not os.access(runner, os.X_OK):
        raise ValueError("Connect as the account where XcodeHomeRunner is installed.")
    if mode == "select" and not os.path.lexists(app):
        return 42

    published = False
    if mode == "install":
        with tempfile.TemporaryDirectory(dir=app.parent, prefix=".install-xcode-") as scratch:
            staged = Path(scratch) / name
            subprocess.run(["/usr/bin/ditto", "-x", "-", staged], check=True)
            verify(staged, build)
            published = publish(staged, app)
    if not published:
        verify(app, build)

    developer = app / "Contents/Developer"
    environment = {**os.environ, "DEVELOPER_DIR": str(developer)}
    status = subprocess.run(["/usr/bin/xcodebuild", "-checkFirstLaunchStatus"], env=environment)
    if status.returncode:
        if first_launch == "admin":
            if mode == "finish":
                raise ValueError(f"First-launch setup for {app} is still pending after authorization.")
            helper = Path("/Library/PrivilegedHelperTools/lynnpd.xcodehomerunner.first-launch")
            if not os.access(helper, os.X_OK):
                raise ValueError("Enroll the first-launch helper on this Mac, then rerun install-xcode. "
                                 "See 'Authorize Xcode setup on a runner' in the setup guide.")
            for path, expected in ((helper.parent, stat.S_ISDIR), (helper, stat.S_ISREG)):
                info = path.lstat()
                if not expected(info.st_mode) or info.st_uid != 0 or info.st_mode & 0o022:
                    raise ValueError(f"{path} must be owned by root and writable only by root.")
            return 43
        elif first_launch == "setup":
            setup = subprocess.run(["/usr/bin/xcodebuild", "-runFirstLaunch"], env=environment)
            if setup.returncode:
                raise ValueError(f"First-launch setup exited with status {setup.returncode}. "
                                 "Rerun with --authorize-first-launch for administrator approval.")
        else:
            raise ValueError(f"Complete first-launch setup for {app} or rerun with --authorize-first-launch.")
        subprocess.run(["/usr/bin/xcodebuild", "-checkFirstLaunchStatus"], env=environment, check=True)
    subprocess.run(["/usr/bin/xcodebuild", "-version"], env=environment, check=True)
    failures = []
    for platform in dict.fromkeys(platforms):
        try:
            install_platform(platform, environment)
        except (OSError, ValueError, subprocess.CalledProcessError) as error:
            failures.append(f"{platform}: {error}")
    if failures:
        raise ValueError("\n".join(failures))
    subprocess.run([runner, "host", "configure", "--local", "--xcode", developer], stdout=subprocess.DEVNULL, check=True)
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main(*json.loads(base64.b64decode(sys.argv[1]))))
    except (OSError, ValueError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
