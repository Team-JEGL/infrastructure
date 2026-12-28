"""CI-only faults at subprocess and S3 boundaries. Run the unmodified CLI."""
import os
from pathlib import Path
import runpy
import signal
import subprocess
import sys
from unittest.mock import patch

from botocore.client import BaseClient

fault = sys.argv.pop(1)
real_run = subprocess.run
real_call = BaseClient._make_api_call
read_text = Path.read_text


def command(cmd, **options):
    if "pg_dump" in cmd and cmd[-1] == "user_db":
        if fault == "term":
            os.kill(os.getpid(), signal.SIGTERM)
        if fault == "mid-dump":
            options["stdout"].write(b"partial")
            raise subprocess.CalledProcessError(42, cmd)
        if fault == "bad-dump":
            options["stdout"].write(b"invalid")
            return subprocess.CompletedProcess(cmd, 0)
    result = real_run(cmd, **options)
    if fault == "row-count" and "pg_restore" in cmd and "--create" in cmd:
        real_run(cmd[:cmd.index("pg_restore")] + [
            "psql", "-X", "-U", "postgres", "-d", "auth_db", "-c",
            "INSERT INTO sample VALUES (99)"], check=True)
    return result


def request(client, operation, params):
    receipt = params.get("Key", "").startswith("receipts/")
    if operation == "PutObject":
        assert params.get("IfNoneMatch") == "*"
        if receipt and fault == "receipt-upload":
            raise OSError
    response = real_call(client, operation, params)
    if operation == "GetObject":
        if fault == "readback" and not receipt:
            response["ContentLength"] += 1
        if fault == "receipt-readback" and receipt:
            response["Body"].read(1)
    return response


def read(path, *args, **kwargs):
    if path == Path("/proc/swaps") and fault == "swap":
        return "header\nactive\n"
    return read_text(path, *args, **kwargs)


with patch.object(subprocess, "run", command), patch.object(BaseClient, "_make_api_call", request), \
        patch.object(Path, "read_text", read):
    runpy.run_path("scripts/postgres-offsite.py", run_name="__main__")
