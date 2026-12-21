"""MN56 local operator probe. Standard library only. No retries or redirects."""

import http.client
import os
import re
import resource
import stat
import sys


def read_key():
    directory = os.open("/etc/ggyaal-illustrator", os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        info = os.fstat(directory)
        if info.st_uid or info.st_mode != stat.S_IFDIR | 0o700:
            raise PermissionError
        fd = os.open(
            "env", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory
        )
    finally:
        os.close(directory)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        if (
            info.st_uid
            or info.st_mode != stat.S_IFREG | 0o600
            or info.st_nlink != 1
            or info.st_size > 65536
        ):
            raise PermissionError
        key = None
        for line in source:
            if line.startswith(b"FAL_KEY="):
                if key is not None:
                    raise ValueError
                key = line[8:].removesuffix(b"\n")
        if (
            not re.fullmatch(rb"[A-Za-z0-9._:/+=-]{1,4096}", key or b"")
            or os.fstat(fd).st_ctime_ns != info.st_ctime_ns
        ):
            raise ValueError
        return key.decode("ascii")


def probe():
    try:
        key = read_key()
    except (OSError, ValueError):
        return "none", "configuration_unavailable"
    try:
        conn = http.client.HTTPSConnection("api.fal.ai", timeout=6)
        try:
            conn.request(
                "GET",
                "/v1/models/requests/by-endpoint?endpoint_id=fal-ai%2Fflux-2%2Flora&limit=1",
                headers={"Authorization": "Key " + key},
            )
            code = conn.getresponse().status
        finally:
            conn.close()
        return code, {200: "authenticated", 401: "rejected", 403: "forbidden"}.get(
            code, "unknown"
        )
    except (OSError, http.client.HTTPException, ValueError):
        return "none", "transport_error"


if __name__ == "__main__":
    if len(sys.argv) != 1:
        sys.exit(2)
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    os.environ.pop("SSLKEYLOGFILE", None)
    print(*probe())
