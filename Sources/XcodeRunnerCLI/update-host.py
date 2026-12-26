"""Install an administrator-selected signed app without accepting work on a server."""
import base64
from contextlib import contextmanager, ExitStack
from enum import Enum
import fcntl
import json
import os
from pathlib import Path
import plistlib
import re
import select
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from xml.parsers.expat import ExpatError


IDENTIFIER = "lynnpd.xcodehomerunner"


class UpdatePhase(Enum):
    PREPARED = "prepared"
    INSTALLING = "installing"
    VERIFYING = "verifying"
    FINALIZING = "finalizing"
    VERIFIED = "verified"
    RESTORING = "restoring"
    RESTORED = "restored"
    RECOVERY_REQUIRED = "recoveryRequired"

    @property
    def requires_rollback(self):
        return self in (self.INSTALLING, self.VERIFYING)

    @property
    def may_release_pause(self):
        return self in (self.PREPARED, self.FINALIZING, self.VERIFIED, self.RESTORED)

    @property
    def may_remove_stage(self):
        return self not in (self.RECOVERY_REQUIRED, self.FINALIZING)


class SSHConnectionState(Enum):
    CONNECTED = "connected"
    INTERRUPTED = "interrupted"
    CLOSED = "closed"


class SSHConnection:
    """The SSH channel's write end reports EOF even when no progress text changes."""
    def __init__(self, descriptor, control=None):
        self.descriptor = descriptor
        self.control = control
        self.state = SSHConnectionState.CONNECTED
        self.lock = threading.Lock()

    def __enter__(self):
        self.queue = select.kqueue()
        self.wake_read, self.wake_write = os.pipe()
        try:
            changes = [
                select.kevent(self.descriptor, filter=select.KQ_FILTER_WRITE, flags=select.KQ_EV_ADD | select.KQ_EV_CLEAR),
                select.kevent(self.wake_read, filter=select.KQ_FILTER_READ, flags=select.KQ_EV_ADD),
            ]
            if self.control is not None:
                changes.append(select.kevent(self.control, filter=select.KQ_FILTER_READ, flags=select.KQ_EV_ADD))
            self.queue.control(changes, 0, 0)
            self.thread = threading.Thread(target=self.watch, daemon=True)
            self.thread.start()
        except BaseException:
            self.queue.close()
            os.close(self.wake_read)
            os.close(self.wake_write)
            raise
        return self

    def interrupt(self):
        with self.lock:
            if self.state == SSHConnectionState.CONNECTED:
                self.state = SSHConnectionState.INTERRUPTED
                os.kill(os.getpid(), signal.SIGHUP)

    def cancel(self):
        # Once recovery has started, channel loss must not interrupt that recovery again.
        with self.lock:
            self.state = SSHConnectionState.INTERRUPTED

    def watch(self):
        try:
            while True:
                for event in self.queue.control(None, 2, None):
                    if event.ident == self.wake_read:
                        return
                    if event.ident == self.control or event.flags & (select.KQ_EV_EOF | select.KQ_EV_ERROR):
                        self.interrupt()
                        return
        except OSError:
            self.interrupt()

    def check(self):
        probe = select.kqueue()
        try:
            changes = [select.kevent(self.descriptor, filter=select.KQ_FILTER_WRITE, flags=select.KQ_EV_ADD)]
            if self.control is not None:
                changes.append(select.kevent(self.control, filter=select.KQ_FILTER_READ, flags=select.KQ_EV_ADD))
            events = probe.control(changes, 2, 0)
        finally:
            probe.close()
        with self.lock:
            if any(event.ident == self.control or event.flags & (select.KQ_EV_EOF | select.KQ_EV_ERROR) for event in events):
                self.state = SSHConnectionState.INTERRUPTED
            if self.state != SSHConnectionState.CONNECTED:
                raise InterruptedError("The SSH connection closed during the host update.")

    def __exit__(self, *_):
        with self.lock:
            self.state = SSHConnectionState.CLOSED
        os.write(self.wake_write, b"x")
        self.thread.join()
        self.queue.close()
        os.close(self.wake_read)
        os.close(self.wake_write)


class UpdateProcessStillRunning(RuntimeError):
    pass


def stop_update_process(process):
    # Delay repeated cancellation while checking that every installer child has stopped.
    saved = {number: signal.signal(number, signal.SIG_IGN) for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
    try:
        try:
            os.killpg(process.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        deadline = time.monotonic() + 5
        forced = False
        while True:
            process.poll()
            table = subprocess.check_output(["/bin/ps", "-axo", "pgid=,stat="], text=True)
            live = any(int(group) == process.pid and not state.startswith("Z")
                       for group, state in (line.split() for line in table.splitlines()))
            if not live:
                process.wait()
                return
            if time.monotonic() >= deadline:
                if forced:
                    raise RuntimeError("The update process group did not finish shutdown.")
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                forced = True
                deadline = time.monotonic() + 5
            time.sleep(0.05)
    finally:
        for number, handler in saved.items():
            signal.signal(number, handler)


class DeferredUpdateSignal:
    def __init__(self):
        self.number = None

    def __call__(self, number, _):
        if self.number is None:
            self.number = number


@contextmanager
def defer_update_signals():
    pending = DeferredUpdateSignal()
    saved = {number: signal.signal(number, pending) for number in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP)}
    try:
        yield
    finally:
        for number, handler in saved.items():
            signal.signal(number, handler)
    if pending.number is not None:
        # A surrounding recovery scope owns cancellation until restoration finishes.
        handler = saved[pending.number]
        if isinstance(handler, DeferredUpdateSignal):
            handler(pending.number, None)
        else:
            interrupted(pending.number, None)


def run_update_process(command, capture_output=False, check=True, pass_fds=(), env=None):
    process = None
    try:
        # A signal must not escape between fork and obtaining the process handle.
        with defer_update_signals():
            process = subprocess.Popen(command, start_new_session=True, stdout=subprocess.PIPE if capture_output else None, text=capture_output, pass_fds=pass_fds, env=env)
        output, _ = process.communicate()
    except BaseException as error:
        if process is None:
            raise
        try:
            stop_update_process(process)
        except BaseException as termination:
            raise UpdateProcessStillRunning(f"Update interrupted: {error}. Could not stop its process group: {termination}. "
                                            "Verify the update processes have stopped before restoring the app.") from error
        raise
    result = subprocess.CompletedProcess(command, process.returncode, output)
    if check and result.returncode != 0:
        try:
            stop_update_process(process)
        except BaseException as termination:
            raise UpdateProcessStillRunning(f"The update exited with status {result.returncode}, but its children could not be stopped: {termination}.") from termination
        result.check_returncode()
    return result


def cli(app):
    return Path(app) / "Contents/Helpers/xcode-runner"


def read_json(command, timeout=15):
    return json.loads(subprocess.check_output([str(value) for value in command], text=True, timeout=timeout))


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
        status = read_json([tool, "host", "update", "--status"], timeout=45)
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
                status = read_json([tool, "host", "update", "--confirm-handoff", "--update-id", update_id], timeout=45)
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
    preparing_instance = None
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
            if preparing_instance is None:
                preparing_instance = status["serviceInstance"]
            if wait_while_preparing and status["serviceInstance"] == preparing_instance:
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
        try:
            path.lstat()
        except FileNotFoundError:
            return
        path.unlink()
    else:
        data, mode = contents
        try:
            if path.read_bytes() == data and path.stat().st_mode & 0o777 == mode:
                return
        except FileNotFoundError:
            pass
        # The installer writes existing plists in place. Keep their ownership, ACLs and hard links too.
        descriptor = os.open(path, os.O_WRONLY | os.O_CREAT, mode)
        with os.fdopen(descriptor, "wb") as file:
            if os.fstat(file.fileno()).st_mode & 0o777 != mode:
                os.fchmod(file.fileno(), mode)
            file.write(data)
            file.truncate()


def restore_link(path, target):
    if target is None:
        path.unlink(missing_ok=True)
        return
    if path.is_symlink() and os.readlink(path) == target:
        return
    pending = path.with_name(".host-update-cli-" + str(uuid.uuid4()))
    pending.symlink_to(target)
    try:
        os.replace(pending, path)
    except BaseException as error:
        try:
            pending.unlink(missing_ok=True)
        except OSError as cleanup:
            raise RuntimeError(f"Restoring {path} failed: {error}. Removing {pending} also failed: {cleanup}") from error
        raise


def restore_configuration(saved_files, link, old_link):
    failures = []
    for path, contents in saved_files.items():
        try:
            restore_file(path, contents)
        except OSError as error:
            failures.append(f"{path}: {error}")
    try:
        restore_link(link, old_link)
    except (OSError, RuntimeError) as error:
        failures.append(f"{link}: {error}")
    if failures:
        raise RuntimeError("Could not restore host configuration: " + "; ".join(failures))


def candidate_recovery_location(paths, inode):
    for path in paths:
        if path is None:
            continue
        try:
            if path.lstat().st_ino == inode:
                return f"The selected candidate remains at {path}."
        except FileNotFoundError:
            continue
        except OSError as error:
            return f"Could not locate the selected candidate at {path}: {error}."
    return "The selected candidate is no longer in the update locations; provide the signed source again."


@contextmanager
def staged_app(installer, source, may_remove=lambda: True):
    path = Path(run_update_process(["/bin/bash", installer, "--stage-only", source], capture_output=True).stdout.removesuffix("\n"))
    applications = Path.home() / "Applications"
    if (not path.is_absolute() or path.name != "XcodeHomeRunner.app"
            or not path.parent.name.startswith(".runner-host.") or path.parent.name == ".runner-host."
            or path.parent.parent.resolve() != applications.resolve()):
        raise ValueError("The installer did not return an absolute staged app inside Applications/.runner-host.*.")
    failure = None
    try:
        yield path
    except BaseException as error:
        failure = error
        raise
    finally:
        try:
            if may_remove() and path.parent.exists():
                shutil.rmtree(path.parent)
        except OSError as error:
            original = f"Host update failed: {failure}. " if failure is not None else ""
            raise RuntimeError(original + f"Could not remove the update staging folder {path.parent}: {error}") from error


def agent_loaded(service):
    result = subprocess.run(["/bin/launchctl", "print", service], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
    if result.returncode == 113:  # launchctl's service-not-found result.
        return False
    result.check_returncode()
    return True


def snapshot_file(path, required=False):
    try:
        with path.open("rb") as file:
            contents = file.read(), os.fstat(file.fileno()).st_mode & 0o777
    except FileNotFoundError:
        if required:
            raise
        return None
    return contents


def rollback_agent(plist, installed):
    try:
        contents, mode = snapshot_file(plist, required=True)
        agent = plistlib.loads(contents)
    except (OSError, ValueError, plistlib.InvalidFileException, ExpatError) as error:
        raise ValueError(f"Restore the installed host LaunchAgent at {plist} before updating: {error}") from error
    if not isinstance(agent, dict) or agent.get("Label") != IDENTIFIER:
        raise ValueError(f"Restore the {IDENTIFIER} LaunchAgent at {plist} before updating; rollback must bootstrap the same service.")
    arguments = agent.get("ProgramArguments")
    if not isinstance(arguments, list) or not arguments or not all(isinstance(value, str) for value in arguments):
        raise ValueError(f"Restore the host and settings-service arguments in {plist} before updating.")
    service_arguments = []
    index = 1
    while index < len(arguments):
        argument = arguments[index]
        # Match HostOptions.ownArguments: AppKit consumes single-dash default/value pairs.
        if argument.startswith("-") and not argument.startswith("--"):
            index += 2
        else:
            service_arguments.append(argument)
            index += 1
    # These are the service-mode arguments the installer writes; another mode cannot restore this host.
    if sorted(service_arguments) != ["--host", "--settings-service"]:
        raise ValueError(f"Restore the host and settings-service arguments in {plist} before updating.")
    program = agent.get("Program", arguments[0])
    if isinstance(program, str) and not Path(program).is_absolute():
        program = None if "Program" in agent else shutil.which(program, path=os.confstr("CS_PATH"))
    try:
        if not isinstance(program, str) or Path(program).resolve(strict=True) != (installed / "Contents/MacOS/XcodeHomeRunner").resolve(strict=True):
            raise ValueError(f"The rollback LaunchAgent must start the installed host app: {plist}")
    except OSError as error:
        raise ValueError(f"Restore the host executable in {plist} before updating: {error}") from error
    services = agent.get("MachServices")
    settings_service = services.get("lynnpd.xcodehomerunner.settings") if isinstance(services, dict) else None
    if settings_service is not True and not isinstance(settings_service, dict):
        raise ValueError(f"Restore the settings Mach service in {plist} before updating.")
    return contents, mode


def update(source, connection=None):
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
        signature(installed, team)
        current = read_json([tool, "host", "update", "--health"])
        if read_json([cli(installed), "host", "update", "--identity"]) != current["identity"]:
            raise ValueError("The installed app differs from the running host. Reconcile it with the existing installer before updating, so rollback can restore the running app.")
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
        phase = UpdatePhase.PREPARED
        with staged_app(installer, source, may_remove=lambda: phase.may_remove_stage) as stage:
            signature(stage, team)
            staged_tool = cli(stage)
            candidate_entry = stage.lstat()
            candidate_inode = candidate_entry.st_ino
            if read_json([staged_tool, "host", "update", "--identity"]) != identity:
                raise ValueError("The staged app changed during preparation.")
            setup = stage / "Contents/Resources/HostSetup"
            installer = setup / "install-runner-host.sh"
            stop_script = (setup / "stop-runner-service.py").read_text()
            exchange_script = (setup / "host-app-exchange.py").read_text()
            previous = applications / "XcodeHomeRunner.previous.app"
            domain = f"gui/{os.getuid()}"
            plist = Path.home() / f"Library/LaunchAgents/{IDENTIFIER}.plist"
            awake_plist = plist.with_name("dev.lynnswap.XcodeRunnerKit.awake.plist")
            awake_service = f"{domain}/dev.lynnswap.XcodeRunnerKit.awake"
            awake_was_loaded = agent_loaded(awake_service)
            rollback_plist = plist.resolve()
            rollback_awake_plist = awake_plist.resolve()
            saved_files = {rollback_plist: rollback_agent(rollback_plist, installed),
                           rollback_awake_plist: snapshot_file(rollback_awake_plist)}
            link = root / "bin/xcode-runner"
            try:
                old_link = os.readlink(link)
            except FileNotFoundError:
                old_link = None
            original_entry = installed.lstat()
            original_target = installed.resolve(strict=True)
            hold = None
            phase = UpdatePhase.PREPARED
            update_id = str(uuid.uuid4())
            failure = None
            with ExitStack() as recovery:
                try:
                    # Prepare real settings before pause. Failed or cancelled preparation never stops the host.
                    run_update_process(["/bin/bash", installer, "--prepare-install", stage], pass_fds=(install_lock.fileno(),),
                                       env={**os.environ, "XCODE_RUNNER_HOST_INSTALL_LOCK_FD": str(install_lock.fileno())})
                    if connection is not None:
                        connection.check()
                    print("Candidate staged; waiting for this Mac's existing jobs and cleanup.", flush=True)
                    waiting_for_execution = False
                    while True:
                        acquired = read_json([staged_tool, "host", "update", "--pause-for-update", "--update-id", update_id])
                        if acquired == "waiting":
                            # Surface recovery requirements even when execution must remain available.
                            status = read_json([staged_tool, "host", "update", "--status"], timeout=45)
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
                    protected_fds = (install_lock.fileno(), hold.fileno())
                    phase = UpdatePhase.INSTALLING
                    # The mutating installer and its commands retain ownership if this receiver exits.
                    run_update_process(["/bin/bash", installer, "--activate-staged", stage], pass_fds=protected_fds,
                                       env={**os.environ, "XCODE_RUNNER_HOST_INSTALL_LOCK_FD": str(install_lock.fileno())})
                    phase = UpdatePhase.VERIFYING
                    wait_for_host(cli(installed), identity, wait_while_preparing=True)
                    if connection is not None:
                        connection.check()
                    phase = UpdatePhase.FINALIZING
                    run_update_process(["/usr/bin/python3", "-c", exchange_script, "retain", str(stage), str(previous),
                                        json.dumps(str(original_target))], capture_output=True, pass_fds=protected_fds)
                    phase = UpdatePhase.VERIFIED
                    print("Updated the running host to " + identity["executableIdentity"] + ".", flush=True)
                except BaseException as error:
                    recovery.enter_context(defer_update_signals())
                    if connection is not None:
                        connection.cancel()
                    failure = error
                    if phase == UpdatePhase.FINALIZING:
                        raise RuntimeError(f"The replacement host is running and verified, but retaining its previous app failed: {error}. "
                                           f"Keep {stage.parent} until its backup and cleanup are complete. The previous app path is {previous}.") from error
                    if isinstance(error, UpdateProcessStillRunning):
                        status = ("Local execution remains paused; inspect the host installation before retrying. "
                                  if phase.requires_rollback else
                                  "The running host was not stopped, but settings preparation has not been confirmed stopped. Inspect it before retrying. ")
                        phase = UpdatePhase.RECOVERY_REQUIRED
                        raise UpdateProcessStillRunning(f"{error} " + status
                                                       + candidate_recovery_location([stage, installed], candidate_inode)) from error
                    if phase.requires_rollback:
                        phase = UpdatePhase.RESTORING
                        try:
                            exchange_arguments = [str(stage), str(installed), json.dumps([original_entry.st_dev, original_entry.st_ino]),
                                                  json.dumps([candidate_entry.st_dev, candidate_entry.st_ino])]
                            exchanged = json.loads(run_update_process(["/usr/bin/python3", "-c", exchange_script, "state", *exchange_arguments],
                                                                      capture_output=True, pass_fds=protected_fds).stdout)
                            if exchanged == "exchanged":
                                run_update_process(["/usr/bin/python3", "-c", stop_script, f"{domain}/{IDENTIFIER}",
                                                    "--ownership-lock", str(root / "runner-host.lock")], pass_fds=protected_fds)
                                run_update_process(["/usr/bin/python3", "-c", exchange_script, "restore", *exchange_arguments], pass_fds=protected_fds)
                            elif exchanged != "prepared":
                                raise ValueError("The app exchange returned an unknown recovery state.")
                            restore_configuration(saved_files, link, old_link)
                            if exchanged == "exchanged" and not awake_was_loaded:
                                result = run_update_process(["/bin/launchctl", "bootout", awake_service], check=False, pass_fds=protected_fds)
                                if result.returncode != 0 and agent_loaded(awake_service):
                                    result.check_returncode()
                            if not agent_loaded(f"{domain}/{IDENTIFIER}"):
                                if exchanged == "prepared":
                                    # bootout can remove the registration before the old process releases ownership.
                                    run_update_process(["/usr/bin/python3", "-c", stop_script, f"{domain}/{IDENTIFIER}",
                                                        "--ownership-lock", str(root / "runner-host.lock")], pass_fds=protected_fds)
                                bootstrap = ["/bin/launchctl", "bootstrap", domain, plist]
                                result = run_update_process(bootstrap, check=False, pass_fds=protected_fds)
                                if result.returncode == 5:
                                    time.sleep(1)  # launchd can briefly retain a booted-out service.
                                    result = run_update_process(bootstrap, check=False, pass_fds=protected_fds)
                                result.check_returncode()
                            wait_for_host(cli(installed), current["identity"], report_progress=False)
                            phase = UpdatePhase.RESTORED
                        except BaseException as rollback:
                            phase = UpdatePhase.RECOVERY_REQUIRED
                            raise RuntimeError(f"Host update failed: {error}. Restoring the previous host also failed: {rollback}. "
                                               f"Local execution remains paused; a responsive coordinator can continue forwarding after the handoff is released. Keep {installed} and {stage}. "
                                               + candidate_recovery_location([stage, installed], candidate_inode)) from error
                        raise RuntimeError(f"Host update failed; the previous host was restored: {error}") from error
                    if phase == UpdatePhase.PREPARED:
                        try:
                            restore_configuration(saved_files, link, old_link)
                        except (OSError, RuntimeError) as restoration:
                            phase = UpdatePhase.RECOVERY_REQUIRED
                            raise RuntimeError(f"Preparing the host update failed: {error}. Restoring its settings also failed: {restoration}. "
                                               "The running host was not stopped. Inspect its configuration before retrying. "
                                               + candidate_recovery_location([stage, installed], candidate_inode)) from error
                    raise
                finally:
                    with defer_update_signals():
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


def main(mode, name, archive_bytes=None):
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
            archive = Path(scratch) / "candidate.zip"
            remaining = int(archive_bytes)
            with archive.open("wb") as output:
                while remaining:
                    chunk = os.read(sys.stdin.fileno(), min(remaining, 1024 * 1024))
                    if not chunk:
                        raise ValueError("The SSH transfer ended before the complete candidate arrived.")
                    output.write(chunk)
                    remaining -= len(chunk)
            os.write(sys.stdout.fileno(), b"\x00XHR_ARCHIVE_RECEIVED\x00")
            start = bytearray()
            while not start.endswith(b"\n"):
                chunk = os.read(sys.stdin.fileno(), 1)
                if not chunk:
                    raise InterruptedError("The SSH transfer ended before update activation.")
                start.extend(chunk)
            if start != b"start\n":
                raise InterruptedError("The host update was cancelled before activation.")
            with SSHConnection(sys.stdout.fileno(), control=sys.stdin.fileno()) as connection:
                run_update_process(["/usr/bin/ditto", "-x", archive, app])
                update(app, connection)


if __name__ == "__main__":
    try:
        main(*json.loads(base64.b64decode(sys.argv[1])))
    except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
        sys.exit(str(error))
