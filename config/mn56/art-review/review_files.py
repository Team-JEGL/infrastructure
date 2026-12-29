"""Bounded reads for private review files. Never follow links or hide I/O errors."""
import json
import os
from pathlib import Path
import re
import stat

from fal_edit import Stop

SHA256 = re.compile(r"[0-9a-f]{64}")
JSON_LIMIT = 1_048_576


def present(path):
    # lexists also hides EIO and permission errors. Only ENOENT means absent.
    try:
        os.lstat(path)
    except FileNotFoundError:
        return False
    return True


def is_sha256(value):
    return type(value) is str and bool(SHA256.fullmatch(value))


def read_regular(path, what, limit=None, err=Stop):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        raise err(f"{what} missing") from None
    except OSError:
        raise err(f"{what} is not a regular file") from None
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise err(f"{what} is not a single regular file")
        data = f.read() if limit is None else f.read(limit + 1)
    if limit is not None and len(data) > limit:
        raise err(f"{what} too large")
    return data


def check_single_file(path, what, err=Stop):
    if not present(path):
        return
    try:
        info = Path(path).lstat()
    except OSError:
        raise err(f"{what} is not a single regular file") from None
    if stat.S_ISLNK(info.st_mode) or not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
        raise err(f"{what} is not a single regular file")


def unique_keys(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError("duplicate key")
    return result


def load_json_dict(path, what, err=Stop):
    try:
        data = json.loads(read_regular(path, what, limit=JSON_LIMIT, err=err).decode("utf-8"),
                          object_pairs_hook=unique_keys)
    except (UnicodeDecodeError, ValueError):
        raise err(f"{what} is invalid") from None
    if not isinstance(data, dict):
        raise err(f"{what} is invalid")
    return data
