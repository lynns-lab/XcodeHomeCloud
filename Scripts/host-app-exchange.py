"""Keep the original app entry in its staging slot until the replacement is verified."""
import ctypes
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


def restore(stage, installed, original, candidate):
    entries = identity(installed), identity(stage)
    if entries == (tuple(candidate), tuple(original)):
        exchange(stage, installed)
    elif entries != (tuple(original), tuple(candidate)):
        raise RuntimeError("The original and replacement app entries changed; keep both locations for recovery.")


def retain_previous(stage, previous, original_target):
    if stage.is_symlink():
        # The opaque original link was moved with RENAME_SWAP; resolve its target from before that move.
        original_target.stat()
        if previous.is_dir() and not previous.is_symlink() and original_target.is_relative_to(previous.resolve()):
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
    elif operation == "restore":
        restore(Path(arguments[0]), Path(arguments[1]), json.loads(arguments[2]), json.loads(arguments[3]))
    elif operation == "retain":
        target = retain_previous(Path(arguments[0]), Path(arguments[1]), Path(json.loads(arguments[2])))
        print(json.dumps(str(target)))
    else:
        raise ValueError("Unknown app exchange operation: " + operation)


if __name__ == "__main__":
    main(*sys.argv[1:])
