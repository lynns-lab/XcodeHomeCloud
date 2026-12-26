#!/usr/bin/env python3
"""Check unified job storage and installers without starting a GUI service."""
import json
import fcntl
import functools
import http.server
import os
from pathlib import Path
import plistlib
import pwd
import runpy
import select
import shutil
import signal
import stat
import socket
import struct
import subprocess
import sys
import tempfile
import threading
import time
import types
import uuid
import unicodedata
from unittest.mock import patch
from execution_pool_probe import build_execution_pool_probe

scripts = Path(__file__).resolve().parent
executable = Path(sys.argv[1]).resolve()


def check_xcode_platform_setup():
    receiver = runpy.run_path(str(scripts.parent / "Sources/XcodeRunnerCLI/install-xcode.py"))
    identifier = "com.apple.CoreSimulator.SimRuntime.iOS-27-3"

    def output(args, **kwargs):
        if args[0] == "/usr/bin/curl":
            if not online:
                return b'<?xml version="1.0"?><plist><dict>'
            return plistlib.dumps({"sdkToSimulatorMappings": [{"sdkIdentifier": "iphoneos27.3",
                                  "sdkBuildUpdate": "24C60", "simulatorBuildUpdate": "24C64"}]})
        if args[1:] == ["--sdk", "iphoneos", "--show-sdk-build-version"]:
            return "24C60\n"
        if args[1:] == ["--sdk", "iphoneos", "--show-sdk-version"]:
            return "27.3\n"
        if args[1:] == ["simctl", "list", "runtimes", "-j"]:
            images = [(identifier + "-iPhone19-4", "24C60"), (identifier, "24C5037i")]
            if mounted:
                images.append((identifier, "24C64"))
            return json.dumps({"runtimes": [{"identifier": name, "version": "27.3.1" if build == "24C64" else "27.3",
                                             "buildversion": build,
                                             "isAvailable": True} for name, build in images]})
        if args[1:] == ["simctl", "runtime", "match", "list", "-j"]:
            if not online and not mounted:
                return "{}"
            chosen = "24C5037i" if online else (mounted_choice if mounted else "24C60")
            return json.dumps({"iphoneos27.3": {"chosenRuntimeBuild": chosen, "sdkBuild": "24C60"}})
        assert args[1:] == ["simctl", "runtime", "list", "-j"], args
        return json.dumps({"image": {"version": "27.3.1", "build": "24C64",
                                     "runtimeIdentifier": identifier, "state": "Ready"}})

    def run(args, **kwargs):
        nonlocal mounted
        expected = ["-downloadPlatform", "iOS"] + (["-buildVersion", "24C64"] if online else [])
        if args[1:] == expected:
            return subprocess.CompletedProcess(args, 70)  # Xcode reports that the image is already downloaded.
        assert args[1:] == ["simctl", "runtime", "scan-and-mount"], args
        mounted = True
        return subprocess.CompletedProcess(args, 0)

    with tempfile.TemporaryDirectory() as home, patch.dict(os.environ, HOME=home), \
         patch.object(subprocess, "check_output", output), patch.object(subprocess, "run", run):
        mounted_choice = "24C64"
        for online in (False, True):
            receiver["catalog_mappings"].cache_clear()
            mounted = False
            receiver["install_platform"]("iOS", {})
            assert mounted, "The SDK needs its matching generic runtime even when other builds are available."
        online = False
        mounted_choice = "24C60"  # This SDK only reports its own build; the previous catalog resolves it.
        receiver["catalog_mappings"].cache_clear()
        with patch.object(subprocess, "run", side_effect=AssertionError("The installed build should be reused")):
            receiver["install_platform"]("iOS", {})



def check_host_update():
    receiver = runpy.run_path(str(scripts.parent / "Sources/XcodeRunnerCLI/update-host.py"))
    update = receiver["update"]
    app_exchange = runpy.run_path(str(scripts / "host-app-exchange.py"))
    for scenario in ("success", "current", "paused", "stage", "install", "health", "interrupted", "disconnected", "unconfirmed", "rollback", "bootstrapRetry", "concurrentPause", "outbound", "outboundDuringDrain", "cleanup", "pauseReplyLost", "sourceRemoved", "recover", "output", "outputAndPauseRelease", "currentUnhealthy", "waitingNeedsRecovery", "rollbackInterrupted", "releaseInterrupted", "awakeInitiallyLoaded", "teamChanged", "installedMismatch", "hostPlistMissing", "hostPlistInvalid", "hostPlistOtherService", "hostPlistExecutable", "hostPlistArguments", "hostPlistMachService", "hostPlistSymlink", "hostPlistProgramKey", "hostPlistMachDictionary", "hostPlistSymlinkRollback", "awakePlistSymlinkRollback", "hostPlistHardLinkRollback", "awakePlistDanglingRollback", "hostPlistReadOnly", "awakePlistReadOnly", "awakeParentReadOnly", "prepareAwakeFailure", "preparePlistFailure", "prepareLinkFailure", "prepareInterrupted", "prepareInterruptedWhilePaused", "prepareDisconnected", "prepareUnconfirmed", "prepareRestoreFailure", "cliLinkMissing", "cliLinkMissingRollback", "hostPlistControl", "hostPlistTerminator", "hostPlistAppKitDefaults", "appAliasRollback", "appRelativeAliasRollback", "appPreviousAliasRollback", "appPreviousDirectoryRollback", "appPreviousDirectory", "previousExecutableRollback", "previousCLIRollback", "finalization", "finalizationInterrupted", "finalizationAfterRetain", "activationBeforeExchange", "stageCleanup", "stageCleanupAfterFailure", "activationAfterStop", "appPreviousDirectoryUnicode", "cliFile", "cliFileRollback"):
        with tempfile.TemporaryDirectory(prefix="Host update ") as temporary:
            root = Path(temporary)
            home = root / ("homeガ" if scenario == "appPreviousDirectoryUnicode" else "home")
            host = home / "Library/Application Support/XcodeRunnerKit.noindex"
            installed = home / "Applications/XcodeHomeRunner.app"
            source = root / "input/XcodeHomeRunner.app"
            if scenario == "hostPlistSymlink":
                home.mkdir()
                physical_applications = root / "physical Applications"
                physical_applications.mkdir()
                (home / "Applications").symlink_to(physical_applications, target_is_directory=True)
            for app, text in ((source, "old" if scenario in ("current", "recover", "currentUnhealthy") else "new"), (installed, "old")):
                (app / "Contents/Helpers").mkdir(parents=True)
                (app / "Contents/Helpers/xcode-runner").write_text(text)
                (app / "Contents/MacOS").mkdir()
                (app / "Contents/MacOS/XcodeHomeRunner").write_text(text)
                setup = app / "Contents/Resources/HostSetup"
                setup.mkdir(parents=True)
                (setup / "install-runner-host.sh").write_text("installer")
                (setup / "stop-runner-service.py").write_text("stop")
                (setup / "host-app-exchange.py").write_bytes((scripts / "host-app-exchange.py").read_bytes())
            previous_app = installed.with_name("XcodeHomeRunner.previous.app")
            if scenario.startswith("app"):
                if scenario.startswith("appPreviousDirectory"):
                    installed.rename(previous_app)
                    installed.symlink_to(unicodedata.normalize("NFD", str(previous_app)) if scenario == "appPreviousDirectoryUnicode" else previous_app, target_is_directory=True)
                else:
                    versioned_app = root / "versioned app"
                    installed.rename(versioned_app)
                    target = versioned_app
                    if scenario == "appPreviousAliasRollback":
                        previous_app.symlink_to(versioned_app, target_is_directory=True)
                        target = root / "intermediate app"
                        target.symlink_to(previous_app, target_is_directory=True)
                    installed.symlink_to(os.path.relpath(target, installed.parent) if scenario == "appRelativeAliasRollback" else target,
                                         target_is_directory=True)
            elif scenario in ("previousExecutableRollback", "previousCLIRollback"):
                previous_app.symlink_to(installed, target_is_directory=True)
            previous_entry = (previous_app.lstat().st_ino, os.readlink(previous_app) if previous_app.is_symlink() else None) if os.path.lexists(previous_app) else None
            (host / "bin").mkdir(parents=True)
            link = host / "bin/xcode-runner"
            link.symlink_to(installed / "Contents/Helpers/xcode-runner")
            if scenario.startswith("prepare"):
                original_cli = root / "original-cli"
                original_cli.write_text("old")
                link.unlink()
                link.symlink_to(original_cli)
            if scenario == "previousCLIRollback":
                link.unlink()
                link.symlink_to(previous_app / "Contents/Helpers/xcode-runner")
            if scenario.startswith("cliFile"):
                link.unlink()
                link.write_bytes(b"#!/bin/sh\nexit 0\n")
                link.chmod(0o750)
            old_link = app_exchange["snapshot_link"](link)
            if scenario.startswith("cliLinkMissing"):
                link.unlink()
                old_link = None
            plist = home / "Library/LaunchAgents/lynnpd.xcodehomerunner.plist"
            plist.parent.mkdir(parents=True)
            agent = {"Label": "lynnpd.xcodehomerunner",
                "ProgramArguments": [str(installed / "Contents/MacOS/XcodeHomeRunner"), "--host", "--settings-service"],
                "MachServices": {"lynnpd.xcodehomerunner.settings": True}}
            if scenario == "previousExecutableRollback":
                agent["ProgramArguments"][0] = str(previous_app / "Contents/MacOS/XcodeHomeRunner")
            elif scenario == "hostPlistExecutable":
                agent["ProgramArguments"][0] = str(source / "Contents/MacOS/XcodeHomeRunner")
            elif scenario == "hostPlistArguments":
                agent["ProgramArguments"].remove("--settings-service")
            elif scenario == "hostPlistMachService":
                agent["MachServices"] = {}
            elif scenario == "hostPlistControl":
                agent["ProgramArguments"].append("--control")
            elif scenario == "hostPlistTerminator":
                agent["ProgramArguments"].insert(1, "--")
            elif scenario == "hostPlistAppKitDefaults":
                agent["ProgramArguments"] = [agent["ProgramArguments"][0], "--settings-service", "-NSDocumentRevisionsDebugMode", "YES", "--host"]
            elif scenario == "hostPlistSymlink":
                agent["ProgramArguments"][0] = str((installed / "Contents/MacOS/XcodeHomeRunner").resolve())
            elif scenario == "hostPlistProgramKey":
                agent["Program"] = agent["ProgramArguments"][0]
                agent["ProgramArguments"][0] = "XcodeHomeRunner"
            elif scenario == "hostPlistMachDictionary":
                agent["MachServices"] = {"lynnpd.xcodehomerunner.settings": {}}
            old_plist = plistlib.dumps(agent)
            plist.write_bytes(old_plist)
            if scenario == "hostPlistMissing":
                plist.unlink()
            elif scenario == "hostPlistInvalid":
                plist.write_bytes(b"<plist><dict>")
            elif scenario == "hostPlistOtherService":
                plist.write_bytes(plistlib.dumps({"Label": "another.service"}))
            awake_plist = plist.with_name("dev.lynnswap.XcodeRunnerKit.awake.plist")
            managed_plist = root / "Managed host.plist"
            managed_awake = root / "Managed awake.plist"
            old_awake = plistlib.dumps({"Label": "dev.lynnswap.XcodeRunnerKit.awake",
                "ProgramArguments": ["/usr/bin/caffeinate", "-i", "-s"]})
            if scenario == "hostPlistSymlinkRollback":
                plist.rename(managed_plist)
                plist.symlink_to(managed_plist)
            elif scenario == "hostPlistHardLinkRollback":
                os.link(plist, managed_plist)
            elif scenario in ("awakePlistSymlinkRollback", "awakePlistDanglingRollback"):
                if scenario == "awakePlistSymlinkRollback":
                    managed_awake.write_bytes(old_awake)
                awake_plist.symlink_to(managed_awake)
            elif scenario == "hostPlistReadOnly":
                plist.chmod(0o400)
            elif scenario == "awakePlistReadOnly":
                awake_plist.write_bytes(old_awake)
                awake_plist.chmod(0o400)
            elif scenario == "awakeParentReadOnly":
                read_only = root / "Read-only configuration"
                read_only.mkdir(mode=0o500)
                awake_plist.symlink_to(read_only / "awake.plist")
            stage = installed.parent / ".runner-host.fixture/XcodeHomeRunner.app"
            identity = {"protocolVersion": 76, "executableIdentity": "new", "workflowEngine": "engine"}
            old_identity = {**identity, "executableIdentity": "old"}
            if scenario in ("current", "recover", "currentUnhealthy"):
                identity = old_identity
            paused = scenario in ("paused", "prepareInterruptedWhilePaused")
            events = []
            recovered = False
            awake_loaded = scenario == "awakeInitiallyLoaded"
            service_loaded = True
            tokens = []

            def read(command, **_):
                if "--pause-for-update" in command:
                    tokens.append(command[-1])
                    if scenario == "waitingNeedsRecovery":
                        assert len(tokens) == 1, "Waited again without checking recovery requirements"
                        return "waiting"
                    if scenario == "outbound" and "outbound waited" not in events:
                        events.append("outbound waited")
                        return "waiting"
                    events.append(("pause", True))
                    if scenario == "pauseReplyLost":
                        raise InterruptedError("Pause reply lost")
                    return "acquired"
                if command[2:4] == ["storage", "status"]:
                    return {"hostRoot": str(host), "applicationsDirectory": str(installed.parent)}
                if command[-1] == "--identity":
                    if Path(command[0]) == installed / "Contents/Helpers/xcode-runner":
                        return {**old_identity, "executableIdentity": "unexpected"} if scenario == "installedMismatch" else old_identity
                    return identity
                assert command[-1] in ("--status", "--health"), command
                if scenario == "waitingNeedsRecovery" and command[-1] == "--status":
                    raise ValueError("Restore the disabled public VM slot before updating")
                return {"identity": old_identity, "paused": paused, "pending": {}, **({"updatePauseID": "stale"} if scenario == "recover" and not recovered else {})}

            def stage_app(command, **kwargs):
                nonlocal paused, stage
                assert command[0] == "/usr/bin/ditto" and Path(command[1]) == source, command
                stage = Path(command[2])
                events.append("stage")
                if scenario == "concurrentPause":
                    paused = True
                if scenario == "stage":
                    raise subprocess.CalledProcessError(1, command)
                shutil.copytree(source, stage)
                if scenario == "sourceRemoved":
                    shutil.rmtree(source)
                return str(stage) + "\n"

            def pause(tool, value):
                nonlocal recovered
                if not value:
                    recovered = True
                events.append(("pause", value))

            def finish(tool, token):
                if scenario == "outputAndPauseRelease":
                    raise OSError("pause release failed")
                if tokens:
                    assert token == tokens[-1]
                elif scenario == "recover":
                    assert token == "stale"
                else:
                    uuid.UUID(token)
                pause(tool, False)
                if scenario == "releaseInterrupted":
                    signal.getsignal(signal.SIGINT)(signal.SIGINT, None)

            def handoff(tool, root, update_id):
                assert stage.exists()
                assert paused or events[-1] == ("pause", True)
                events.append("handoff")
                if scenario == "outboundDuringDrain" and events.count("handoff") == 1:
                    raise receiver["ExecutionDependency"]()
                if scenario == "cleanup":
                    raise ValueError("Cleanup requires a restart")
                return types.SimpleNamespace(fileno=lambda: 101)

            def run(command, **kwargs):
                nonlocal awake_loaded, service_loaded
                if command[0] == "/usr/bin/ditto":
                    stage_app(command)
                    return subprocess.CompletedProcess(command, 0)
                if command[:2] == ["/bin/launchctl", "print"]:
                    loaded = service_loaded if command[2].endswith("/lynnpd.xcodehomerunner") else awake_loaded
                    return subprocess.CompletedProcess(command, 0 if loaded else 113)
                if command[:2] == ["/bin/launchctl", "bootout"]:
                    awake_loaded = False
                    return subprocess.CompletedProcess(command, 0)
                if command[0] == "/bin/bash":
                    assert Path(command[1]) == stage / "Contents/Resources/HostSetup/install-runner-host.sh"
                    assert Path(command[1]).exists()
                    if command[2] == "--prepare-install":
                        events.append("prepare")
                        awake_plist.write_bytes(b"new awake plist")
                        if scenario == "prepareAwakeFailure":
                            raise subprocess.CalledProcessError(1, command)
                        plist.write_bytes(b"new plist")
                        if scenario == "preparePlistFailure":
                            raise subprocess.CalledProcessError(1, command)
                        pending = root / "prepared-link"
                        pending.symlink_to(installed / "Contents/Helpers/xcode-runner")
                        os.replace(pending, link)
                        if scenario in ("prepareLinkFailure", "stageCleanupAfterFailure"):
                            raise subprocess.CalledProcessError(1, command)
                        if scenario in ("prepareInterrupted", "prepareInterruptedWhilePaused"):
                            raise InterruptedError("Preparation interrupted")
                        if scenario == "prepareUnconfirmed":
                            raise receiver["UpdateProcessStillRunning"]("Preparation children could not be confirmed stopped")
                        if scenario == "prepareRestoreFailure":
                            plist.chmod(0o400)
                            raise RuntimeError("Preparation failed after settings changed")
                        return subprocess.CompletedProcess(command, 0)
                    assert command[2] == "--activate-staged", command
                    assert events[-1] == "handoff"
                    events.append("install")
                    if scenario == "activationAfterStop":
                        service_loaded = False
                        raise InterruptedError("Interrupted after stopping, before exchange")
                    if scenario == "activationBeforeExchange":
                        raise InterruptedError("Interrupted before atomic exchange")
                    app_exchange["exchange"](stage, installed)
                    awake_loaded = True
                    service_loaded = True
                    if scenario == "install":
                        raise subprocess.CalledProcessError(1, command)
                    if scenario == "interrupted":
                        raise InterruptedError("interrupted")
                    if scenario == "unconfirmed":
                        raise receiver["UpdateProcessStillRunning"]("Installer children could not be confirmed stopped")
                elif command[0] == "/usr/bin/python3":
                    if command[3] == "state":
                        value = app_exchange["state"](Path(command[4]), Path(command[5]), json.loads(command[6]), json.loads(command[7]))
                        return subprocess.CompletedProcess(command, 0, stdout=json.dumps(value.value))
                    if command[3] in ("retain", "restore"):
                        if command[3] == "retain" and scenario in ("finalization", "finalizationInterrupted"):
                            if scenario == "finalizationInterrupted":
                                raise InterruptedError("Finalization interrupted")
                            raise OSError("Retaining the previous app failed")
                        app_exchange["main"](*command[3:])
                        if command[3] == "retain" and scenario == "finalizationAfterRetain":
                            raise InterruptedError("Interrupted after retaining the previous app")
                        return subprocess.CompletedProcess(command, 0, stdout="")
                    events.append("stop")
                    service_loaded = False
                    if scenario == "rollbackInterrupted":
                        signal.getsignal(signal.SIGINT)(signal.SIGINT, None)
                else:
                    assert command[:2] == ["/bin/launchctl", "bootstrap"], command
                    if scenario == "activationAfterStop":
                        assert "stop" in events, "Bootstrap must wait for the original process ownership"
                    if scenario == "bootstrapRetry" and "bootstrap" not in events:
                        events.append("bootstrap")
                        return subprocess.CompletedProcess(command, 5)
                    events.append("bootstrap")
                    if scenario == "rollback":
                        raise subprocess.CalledProcessError(1, command)
                    service_loaded = True
                return subprocess.CompletedProcess(command, 0)

            def healthy(tool, expected, **kwargs):
                if expected == identity and scenario in ("health", "rollback", "bootstrapRetry", "currentUnhealthy", "rollbackInterrupted", "awakeInitiallyLoaded", "hostPlistSymlinkRollback", "awakePlistSymlinkRollback", "hostPlistHardLinkRollback", "awakePlistDanglingRollback", "cliLinkMissingRollback", "cliFileRollback", "previousExecutableRollback", "previousCLIRollback") or expected == identity and scenario.startswith("app") and scenario.endswith("Rollback"):
                    raise ValueError("startup failed")
                assert service_loaded
                assert Path(tool).read_text() == expected["executableIdentity"]
                events.append("healthy")
                return {}

            def output(*args, **kwargs):
                if scenario in ("output", "outputAndPauseRelease") and args[0].startswith("Updated the running host"):
                    raise BrokenPipeError("status output failed")
                print(*args, **kwargs)

            def signed(app, team=None):
                if scenario == "teamChanged" and Path(app) == installed and team is not None:
                    with (host / "host-update-install.lock").open("a+b") as competing:
                        try:
                            fcntl.flock(competing, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        except BlockingIOError:
                            pass
                        else:
                            raise AssertionError("The installed signing team was rechecked without the installation lock")
                    raise ValueError("The installed signing team changed during candidate verification")
                return "TEAM"

            remove_tree = shutil.rmtree
            def cleanup(path, *args, **kwargs):
                if scenario.startswith("stageCleanup") and Path(path) == stage.parent:
                    raise PermissionError("Staging cleanup denied")
                return remove_tree(path, *args, **kwargs)

            with patch.dict(os.environ, HOME=str(home)), patch.dict(update.__globals__, {
                "signature": signed, "read_json": read, "finish_update": finish, "print": output,
                "run_update_process": lambda command, capture_output=False, check=True, **kwargs: run(command, **kwargs),
                "wait_for_handoff": handoff, "wait_for_host": healthy, "release": lambda _: events.append("released"),
            }), patch.object(time, "sleep"), patch.object(subprocess, "run", run), patch.object(shutil, "rmtree", cleanup):
                failure = None
                try:
                    connection_checks = []
                    def disconnect():
                        connection_checks.append(None)
                        if scenario == "prepareDisconnected" or len(connection_checks) > 1:
                            raise InterruptedError("SSH disconnected")
                    update(source, types.SimpleNamespace(check=disconnect, cancel=lambda: None) if scenario in ("disconnected", "prepareDisconnected") else None)
                except (OSError, ValueError, RuntimeError, subprocess.CalledProcessError) as error:
                    failure = error
            if scenario == "activationAfterStop":
                assert "stop" in events, events
            assert (failure is None) == (scenario in ("success", "current", "paused", "concurrentPause", "outbound", "outboundDuringDrain", "sourceRemoved", "recover", "hostPlistSymlink", "hostPlistProgramKey", "hostPlistMachDictionary", "cliLinkMissing", "hostPlistAppKitDefaults", "appPreviousDirectory", "appPreviousDirectoryUnicode", "cliFile")), (scenario, failure)
            assert (installed / "Contents/Helpers/xcode-runner").read_text() == ("new" if scenario in ("output", "outputAndPauseRelease", "unconfirmed", "releaseInterrupted", "finalization", "finalizationInterrupted", "finalizationAfterRetain", "stageCleanup") or failure is None and scenario not in ("current", "recover") else "old")
            if failure and scenario not in ("output", "outputAndPauseRelease", "unconfirmed", "releaseInterrupted", "finalization", "finalizationInterrupted", "finalizationAfterRetain", "stageCleanup"):
                assert awake_loaded == (scenario == "awakeInitiallyLoaded"), (scenario, events)
            assert stage.parent.exists() == (scenario in ("rollback", "unconfirmed", "prepareUnconfirmed", "prepareRestoreFailure", "finalization", "finalizationInterrupted", "finalizationAfterRetain", "stageCleanup", "stageCleanupAfterFailure")), (scenario, events)
            if scenario in ("stage", "hostPlistMissing", "hostPlistInvalid", "hostPlistOtherService", "hostPlistExecutable", "hostPlistArguments", "hostPlistMachService", "hostPlistControl", "hostPlistTerminator"):
                assert events == ["stage"]
            elif scenario in ("hostPlistReadOnly", "awakePlistReadOnly", "awakeParentReadOnly", "prepareAwakeFailure", "preparePlistFailure", "prepareLinkFailure", "prepareInterrupted", "prepareInterruptedWhilePaused", "prepareDisconnected", "stageCleanupAfterFailure"):
                assert "stop" not in events and "install" not in events and "handoff" not in events, events
                assert events == ["stage", "prepare", ("pause", False), "released"], events
                assert plist.read_bytes() == old_plist and os.readlink(link) == old_link
                assert paused == (scenario == "prepareInterruptedWhilePaused")
            elif scenario in ("prepareUnconfirmed", "prepareRestoreFailure"):
                assert "stop" not in events and "install" not in events and "handoff" not in events, events
                assert ("pause", True) not in events and ("pause", False) not in events
                assert "running host was not stopped" in str(failure)
                if scenario == "prepareRestoreFailure":
                    assert "Restoring its settings also failed" in str(failure)
                    assert os.readlink(link) == old_link and not awake_plist.exists()
                    receipt = stage.parent / "installation.json"
                    saved_files, saved_link, saved_target = app_exchange["configuration_from_receipt"](json.loads(receipt.read_text()))
                    assert saved_files[plist.resolve()][0] == old_plist
                    assert saved_link == link and saved_target == old_link
                    assert receipt.stat().st_mode & 0o777 == 0o600

            elif scenario == "activationBeforeExchange":
                assert "stop" not in events and "bootstrap" not in events and service_loaded
                assert plist.read_bytes() == old_plist and os.readlink(link) == old_link
                assert events[-2:] == [("pause", False), "released"]
            elif scenario == "stageCleanup":
                assert "Could not remove the update staging folder" in str(failure)
                assert "stop" not in events and "bootstrap" not in events
                assert events[-2:] == [("pause", False), "released"]
            elif scenario.startswith("finalization"):
                assert "running and verified" in str(failure)
                assert "stop" not in events and "bootstrap" not in events
                assert events[-2:] == [("pause", False), "released"]
            elif scenario == "current":
                assert events == ["healthy"]
            elif scenario in ("currentUnhealthy", "teamChanged", "installedMismatch"):
                assert events == []
            elif scenario == "recover":
                assert events == ["healthy", ("pause", False), "healthy"]
            elif scenario == "unconfirmed":
                assert "bootstrap" not in events
                assert ("pause", False) not in events
                assert "Local execution remains paused" in str(failure)
                assert str(installed) in str(failure)
                assert (installed / "Contents/Helpers/xcode-runner").read_text() == "new"
            elif scenario in ("output", "outputAndPauseRelease", "currentUnhealthy", "waitingNeedsRecovery", "releaseInterrupted"):
                assert "bootstrap" not in events
                if scenario == "outputAndPauseRelease":
                    assert "status output failed" in str(failure) and "pause release failed" in str(failure)
                    assert ("pause", False) not in events
                else:
                    assert events[-2:] == [("pause", False), "released"]
            elif scenario in ("cleanup", "pauseReplyLost", "waitingNeedsRecovery"):
                assert "install" not in events
                assert events[-2:] == [("pause", False), "released"]
            else:
                assert events.index("stage") < events.index("handoff") < events.index("install")
                if scenario == "rollback":
                    assert ("pause", False) not in events
                    assert "Restoring the previous host also failed" in str(failure)
                    candidate = stage
                    assert str(candidate) in str(failure)
                    assert (candidate / "Contents/Helpers/xcode-runner").read_text() == "new"
                else:
                    assert events[-2:] == [("pause", False), "released"], (scenario, events)
                if failure:
                    assert plist.read_bytes() == old_plist
                    assert "bootstrap" in events
                    if scenario != "rollback":
                        assert "previous host was restored" in str(failure)
            if scenario == "appPreviousDirectoryUnicode":
                assert previous_app.lstat().st_ino == previous_entry[0] and not previous_app.is_symlink()
                assert (previous_app / "Contents/Helpers/xcode-runner").read_text() == "old"
            if scenario.endswith("Rollback") and previous_entry is not None:
                assert previous_app.lstat().st_ino == previous_entry[0]
                if previous_entry[1] is not None:
                    assert os.readlink(previous_app) == previous_entry[1]
                assert plist.read_bytes() == old_plist and os.readlink(link) == old_link
            if scenario == "cliFileRollback":
                assert not link.is_symlink() and app_exchange["snapshot_link"](link) == old_link
            elif scenario == "cliFile":
                assert link.is_symlink() and link.resolve() == (installed / "Contents/Helpers/xcode-runner").resolve()
            elif scenario == "cliLinkMissing":
                assert link.resolve() == (installed / "Contents/Helpers/xcode-runner").resolve()
            elif scenario == "cliLinkMissingRollback":
                assert not link.exists() and not link.is_symlink()
            elif scenario == "hostPlistSymlinkRollback":
                assert plist.is_symlink() and managed_plist.read_bytes() == old_plist
            elif scenario == "hostPlistHardLinkRollback":
                assert plist.samefile(managed_plist) and managed_plist.read_bytes() == old_plist
            elif scenario == "awakePlistSymlinkRollback":
                assert awake_plist.is_symlink() and managed_awake.read_bytes() == old_awake
            elif scenario == "awakePlistDanglingRollback":
                assert awake_plist.is_symlink() and not managed_awake.exists()

    with tempfile.TemporaryDirectory(prefix="Unchanged recovery file ") as temporary:
        path = Path(temporary) / "agent.plist"
        path.write_bytes(b"unchanged")
        path.chmod(0o400)
        app_exchange["restore_file"](path, (b"unchanged", 0o400))
        assert path.read_bytes() == b"unchanged" and path.stat().st_mode & 0o777 == 0o400

    for unconfirmed in (False, True):
        with tempfile.TemporaryDirectory(prefix="Owned host staging ") as temporary:
            home = Path(temporary)
            applications = home / "Applications"
            applications.mkdir()
            copied = []
            def interrupted_copy(command, **kwargs):
                assert command[0] == "/usr/bin/ditto"
                path = Path(command[2])
                path.mkdir()
                (path / "payload").write_text("completed candidate")
                copied.append(path)
                if unconfirmed:
                    raise receiver["UpdateProcessStillRunning"]("The copy process still owns its output")
                raise InterruptedError("Copy finished but its result was interrupted")
            with patch.dict(os.environ, HOME=str(home)), patch.dict(receiver["staged_app"].__wrapped__.__globals__, run_update_process=interrupted_copy):
                try:
                    with receiver["staged_app"](home / "source.app"):
                        raise AssertionError("An interrupted copy entered activation")
                except (InterruptedError, receiver["UpdateProcessStillRunning"]) as error:
                    if unconfirmed:
                        assert str(copied[0].parent) in str(error)
            assert copied[0].parent.exists() == unconfirmed

    waiting = receiver["wait_for_handoff"]
    with tempfile.TemporaryDirectory() as temporary:
        root = Path(temporary)
        samples = iter(((False, False), (True, False), (False, True), (True, False), (True, True)))
        sampled = []
        def readiness(command, **_):
            ready, locked = next(samples)
            path = root / "host-update-handoff.lock"
            with path.open("a+b") as other:
                try:
                    fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    assert locked
                else:
                    assert not locked
            if locked:
                assert "--confirm-handoff" in command
                assert path.read_text() == "P" + "00000000-0000-0000-0000-000000000001"
                if ready:
                    with path.open("r+b") as record:
                        record.write(b"A")
            else:
                assert command[-1] == "--status"
            sampled.append((ready, locked))
            return {"readiness": "ready" if ready else "draining", "paused": True, "pending": {"vmWorkers": int(not ready)}}
        def after_busy(_):
            with (root / "host-update-handoff.lock").open("a+b") as other:
                fcntl.flock(other, fcntl.LOCK_EX | fcntl.LOCK_NB)
        with patch.dict(waiting.__globals__, read_json=readiness), patch.object(time, "sleep", after_busy):
            hold = waiting("unused", root, "00000000-0000-0000-0000-000000000001")
            assert (root / "host-update-handoff.lock").read_bytes().startswith(b"A")
            assert len(sampled) == 5
            hold.close()

    health = receiver["wait_for_host"]
    states = iter(("Starting", "Preparing storage", "Running"))
    with patch.dict(health.__globals__, read_json=lambda _: {"identity": {}, "serviceInstance": "same-process", "hostState": next(states)}), patch.object(time, "sleep"), patch.object(time, "monotonic", side_effect=[0, 100, 101, 200, 201]):
        assert health("unused", {}, wait_while_preparing=True)["hostState"] == "Running"
    instances = iter(("first", "restarted", "restarted-again"))
    with patch.dict(health.__globals__, read_json=lambda _: {"identity": {}, "serviceInstance": next(instances), "hostState": "Preparing storage"}), patch.object(time, "sleep"), patch.object(time, "monotonic", side_effect=[0, 10, 11, 50, 71]):
        try:
            health("unused", {}, wait_while_preparing=True)
        except ValueError as error:
            assert "did not start" in str(error)
        else:
            raise AssertionError("Repeated host crashes indefinitely extended startup verification")
    with patch.dict(health.__globals__, read_json=lambda _: {"identity": {}, "hostState": "Needs attention"}):
        try:
            health("unused", {}, timeout=0)
        except (ValueError, RuntimeError) as error:
            assert "storage" in str(error)
        else:
            raise AssertionError("The updater accepted an unprepared host")

    recovery_states = iter(("Preparing storage", "Running"))
    with patch.dict(health.__globals__, read_json=lambda _: {"identity": {}, "serviceInstance": "same-process", "hostState": next(recovery_states)}), patch.object(time, "sleep"), patch("builtins.print", side_effect=BrokenPipeError("disconnected")):
        assert health("unused", {}, report_progress=False)["hostState"] == "Running"

    with patch.dict(health.__globals__, read_json=lambda _: (_ for _ in ()).throw(InterruptedError("interrupted"))):
        try:
            health("unused", {}, timeout=0)
        except InterruptedError:
            pass
        else:
            raise AssertionError("A startup interrupt was swallowed")

    # A silent SSH channel must still cancel the receiver when its reader disappears.
    reader, writer = os.pipe()
    disconnected = threading.Event()
    with patch.object(os, "kill", lambda *_: disconnected.set()):
        with receiver["SSHConnection"](writer) as connection:
            connection.check()
            os.close(reader)
            assert disconnected.wait(5), "The closed SSH channel did not interrupt the receiver"
            try:
                connection.check()
            except InterruptedError:
                pass
            else:
                raise AssertionError("A closed channel was accepted at commit")
    os.close(writer)

    # Reproduce an interrupted installer whose descendant ignores SIGTERM.
    real_popen = subprocess.Popen
    processes = []
    child_pid = None
    def interrupting_popen(*args, **kwargs):
        process = real_popen(*args, **kwargs)
        processes.append(process)
        nonlocal child_pid
        child_pid = int(process.stdout.readline())
        os.kill(os.getpid(), signal.SIGINT)
        return process
    child = "import os,signal,time; signal.signal(signal.SIGTERM,signal.SIG_IGN); print(os.getpid(),flush=True); time.sleep(60)"
    installer = "import subprocess,sys; subprocess.Popen([sys.executable,'-c',sys.argv[1]]).wait()"
    try:
        boundary = types.SimpleNamespace(Popen=interrupting_popen, PIPE=subprocess.PIPE, CompletedProcess=subprocess.CompletedProcess, check_output=subprocess.check_output)
        with patch.dict(receiver["run_update_process"].__globals__, subprocess=boundary):
            try:
                receiver["run_update_process"]([sys.executable, "-c", installer, child], capture_output=True)
            except InterruptedError:
                pass
            else:
                raise AssertionError("The interrupted installer was accepted")
        status = subprocess.run(["/bin/ps", "-o", "stat=", "-p", str(child_pid)], capture_output=True, text=True)
        assert not status.stdout.strip() or status.stdout.strip().startswith("Z"), "An installer child survived rollback admission"
    finally:
        for process in processes:
            try:
                os.killpg(process.pid, signal.SIGKILL)
            except ProcessLookupError:
                pass
            process.wait()

    # A mutating command keeps both ownership locks after its receiver cannot confirm shutdown.
    with tempfile.TemporaryDirectory() as temporary:
        paths = [Path(temporary) / name for name in ("installation.lock", "handoff.lock")]
        locks = [path.open("a+b") for path in paths]
        for lock in locks:
            fcntl.flock(lock, fcntl.LOCK_EX)
        processes.clear()
        try:
            boundary = types.SimpleNamespace(Popen=interrupting_popen, PIPE=subprocess.PIPE, CompletedProcess=subprocess.CompletedProcess, check_output=subprocess.check_output)
            def unconfirmed(_):
                raise OSError("process status unavailable")
            with patch.dict(receiver["run_update_process"].__globals__, subprocess=boundary, stop_update_process=unconfirmed):
                try:
                    receiver["run_update_process"](["/bin/sh", "-c", "echo $$; sleep 60"], capture_output=True,
                                                   pass_fds=tuple(lock.fileno() for lock in locks))
                except receiver["UpdateProcessStillRunning"]:
                    pass
                else:
                    raise AssertionError("Unconfirmed shutdown was accepted")
            for lock in locks:
                lock.close()
            for path in paths:
                with path.open("a+b") as competing:
                    try:
                        fcntl.flock(competing, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    except BlockingIOError:
                        pass
                    else:
                        raise AssertionError("A surviving installer lost update ownership")
        finally:
            for lock in locks:
                lock.close()
            for process in processes:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                process.wait()

    # The archive ends at its declared byte count; cancellation keeps the same channel open.
    channel_probe = """
import pathlib,runpy,sys,threading
receiver=runpy.run_path(sys.argv[1])
def unpack(command, **_):
    assert pathlib.Path(command[2]).read_bytes() == b'candidate'
def wait_for_cancel(*_):
    print('ready',flush=True)
    threading.Event().wait()
receiver['main'].__globals__.update(run_update_process=unpack,update=wait_for_cancel)
try:
    receiver['main']('receive','XcodeHomeRunner.app','9')
except InterruptedError:
    print('cancelled',flush=True)
    sys.exit(17)
"""
    process = subprocess.Popen([sys.executable, "-c", channel_probe, str(scripts.parent / "Sources/XcodeRunnerCLI/update-host.py")],
                               stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    try:
        process.stdin.write(b"candidatestart\n")
        process.stdin.flush()
        assert process.stdout.readline() == b"\x00XHR_ARCHIVE_RECEIVED\x00ready\n"
        process.stdin.write(b"cancel\n")
        process.stdin.flush()
        output, error = process.communicate(timeout=30)
        assert process.returncode == 17 and b"cancelled" in output, (process.returncode, output, error)
    finally:
        if process.poll() is None:
            process.kill()
        process.communicate()

    verify = receiver["signature"]
    with tempfile.TemporaryDirectory() as temporary:
        app = Path(temporary)
        (app / "Contents").mkdir()
        (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
            "CFBundleIdentifier": "lynnpd.xcodehomerunner", "CFBundleExecutable": "XcodeHomeRunner",
        }))
        with patch.object(subprocess, "run"), patch.object(subprocess, "check_output", return_value="TeamIdentifier=TEAM\n"):
            assert verify(app, "TEAM") == "TEAM"
            try:
                verify(app, "OTHER")
            except ValueError:
                pass
            else:
                raise AssertionError("A different signing team was accepted")
        with patch.object(subprocess, "run"), patch.object(subprocess, "check_output", return_value="Signature=adhoc\n"):
            try:
                verify(app)
            except ValueError:
                pass
            else:
                raise AssertionError("An ad hoc candidate was accepted")


check_host_update()

check_xcode_platform_setup()
computer_name = subprocess.run(["/usr/sbin/scutil", "--get", "ComputerName"], capture_output=True, text=True)
if computer_name.returncode == 0:
    mac_name = computer_name.stdout.rstrip("\n")
else:
    mac_name = subprocess.check_output(
        ["xcrun", "swift", "-e", "import Foundation; print(ProcessInfo.processInfo.hostName)"], text=True
    ).rstrip("\n")


def configure(home, directory):
    return subprocess.run([str(executable), "host", "storage", "configure", "--directory", str(directory), "--json"],
                          env={**os.environ, "HOME": str(home)}, umask=0o022,
                          check=True, capture_output=True, text=True)


def storage_status(home):
    result = subprocess.run([str(executable), "host", "storage", "status", "--json"],
                            env={**os.environ, "HOME": str(home)}, check=True, capture_output=True, text=True)
    layout = json.loads(result.stdout)
    assert layout.pop("macName") == mac_name
    return layout


def storage_text(home, stderr=subprocess.PIPE):
    return subprocess.run([str(executable), "host", "storage", "status"],
                          env={**os.environ, "HOME": str(home)}, stdout=subprocess.PIPE,
                          stderr=stderr, check=True, text=True, timeout=HANG_LIMIT)


def check_storage_read(home, directory, message):
    status = storage_text(home)
    assert status.stdout == message + "\n"
    assert status.stderr == f"Local Mac: {mac_name}\n"
    assert storage_status(home).get("storageDirectory") == directory
    result = subprocess.run([str(executable), "host", "settings", "get", "--scope", "storage"],
                            env={**os.environ, "HOME": str(home)}, check=True, capture_output=True, text=True)
    snapshot = json.loads(result.stdout)
    assert snapshot["macName"] == mac_name
    setting, = snapshot["settings"]
    assert setting["value"] == setting["activeValue"] == directory


# Steps wait for the state they need. This limit only reports a process that hangs.
HANG_LIMIT = 120


def wait_for(predicate, description, timeout=HANG_LIMIT):
    deadline = time.monotonic() + timeout
    while not predicate():
        if time.monotonic() >= deadline:
            raise AssertionError(description)
        time.sleep(0.02)


def has_open(process, path):
    result = subprocess.run(["/usr/sbin/lsof", "-t", "-a", "-p", str(process.pid), "--", str(path)],
                            capture_output=True, text=True, timeout=HANG_LIMIT)
    return result.stdout.split() == [str(process.pid)]


def install_cli(home):
    installed = home / "Library/Application Support/XcodeRunnerKit.noindex/bin/xcode-runner"
    installed.parent.mkdir(parents=True, exist_ok=True)
    shutil.copy2(executable, installed)


def stage_for_installer(app, home):
    updater = runpy.run_path(str(scripts.parent / "Sources/XcodeRunnerCLI/update-host.py"))
    (home / "Applications").mkdir(parents=True, exist_ok=True)
    with patch.dict(os.environ, HOME=str(home)):
        with updater["staged_app"](app, may_remove=lambda: False) as stage:
            return str(stage)


def host_app(directory):
    """An XcodeHomeRunner bundle whose embedded CLI is the CLI under test."""
    app = directory / "XcodeHomeRunner.app"
    (app / "Contents/MacOS").mkdir(parents=True)
    (app / "Contents/MacOS/XcodeHomeRunner").write_text("first executable")
    (app / "Contents/Helpers").mkdir()
    shutil.copy2(executable, app / "Contents/Helpers/xcode-runner")
    (app / "Contents/Info.plist").write_bytes(plistlib.dumps({
        "CFBundleIdentifier": "lynnpd.xcodehomerunner",
        "CFBundleExecutable": "XcodeHomeRunner",
    }))
    return app


def compilation_cache_in(log):
    setting = "COMPILATION_CACHE_CAS_PATH = "
    return Path(next(line.strip()[len(setting):] for line in log.read_text().splitlines()
                     if line.strip().startswith(setting))).resolve()


with tempfile.TemporaryDirectory(prefix="Host storage permissions ") as temporary:
    root = Path(temporary)
    home = root / "home"
    storage = root / "Selected parent"
    storage.mkdir(mode=0o750)
    parent_mode = stat.S_IMODE(storage.stat().st_mode)
    unconfigured = "Storage is not configured on this Mac."
    check_storage_read(home, None, unconfigured)
    assert storage_text(home, stderr=subprocess.STDOUT).stdout.splitlines()[0] == unconfigured
    reader, writer = os.pipe()
    with os.fdopen(reader, "rb") as pipe_reader, os.fdopen(writer, "wb") as pipe_writer:
        os.set_blocking(writer, False)
        try:
            while True:
                os.write(writer, b"x" * 512)
        except BlockingIOError:
            os.set_blocking(writer, True)
        assert storage_text(home, stderr=pipe_writer).stdout == unconfigured + "\n"
        pipe_reader.close()
        assert storage_text(home, stderr=pipe_writer).stdout == unconfigured + "\n"
    layout = json.loads(configure(home, storage).stdout)
    directory = str(storage.resolve())
    check_storage_read(home, directory, f"Job data: {directory}")
    assert stat.S_IMODE(storage.stat().st_mode) == parent_mode
    for name in ("Work", "CompilationCache", "Build"):
        assert stat.S_IMODE((storage / name).stat().st_mode) == 0o700
        shutil.rmtree(storage / name)
    assert json.loads(configure(home, storage).stdout) == layout
    assert stat.S_IMODE(storage.stat().st_mode) == parent_mode
    for name in ("Work", "CompilationCache", "Build"):
        assert stat.S_IMODE((storage / name).stat().st_mode) == 0o700
    shutil.rmtree(storage)
    failure = subprocess.run([str(executable), "host", "storage", "configure", "--json"],
                             env={**os.environ, "HOME": str(home)}, capture_output=True, timeout=HANG_LIMIT)
    assert failure.returncode != 0, "Reinitialization must fail when the saved parent is unavailable"
    assert not storage.exists(), "Reinitialization recreated an unavailable parent"
    assert storage_status(home) == layout, "Failed reinitialization changed the active storage record"


with tempfile.TemporaryDirectory(prefix="Host storage concurrent initialization ") as temporary:
    root = Path(temporary)
    home = root / "home"
    parents = [root / "First parent", root / "Second parent"]
    processes = []
    try:
        for parent in parents:
            processes.append(subprocess.Popen(
                ["/bin/bash", "-c", 'read -r start; exec "$@"', "host-storage-configure",
                 str(executable), "host", "storage", "configure", "--directory", str(parent), "--json"],
                env={**os.environ, "HOME": str(home)}, umask=0o022,
                stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True))
        for process in processes:
            process.stdin.write("start\n")
            process.stdin.flush()
        outputs = [process.communicate(timeout=HANG_LIMIT) for process in processes]
        winners = [index for index, process in enumerate(processes) if process.returncode == 0]
        assert len(winners) == 1, [(process.returncode, outputs[index]) for index, process in enumerate(processes)]
        winner = winners[0]
        layout = json.loads(outputs[winner][0])
        assert layout["storageDirectory"] == str(parents[winner].resolve())
        assert storage_status(home) == layout
        assert not parents[1 - winner].exists(), "The rejected initializer prepared its requested parent"
    finally:
        for process in processes:
            if process.poll() is None:
                process.kill()
                process.wait(timeout=HANG_LIMIT)


with tempfile.TemporaryDirectory(prefix="Host package failure ") as temporary:
    root = Path(temporary)
    layout = json.loads(configure(root / "home", root / "storage").stdout)
    package = root / "Probe"
    sources = package / "Sources/Probe"
    sources.mkdir(parents=True)
    (sources / "Probe.swift").write_text("public struct Probe {}\n")
    # SwiftPM records release fingerprints by URL outside the checkout.
    repository = f"example-{uuid.uuid4().hex[:16]}/FixtureDependency"
    url = f"https://github.com/{repository}.git"
    manifest = package / "Package.swift"
    manifest.write_text(f'''// swift-tools-version: 6.4
import PackageDescription
let package = Package(name: "Probe", products: [.library(name: "Probe", targets: ["Probe"])],
    dependencies: [.package(url: "{url}", from: "1.0.0")],
    targets: [.target(name: "Probe", dependencies: [.product(name: "FixtureDependency", package: "FixtureDependency")])])
''')
    # Xcode and SwiftPM run normally. Only Git's transport for the fixture URL is replaced.
    transport = root / "git-failure"
    transport.write_text('#!/bin/sh\nprintf "%s\\n" "$FIXTURE_GIT_FAILURE" >&2\nexit 128\n')
    transport.chmod(0o700)
    ext_command = str(transport).replace("%", "%%").replace(" ", "% ")
    # This temporary installation has no running settings service, even on a Mac running XcodeHomeRunner.
    pool = root / "pool"
    subprocess.run([str(executable), "pool", "configure", "--pool-directory", str(pool),
                    "--maximum-concurrent-jobs", "1"], check=True, capture_output=True)
    environment = {**os.environ, "XCODE_RUNNER_HOST_STORAGE_DIRECTORY": layout["storageDirectory"],
                   "XCODE_RUNNER_HOST_ROOT": layout["hostRoot"], "GITHUB_REPOSITORY_ID": "101",
                   "GIT_CONFIG_COUNT": "2", "GIT_CONFIG_KEY_0": f"url.ext::{ext_command}.insteadOf",
                   "GIT_CONFIG_VALUE_0": url, "GIT_CONFIG_KEY_1": "protocol.ext.allow", "GIT_CONFIG_VALUE_1": "always"}
    guide = f"the GitHub App is installed on {repository} with Contents: read permission."
    forbidden = f"fatal: unable to access '{url}/': The requested URL returned error: 403"
    rpc_forbidden = "error: RPC failed; HTTP 403 curl 22 The requested URL returned error: 403"
    relay_reason = "Sign in to GitHub on the coordinator to fetch private packages."

    def build_with_dependency(environment, *arguments, quiet=False):
        return subprocess.run(
            [str(executable), "build", "--package", str(package), "--scheme", "Probe", "--pool-directory", str(pool), *arguments,
             "--", "-scmProvider", "system", "-disablePackageRepositoryCache", *(["-quiet"] if quiet else [])],
            env=environment, capture_output=True, text=True, timeout=HANG_LIMIT)

    def check_failure(result, error, expected, unidentified=0, quiet_hint=0, unknown_server=0, host_only=0):
        assert result.returncode == os.EX_IOERR, (result.returncode, result.stdout, result.stderr)
        log = Path(next(line[5:] for line in result.stderr.splitlines() if line.startswith("Log: "))).read_text()
        for output in (result.stdout, log):
            assert error in output and output.count(guide) == expected, output
            assert output.count("without identifying the repository") == unidentified, output
            assert output.count("Rerun without -quiet") == quiet_hint, output
            assert output.count("without identifying the server") == unknown_server, output
            assert output.count("Verify Git reached that repository before changing access.") == host_only, output

    authentication = "fatal: could not read Username for 'https://github.com': terminal prompts disabled"
    password_prompt = "fatal: could not read Password for 'https://fixture-user@github.com': terminal prompts disabled"
    for error in (authentication, password_prompt):
        check_failure(build_with_dependency({**environment, "FIXTURE_GIT_FAILURE": error}), error, 1, host_only=1)
    for error, expected in [(forbidden, 1),
                            ("fatal: unable to access 'https://github.com/': Could not resolve host: github.com", 0),
                            (f"fatal: repository '{url}/' not found", 1)]:
        check_failure(build_with_dependency({**environment, "FIXTURE_GIT_FAILURE": error}), error, expected)
    for error in (rpc_forbidden, "fatal: unable to get password from user"):
        check_failure(build_with_dependency({**environment, "FIXTURE_GIT_FAILURE": error}), error, 0, unknown_server=1)
    original_manifest = manifest.read_text()
    alternate_url = url.replace("https://github.com/", "https://GitHub.com:443/")
    alternate_error = forbidden.replace(url, alternate_url)
    manifest.write_text(original_manifest.replace(url, alternate_url))
    check_failure(build_with_dependency({**environment, "GIT_CONFIG_VALUE_0": alternate_url, "FIXTURE_GIT_FAILURE": alternate_error}),
                  alternate_error, 1)
    manifest.write_text(original_manifest)

    # A new version constraint has to update the existing checkout. Git's error precedes the final summary.
    def make_dependency(name):
        dependency = root / name
        dependency_sources = dependency / "Sources" / name
        dependency_sources.mkdir(parents=True)
        (dependency_sources / f"{name}.swift").write_text(f"public struct {name} {{}}\n")
        (dependency / "Package.swift").write_text(f'''// swift-tools-version: 6.4
import PackageDescription
let package = Package(name: "{name}", products: [.library(name: "{name}", targets: ["{name}"])], targets: [.target(name: "{name}")])
''')
        for arguments in [("init",), ("add", "."), ("commit", "-m", "Initial package"), ("tag", "1.0.0")]:
            subprocess.run(["git", "-c", "user.name=Fixture", "-c", "user.email=fixture@example.invalid", *arguments],
                           cwd=dependency, check=True, capture_output=True)
        return dependency

    dependency = make_dependency("FixtureDependency")
    # Substitute the two Git HTTP origins. Only the direct GitHub URL serves the public dependency,
    # and only the relay URL serves the private one. Git runs the published remote helper for both.
    subprocess.run(["git", "update-server-info"], cwd=dependency, check=True)
    origin_root = root / "origins"
    origin_root.mkdir()
    class GitHubOrigin(http.server.SimpleHTTPRequestHandler):
        def do_GET(self):
            if self.path.startswith("/reset/"):
                self.connection.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
                self.connection.close()
                return
            if (self.path.startswith("/direct/OwNeR/") or
                    (self.path.startswith("/direct/Job/") and self.headers.get("Authorization") != "Basic Zml4dHVyZTpmaXh0dXJl")):
                self.send_response(401)
                self.send_header("WWW-Authenticate", 'Basic realm="GitHub"')
                self.end_headers()
            else:
                super().do_GET()

    handler = functools.partial(GitHubOrigin, directory=origin_root)
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler) as origins:
        threading.Thread(target=origins.serve_forever, daemon=True).start()
        relay_script = scripts.parent / "Sources/XcodeRunnerHostApp/Resources/github-package-access.py"
        config = root / "github-packages.gitconfig"
        relay = runpy.run_path(str(relay_script))
        relay["publish"](config, origins.server_port, "Bearer fixture", managed=True)
        native = root / "native"
        native.mkdir()
        system_helpers = Path(subprocess.check_output(["git", "--exec-path"], text=True).strip())
        direct = native / "git-remote-https"
        direct.write_text('#!/bin/sh\ncase "$2" in https://github.com/*) set -- "$1" "$DIRECT_ORIGIN/${2#https://github.com/}";; esac\n'
                          'exec "$NATIVE_HTTP" "$@"\n')
        direct.chmod(0o700)
        installed = root / "default-toolchain"
        installed.mkdir()
        (installed / "git-remote-https").symlink_to("/usr/bin/false")
        (installed / "git").symlink_to("/usr/bin/false")
        relay["install_transport"](config, installed)
        linked_bin = root / "linked-bin"
        linked_bin.mkdir()
        (linked_bin / "git").symlink_to(root / "package-git-bin/git")
        linked_only = {"PATH": str(linked_bin)}
        version = subprocess.check_output(["git", "--version"], cwd=root, env=linked_only, timeout=HANG_LIMIT)
        assert version == subprocess.check_output(["/usr/bin/git", "--version"], cwd=root, env=linked_only)

        bin_dir = root / "bin"
        bin_dir.mkdir()
        git = bin_dir / "git"
        git.write_text('#!/bin/sh\nif [ "$1" = --exec-path ]; then echo "$FIXTURE_GIT_CORE"; else exec /usr/bin/git "$@"; fi\n')
        git.chmod(0o700)
        askpass = bin_dir / "askpass"
        askpass.write_text('#!/bin/sh\ntouch "$ASKPASS_MARKER"\nexit 1\n')
        askpass.chmod(0o700)
        marker = root / "prompted"
        git_environment = {"SSH_ASKPASS": str(askpass), "ASKPASS_MARKER": str(marker), "PATH": str(root / "package-git-bin") + ":" + str(bin_dir) + ":/usr/bin:/bin", "FIXTURE_GIT_CORE": str(native),
                           "GIT_EXEC_PATH": str(root / "package-git-core"),
                           "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "GIT_TERMINAL_PROMPT": "0",
                           "NATIVE_HTTP": str(system_helpers / "git-remote-http"),
                           "DIRECT_ORIGIN": f"http://127.0.0.1:{origins.server_port}/direct"}
        linked_environment = {**git_environment, "PATH": f"{linked_bin}:{bin_dir}"}
        selected = subprocess.check_output(["git", "--exec-path"], cwd=root, env=linked_environment,
                                           text=True, timeout=HANG_LIMIT)
        assert Path(selected.strip()) == native
        expected = subprocess.check_output(["git", "rev-parse", "HEAD"], cwd=dependency).strip()
        for name, path in [("Other/Public", "direct/Other/Public"), ("OwNeR/NewPackage", "OwNeR/NewPackage")]:
            repo = origin_root / (path + ".git")
            repo.parent.mkdir(parents=True)
            repo.symlink_to(dependency / ".git")
            head = subprocess.check_output(["git", "-c", "credential.helper=",
                                            "ls-remote",
                                            "https://github.com/" + name + ".git", "HEAD"], cwd=root, env=git_environment)
            assert head.split() == [expected, b"HEAD"], head
        offline = {**git_environment, "DIRECT_ORIGIN": f"http://127.0.0.1:{origins.server_port}/reset"}
        head = subprocess.check_output(["git", "ls-remote",
                                        "https://github.com/OwNeR/NewPackage.git", "HEAD"], cwd=root, env=offline)
        assert head.split() == [expected, b"HEAD"], head
        assert not marker.exists(), "A package fetch on the runner opened an authentication prompt"
        command = native / "git-check-toolchain"
        command.write_text("#!/bin/sh\necho selected\n")
        command.chmod(0o700)
        assert subprocess.check_output(["git", "check-toolchain"], cwd=root, env=git_environment).strip() == b"selected"
        # The job supplies its own noninteractive credential for a repository the relay does not serve.
        repo = origin_root / "direct/Job/Library.git"
        repo.parent.mkdir(parents=True)
        repo.symlink_to(dependency / ".git")
        askpass.write_text("#!/bin/sh\necho fixture\n")
        head = subprocess.check_output(["git", "-c", "credential.helper=", "ls-remote", "https://github.com/Job/Library.git", "HEAD"],
                                       cwd=root, env={**git_environment, "GIT_ASKPASS": str(askpass)})
        assert head.split() == [expected, b"HEAD"], head
        origins.shutdown()

    derived = ["--derived-data", str(root / "CachedDependencies")]
    primary_rewrite = {"GIT_CONFIG_KEY_0": f"url.{dependency.as_uri()}.insteadOf"}
    cached = build_with_dependency({**environment, **primary_rewrite}, *derived)
    assert cached.returncode == 0, (cached.stdout, cached.stderr)
    manifest.write_text(manifest.read_text().replace('from: "1.0.0"', 'from: "2.0.0"'))
    update = build_with_dependency({**environment, "FIXTURE_GIT_FAILURE": forbidden}, *derived)
    assert update.stdout.replace("’", "'").count("Couldn't fetch updates from remote repositories:") >= 2, update.stdout
    check_failure(update, forbidden, 1)
    loopback = "http://127.0.0.1:43210/"
    loopback_error = forbidden.replace("https://github.com/", loopback)
    check_failure(build_with_dependency({**environment, "FIXTURE_GIT_FAILURE": loopback_error}, *derived), loopback_error, 0)
    relay_metadata = Path(layout["hostRoot"]) / "github-packages.json"
    relay_metadata.write_text(json.dumps({"origin": loopback}))
    check_failure(build_with_dependency({**environment, "FIXTURE_GIT_FAILURE": loopback_error}, *derived), loopback_error, 1)
    relay_not_found = f"fatal: repository '{url.replace('https://github.com/', loopback)}/' not found"
    check_failure(build_with_dependency({**environment, "FIXTURE_GIT_FAILURE": relay_not_found}), relay_not_found, 1)
    check_failure(build_with_dependency({**environment, "FIXTURE_GIT_FAILURE": rpc_forbidden}), rpc_forbidden, 0, unknown_server=1)

    spare = make_dependency("SpareDependency")
    spare_url = url.replace("FixtureDependency.git", "SpareDependency.git")
    manifest.write_text(manifest.read_text()
                        .replace(f'.package(url: "{url}", from: "2.0.0")',
                                 f'.package(url: "{url}", from: "1.0.0"), .package(url: "{spare_url}", from: "1.0.0")')
                        .replace('.product(name: "FixtureDependency", package: "FixtureDependency")',
                                 '.product(name: "FixtureDependency", package: "FixtureDependency"), '
                                 '.product(name: "SpareDependency", package: "SpareDependency")'))
    spare_rewrite = {"GIT_CONFIG_COUNT": "3", "GIT_CONFIG_KEY_2": f"url.{spare.as_uri()}.insteadOf", "GIT_CONFIG_VALUE_2": spare_url}
    cached = build_with_dependency({**environment, **primary_rewrite, **spare_rewrite}, *derived)
    assert cached.returncode == 0, (cached.stdout, cached.stderr)
    subprocess.run(["git", "tag", "2.0.0"], cwd=spare, check=True, capture_output=True)
    manifest.write_text(manifest.read_text().replace('from: "1.0.0"', 'from: "2.0.0"'))
    ambiguous = build_with_dependency({**environment, **spare_rewrite, "FIXTURE_GIT_FAILURE": authentication}, *derived)
    assert f"Updating from {url}" in ambiguous.stdout and f"Updating from {spare_url}" in ambiguous.stdout, ambiguous.stdout
    check_failure(ambiguous, authentication, 0, unidentified=1)
    # A coordinator that is not signed in denies the fetch with a status. Git prints the coordinator's reason before it.
    denial = f"remote: {relay_reason}\n{loopback_error}"
    denied = build_with_dependency({**environment, **spare_rewrite, "FIXTURE_GIT_FAILURE": denial}, *derived)
    check_failure(denied, loopback_error, 1)
    # An earlier coordinator refused in words alone, which the relay passes on as a gateway error.
    relay_status = loopback_error.replace("403", "502")
    refusal = f"remote: Error: {relay_reason}\n{relay_status}"
    refused = build_with_dependency({**environment, **spare_rewrite, "FIXTURE_GIT_FAILURE": refusal}, *derived)
    check_failure(refused, relay_status, 0)
    quiet = build_with_dependency({**environment, **spare_rewrite, "FIXTURE_GIT_FAILURE": forbidden}, *derived, quiet=True)
    check_failure(quiet, "fetch updates from remote repositories:", 0, quiet_hint=1)


with tempfile.TemporaryDirectory(prefix="Hosted CLI unavailable storage ") as temporary:
    root = Path(temporary)
    home = root / "home"
    storage = root / "Job data"
    layout = json.loads(configure(home, storage).stdout)
    offline = root / "Offline job data"
    environment = {**os.environ, "HOME": str(home),
                   "XCODE_RUNNER_HOST_STORAGE_DIRECTORY": layout["storageDirectory"],
                   "XCODE_RUNNER_HOST_ROOT": layout["hostRoot"],
                   "GITHUB_REPOSITORY_ID": "101"}
    package = root / "BuildProbe"
    shutil.copytree(scripts.parent / "Tests/Fixtures/BuildProbe", package,
                    ignore=shutil.ignore_patterns(".build", ".swiftpm"))
    build = [str(executable), "build", "--package", str(package), "--scheme", "BuildProbe",
             "--destination", "platform=macOS,arch=arm64", "--", "-jobs", "2"]
    storage.rename(offline)
    failure = subprocess.run(build, env=environment, capture_output=True, timeout=HANG_LIMIT)
    assert failure.returncode != 0, "A job accepted its unavailable storage parent"
    assert not storage.exists(), "A job recreated its unavailable storage parent"
    assert not list((offline / "Build").iterdir())
    assert storage_status(home) == layout
    offline.rename(storage)

    probe = root / "pool-probe"
    build_execution_pool_probe(probe)
    admission = root / "Admission"
    admission.mkdir()
    pool = admission / "pool"

    def pool_status():
        result = subprocess.run([str(executable), "pool", "status", "--pool-directory", str(pool), "--json"],
                                env=environment, check=True, capture_output=True, text=True)
        return json.loads(result.stdout)

    subprocess.run([str(executable), "pool", "configure", "--pool-directory", str(pool),
                    "--maximum-concurrent-jobs", "1"], env=environment, check=True, capture_output=True)
    pool_arguments = ["--pool-directory", str(pool)]
    blocker = subprocess.Popen([str(probe), str(admission), "blocker"],
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    queued = None
    try:
        wait_for(lambda: (admission / "blocker.started").exists(), "Pool blocker did not acquire its slot")
        queued = subprocess.Popen(build[:-3] + pool_arguments + build[-3:], env=environment,
                                  stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        wait_for(lambda: pool_status()["waitingJobCount"] == 1,
                 "The job did not wait for the pool")
        assert queued.poll() is None
        assert not list((storage / "Build").iterdir())
        storage.rename(offline)
        (admission / "blocker.release").touch()
        stdout, stderr = blocker.communicate(timeout=HANG_LIMIT)
        assert blocker.returncode == 0, (stdout, stderr)
        stdout, stderr = queued.communicate(timeout=HANG_LIMIT)
        assert queued.returncode != 0, (stdout, stderr)
        assert not storage.exists(), "A queued operation recreated its unavailable storage parent"
        assert not list((offline / "Build").iterdir())
        status = pool_status()
        assert status["activeJobCount"] == 0 and status["waitingJobCount"] == 0
    finally:
        for process in (queued, blocker):
            if process is not None and process.poll() is None:
                process.terminate()
                try:
                    process.communicate(timeout=HANG_LIMIT)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.communicate()

    environment["XCODE_RUNNER_HOST_STORAGE_UUID"] = "00000000-0000-0000-0000-000000000000"
    override_build = root / "Override Build"
    override_cache = root / "Override Cache"
    result = subprocess.run(build[:-3] + ["--output-directory", str(override_build),
                            "--compilation-cache", str(override_cache), *pool_arguments, *build[-3:]],
                            env=environment, check=True, capture_output=True, text=True, timeout=300)
    log = Path(next(line[5:] for line in result.stdout.splitlines() if line.startswith("Log: ")))
    assert override_build.resolve() in log.resolve().parents
    assert compilation_cache_in(log) == override_cache.resolve()
    assert not storage.exists(), "Explicit paths changed the unavailable managed parent"


with tempfile.TemporaryDirectory(prefix="XcodeRunnerKit host setup ") as temporary:
    root = Path(temporary)
    home = root / "home"
    home.mkdir()
    tools = root / "tools"
    tools.mkdir()
    for name, body in {"codesign": "exit 0", "launchctl": '[[ "$1" != print ]]'}.items():
        tool = tools / name
        tool.write_text("#!/bin/bash\n" + body + "\n")
        tool.chmod(0o755)
    environment = {**os.environ, "HOME": str(home), "PATH": str(tools) + os.pathsep + os.environ["PATH"]}
    host = home / "Library/Application Support/XcodeRunnerKit.noindex"
    storage = root / "External disk" / "Job data"
    cache = storage / "CompilationCache"
    cache.mkdir(parents=True)
    (cache / "retained").write_text("cache data")
    host.mkdir(parents=True)
    (host / "CompilationCache").symlink_to(cache, target_is_directory=True)
    work = storage / "Work" / "existing-runner"
    work.mkdir(parents=True)
    (work / "retained").write_text("work data")
    existing_modes = {path: stat.S_IMODE(path.stat().st_mode) for path in (storage, cache, work.parent)}
    home_relative = "~/" + os.path.relpath(storage.resolve(), pwd.getpwuid(os.getuid()).pw_dir)
    command = ["bash", str(scripts / "install-runner-host.sh"), str(host_app(root / "input")), home_relative]
    subprocess.run(command, env=environment, check=True, capture_output=True)
    assert (host / "CompilationCache").is_symlink()
    assert (host / "CompilationCache").resolve() == cache.resolve()
    assert (storage / "Build").is_dir()
    assert all(stat.S_IMODE(path.stat().st_mode) == mode for path, mode in existing_modes.items())
    layout = json.loads(configure(home, storage).stdout)
    assert layout["storageDirectory"] == str(storage.resolve())
    assert layout["buildDirectory"] == str((storage / "Build").resolve())
    assert layout["workDirectory"] == str((storage / "Work").resolve())
    storage_alias = root / "Storage alias"
    storage_alias.symlink_to(storage, target_is_directory=True)
    build_alias = root / "Build alias"
    build_alias.symlink_to(storage / "Build", target_is_directory=True)
    with (host / "storage.lock").open("rb") as coordinator:
        fcntl.flock(coordinator, fcntl.LOCK_EX)
        for path in (home_relative, layout["storageDirectory"], str(storage_alias), str(build_alias / "..")):
            subprocess.run(command[:-1] + [path], env=environment, check=True, capture_output=True, timeout=HANG_LIMIT)
        disconnected = root / "Disconnected storage"
        storage.rename(disconnected)
        try:
            subprocess.run(command[:-1] + [layout["storageDirectory"] + "/."], env=environment,
                           check=True, capture_output=True, timeout=HANG_LIMIT)
        finally:
            disconnected.rename(storage)
    assert (cache / "retained").read_text() == "cache data"
    assert (work / "retained").read_text() == "work data"
    failure = subprocess.run(command[:-1] + [str(root / "Different storage")], env=environment, capture_output=True)
    assert failure.returncode != 0
    assert (host / "CompilationCache").resolve() == cache.resolve()
    assert (cache / "retained").read_text() == "cache data"
    assert (work / "retained").read_text() == "work data"
    absent_volume = root / "Absent volume"
    absent_volume.symlink_to(root / "missing-volume", target_is_directory=True)
    failure = subprocess.run(command[:-1] + [str(absent_volume / "Job data")],
                             env={**environment, "HOME": str(root / "fresh-home")}, capture_output=True)
    assert failure.returncode != 0
    unwritable = root / "Unwritable storage"
    unwritable.mkdir()
    unwritable.chmod(0o555)
    try:
        failure = subprocess.run(command[:-1] + [str(unwritable)],
                                 env={**environment, "HOME": str(root / "readonly-home")}, capture_output=True)
        assert failure.returncode != 0
    finally:
        unwritable.chmod(0o755)

    package = storage / "Work" / "BuildProbe"
    shutil.copytree(scripts.parent / "Tests/Fixtures/BuildProbe", package,
                    ignore=shutil.ignore_patterns(".build", ".swiftpm"))
    developer = Path(os.environ.get("DEVELOPER_DIR") or subprocess.run(
        ["xcode-select", "-p"], check=True, capture_output=True, text=True).stdout.strip())
    bundled_service = developer.parent / (
        "SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/"
        "SWBBuildService.bundle/Contents/MacOS/SWBBuildService")
    assert bundled_service.is_file(), bundled_service
    # Xcode reads the selected service's Mach-O deployment target before launching it.
    service_source = root / "BuildServiceProbe.c"
    service_source.write_text('''#include <stdio.h>
#include <stdlib.h>
#include <unistd.h>
int main(int argc, char **argv) {
    char *marker;
    if (asprintf(&marker, "%s.started", argv[0]) < 0) return 1;
    FILE *output = fopen(marker, "a");
    free(marker);
    if (!output) { perror("service marker"); return 1; }
    fputs("started\\n", output);
    if (fclose(output) != 0) { perror("service marker"); return 1; }
    execv(getenv("XRK_FIXTURE_BUNDLED_SERVICE"), argv);
    perror("bundled service");
    return 1;
}
''')
    service_wrappers = [root / name for name in ("Saved service", "Operation service")]
    service_markers = [Path(str(wrapper) + ".started") for wrapper in service_wrappers]
    subprocess.run(["xcrun", "clang", str(service_source), "-o", str(service_wrappers[0])], check=True)
    shutil.copy2(service_wrappers[0], service_wrappers[1])
    service_command = [str(executable), "host", "build-service"]
    initial_service_status = json.loads(subprocess.run(
        service_command + ["status", "--json"], env=environment,
        check=True, capture_output=True, text=True, timeout=HANG_LIMIT).stdout)
    assert initial_service_status == {"hostRoot": layout["hostRoot"]}
    configured_service_status = json.loads(subprocess.run(
        service_command + ["configure", "--path", str(service_wrappers[0]), "--json"],
        env=environment, check=True, capture_output=True, text=True, timeout=HANG_LIMIT).stdout)
    assert configured_service_status == {**initial_service_status,
                                         "buildServiceExecutablePath": str(service_wrappers[0])}
    hosted_environment = {**environment, "HOME": str(root / "different-home"),
                          "XCODE_RUNNER_HOST_STORAGE_DIRECTORY": str(storage.resolve()),
                          "XCODE_RUNNER_HOST_ROOT": str(host.resolve()),
                          "GITHUB_REPOSITORY_ID": "101",
                          "XRK_FIXTURE_BUNDLED_SERVICE": str(bundled_service),
                          "SWBBUILDSERVICE_PATH": str(root / "missing inherited SWB service"),
                          "XCBBUILDSERVICE_PATH": str(root / "missing inherited XCB service")}
    # This fixture exercises a separate host with its own local service selection.
    hosted_environment.pop("XCODE_RUNNER_SWIFT_BUILD", None)
    build = [str(executable), "build", "--package", str(package), "--scheme", "BuildProbe",
             "--destination", "platform=macOS,arch=arm64", "--", "-jobs", "2"]
    missing_configuration = subprocess.run(build, env=hosted_environment, capture_output=True, text=True, timeout=HANG_LIMIT)
    assert missing_configuration.returncode != 0, "A job initialized an unconfigured pool"
    subprocess.run([str(executable), "pool", "configure", "--pool-directory", str(host / "Pool"),
                    "--maximum-concurrent-jobs", "4"], env=environment, check=True, capture_output=True)
    shutil.rmtree(storage / "Build")
    derived_data_directories = []
    for repository_id in ("101", "101", "202"):
        result = subprocess.run(build, env={**hosted_environment, "GITHUB_REPOSITORY_ID": repository_id},
                                check=True, capture_output=True, text=True, timeout=300)
        log = Path(next(line[5:] for line in result.stdout.splitlines() if line.startswith("Log: ")))
        assert (storage / "Build").resolve() in log.parents
        assert compilation_cache_in(log) == (cache / repository_id).resolve()
        derived_data = log.resolve().parent / "DerivedData"
        assert (derived_data / "Build/Products").is_dir()
        derived_data_directories.append(derived_data)
    assert len(set(derived_data_directories)) == 3, "Separate CLI jobs shared DerivedData"
    assert (cache / "retained").read_text() == "cache data"
    assert not any((cache / repository_id / "retained").exists() for repository_id in ("101", "202"))
    physical_cache = root / "Linked compiler cache"
    cache.rename(physical_cache)
    cache.symlink_to(physical_cache, target_is_directory=True)
    managed_cache = physical_cache / "101"
    obsolete = managed_cache / "builtin" / "corrupt.0.v1.7"
    obsolete.mkdir()
    (obsolete / "cleanup-probe").write_text("obsolete")
    subprocess.run(build[:-3] + ["--compilation-cache", str(managed_cache), *build[-3:]],
                   env=hosted_environment, check=True, capture_output=True, text=True, timeout=300)
    assert not obsolete.exists()
    queue = managed_cache / ".obsolete-generations"
    assert [marker.read_text() for marker in queue.glob("*/cleanup-probe")] == ["obsolete"]
    cache.unlink()
    physical_cache.rename(cache)
    cleared_cache = root / "Cleared CompilationCache"
    cache.rename(cleared_cache)
    result = subprocess.run(build, env=hosted_environment, capture_output=True, text=True, timeout=300)
    assert result.returncode == 0, (result.stdout, result.stderr)
    log = Path(next(line[5:] for line in result.stdout.splitlines() if line.startswith("Log: ")))
    assert cache.is_dir()
    assert compilation_cache_in(log) == (cache / "101").resolve()
    assert (cleared_cache / "retained").read_text() == "cache data"
    saved_service_launches = service_markers[0].read_text()
    assert saved_service_launches and not service_markers[1].exists()
    existing_builds = set((storage / "Build").iterdir())
    for repository_id in (None, "../other-repository"):
        invalid_environment = dict(hosted_environment)
        if repository_id is None:
            invalid_environment.pop("GITHUB_REPOSITORY_ID")
        else:
            invalid_environment["GITHUB_REPOSITORY_ID"] = repository_id
        failure = subprocess.run(build, env=invalid_environment, capture_output=True, text=True, timeout=HANG_LIMIT)
        assert failure.returncode != 0 and "GITHUB_REPOSITORY_ID" in failure.stderr, (failure.stdout, failure.stderr)
        assert set((storage / "Build").iterdir()) == existing_builds
        assert service_markers[0].read_text() == saved_service_launches
    pool_status = subprocess.run([str(executable), "pool", "status", "--pool-directory", str(host / "Pool"), "--json"],
                                 env=environment, check=True, capture_output=True, text=True)
    assert json.loads(pool_status.stdout)["configuration"]["maximumConcurrentJobs"] == 4
    assert not (root / "different-home").exists()
    override = root / "Overrides"
    override_build = override / "Build"
    override_cache = override / "Cache"
    override_pool = override / "Pool"
    subprocess.run([str(executable), "pool", "configure", "--pool-directory", str(override_pool),
                    "--maximum-concurrent-jobs", "1"], env=environment, check=True, capture_output=True)
    override_environment = dict(hosted_environment)
    override_environment.pop("GITHUB_REPOSITORY_ID")
    result = subprocess.run(build[:-3] + ["--output-directory", str(override_build),
                            "--compilation-cache", str(override_cache),
                            "--pool-directory", str(override_pool),
                            "--build-service-path", str(service_wrappers[1]),
                            *build[-3:]], env=override_environment, check=True, capture_output=True, text=True, timeout=300)
    log = Path(next(line[5:] for line in result.stdout.splitlines() if line.startswith("Log: ")))
    assert override_build.resolve() in log.resolve().parents
    assert compilation_cache_in(log) == override_cache.resolve()
    assert json.loads(subprocess.run([str(executable), "pool", "status", "--pool-directory", str(override_pool), "--json"],
                                    env=environment, check=True, capture_output=True, text=True).stdout)["configuration"]["maximumConcurrentJobs"] == 1
    assert service_markers[1].read_text()
    assert service_markers[0].read_text() == saved_service_launches
    # A saved Xcode is for jobs that name none. DEVELOPER_DIR and --developer-directory come first.
    missing_xcode = root / "Missing Xcode/Contents/Developer"
    settings_command = [str(executable), "host", "settings"]
    saved_xcode = json.loads(subprocess.run(
        settings_command + ["update", json.dumps({"scope": "xcode", "developerDirectory": str(missing_xcode)})],
        env=environment, check=True, capture_output=True, text=True, timeout=HANG_LIMIT).stdout)
    assert saved_xcode["settings"][0]["value"] == str(missing_xcode), saved_xcode
    unnamed_environment = {key: value for key, value in hosted_environment.items() if key != "DEVELOPER_DIR"}
    unnamed = subprocess.run(build, env=unnamed_environment, capture_output=True, text=True, timeout=300)
    assert unnamed.returncode != 0 and str(missing_xcode) in unnamed.stdout + unnamed.stderr, (
        unnamed.stdout[-2000:], unnamed.stderr[-2000:])
    subprocess.run(build, env={**unnamed_environment, "DEVELOPER_DIR": str(developer)},
                   check=True, capture_output=True, text=True, timeout=300)
    subprocess.run(build[:-3] + ["--developer-directory", str(developer), *build[-3:]], env=unnamed_environment,
                   check=True, capture_output=True, text=True, timeout=300)
    cleared_xcode = json.loads(subprocess.run(
        settings_command + ["update", json.dumps({"scope": "xcode", "developerDirectory": None})],
        env=environment, check=True, capture_output=True, text=True, timeout=HANG_LIMIT).stdout)
    assert cleared_xcode["settings"][0]["value"] is None, cleared_xcode
    assert json.loads(subprocess.run(service_command + ["status", "--json"], env=environment,
                                    check=True, capture_output=True, text=True, timeout=HANG_LIMIT).stdout) == configured_service_status
    assert json.loads(subprocess.run(service_command + ["configure", "--json"], env=environment,
                                    check=True, capture_output=True, text=True, timeout=HANG_LIMIT).stdout) == initial_service_status
    assert json.loads(subprocess.run(service_command + ["status", "--json"], env=environment,
                                    check=True, capture_output=True, text=True, timeout=HANG_LIMIT).stdout) == initial_service_status

    runner_temp = root / "work" / "_temp"
    runner_temp.mkdir(parents=True)
    package = runner_temp / "SourcePackages" / "checkout"
    package.mkdir(parents=True)
    (package / "target").write_text("ordinary file")
    (package / "link").symlink_to("target")
    (package / "dangling").symlink_to("missing")
    outside = root / "outside"
    outside.mkdir()
    (outside / "retained").write_text("outside data")
    (runner_temp / "outside-directory").symlink_to(outside, target_is_directory=True)
    commands = runner_temp / "_runner_file_commands"
    commands.mkdir()
    (commands / "output").write_text("pending file command")
    subprocess.run(["bash", str(scripts / "cleanup-runner-temp.sh")], env={**environment, "RUNNER_TEMP": str(runner_temp)}, check=True)
    assert not (package / "link").is_symlink()
    assert not (package / "dangling").is_symlink()
    assert not (runner_temp / "outside-directory").is_symlink()
    assert (package / "target").read_text() == "ordinary file"
    assert (outside / "retained").read_text() == "outside data"
    assert (commands / "output").read_text() == "pending file command"
    failure = subprocess.run(["bash", str(scripts / "cleanup-runner-temp.sh")], env={**environment, "RUNNER_TEMP": str(outside)}, capture_output=True)
    assert failure.returncode != 0
    assert (outside / "retained").read_text() == "outside data"
    (outside / "outside-link").symlink_to("retained")
    linked_root = root / "linked-root" / "_temp"
    linked_root.parent.mkdir()
    linked_root.symlink_to(outside, target_is_directory=True)
    failure = subprocess.run(["bash", str(scripts / "cleanup-runner-temp.sh")], env={**environment, "RUNNER_TEMP": str(linked_root)}, capture_output=True)
    assert failure.returncode != 0
    assert (outside / "outside-link").is_symlink()
    unreadable = runner_temp / "unreadable"
    unreadable.mkdir()
    unreadable.chmod(0)
    try:
        failure = subprocess.run(["bash", str(scripts / "cleanup-runner-temp.sh")], env={**environment, "RUNNER_TEMP": str(runner_temp)}, capture_output=True)
        assert failure.returncode != 0
    finally:
        unreadable.chmod(0o700)


with tempfile.TemporaryDirectory(prefix="XcodeRunnerKit-runner-") as temporary:
    import io
    import tarfile

    root = Path(temporary)
    tools = root / "tools"
    tools.mkdir()
    gh = tools / "gh"
    gh.write_text("""#!/bin/sh
[ "$3" = --hostname ] && [ "$4" = github.com ] || exit 1
case "$2" in
    repos/OWNER_TEAM/REPO) printf '{"id":42,"full_name":"OWNER_TEAM/REPO","private":true,"visibility":"%s"}\\n' "${XRK_FIXTURE_VISIBILITY:-private}" ;;
    repositories/42/actions/permissions/fork-pr-workflows-private-repos)
        printf '{"run_workflows_from_fork_pull_requests":%s}\\n' "${XRK_FIXTURE_FORKS:-false}" ;;
    repositories/42/actions/runners/registration-token)
        [ "$5" = -X ] && [ "$6" = POST ] || exit 1
        touch "$HOME/requested"
        echo '{"token":"fixture-token"}' ;;
    *) exit 1 ;;
esac
""")
    gh.chmod(0o755)
    checksum = tools / "shasum"
    checksum.write_text("#!/bin/bash\necho ${XRK_FIXTURE_ARCHIVE_SHA256:-df4cebda25c86a886ed204e49fee63f5c2e7cec5f447b5c98440a826bbdf9df2} fixture\n")
    checksum.chmod(0o755)
    launchctl = tools / "launchctl"
    launchctl.write_text("#!/bin/bash\nexit 0\n")
    launchctl.chmod(0o755)
    archive = root / "runner.tar.gz"
    config = """#!/usr/bin/env python3
import json, os, sys, time
from pathlib import Path
a=sys.argv
assert a[a.index('--token')+1] == "fixture-token"
if counter := os.environ.get('XRK_FIXTURE_CONFIG_COUNTER'):
    with Path(counter).open('a') as output: output.write('configured\\n')
if arguments := os.environ.get('XRK_FIXTURE_CONFIG_ARGUMENTS'):
    Path(arguments).write_text(json.dumps(a[1:]))
if os.environ.get('XRK_FIXTURE_CONFIG_FAIL') == '1':
    raise SystemExit('Fixture registration failed before creating .runner')
if remote := os.environ.get('XRK_FIXTURE_REMOTE_REGISTRATION'):
    remote = Path(remote)
    if not remote.exists():
        remote.write_text('remote registration created')
        Path('.credentials').write_text('partial credentials')
        raise SystemExit('Fixture registration interrupted before saving .runner')
    if '--replace' not in a:
        raise SystemExit('A runner exists with the same name')
if gate := os.environ.get('XRK_FIXTURE_CONFIG_GATE'):
    gate = Path(gate)
    (gate / 'entered').touch()
    while not (gate / 'release').exists(): time.sleep(0.02)
Path('.runner').write_text(json.dumps({'workFolder':a[a.index('--work')+1], 'labels':a[a.index('--labels')+1]}), encoding='utf-8-sig')
Path('.env').write_text('')
Path('.credentials').write_text('registered credentials')
"""
    with tarfile.open(archive, "w:gz") as target:
        for name, content in {"config.sh": config, "svc.sh": "#!/bin/bash\nprintf '%s\\n' fixture.plist > .service\n", "bin/runsvc.sh": "#!/bin/bash\nexit 0\n"}.items():
            data = content.encode()
            info = tarfile.TarInfo(name)
            info.size = len(data)
            info.mode = 0o755
            target.addfile(info, io.BytesIO(data))
    environment = {**os.environ, "HOME": str(root), "PATH": str(tools) + os.pathsep + os.environ["PATH"]}
    installation_root = root / "Library/XcodeRunnerKit.noindex/runners"
    physical_work = root / "External work data"
    physical_work.mkdir()
    work_alias = root / "work-alias"
    work_alias.symlink_to(physical_work, target_is_directory=True)
    configure(root, work_alias)
    install_cli(root)
    work = physical_work / "Work" / "fixture"
    installer = ["bash", str(scripts / "install-github-runner.sh"), "OWNER_TEAM/REPO", "fixture", str(archive), "xcode-runnerkit,custom-host"]
    prepare = installer[:2] + ["--prepare", "OWNER_TEAM/REPO"]
    for override, reason in [({"XRK_FIXTURE_VISIBILITY": "internal"}, "private repository"),
                             ({"XRK_FIXTURE_FORKS": "true"}, "require approval")]:
        denied = subprocess.run(prepare, text=True, capture_output=True, env={**environment, **override})
        assert denied.returncode != 0 and reason in denied.stderr
        assert not denied.stdout and not (root / "requested").exists()
    prepared = subprocess.run(prepare, text=True, env=environment, check=True, capture_output=True).stdout
    assert (root / "requested").exists()
    gh.write_text("#!/bin/sh\ntouch \"$HOME/invoked-gh\"\nexit 1\n")
    for invalid in [prepared.replace("OWNER_TEAM/REPO", "OTHER/REPO"), "OWNER_TEAM/REPO\n"]:
        denied = subprocess.run(installer, input=invalid, text=True, env=environment, capture_output=True)
        assert denied.returncode != 0 and not (installation_root / "fixture").exists()
    subprocess.run(installer, input=prepared, text=True, env=environment, check=True, capture_output=True)
    assert not (root / "invoked-gh").exists()
    installation = installation_root / "fixture"
    received = json.loads((installation / ".runner").read_text(encoding="utf-8-sig"))
    assert received == {"workFolder": str(work.resolve()), "labels": "xcode-runnerkit,custom-host"}
    assert work.is_dir()
    assert (installation / ".xcode-runner-host").exists()
    assert not (installation / ".service").exists()
    assert (installation / "runsvc.sh").is_file()
    hook = Path((installation / ".env").read_text().strip().split("=", 1)[1])
    assert hook.is_absolute() and installation not in hook.parents
    temporary_data = work / "_temp"
    temporary_data.mkdir()
    (temporary_data / "dangling").symlink_to("missing")
    subprocess.run(["bash", str(hook)], env={**environment, "RUNNER_TEMP": str(temporary_data)}, check=True)
    assert not (temporary_data / "dangling").is_symlink()

    release_digest = "a" * 64
    release_environment = {**environment, "XRK_FIXTURE_ARCHIVE_SHA256": release_digest}
    released = installer[:3] + ["release-digest", str(archive), "xcode-runnerkit", release_digest]
    subprocess.run(released, input=prepared, text=True, env=release_environment, check=True, capture_output=True)
    assert (installation_root / "release-digest" / ".xcode-runner-host").exists()
    rejected = installer[:3] + ["wrong-digest", str(archive), "xcode-runnerkit", "b" * 64]
    failure = subprocess.run(rejected, input=prepared, text=True, env=release_environment, capture_output=True)
    assert failure.returncode != 0 and "does not match the expected release digest" in failure.stderr
    assert not (installation_root / "wrong-digest").exists()
    assert not (physical_work / "Work" / "wrong-digest").exists()

    managed_environment = {**environment, "XCODE_RUNNER_INSTALLATION_REPOSITORY_ID": "42"}
    pending_name = "pending-configuration"
    pending_directory = installation_root / pending_name
    pending = installer[:3] + [pending_name, str(archive)]
    pending_counter = root / "pending-config-count"
    failing_environment = {**managed_environment, "XRK_FIXTURE_CONFIG_FAIL": "1",
                           "XRK_FIXTURE_CONFIG_COUNTER": str(pending_counter)}
    for _ in range(3):
        failure = subprocess.run(pending, input="fixture-token\n", text=True, env=failing_environment, capture_output=True)
        assert failure.returncode != 0
        assert (pending_directory / ".xcode-runner-installation").read_text().strip() == "42"
        assert not (pending_directory / ".runner").exists()
    assert len(pending_counter.read_text().splitlines()) == 3
    subprocess.run(pending, input="fixture-token\n", text=True,
                   env={**managed_environment, "XRK_FIXTURE_CONFIG_COUNTER": str(pending_counter)},
                   check=True, capture_output=True)
    assert len(pending_counter.read_text().splitlines()) == 4
    assert (pending_directory / ".xcode-runner-host").exists()
    assert not (pending_directory / ".xcode-runner-installation").exists()

    remote_pending = installer[:3] + ["pending-remote-registration", str(archive)]
    remote_directory = installation_root / "pending-remote-registration"
    remote_arguments = root / "remote-registration-arguments"
    remote_environment = {**managed_environment, "XRK_FIXTURE_REMOTE_REGISTRATION": str(root / "remote-registration"),
                          "XRK_FIXTURE_CONFIG_ARGUMENTS": str(remote_arguments)}
    failure = subprocess.run(remote_pending, input="fixture-token\n", text=True, env=remote_environment, capture_output=True)
    assert failure.returncode != 0 and "interrupted before saving .runner" in failure.stderr
    assert "--replace" not in json.loads(remote_arguments.read_text())
    assert not (remote_directory / ".runner").exists()
    failure = subprocess.run(remote_pending, input="fixture-token\n", text=True, env=remote_environment, capture_output=True)
    assert failure.returncode != 0 and "A runner exists with the same name" in failure.stderr
    subprocess.run(remote_pending, input="fixture-token\n", text=True,
                   env={**remote_environment, "XCODE_RUNNER_REPLACE_REGISTRATION": "1"}, check=True, capture_output=True)
    assert "--replace" in json.loads(remote_arguments.read_text())
    assert (remote_directory / ".xcode-runner-host").exists()
    assert not (remote_directory / ".xcode-runner-installation").exists()

    refused_replace_arguments = root / "unowned-replace-arguments"
    refused_replace = installer[:3] + ["unowned-replacement", str(archive)]
    failure = subprocess.run(refused_replace, input="fixture-token\n", text=True,
                             env={**managed_environment, "XCODE_RUNNER_REPLACE_REGISTRATION": "1",
                                  "XRK_FIXTURE_CONFIG_ARGUMENTS": str(refused_replace_arguments)}, capture_output=True)
    assert failure.returncode != 0 and "existing incomplete installation" in failure.stderr
    assert not refused_replace_arguments.exists()

    setup = root / "resumable-setup"
    setup.mkdir()
    for name in ("install-github-runner.sh", "lock-host-storage.py", "cleanup-runner-temp.sh", "cleanup-runner-temp.py"):
        shutil.copy2(scripts / name, setup / name)
    (setup / "enable-hosted-runner.sh").write_text('''#!/bin/bash
if [[ "${XRK_FIXTURE_OPT_IN_FAIL:-}" == "1" ]]; then
    echo "Fixture opt-in failed after registration" >&2
    exit 1
fi
exec /bin/bash "$XRK_FIXTURE_ENABLE_SCRIPT" "$@"
''')
    registered_counter = root / "registered-config-count"
    registered_environment = {**managed_environment, "XRK_FIXTURE_CONFIG_COUNTER": str(registered_counter),
                              "XRK_FIXTURE_ENABLE_SCRIPT": str(scripts / "enable-hosted-runner.sh")}
    registered = ["bash", str(setup / "install-github-runner.sh"), "OWNER/REPO", "pending-opt-in", str(archive)]
    failure = subprocess.run(registered, input="fixture-token\n", text=True,
                             env={**registered_environment, "XRK_FIXTURE_OPT_IN_FAIL": "1"}, capture_output=True)
    assert failure.returncode != 0 and "Fixture opt-in failed" in failure.stderr
    registered_directory = installation_root / "pending-opt-in"
    metadata = (registered_directory / ".runner").read_bytes()
    credentials = (registered_directory / ".credentials").read_bytes()
    assert not (registered_directory / ".xcode-runner-host").exists()
    subprocess.run(registered, input="fixture-token\n", text=True, env=registered_environment, check=True, capture_output=True)
    assert len(registered_counter.read_text().splitlines()) == 1
    assert (registered_directory / ".runner").read_bytes() == metadata
    assert (registered_directory / ".credentials").read_bytes() == credentials
    assert (registered_directory / ".xcode-runner-host").exists()
    assert not (registered_directory / ".xcode-runner-installation").exists()
    assert len((registered_directory / ".env").read_text().splitlines()) == 1

    unowned_directory = installation_root / "unowned"
    unowned_directory.mkdir()
    retained = unowned_directory / "retained"
    retained.write_text("existing user data")
    unowned = installer[:3] + ["unowned", str(archive)]
    failure = subprocess.run(unowned, input="fixture-token\n", text=True, env=managed_environment, capture_output=True)
    assert failure.returncode != 0 and "not this repository's incomplete installation" in failure.stderr
    assert retained.read_text() == "existing user data"
    assert not (unowned_directory / "config.sh").exists()

    individual = installation / ".service"
    individual.write_text("individual.plist")
    failure = subprocess.run(["bash", str(scripts / "enable-hosted-runner.sh"), str(installation)],
                             env=environment, capture_output=True)
    assert failure.returncode != 0 and b"individual service" in failure.stderr
    assert individual.read_text() == "individual.plist"
    individual.unlink()

    storage_probe_source = root / "StorageProbe.swift"
    storage_probe_source.write_text('''import Foundation
@main enum StorageProbe {
    static func main() async throws {
        let arguments = CommandLine.arguments
        let installation = HostInstallation(homeDirectory: URL(filePath: arguments[2]))
        if arguments[1] == "request" {
            _ = try await installation.requestStorageDirectory(URL(filePath: arguments[3]))
        } else {
            if arguments.count > 3 { try Data().write(to: URL(filePath: arguments[3])) }
            let storage = try await installation.prepareStorageForLaunch()
            print(storage.directory.path(percentEncoded: false))
        }
    }
}
''')
    storage_probe = root / "storage-probe"
    subprocess.run(["xcrun", "swiftc", "-parse-as-library", "-swift-version", "6",
                    "-package-name", "XcodeRunnerKit",
                    *[str(scripts.parent / "Sources/XcodeRunnerHostSupport" / name) for name in
                      ("HostInstallation.swift", "HostStorageMigration.swift", "RunnerDirectory.swift",
                       "CompilationCacheMaintenance.swift")],
                    str(storage_probe_source), "-o", str(storage_probe)], check=True)

    def request_storage(home, target):
        subprocess.run([str(storage_probe), "request", str(home), str(target)],
                       check=True, capture_output=True, text=True, timeout=HANG_LIMIT)

    # Registration owns storage from layout selection through publishing its registration marker.
    first_home = root / "registration-first-home"
    source = root / "Registration first source"
    target = root / "Registration first target"
    target.mkdir()
    configure(first_home, source)
    install_cli(first_home)
    request_storage(first_home, target)
    gate = root / "registration-gate"
    gate.mkdir()
    runner_name = "registration-first"
    first_environment = {**environment, "HOME": str(first_home), "XRK_FIXTURE_CONFIG_GATE": str(gate)}
    registration = subprocess.Popen(installer[:3] + [runner_name, str(archive)],
                                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                    text=True, env=first_environment, start_new_session=True)
    migration = None
    try:
        registration.stdin.write(prepared)
        registration.stdin.flush()
        wait_for(lambda: (gate / "entered").exists(), "Runner configuration did not reach its gate")
        retained = source / "Work" / runner_name / "retained"
        retained.write_text("runner work data")
        started = root / "registration-first-migration-started"
        migration = subprocess.Popen([str(storage_probe), "prepare", str(first_home), str(started)],
                                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                     start_new_session=True)
        wait_for(started.exists, "Storage preparation did not start")
        lock_path = first_home / "Library/Application Support/XcodeRunnerKit.noindex/storage.lock"
        with lock_path.open("r+") as lock:
            try:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                pass
            else:
                raise AssertionError("Runner configuration released its storage transaction before opt-in")
        assert migration.poll() is None and storage_status(first_home)["storageDirectory"] == str(source.resolve())
        assert not (target / "Work").exists()
        (gate / "release").touch()
        stdout, stderr = registration.communicate(timeout=HANG_LIMIT)
        assert registration.returncode == 0, (stdout, stderr)
        stdout, stderr = migration.communicate(timeout=HANG_LIMIT)
        assert migration.returncode == 0, (stdout, stderr)
        runner = first_home / "Library/XcodeRunnerKit.noindex/runners" / runner_name
        record = json.loads((runner / ".runner").read_text(encoding="utf-8-sig"))
        assert record["workFolder"] == str((target / "Work" / runner_name).resolve())
        assert (runner / ".xcode-runner-host").exists()
        assert (target / "Work" / runner_name / "retained").read_text() == "runner work data"
        assert retained.read_text() == "runner work data"
        assert storage_status(first_home)["storageDirectory"] == str(target.resolve())
    finally:
        for process in (registration, migration):
            if process is not None and process.poll() is None:
                os.killpg(process.pid, signal.SIGKILL)
                process.communicate(timeout=HANG_LIMIT)

    # A queued registration obtains the committed layout after the migration transaction.
    second_home = root / "migration-first-home"
    source = root / "Migration first source"
    target = root / "Migration first target"
    target.mkdir()
    layout = json.loads(configure(second_home, source).stdout)
    install_cli(second_home)
    request_storage(second_home, target)
    runner_name = "migration-first"
    second_environment = {**environment, "HOME": str(second_home)}
    unhosted = second_home / "Library/XcodeRunnerKit.noindex/runners/unhosted"
    unhosted.mkdir(parents=True)
    old_work = source / "Work" / unhosted.name
    old_work.mkdir()
    original_registration = ('\ufeff' + json.dumps({"workFolder": str(old_work.resolve())})).encode()
    (unhosted / ".runner").write_bytes(original_registration)
    (unhosted / "bin").mkdir()
    (unhosted / "bin/runsvc.sh").write_text("#!/bin/bash\nexit 0\n")
    (unhosted / "runsvc.sh").write_text("original service script")
    activation = None
    lock_path = Path(layout["hostRoot"]) / "storage.lock"
    with lock_path.open("r+") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX)
        registration = subprocess.Popen(installer[:3] + [runner_name, str(archive)],
                                        stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                        text=True, env=second_environment, start_new_session=True)
        try:
            registration.stdin.write(prepared)
            registration.stdin.flush()
            activation = subprocess.Popen(["bash", str(scripts / "enable-hosted-runner.sh"), str(unhosted)],
                                          stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
                                          env=second_environment, start_new_session=True)
            # lock-host-storage.py opens the lock immediately before waiting on it, so an open lock
            # shows the operation is queued before it can read the storage layout.
            wait_for(lambda: has_open(registration, lock_path), "Runner registration did not reach the storage lock")
            wait_for(lambda: has_open(activation, lock_path), "Runner activation did not reach the storage lock")
            subprocess.run([str(storage_probe), "prepare", str(second_home)],
                           env={**second_environment, "XCODE_RUNNER_STORAGE_LOCK_DESCRIPTOR": str(lock.fileno())},
                           pass_fds=(lock.fileno(),), check=True, capture_output=True, text=True, timeout=HANG_LIMIT)
            assert registration.poll() is None
            assert activation.poll() is None
            assert not (source / "Work" / runner_name).exists()
            assert not (target / "Work" / runner_name).exists()
            fcntl.flock(lock, fcntl.LOCK_UN)
            stdout, stderr = registration.communicate(timeout=HANG_LIMIT)
            assert registration.returncode == 0, (stdout, stderr)
            runner = second_home / "Library/XcodeRunnerKit.noindex/runners" / runner_name
            record = json.loads((runner / ".runner").read_text(encoding="utf-8-sig"))
            assert record["workFolder"] == str((target / "Work" / runner_name).resolve())
            assert (runner / ".xcode-runner-host").exists()
            assert not (source / "Work" / runner_name).exists()
            stdout, stderr = activation.communicate(timeout=HANG_LIMIT)
            assert activation.returncode != 0 and "Reconfigure this runner with --work" in stderr, (stdout, stderr)
            assert str((target / "Work" / unhosted.name).resolve()) in stderr
            assert not (unhosted / ".xcode-runner-host").exists()
            assert not (unhosted / ".service").exists()
            assert (unhosted / ".runner").read_bytes() == original_registration
            assert (unhosted / "runsvc.sh").read_text() == "original service script"
            assert not (unhosted / "runsvc.sh.new").exists()
        finally:
            for process in (registration, activation):
                if process is not None and process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.communicate(timeout=HANG_LIMIT)

    unrelated = root / "unrelated-lock"
    with unrelated.open("w+") as wrong_lock:
        failure = subprocess.run(["bash", str(scripts / "enable-hosted-runner.sh"), str(installation)],
                                 env={**environment, "XCODE_RUNNER_STORAGE_LOCK_DESCRIPTOR": str(wrong_lock.fileno())},
                                 pass_fds=(wrong_lock.fileno(),), capture_output=True, text=True, timeout=HANG_LIMIT)
    assert failure.returncode != 0 and "does not match" in failure.stderr
    assert json.loads((installation / ".runner").read_text(encoding="utf-8-sig")) == received

    broken = root / "unavailable"
    broken.symlink_to(root / "missing-volume", target_is_directory=True)
    (physical_work / "Work" / "unavailable").symlink_to(broken, target_is_directory=True)
    failure = subprocess.run(installer[:3] + ["unavailable", str(archive)], input=prepared, text=True, env=environment, capture_output=True)
    assert failure.returncode != 0 and "mkdir" in failure.stderr
    assert not (installation_root / "unavailable").exists()
    readonly = physical_work / "Work" / "readonly"
    readonly.mkdir()
    readonly.chmod(0o555)
    try:
        failure = subprocess.run(installer[:3] + ["readonly", str(archive)], input=prepared, text=True, env=environment, capture_output=True)
        assert failure.returncode != 0 and "mktemp" in failure.stderr
        assert not (installation_root / "readonly").exists()
    finally:
        readonly.chmod(0o755)

with tempfile.TemporaryDirectory(prefix="RunnerHost installer ") as temporary:
    app_exchange = runpy.run_path(str(scripts / "host-app-exchange.py"))
    root = Path(temporary)
    home = root / "home"
    home.mkdir()
    tools = root / "tools"
    tools.mkdir()
    launchctl_log = root / "launchctl.log"
    fake_launchctl = ('echo "$*" >> "$LAUNCHCTL_LOG"\n'
                      'if [[ "$1" == bootout ]]; then printf "%s" "$2" > "$LAUNCHCTL_STATE"; fi\n'
                      'if [[ "$1" == bootstrap ]]; then rm -f "$LAUNCHCTL_STATE"; fi\n'
                      'if [[ "$1" == bootout && -n "$NEXT_STORAGE" ]]; then printf "%s" "$NEXT_STORAGE" > "$STORAGE_RECORD"; fi\n'
                      'if [[ "$1" == print ]]; then stopped=; if [[ -f "$LAUNCHCTL_STATE" ]]; then read -r stopped < "$LAUNCHCTL_STATE"; fi; [[ "$2" == */"${ACTIVE_SERVICE:-}" && "$stopped" != "$2" ]]; fi')
    for name, body in {"codesign": "exit 0", "launchctl": fake_launchctl}.items():
        tool = tools / name
        tool.write_text("#!/bin/bash\n" + body + "\n")
        tool.chmod(0o755)
    app = host_app(root / "input")
    setup = app / "Contents/Resources/HostSetup"
    setup.mkdir(parents=True)
    (setup / "install-github-runner.sh").write_text("first setup script")
    env = {**os.environ, "HOME": str(home), "PATH": str(tools) + os.pathsep + os.environ["PATH"],
           "LAUNCHCTL_LOG": str(launchctl_log), "LAUNCHCTL_STATE": str(root / "launchctl.state")}
    runners = home / "Library/XcodeRunnerKit.noindex/runners"
    host = home / "Library/Application Support/XcodeRunnerKit.noindex"
    applications = home / "Applications"
    command = ["bash", str(scripts / "install-runner-host.sh"), str(app)]
    staged_without_storage = stage_for_installer(app, home)
    assert not (host / "storage-directory").exists(), "Staging initialized the host's storage selection"
    assert not launchctl_log.exists(), "Staging contacted launchd"
    shutil.rmtree(Path(staged_without_storage).parent)
    subprocess.run(command, env=env, check=True, capture_output=True)
    plist = plistlib.loads((home / "Library/LaunchAgents/lynnpd.xcodehomerunner.plist").read_bytes())
    assert plist["AssociatedBundleIdentifiers"] == ["lynnpd.xcodehomerunner"]
    assert plist["ProgramArguments"] == [str(applications.resolve() / "XcodeHomeRunner.app/Contents/MacOS/XcodeHomeRunner"), "--host", "--settings-service"]
    assert plist["MachServices"] == {"lynnpd.xcodehomerunner.settings": True}
    # Without a type, launchd runs XcodeHomeRunner, its runners, and their builds at a lowered priority.
    assert plist["ProcessType"] == "Interactive"
    assert (applications / "XcodeHomeRunner.app/Contents/Resources/HostSetup/install-github-runner.sh").read_text() == "first setup script"
    installed_cli = applications.resolve() / "XcodeHomeRunner.app/Contents/Helpers/xcode-runner"
    assert (host / "bin/xcode-runner").resolve() == installed_cli
    awake = plistlib.loads((home / "Library/LaunchAgents/dev.lynnswap.XcodeRunnerKit.awake.plist").read_bytes())
    assert awake["ProgramArguments"] == ["/usr/bin/caffeinate", "-i", "-s"]
    (app / "Contents/MacOS/XcodeHomeRunner").write_text("updated executable")
    (setup / "install-github-runner.sh").write_text("updated setup script")
    before_stage = launchctl_log.read_bytes()
    staged = stage_for_installer(app, home)
    assert launchctl_log.read_bytes() == before_stage, "Preparing an update changed the live service"
    assert (applications / "XcodeHomeRunner.app/Contents/MacOS/XcodeHomeRunner").read_text() == "first executable"
    with (host / "storage.lock").open("rb") as coordinator:
        fcntl.flock(coordinator, fcntl.LOCK_EX)
        with (host / "host-update-install.lock").open("a+b") as installation:
            fcntl.flock(installation, fcntl.LOCK_EX)
            rejected = subprocess.run(command, env=env, capture_output=True, text=True, timeout=HANG_LIMIT)
            assert rejected.returncode != 0 and "installation lock" in rejected.stderr
            assert launchctl_log.read_bytes() == before_stage
            with (root / "unrelated-lock").open("a+b") as unrelated:
                rejected = subprocess.run(command, env={**env, "XCODE_RUNNER_HOST_INSTALL_LOCK_FD": str(unrelated.fileno())},
                                          pass_fds=(unrelated.fileno(),), capture_output=True, text=True, timeout=HANG_LIMIT)
                assert rejected.returncode != 0 and "does not match" in rejected.stderr
            (Path(staged).parent / "caller notes").write_text("preserved caller data")
            subprocess.run(["bash", str(scripts / "install-runner-host.sh"), staged],
                           env={**env, "XCODE_RUNNER_HOST_INSTALL_LOCK_FD": str(installation.fileno())},
                           pass_fds=(installation.fileno(),), check=True, capture_output=True, timeout=HANG_LIMIT)
    assert Path(staged).exists() and (Path(staged).parent / "caller notes").read_text() == "preserved caller data"
    shutil.rmtree(Path(staged).parent)
    assert (applications / "XcodeHomeRunner.previous.app/Contents/MacOS/XcodeHomeRunner").read_text() == "first executable"
    assert (applications / "XcodeHomeRunner.app/Contents/MacOS/XcodeHomeRunner").read_text() == "updated executable"
    assert (applications / "XcodeHomeRunner.previous.app/Contents/Resources/HostSetup/install-github-runner.sh").read_text() == "first setup script"
    assert (applications / "XcodeHomeRunner.app/Contents/Resources/HostSetup/install-github-runner.sh").read_text() == "updated setup script"
    assert (host / "bin/xcode-runner").resolve() == installed_cli
    staged = stage_for_installer(app, home)
    host_plist = home / "Library/LaunchAgents/lynnpd.xcodehomerunner.plist"
    awake_plist = home / "Library/LaunchAgents/dev.lynnswap.XcodeRunnerKit.awake.plist"
    cli_link = host / "bin/xcode-runner"
    stable_host, stable_awake = host_plist.read_bytes(), awake_plist.read_bytes()
    before_prepare = launchctl_log.read_bytes()
    prepare = command[:2] + ["--prepare-install", staged]
    installed_app = applications / "XcodeHomeRunner.app"
    previous_app = applications / "XcodeHomeRunner.previous.app"
    preserved_previous = root / "preserved previous.app"
    previous_app.rename(preserved_previous)
    installed_app.rename(previous_app)
    installed_app.symlink_to(previous_app, target_is_directory=True)
    try:
        subprocess.run(prepare, env=env, check=True, capture_output=True, timeout=HANG_LIMIT)
        assert installed_app.is_symlink()
        assert launchctl_log.read_bytes() == before_prepare
        assert (previous_app / "Contents/MacOS/XcodeHomeRunner").read_text() == "updated executable"
        assert Path(staged).exists()
    finally:
        installed_app.unlink()
        previous_app.rename(installed_app)
        preserved_previous.rename(previous_app)
    host_plist.chmod(0o400)
    subprocess.run(prepare, env=env, check=True, capture_output=True, timeout=HANG_LIMIT)
    assert host_plist.stat().st_mode & 0o777 == 0o400
    assert launchctl_log.read_bytes() == before_prepare, "Preparation contacted launchd"
    assert Path(staged).exists(), "Preparation consumed the candidate"
    host_plist.chmod(0o600)
    codesign = tools / "codesign"
    saved_codesign = codesign.read_bytes()
    counter = root / "verification-count"
    codesign.write_text("""#!/bin/bash
if [[ "$1" == --verify ]]; then
    count=0
    if [[ -f "$CODESIGN_COUNTER" ]]; then read -r count < "$CODESIGN_COUNTER"; fi
    count=$((count + 1))
    printf '%s\\n' "$count" > "$CODESIGN_COUNTER"
    if [[ "$count" -eq 2 ]]; then
        if [[ -n "${VERIFICATION_EXIT:-}" ]]; then exit "$VERIFICATION_EXIT"; fi
        exec python3 - <<'PYREADY'
import os, signal
# A CI background pipeline can inherit SIG_IGN; cancel this verifier before announcing readiness.
signal.signal(signal.SIGINT, signal.default_int_handler)
os.write(int(os.environ["READY_DESCRIPTOR"]), b"ready\\n")
signal.pause()
PYREADY
    fi
fi
exit 0
""")
    candidate_entry = app_exchange["identity"](Path(staged))
    original_entry = app_exchange["identity"](installed_app)
    try:
        with (host / "host-update-install.lock").open("a+b") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            verify_env = {**env, "CODESIGN_COUNTER": str(counter), "XCODE_RUNNER_HOST_INSTALL_LOCK_FD": str(lock.fileno())}
            rejected = subprocess.run(command[:2] + ["--activate-staged", staged],
                                      env={**verify_env, "VERIFICATION_EXIT": "1"}, pass_fds=(lock.fileno(),),
                                      capture_output=True, text=True, timeout=HANG_LIMIT)
            assert rejected.returncode != 0 and counter.read_text().strip() == "2"
            assert app_exchange["identity"](Path(staged)) == candidate_entry
            assert app_exchange["identity"](installed_app) == original_entry
            assert launchctl_log.read_bytes() == before_prepare
            counter.unlink()
            ready_read, ready_write = os.pipe()
            process = None
            try:
                process = subprocess.Popen(command[:2] + ["--activate-staged", staged],
                                           env={**verify_env, "READY_DESCRIPTOR": str(ready_write)},
                                           pass_fds=(lock.fileno(), ready_write), start_new_session=True,
                                           stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
                os.close(ready_write)
                ready_write = None
                assert select.select([ready_read], [], [], HANG_LIMIT)[0], "Verification did not reach its signal boundary"
                assert os.read(ready_read, 6) == b"ready\n"
                os.killpg(process.pid, signal.SIGINT)
                process.communicate(timeout=HANG_LIMIT)
                assert process.returncode != 0
            finally:
                os.close(ready_read)
                if ready_write is not None:
                    os.close(ready_write)
                if process is not None and process.poll() is None:
                    os.killpg(process.pid, signal.SIGKILL)
                    process.communicate(timeout=HANG_LIMIT)
            assert app_exchange["identity"](Path(staged)) == candidate_entry
            assert app_exchange["identity"](installed_app) == original_entry
            assert launchctl_log.read_bytes() == before_prepare
    finally:
        codesign.write_bytes(saved_codesign)
    for failing_target in ("host", "link"):
        changed_host = plistlib.loads(stable_host)
        changed_host["ThrottleInterval"] = 99
        host_plist.write_bytes(plistlib.dumps(changed_host))
        changed_awake = plistlib.loads(stable_awake)
        changed_awake["RunAtLoad"] = False
        awake_plist.write_bytes(plistlib.dumps(changed_awake))
        if failing_target == "host":
            host_plist.chmod(0o400)
        else:
            cli_link.unlink()
            cli_link.symlink_to(root / "old-cli")
            cli_link.parent.chmod(0o500)
        saved_files = {path: app_exchange["snapshot_file"](path) for path in (host_plist, awake_plist)}
        old_link = os.readlink(cli_link)
        try:
            failure = subprocess.run(prepare, env=env, capture_output=True, text=True, timeout=HANG_LIMIT)
            assert failure.returncode != 0 and "PermissionError" in failure.stderr, failure.stderr
            assert launchctl_log.read_bytes() == before_prepare, "Failed preparation stopped the live service"
            assert Path(staged).exists(), "Failed preparation removed the candidate before recovery"
            assert (applications / "XcodeHomeRunner.app/Contents/MacOS/XcodeHomeRunner").read_text() == "updated executable"
            app_exchange["restore_configuration"](saved_files, cli_link, old_link)
            assert all(path.read_bytes() == saved[0] for path, saved in saved_files.items())
            assert os.readlink(cli_link) == old_link
        finally:
            host_plist.chmod(0o600)
            cli_link.parent.chmod(0o700)
            host_plist.write_bytes(stable_host)
            awake_plist.write_bytes(stable_awake)
            cli_link.unlink()
            cli_link.symlink_to(installed_cli)
    versioned_app = root / "versioned app\n"
    installed_app.rename(versioned_app)
    installed_app.symlink_to(versioned_app, target_is_directory=True)
    cli_link.unlink()
    cli_link.symlink_to(versioned_app / "Contents/Helpers/xcode-runner")
    subprocess.run(prepare, env=env, check=True, capture_output=True, timeout=HANG_LIMIT)
    assert os.readlink(cli_link) == str(installed_cli), "Preparation kept a link tied to the old version"
    assert installed_app.is_symlink() and launchctl_log.read_bytes() == before_prepare
    previous_app.rename(preserved_previous)
    previous_app.symlink_to(versioned_app, target_is_directory=True)
    intermediate_alias = root / "intermediate app"
    intermediate_alias.symlink_to(previous_app, target_is_directory=True)
    installed_app.unlink()
    installed_app.symlink_to(intermediate_alias, target_is_directory=True)
    cli_link.unlink()
    subprocess.run(prepare, env=env, check=True, capture_output=True, timeout=HANG_LIMIT)
    assert cli_link.resolve() == installed_cli.resolve()
    assert launchctl_log.read_bytes() == before_prepare
    original_entry = app_exchange["identity"](installed_app)
    candidate_entry = app_exchange["identity"](Path(staged))
    original_target = installed_app.resolve()
    previous_entry = app_exchange["identity"](previous_app)
    original_link = os.readlink(installed_app)
    host_plist.chmod(0o400)
    awake_plist.chmod(0o400)
    try:
        subprocess.run(command[:2] + ["--activate-staged", staged], env=env, check=True,
                       capture_output=True, timeout=HANG_LIMIT)
        assert host_plist.read_bytes() == stable_host and awake_plist.read_bytes() == stable_awake
        assert host_plist.stat().st_mode & 0o777 == 0o400
        assert awake_plist.stat().st_mode & 0o777 == 0o400
    finally:
        host_plist.chmod(0o600)
        awake_plist.chmod(0o600)
    assert Path(staged).parent.exists(), "Activation removed the original app before verification"
    assert not installed_app.is_symlink() and versioned_app.exists()
    assert app_exchange["identity"](previous_app) == previous_entry
    app_exchange["restore"](Path(staged), installed_app, original_entry, candidate_entry)
    assert app_exchange["identity"](installed_app) == original_entry and os.readlink(installed_app) == original_link
    assert installed_app.samefile(versioned_app)
    assert (installed_app / "Contents/MacOS/XcodeHomeRunner").read_text() == "updated executable"
    assert cli_link.resolve() == (versioned_app / "Contents/Helpers/xcode-runner").resolve()
    subprocess.run(command[:2] + ["--activate-staged", staged], env=env, check=True,
                   capture_output=True, timeout=HANG_LIMIT)
    app_exchange["retain_previous"](Path(staged), previous_app, original_target)
    assert previous_app.samefile(versioned_app) and not installed_app.is_symlink()
    shutil.rmtree(Path(staged).parent)
    launchctl_log.write_text("")
    record = host / "storage-directory"
    old_storage = record.read_text()
    nearly_matching = root / "Migrated storage"
    nearly_matching.mkdir()
    new_storage = root / "Migrated storage\n"
    new_storage.mkdir()
    original_host = plistlib.loads(host_plist.read_bytes())
    original_host["EnvironmentVariables"] = {"INSTALLER_TEST_MARKER": "original"}
    host_plist.write_bytes(plistlib.dumps(original_host))
    host_plist.chmod(0o640)
    original_awake = plistlib.loads(awake_plist.read_bytes())
    original_awake["RunAtLoad"] = False
    awake_plist.write_bytes(plistlib.dumps(original_awake))
    awake_plist.chmod(0o604)
    cli_link.unlink()
    cli_link.write_text('#!/bin/sh\nexec "$HOME/Applications/XcodeHomeRunner.app/Contents/Helpers/xcode-runner" "$@"\n')
    cli_link.chmod(0o750)
    original_configuration = {path: app_exchange["snapshot_file"](path) for path in (host_plist, awake_plist)}
    original_cli = app_exchange["snapshot_link"](cli_link)
    stages_before = set(applications.glob(".runner-host.*"))
    failure = subprocess.run(command + [old_storage], capture_output=True, timeout=HANG_LIMIT,
                             env={**env, "ACTIVE_SERVICE": "lynnpd.xcodehomerunner",
                                  "STORAGE_RECORD": str(record), "NEXT_STORAGE": str(new_storage.resolve())})
    assert failure.returncode != 0
    assert record.read_text() == str(new_storage.resolve())
    assert all(app_exchange["snapshot_file"](path) == saved for path, saved in original_configuration.items())
    assert not cli_link.is_symlink() and app_exchange["snapshot_link"](cli_link) == original_cli
    assert set(applications.glob(".runner-host.*")) == stages_before
    calls = launchctl_log.read_text().splitlines()
    assert f"bootout gui/{os.getuid()}/lynnpd.xcodehomerunner" in calls
    assert calls[-1] == f"bootstrap gui/{os.getuid()} {home}/Library/LaunchAgents/lynnpd.xcodehomerunner.plist"
    assert (applications / "XcodeHomeRunner.app/Contents/MacOS/XcodeHomeRunner").read_text() == "updated executable"
    launchctl_log.write_text("")
    failure = subprocess.run(command + [str(nearly_matching)], capture_output=True, timeout=HANG_LIMIT,
                             env={**env, "ACTIVE_SERVICE": "lynnpd.xcodehomerunner"})
    assert failure.returncode != 0
    assert not any(call.startswith("bootout ") for call in launchctl_log.read_text().splitlines())
    assert record.read_text() == str(new_storage.resolve())
    # A caller's source directory is never the installer's private recovery directory.
    staged = stage_for_installer(app, home)
    sidecar = Path(staged).parent / "caller notes"
    sidecar.write_text("preserved source data")
    original_entry = app_exchange["identity"](installed_app)
    previous_entry = app_exchange["identity"](previous_app)
    previous_flags = previous_app.lstat().st_flags
    stages_before = set(applications.glob(".runner-host.*"))
    retained = None
    try:
        os.chflags(previous_app, previous_flags | stat.UF_IMMUTABLE, follow_symlinks=False)
        failure = subprocess.run(command[:2] + [staged], env=env,
                                 capture_output=True, text=True, timeout=HANG_LIMIT)
        assert failure.returncode != 0 and "replacement service started" in failure.stderr
        new_stages = set(applications.glob(".runner-host.*")) - stages_before
        assert len(new_stages) == 1
        retained = new_stages.pop()
        receipt = retained / "installation.json"
        record_data = json.loads(receipt.read_text())
        assert app_exchange["identity"](installed_app) == tuple(record_data["candidate"])
        assert app_exchange["identity"](retained / "XcodeHomeRunner.app") == original_entry
        assert app_exchange["identity"](previous_app) == previous_entry
        saved_files, saved_link, saved_target = app_exchange["configuration_from_receipt"](record_data)
        assert saved_files == {path.resolve(): saved for path, saved in original_configuration.items()}
        assert saved_link.parent.samefile(cli_link.parent) and saved_link.name == cli_link.name
        assert saved_target == original_cli and receipt.stat().st_mode & 0o777 == 0o600
        assert sidecar.read_text() == "preserved source data" and Path(staged).exists()
        assert f"bootstrap gui/{os.getuid()} {host_plist}" in launchctl_log.read_text().splitlines()
    finally:
        os.chflags(previous_app, previous_flags, follow_symlinks=False)
        if retained is not None:
            shutil.rmtree(retained)
        shutil.rmtree(Path(staged).parent)
    (tools / "codesign").write_text("#!/bin/bash\nif [[ \"$1\" == -dv ]]; then echo Signature=adhoc >&2; fi\n")
    failure = subprocess.run(command, env=env, capture_output=True)
    assert failure.returncode != 0 and b"certificate signing identity" in failure.stderr
    assert (applications / "XcodeHomeRunner.app/Contents/MacOS/XcodeHomeRunner").read_text() == "updated executable"

    (tools / "codesign").write_text("#!/bin/bash\nexit 0\n")
    for has_previous in (False, True):
        dangling_home = root / ("dangling with backup" if has_previous else "dangling without backup")
        dangling_app = dangling_home / "Applications/XcodeHomeRunner.app"
        dangling_app.parent.mkdir(parents=True)
        dangling_app.symlink_to("missing version.app", target_is_directory=True)
        dangling_entry = app_exchange["identity"](dangling_app)
        previous = dangling_app.with_name("XcodeHomeRunner.previous.app")
        if has_previous:
            previous.mkdir()
            (previous / "payload").write_text("preserved backup")
            previous_entry = app_exchange["identity"](previous)
        dangling_log = root / ("dangling-backup.log" if has_previous else "dangling.log")
        result = subprocess.run(command, env={**env, "HOME": str(dangling_home), "LAUNCHCTL_LOG": str(dangling_log)},
                                capture_output=True, text=True, timeout=HANG_LIMIT)
        if has_previous:
            assert result.returncode != 0 and "keep the existing previous bundle" in result.stderr
            assert app_exchange["identity"](dangling_app) == dangling_entry
            assert app_exchange["identity"](previous) == previous_entry
            assert (previous / "payload").read_text() == "preserved backup"
            assert not (dangling_home / "Library/Application Support/XcodeRunnerKit.noindex/storage-directory").exists()
            assert not dangling_log.exists()
        else:
            assert result.returncode == 0, (result.stdout, result.stderr)
            assert "original app alias was dangling" in result.stderr
            assert not dangling_app.is_symlink() and (dangling_app / "Contents/MacOS/XcodeHomeRunner").read_text() == "updated executable"
            assert app_exchange["identity"](previous) == dangling_entry
            assert previous.is_symlink() and os.readlink(previous) == "missing version.app"

print("PASS: unified storage, serialized initial selection and runner registration/startup migration, unavailable parent rejection at setup and admitted execution, saved and per-operation build service selection, a saved Xcode behind DEVELOPER_DIR and --developer-directory, explicit overrides, managed directory recovery and permissions, existing data preservation, cleanup, physical runner work paths, runner service opt-in, app and bundled CLI installation, and signature requirements")
