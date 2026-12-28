#!/usr/bin/env python3
"""Encrypted launch backups. Only paths and a trusted receipt are CLI inputs."""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess as sp
import sys
import tempfile
import uuid
import zipfile
from datetime import datetime, timezone
from urllib.parse import urlsplit

import boto3
from botocore.config import Config

DATABASES = ("auth_db", "user_db", "notification_db")
PSQL = ["psql", "-XqAt", "-v", "ON_ERROR_STOP=1", "-U", "postgres", "-d"]
COUNTS = r"""
SELECT format('SELECT json_build_array(%L,%L,count(*)) FROM ONLY %I.%I',
              nspname,relname,nspname,relname)
FROM pg_class JOIN pg_namespace ON pg_namespace.oid=relnamespace
WHERE relkind='r' AND nspname !~ '^pg_' AND nspname <> 'information_schema'
ORDER BY nspname COLLATE "C", relname COLLATE "C"
\gexec
"""


def require(ok):
    if not ok:
        raise ValueError("validation failed")


def run(cmd, **kwargs):
    kwargs.setdefault("stdout", sp.PIPE)
    tool = cmd[len(pg)] if cmd[:len(pg)] == pg else cmd[0]
    try:
        return sp.run(cmd, check=True, stderr=sp.DEVNULL, **kwargs).stdout
    except sp.CalledProcessError as error:
        raise sp.CalledProcessError(error.returncode, tool) from None
    except OSError:
        raise sp.CalledProcessError(127, tool) from None


def sql(db, query):
    return run(pg + PSQL + [db], input=query.encode()).decode().strip()


def dump(db, package):
    # Keep the exporting transaction alive through both pg_dump and count(*).
    with sp.Popen(pg + PSQL + [db], stdin=sp.PIPE, stdout=sp.PIPE,
                  stderr=sp.DEVNULL, text=True) as session:
        try:
            session.stdin.write("BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;\n"
                                "SELECT pg_export_snapshot();\n")
            session.stdin.flush()
            snapshot = session.stdout.readline().strip()
            if not snapshot:
                raise sp.CalledProcessError(session.wait() or 1, "psql")
            require(re.fullmatch("[0-9A-Fa-f-]+", snapshot))
            with tempfile.TemporaryFile(dir="/dev/shm") as output:
                run(pg + ["pg_dump", "-U", "postgres", "-Fc", "--snapshot", snapshot,
                          "-d", db], stdout=output, stdin=sp.DEVNULL)
                output.seek(0)
                run(pg + ["pg_restore", "--exit-on-error", "--file=/dev/null"],
                    stdin=output, stdout=sp.DEVNULL)
                output.seek(0)
                with package.open(db, "w", force_zip64=True) as entry:
                    shutil.copyfileobj(output, entry)
            rows, _ = session.communicate(COUNTS + "COMMIT;\n")
            if session.returncode:
                raise sp.CalledProcessError(session.returncode, "psql")
            return rows.strip()
        finally:
            if session.poll() is None:
                session.kill()


def digest(path):
    with path.open("rb") as data:
        return hashlib.file_digest(data, "sha256").hexdigest()


def download(path, key, size, checksum):
    response = client.get_object(Bucket=bucket, Key=key)
    with response["Body"] as stream, path.open("wb") as output:
        require(response["ContentLength"] == size)
        shutil.copyfileobj(stream, output)
    require(path.stat().st_size == size and digest(path) == checksum)


def backup(folder):
    started = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%SZ")
    roles = run(pg + ["pg_dumpall", "-U", "postgres", "--roles-only",
                      "--no-role-passwords"], stdin=sp.DEVNULL)
    # The isolated destination already has its own bootstrap administrator.
    require(roles.count(b"\nCREATE ROLE postgres;\n") == 1)
    roles = re.sub(rb"^(?:CREATE|ALTER) ROLE postgres[ ;].*$", b"", roles, flags=re.M)
    cipher = folder / "cipher"
    with tempfile.TemporaryFile(dir="/dev/shm") as archive:
        with zipfile.ZipFile(archive, "w") as package:
            package.writestr("roles.sql", roles)
            rows = {db: dump(db, package) for db in DATABASES}
            package.writestr("rows.json", json.dumps(rows))
        archive.seek(0)
        run(["age", "-R", args.key, "-o", cipher], stdin=archive)
    checksum = digest(cipher)
    size = cipher.stat().st_size
    key = f"{started}-{uuid.uuid4().hex}-{checksum}.age"
    global stage
    stage = "upload"
    with cipher.open("rb") as data:
        client.put_object(Bucket=bucket, Key=key, Body=data, IfNoneMatch="*")
    stage = "readback"
    cipher.unlink()
    download(cipher, key, size, checksum)
    receipt = dict(key=key, size=size, sha256=checksum,
                   verified=datetime.now(timezone.utc).isoformat())
    payload = json.dumps(receipt).encode()
    remote = receipt_name(key)
    stage = "receipt upload"
    client.put_object(Bucket=bucket, Key=remote, Body=payload, IfNoneMatch="*")
    stage = "receipt readback"
    require(read_receipt(remote) == payload)
    stage = "local receipt"
    with tempfile.NamedTemporaryFile(dir=args.receipt.parent, delete=False) as output:
        pending = Path(output.name)
        try:
            output.write(payload)
            output.flush()
            os.fsync(output.fileno())
            pending.replace(args.receipt)
        finally:
            pending.unlink(missing_ok=True)


def receipt_name(key):
    return f"receipts/{key[:8]}/{key}.json"


def read_receipt(name):
    with client.get_object(Bucket=bucket, Key=name)["Body"] as stream:
        payload = stream.read(4097)
    require(len(payload) <= 4096)
    return payload


def recover_receipt():
    # Prefer server timestamps. A writer can choose an arbitrary filename.
    selector = str(args.key)
    require(selector == "latest" or re.fullmatch(r"\d{8}", selector))
    prefix = "receipts/" if selector == "latest" else f"receipts/{selector}/"
    pages = client.get_paginator("list_objects_v2").paginate(Bucket=bucket, Prefix=prefix)
    candidates = (item for page in pages for item in page.get("Contents", [])
                  if item["Key"].endswith(".age.json"))
    newest = max(candidates, key=lambda item: (item["LastModified"], item["Key"]))
    payload = read_receipt(newest["Key"])
    receipt = json.loads(payload)
    validate_receipt(receipt)
    require(receipt_name(receipt["key"]) == newest["Key"])
    with args.receipt.open("xb") as output:
        output.write(payload)
    print("Receipt uploaded UTC", newest["LastModified"].isoformat())


def validate_receipt(receipt):
    key, checksum = receipt["key"], receipt["sha256"]
    require(re.fullmatch(r"\d{8}T\d{6}Z-[0-9a-f]{32}-[0-9a-f]{64}\.age", key))
    require(key.endswith("-" + checksum + ".age") and receipt["size"] > 0)


def restore(folder):
    global stage
    receipt = json.loads(args.receipt.read_text())
    validate_receipt(receipt)
    cipher = folder / "cipher"
    download(cipher, receipt["key"], receipt["size"], receipt["sha256"])
    stage = "decrypt"
    with tempfile.TemporaryFile(dir="/dev/shm") as archive:
        run(["age", "-d", "-i", args.key, cipher], stdout=archive, stdin=sp.DEVNULL)
        with zipfile.ZipFile(archive) as package:
            names = [*DATABASES, "roles.sql", "rows.json"]
            require(sorted(package.namelist()) == sorted(names))
            require(package.testzip() is None)
            restore_package(package)


def restore_package(package):
    global stage
    rows = json.loads(package.read("rows.json"))
    require(set(rows) == set(DATABASES))
    stage = "target preflight"
    require(sql("postgres", """
        SELECT NOT EXISTS (SELECT FROM pg_database WHERE datname NOT IN
          ('postgres','template0','template1')) AND NOT EXISTS
          (SELECT FROM pg_roles WHERE rolname <> 'postgres' AND rolname !~ '^pg_');
    """) == "t")
    stage = "roles"
    sql("postgres", "REVOKE CONNECT ON DATABASE postgres, template0, template1 FROM PUBLIC;\n"
        + package.read("roles.sql").decode())
    for db in DATABASES:
        stage = "restore " + db
        with tempfile.TemporaryFile(dir="/dev/shm") as data:
            with package.open(db) as entry:
                shutil.copyfileobj(entry, data)
            data.seek(0)
            run(pg + ["pg_restore", "--exit-on-error", "--create", "-U", "postgres",
                      "-d", "postgres"], stdin=data)
        stage = "row counts " + db
        require(sql(db, COUNTS) == rows[db])


def main():
    global pg, client, bucket, args, stage
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=["backup", "restore", "receipt"])
    for name in ("config", "key", "receipt"):
        parser.add_argument(name, type=Path)
    parser.add_argument("compose", nargs=argparse.REMAINDER)
    args = parser.parse_args()
    pg = ["docker", "compose", *args.compose, "exec", "-T", "--user", "postgres", "postgres"]
    require(not args.config.stat().st_mode & 0o077)
    if args.action == "restore":
        stage = "swap check"
        require(len(Path("/proc/swaps").read_text().splitlines()) == 1)
        stage = "identity permissions"
        require(not args.key.stat().st_mode & 0o077)
    cfg = json.loads(args.config.read_text())
    url = urlsplit(cfg["endpoint"])
    require(url.scheme == "https" or (url.scheme == "http" and url.hostname == "127.0.0.1"))
    bucket = cfg["bucket"]
    client = boto3.client("s3", endpoint_url=cfg["endpoint"], region_name="auto",
                          aws_access_key_id=cfg["access"], aws_secret_access_key=cfg["secret"],
                          config=Config(signature_version="s3v4", s3={"addressing_style": "path"},
                                        request_checksum_calculation="when_required"))
    if args.action == "receipt":
        stage = "receipt lookup"
        return recover_receipt()
    require(run(["stat", "-f", "-c", "%T", "/dev/shm"]).strip() == b"tmpfs")
    stage = "dump" if args.action == "backup" else "download"
    with tempfile.TemporaryDirectory(dir="/dev/shm", prefix="pg-offsite-") as work:
        (backup if args.action == "backup" else restore)(Path(work))


if __name__ == "__main__":
    os.umask(0o077)
    signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
    stage = "setup"
    try:
        main()
    except sp.CalledProcessError as error:
        print(f"{error.cmd} exit={error.returncode}", file=sys.stderr)
        sys.exit("PostgreSQL offsite failed at " + stage)
    except Exception:
        sys.exit("PostgreSQL offsite failed at " + stage)
    print("PostgreSQL offsite verified")
