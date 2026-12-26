"""Keep the original app entry in its staging slot until the replacement is verified."""
import ctypes
from enum import Enum
import json
import os
from pathlib import Path
import sys
import uuid


def identity(path):
    entry = path.lstat()
    return entry.st_dev, entry.st_ino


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
    if operation == "exchange":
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
