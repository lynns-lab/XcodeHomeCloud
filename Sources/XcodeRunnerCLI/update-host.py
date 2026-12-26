"""Install an administrator-selected signed app without accepting work on a server."""
import base64
from contextlib import contextmanager
from enum import Enum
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
import uuid


IDENTIFIER = "lynnpd.xcodehomerunner"


class UpdatePhase(Enum):
    PREPARED = "prepared"
    INSTALLING = "installing"
    VERIFYING = "verifying"
    VERIFIED = "verified"
    RESTORING = "restoring"
    RESTORED = "restored"
    RECOVERY_REQUIRED = "recoveryRequired"

    @property
    def requires_rollback(self):
        return self in (self.INSTALLING, self.VERIFYING)

    @property
    def may_release_pause(self):
        return self in (self.PREPARED, self.VERIFIED, self.RESTORED)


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


def finish_update(tool, update_id):
    read_json([tool, "host", "update", "--finish-update", "--update-id", update_id])


def release(hold):
    if hold is not None:
        hold.close()


class ExecutionDependency(Exception):
    pass


def wait_for_handoff(tool, root, update_id):
    previous = None
    while True:
        # Existing work must be able to request signing and archives while draining.
        status = read_json([tool, "host", "update", "--status"])
        if not status["paused"]:
            raise ValueError("This Mac was resumed while the update was waiting; retry the update.")
        if status["readiness"] == "waitingForExecution":
            raise ExecutionDependency()
        if status["readiness"] == "ready":
            hold = (root / "host-update-handoff.lock").open("a+b")
            try:
                os.fchmod(hold.fileno(), 0o600)
                # The installer lock serializes receivers. Clear an old committed phase before locking.
                hold.seek(0)
                hold.truncate()
                hold.write(("P" + update_id).encode())
                hold.flush()
                fcntl.flock(hold, fcntl.LOCK_EX | fcntl.LOCK_NB)
                status = read_json([tool, "host", "update", "--confirm-handoff", "--update-id", update_id])
                if status["readiness"] == "ready":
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


def wait_for_host(tool, expected, timeout=60, wait_while_preparing=False, report_progress=True):
    deadline = time.monotonic() + timeout
    failure = None
    previous = None
    while True:
        try:
            status = read_json([tool, "host", "update", "--health"])
            if status["identity"] != expected:
                raise ValueError("The running host does not match the selected signed app.")
        except InterruptedError:
            raise
        except (OSError, ValueError, subprocess.SubprocessError) as error:
            failure = error
        else:
            state = status["hostState"]
            if state == "Needs attention":
                raise RuntimeError("The selected host could not prepare its storage; inspect the host service log.")
            if state == "Running":
                return status
            failure = ValueError("The selected host has not finished startup: " + state)
            if wait_while_preparing:
                # A responding replacement can still be mounting or preparing valid storage.
                deadline = time.monotonic() + timeout
            if report_progress and previous != state:
                print("Waiting for host startup: " + state, flush=True)
                previous = state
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
        current = read_json([tool, "host", "update", "--health"])
        if current["identity"]["protocolVersion"] != identity["protocolVersion"]:
            raise ValueError("Update the host with the existing rollout procedure before changing its protocol.")
        if current.get("updatePauseID"):
            wait_for_host(tool, current["identity"])
            finish_update(tool, current["updatePauseID"])
            current = read_json([tool, "host", "update", "--health"])
        if current["identity"] == identity:
            wait_for_host(tool, identity)
            print("The selected signed app is already running; execution was not paused.", flush=True)
            return
        engine = root / "WorkflowEngine" / identity["workflowEngine"]
        if (root / "WorkflowEngine").exists() and not all(os.access(engine / name, os.X_OK) for name in ("xrk-act", "node")):
            raise ValueError("Install the workflow engine matching the candidate before updating the host.")
        setup = source / "Contents/Resources/HostSetup"
        installer = setup / "install-runner-host.sh"
        with staged_app(installer, source) as stage:
            signature(stage, team)
            staged_tool = cli(stage)
            if read_json([staged_tool, "host", "update", "--identity"]) != identity:
                raise ValueError("The staged app changed during preparation.")
            setup = stage / "Contents/Resources/HostSetup"
            installer = setup / "install-runner-host.sh"
            stop_script = (setup / "stop-runner-service.py").read_text()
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
            phase = UpdatePhase.PREPARED
            update_id = str(uuid.uuid4())
            failure = None
            try:
                print("Candidate staged; waiting for this Mac's existing jobs and cleanup.", flush=True)
                waiting_for_execution = False
                while True:
                    acquired = read_json([staged_tool, "host", "update", "--pause-for-update", "--update-id", update_id])
                    if acquired == "waiting":
                        # Surface recovery requirements even when execution must remain available.
                        status = read_json([staged_tool, "host", "update", "--status"])
                        if not waiting_for_execution:
                            pending = {name: count for name, count in status["pending"].items() if count}
                            print("Waiting for existing work that needs execution: " + json.dumps(pending, sort_keys=True), flush=True)
                            waiting_for_execution = True
                        time.sleep(0.25)
                        continue
                    if acquired != "acquired":
                        raise ValueError("The host returned an unknown update pause result.")
                    waiting_for_execution = False
                    try:
                        hold = wait_for_handoff(staged_tool, root, update_id)
                        break
                    except ExecutionDependency:
                        finish_update(staged_tool, update_id)
                        update_id = str(uuid.uuid4())
                        # Local submissions need execution available in order to finish.
                        time.sleep(0.25)
                # The handoff lock prevents transfers in both the old and replacement service.
                phase = UpdatePhase.INSTALLING
                subprocess.run(["/bin/bash", installer, "--install-staged", stage], check=True)
                phase = UpdatePhase.VERIFYING
                wait_for_host(cli(installed), identity, wait_while_preparing=True)
                phase = UpdatePhase.VERIFIED
                print("Updated the running host to " + identity["executableIdentity"] + ".", flush=True)
            except BaseException as error:
                failure = error
                if phase.requires_rollback:
                    phase = UpdatePhase.RESTORING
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
                        wait_for_host(cli(installed), current["identity"], report_progress=False)
                        phase = UpdatePhase.RESTORED
                    except BaseException as rollback:
                        phase = UpdatePhase.RECOVERY_REQUIRED
                        raise RuntimeError(f"Host update failed: {error}. Restoring the previous host also failed: {rollback}. "
                                           f"Local execution remains paused; a responsive coordinator can continue forwarding. Inspect {installed} and {previous}.") from error
                    raise RuntimeError(f"Host update failed; the previous host was restored: {error}") from error
                raise
            finally:
                try:
                    # Keep the handoff until the old or verified new service has its prior pause state.
                    if phase.may_release_pause:
                        try:
                            finish_update(cli(installed), update_id)
                        except BaseException as restoration:
                            original = f"Host update failed: {failure}. " if failure is not None else ""
                            raise RuntimeError(original + f"Could not release update pause {update_id}: {restoration}. "
                                               "Re-run host update with the same selected app to recover its update pause.") from restoration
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
