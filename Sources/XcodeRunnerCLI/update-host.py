"""Install an administrator-selected signed app without accepting work on a server."""
import base64
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time


IDENTIFIER = "lynnpd.xcodehomerunner"


def cli(app):
    return Path(app) / "Contents/Helpers/xcode-runner"


def read_json(command):
    return json.loads(subprocess.check_output([str(value) for value in command], text=True, timeout=15))


def signature(app, expected_team=None):
    with (app / "Contents/Info.plist").open("rb") as file:
        info = plistlib.load(file)
    if info.get("CFBundleIdentifier") != IDENTIFIER or info.get("CFBundleExecutable") != "XcodeHomeRunner":
        raise ValueError("Choose an XcodeHomeRunner app bundle.")
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", app], check=True)
    info = subprocess.check_output(["/usr/bin/codesign", "-dv", app], stderr=subprocess.STDOUT, text=True)
    team = re.search(r"^TeamIdentifier=([A-Za-z0-9]+)$", info, re.MULTILINE)
    if "Signature=adhoc" in info or not team:
        raise ValueError("Use an app signed with the installed host's certificate team.")
    team = team[1]
    if expected_team is not None and team != expected_team:
        raise ValueError("The candidate app and installed host use different signing teams.")
    requirement = f'anchor apple generic and identifier "{IDENTIFIER}" and certificate leaf[subject.OU] = "{team}"'
    subprocess.run(["/usr/bin/codesign", "--verify", "--strict", "-R=" + requirement, app], check=True)
    return team


def set_paused(tool, value):
    report = read_json([tool, "host", "settings", "update", json.dumps({"scope": "paused", "paused": value})])
    if report.get("errors"):
        raise ValueError(" ".join(report["errors"]))


def release(hold):
    if hold is not None:
        hold.close()


class OutboundSubmission(Exception):
    pass


def wait_for_handoff(tool, root):
    previous = None
    while True:
        # Existing work must be able to request signing and archives while draining.
        status = read_json([tool, "host", "update", "--status"])
        if not status["paused"]:
            raise ValueError("This Mac was resumed while the update was waiting; retry the update.")
        if status["pending"].get("outboundSubmissions", 0):
            raise OutboundSubmission()
        if status["ready"]:
            hold = (root / "host-update-handoff.lock").open("a+b")
            try:
                os.fchmod(hold.fileno(), 0o600)
                fcntl.flock(hold, fcntl.LOCK_EX | fcntl.LOCK_NB)
                status = read_json([tool, "host", "update", "--status"])
                if status["ready"]:
                    return hold
            except BaseException:
                release(hold)
                raise
            release(hold)
        pending = {name: count for name, count in status["pending"].items() if count}
        if pending != previous:
            print("Waiting for existing work: " + json.dumps(pending, sort_keys=True), flush=True)
            previous = pending
        # The next measured state, rather than elapsed time, authorizes the update.
        time.sleep(0.25)


def wait_for_host(tool, expected, timeout=60):
    deadline = time.monotonic() + timeout
    failure = None
    while True:
        try:
            status = read_json([tool, "host", "update", "--status"])
            if status["identity"] != expected:
                raise ValueError("The running host does not match the selected signed app.")
            if status["hostState"] == "Needs attention":
                raise RuntimeError("The selected host could not prepare its storage; inspect the host service log.")
            if status["hostState"] != "Running":
                raise ValueError("The selected host has not finished startup: " + status["hostState"])
            return status
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            failure = error
        if time.monotonic() >= deadline:
            raise ValueError(f"The host did not start with the selected app: {failure}")
        time.sleep(0.25)


def restore_file(path, contents):
    if contents is None:
        path.unlink(missing_ok=True)
    else:
        data, mode = contents
        descriptor, temporary = tempfile.mkstemp(dir=path.parent, prefix=".host-update-")
        try:
            with os.fdopen(descriptor, "wb") as file:
                file.write(data)
                os.fchmod(file.fileno(), mode)
            os.replace(temporary, path)
        finally:
            Path(temporary).unlink(missing_ok=True)


@contextmanager
def staged_app(installer, source):
    path = Path(subprocess.check_output(["/bin/bash", installer, "--stage-only", source], text=True).removesuffix("\n"))
    try:
        yield path
    finally:
        try:
            if path.parent.exists():
                shutil.rmtree(path.parent)
        except OSError as error:
            print(f"Could not remove the update staging folder {path.parent}: {error}", file=sys.stderr)


def update(source):
    applications = Path.home() / "Applications"
    installed = applications / "XcodeHomeRunner.app"
    team = signature(installed)
    signature(source, team)
    tool = cli(source)
    identity = read_json([tool, "host", "update", "--identity"])
    layout = read_json([tool, "host", "storage", "status", "--json"])
    root = Path(layout["hostRoot"])
    if Path(layout["applicationsDirectory"]).resolve() != applications.resolve():
        raise ValueError("The installed host uses a different Applications directory.")
    # Serialize installers, without changing admission while the candidate is prepared.
    with (root / "host-update-install.lock").open("a+b") as install_lock:
        fcntl.flock(install_lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        current = read_json([tool, "host", "update", "--status"])
        if current["identity"]["protocolVersion"] != identity["protocolVersion"]:
            raise ValueError("Update the host with the existing rollout procedure before changing its protocol.")
        if current["identity"] == identity:
            print("The selected signed app is already running; execution was not paused.", flush=True)
            return
        engine = root / "WorkflowEngine" / identity["workflowEngine"]
        if (root / "WorkflowEngine").exists() and not all(os.access(engine / name, os.X_OK) for name in ("xrk-act", "node")):
            raise ValueError("Install the workflow engine matching the candidate before updating the host.")
        setup = source / "Contents/Resources/HostSetup"
        installer = setup / "install-runner-host.sh"
        stop_script = (setup / "stop-runner-service.py").read_text()
        with staged_app(installer, source) as stage:
            signature(stage, team)
            staged_tool = cli(stage)
            if read_json([staged_tool, "host", "update", "--identity"]) != identity:
                raise ValueError("The staged app changed during preparation.")
            previous = applications / "XcodeHomeRunner.previous.app"
            domain = f"gui/{os.getuid()}"
            plist = Path.home() / f"Library/LaunchAgents/{IDENTIFIER}.plist"
            awake_plist = plist.with_name("dev.lynnswap.XcodeRunnerKit.awake.plist")
            saved_files = {path: (path.read_bytes(), path.stat().st_mode & 0o777) if path.exists() else None
                           for path in (plist, awake_plist)}
            link = root / "bin/xcode-runner"
            old_link = os.readlink(link)
            old_inode = installed.stat().st_ino
            hold = None
            started = False
            healthy = True
            changed_pause = False
            try:
                print("Candidate staged; waiting for this Mac's existing jobs and cleanup.", flush=True)
                waiting_submissions = False
                while True:
                    changed_pause = read_json([staged_tool, "host", "update", "--pause-for-update"])
                    if changed_pause is None:
                        if not waiting_submissions:
                            print("Waiting for jobs submitted from this Mac's host window…", flush=True)
                            waiting_submissions = True
                        time.sleep(0.25)
                        continue
                    waiting_submissions = False
                    try:
                        hold = wait_for_handoff(staged_tool, root)
                        break
                    except OutboundSubmission:
                        if changed_pause:
                            set_paused(staged_tool, False)
                            changed_pause = False
                        # Local submissions need execution available in order to finish.
                        time.sleep(0.25)
                # The handoff lock prevents transfers in both the old and replacement service.
                started = True
                healthy = False
                subprocess.run(["/bin/bash", installer, "--install-staged", stage], check=True)
                wait_for_host(cli(installed), identity)
                healthy = True
                print("Updated the running host to " + identity["executableIdentity"] + ".", flush=True)
            except BaseException as error:
                if started:
                    try:
                        subprocess.run(["/usr/bin/python3", "-c", stop_script, f"{domain}/{IDENTIFIER}",
                                        "--ownership-lock", str(root / "runner-host.lock")], check=True)
                        if previous.exists() and previous.stat().st_ino == old_inode:
                            failed = installed.with_name(".XcodeHomeRunner.failed-" + str(os.getpid()) + ".app")
                            if installed.exists():
                                os.replace(installed, failed)
                            os.replace(previous, installed)
                            if failed.exists():
                                shutil.rmtree(failed)
                        for path, contents in saved_files.items():
                            restore_file(path, contents)
                        link.unlink(missing_ok=True)
                        link.symlink_to(old_link)
                        bootstrap = ["/bin/launchctl", "bootstrap", domain, plist]
                        result = subprocess.run(bootstrap)
                        if result.returncode == 5:
                            time.sleep(1)  # launchd can briefly retain a booted-out service.
                            result = subprocess.run(bootstrap)
                        result.check_returncode()
                        wait_for_host(cli(installed), current["identity"])
                        healthy = True
                    except BaseException as rollback:
                        raise RuntimeError(f"Host update failed: {error}. Restoring the previous host also failed: {rollback}. "
                                           f"The host remains paused; inspect {installed} and {previous}.") from error
                    raise RuntimeError(f"Host update failed; the previous host was restored: {error}") from error
                raise
            finally:
                try:
                    # Keep the handoff until the old or verified new service has its prior pause state.
                    if healthy and changed_pause:
                        set_paused(cli(installed), False)
                finally:
                    release(hold)


def interrupted(number, _):
    raise InterruptedError(f"Host update interrupted by signal {number}.")


def main(mode, name):
    for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(number, interrupted)
    if mode == "verify":
        signature(Path(name))
    elif mode == "local":
        update(Path(name))
    else:
        # Receive the complete administrator-supplied app before touching admission.
        with tempfile.TemporaryDirectory(prefix="XcodeHomeRunner-update-") as scratch:
            app = Path(scratch) / "XcodeHomeRunner.app"
            subprocess.run(["/usr/bin/ditto", "-x", "-", app], check=True)
            update(app)


if __name__ == "__main__":
    try:
        main(*json.loads(base64.b64decode(sys.argv[1])))
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
