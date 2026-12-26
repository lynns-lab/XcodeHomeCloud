"""Exchange staged host apps and preserve their original installation configuration."""
import base64
import ctypes
from enum import Enum
import json
import os
from pathlib import Path
import stat
import sys
import uuid


def snapshot_file(path, required=False):
    try:
        with path.open("rb") as file:
            contents = file.read(), os.fstat(file.fileno()).st_mode & 0o777
    except FileNotFoundError:
        if required:
            raise
        return None
    return contents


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
    if isinstance(target, str) and path.is_symlink() and os.readlink(path) == target:
        return
    pending = path.with_name(".host-update-cli-" + str(uuid.uuid4()))
    stream = None
    if isinstance(target, dict):
        contents = base64.b64decode(target["file"]), target["mode"]
        try:
            if stat.S_ISREG(path.lstat().st_mode) and snapshot_file(path) == contents:
                return
        except FileNotFoundError:
            pass
        descriptor = os.open(pending, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        stream = os.fdopen(descriptor, "wb")
    else:
        pending.symlink_to(target)
    try:
        if stream is not None:
            with stream:
                restore_file(pending, contents)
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


def identity(path):
    entry = path.lstat()
    return entry.st_dev, entry.st_ino


def snapshot_link(path):
    try:
        attributes = path.lstat()
    except FileNotFoundError:
        return None
    else:
        if stat.S_ISLNK(attributes.st_mode):
            return os.readlink(path)
        elif stat.S_ISREG(attributes.st_mode):
            contents, mode = snapshot_file(path, required=True)
            return {"file": base64.b64encode(contents).decode(), "mode": mode}
        else:
            raise OSError(f"The installed CLI is neither a regular file nor a symbolic link: {path}")


def snapshot_installation(installed, stage, root):
    agents = Path.home() / "Library/LaunchAgents"
    paths = [agents / "lynnpd.xcodehomerunner.plist", agents / "dev.lynnswap.XcodeRunnerKit.awake.plist"]
    files = {}
    for path in paths:
        path = path.resolve()
        saved = snapshot_file(path)
        files[str(path)] = [base64.b64encode(saved[0]).decode(), saved[1]] if saved is not None else None
    link = root / "bin/xcode-runner"
    target = snapshot_link(link)
    record = {"installed": str(installed), "original": identity(installed) if os.path.lexists(installed) else None,
              "candidate": identity(stage), "originalTarget": str(installed.resolve()) if installed.exists() else None,
              "files": files, "link": str(link), "target": target}
    receipt = stage.parent / "installation.json"
    descriptor = os.open(receipt, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
    try:
        with os.fdopen(descriptor, "w") as file:
            json.dump(record, file)
    except BaseException as error:
        try:
            receipt.unlink(missing_ok=True)
        except OSError as cleanup:
            raise RuntimeError(f"Saving the installation receipt failed: {error}. Removing {receipt} also failed: {cleanup}") from error
        raise
    return record


def configuration_from_receipt(record):
    files = {Path(path): (base64.b64decode(saved[0]), saved[1]) if saved is not None else None
             for path, saved in record["files"].items()}
    return files, Path(record["link"]), record["target"]


def restore_prepared_configuration(record):
    installed = Path(record["installed"])
    current = identity(installed) if os.path.lexists(installed) else None
    if current == tuple(record["candidate"]):
        return ExchangeState.EXCHANGED
    original = tuple(record["original"]) if record["original"] is not None else None
    if current != original:
        raise RuntimeError("The installed app entry changed; keep its installation receipt for recovery.")
    restore_configuration(*configuration_from_receipt(record))
    return ExchangeState.PREPARED


def exchange(left, right):
    # rename(2): RENAME_SWAP exchanges directories and symlinks without resolving the final component.
    libc = ctypes.CDLL(None, use_errno=True)
    if libc.renamex_np(os.fsencode(left), os.fsencode(right), 0x00000002) != 0:
        code = ctypes.get_errno()
        raise OSError(code, os.strerror(code), str(right))


class ExchangeState(Enum):
    PREPARED = "prepared"
    EXCHANGED = "exchanged"


def state(stage, installed, original, candidate):
    entries = identity(installed), identity(stage)
    if entries == (tuple(candidate), tuple(original)):
        return ExchangeState.EXCHANGED
    if entries == (tuple(original), tuple(candidate)):
        return ExchangeState.PREPARED
    raise RuntimeError("The original and replacement app entries changed; keep both locations for recovery.")


def restore(stage, installed, original, candidate):
    if state(stage, installed, original, candidate) == ExchangeState.EXCHANGED:
        exchange(stage, installed)


def retain_previous(stage, previous, original_target):
    if stage.is_symlink() and original_target is not None:
        # The opaque original link was moved with RENAME_SWAP; resolve its target from before that move.
        original_target.stat()
        if previous.is_dir() and not previous.is_symlink() and any(
            ancestor.samefile(previous) for ancestor in (original_target, *original_target.parents)
        ):
            stage.unlink()
            return original_target
        pending = stage.with_name(".previous-app-" + str(uuid.uuid4()))
        pending.symlink_to(original_target, target_is_directory=True)
        try:
            os.replace(pending, stage)
        except BaseException as error:
            try:
                pending.unlink(missing_ok=True)
            except OSError as cleanup:
                raise RuntimeError(f"Preparing the previous app failed: {error}. Removing {pending} also failed: {cleanup}") from error
            raise
    if os.path.lexists(previous):
        exchange(stage, previous)
    else:
        os.replace(stage, previous)
    return previous


def main(operation, *arguments):
    if operation == "snapshot":
        snapshot_installation(*map(Path, arguments))
    elif operation == "restore-prepared-configuration":
        print(restore_prepared_configuration(json.loads(Path(arguments[0]).read_text())).value)
    elif operation == "restore-configuration":
        restore_configuration(*configuration_from_receipt(json.loads(Path(arguments[0]).read_text())))
    elif operation == "exchange":
        stage, installed = map(Path, arguments)
        if os.path.lexists(installed):
            exchange(stage, installed)
        else:
            os.replace(stage, installed)
    elif operation in ("state", "restore"):
        inputs = Path(arguments[0]), Path(arguments[1]), json.loads(arguments[2]), json.loads(arguments[3])
        if operation == "state":
            print(json.dumps(state(*inputs).value))
        else:
            restore(*inputs)
    elif operation == "retain":
        original_target = json.loads(arguments[2])
        target = retain_previous(Path(arguments[0]), Path(arguments[1]), Path(original_target) if original_target is not None else None)
        if original_target is None and target.is_symlink():
            print(f"The original app alias was dangling; its unchanged entry is retained at {target}.", file=sys.stderr)
        print(json.dumps(str(target)))
    else:
        raise ValueError("Unknown app exchange operation: " + operation)


if __name__ == "__main__":
    main(*sys.argv[1:])
