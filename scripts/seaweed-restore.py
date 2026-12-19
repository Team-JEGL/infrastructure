"""Offline SeaweedFS migration rehearsal on disposable Docker volumes."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import signal
import subprocess
import tempfile
import time
from contextlib import ExitStack

OLD = "chrislusf/seaweedfs:4.57@sha256:ac75168c58bd25cb9a01ae7e41647373c53a20894ed5696f3aa2d17f12a29e6f"
NEW = "chrislusf/seaweedfs:4.58@sha256:f26673b1a6c7545d8b68f70513ebe07b71d2c5d1173357039e5b679bcb5ea168"
BUCKETS = ("user-service", "notification-service")
NAME = "restore-" + secrets.token_hex(8)
KEYS = {b: (secrets.token_hex(10), secrets.token_hex(20)) for b in BUCKETS}


def docker(*args):
    return subprocess.check_output(["docker", *args], text=True, timeout=90).strip()


def s3(owner, operation, *args, bucket=None, error=None):
    key, secret = KEYS[owner]
    env = dict(PATH=os.environ["PATH"], AWS_ACCESS_KEY_ID=key, AWS_SECRET_ACCESS_KEY=secret,
               AWS_REGION="us-east-1", AWS_CONFIG_FILE="/dev/null", AWS_MAX_ATTEMPTS="1",
               AWS_SHARED_CREDENTIALS_FILE="/dev/null", AWS_EC2_METADATA_DISABLED="true",
               AWS_REQUEST_CHECKSUM_CALCULATION="when_required",
               AWS_RESPONSE_CHECKSUM_VALIDATION="when_required")
    result = subprocess.run(["aws", "--endpoint-url", endpoint, "s3api", operation,
                             "--bucket", bucket or owner, *args],
                            env=env, capture_output=True, text=True, timeout=30)
    if error:
        if result.returncode and f"({error})" in result.stderr:
            return
        raise RuntimeError(f"{owner} {operation} expected {error}: {result.stderr}")
    result.check_returncode()
    return json.loads(result.stdout or "{}")


def seed(bucket):
    plain = Path("plain")
    plain.write_bytes((bucket + "\n").encode())
    s3(bucket, "put-object", "--key", "plain", "--body", plain)
    key = ["--key", "multipart"]
    upload = s3(bucket, "create-multipart-upload", *key)
    key += ["--upload-id", upload["UploadId"]]
    data = b""
    parts = []
    for number, size in enumerate((5 * 1024**2, 8192), 1):
        part = os.urandom(size)
        data += part
        Path("part").write_bytes(part)
        response = s3(bucket, "upload-part", *key, "--part-number", str(number), "--body", "part")
        parts.append(dict(PartNumber=number, ETag=response["ETag"]))
    s3(bucket, "complete-multipart-upload", *key, "--multipart-upload", json.dumps(dict(Parts=parts)))
    return {"plain": plain.read_bytes(), "multipart": data}


def verify(stage, bucket, expected):
    other = next(b for b in BUCKETS if b != bucket)
    listing = s3(bucket, "list-objects-v2")
    sizes = {obj["Key"]: obj["Size"] for obj in listing.get("Contents", [])}
    print(stage, bucket, sizes)
    if sizes != {k: len(v) for k, v in expected.items()}:
        raise RuntimeError("inventory mismatch")
    for key, data in expected.items():
        check_bytes(bucket, key, data)
    for op, args in [("list-objects-v2", []), ("get-object", ["--key", "plain", "foreign"]),
                     ("put-object", ["--key", "forbidden", "--body", "plain"]),
                     ("delete-object", ["--key", "plain"])]:
        s3(bucket, op, *args, bucket=other, error="AccessDenied")
    if stage == "restore":
        s3(bucket, "get-object", "--key", "upgrade", "missing", error="NoSuchKey")
        print(bucket, "upgrade object absent")
    probe = os.urandom(64)
    Path("probe").write_bytes(probe)
    s3(bucket, "put-object", "--key", stage, "--body", "probe")
    check_bytes(bucket, stage, probe)
    if stage != "upgrade":
        s3(bucket, "delete-object", "--key", stage)
        s3(bucket, "get-object", "--key", stage, "missing", error="NoSuchKey")
    print(stage, bucket, "read/write OK, cross-bucket list/get/put/delete denied")


def check_bytes(bucket, key, data):
    s3(bucket, "get-object", "--key", key, "download")
    digest = hashlib.sha256(Path("download").read_bytes()).hexdigest()
    print(bucket, key, digest)
    if digest != hashlib.sha256(data).hexdigest():
        raise RuntimeError("SHA256 mismatch")


def phase(stage, image, expected):
    global endpoint
    print(stage, image)
    docker("run", "-d", "--name", NAME, "--network", NAME, "-p", "127.0.0.1::8333",
           "-v", f"{NAME}-{stage}:/data", "-v", f"{Path('config').resolve()}:/config.json:ro",
           image, "mini", "-dir=/data", "-s3.config=/config.json", "-s3.autoCreateBucket=false",
           "-s3.iam=false", "-bucket=" + ",".join(BUCKETS), "-admin.ui=false", "-webdav=false")
    try:
        endpoint = "http://" + docker("port", NAME, "8333/tcp")
        for _ in range(60):
            if not subprocess.call(["curl", "-fs", "--max-time", "2", "-o", "/dev/null",
                                    endpoint + "/readyz"]):
                break
            time.sleep(1)
        else:
            raise RuntimeError("readiness timeout")
        for bucket in BUCKETS:
            if stage == "baseline":
                expected[bucket] = seed(bucket)
            verify(stage, bucket, expected[bucket])
        docker("stop", "-t", "30", NAME)
        code = docker("inspect", "-f", "{{.State.ExitCode}}", NAME)
        print(stage, "stop exit", code)
        if code != "0":
            raise RuntimeError("unclean shutdown")
    finally:
        docker("rm", "-fv", NAME)


def copy_data(source, target):
    # Copy the directory itself to retain the root mode and numeric ownership.
    docker("run", "--rm", "--network", "none", "--entrypoint", "sh",
           "-v", f"{NAME}-{source}:/src:ro", "-v", f"{NAME}-{target}:/dst", OLD,
           "-ec", """set -o pipefail
           test -z "$(ls -A /dst)"
           cd /src
           tar cf - . | tar xpf - -C /dst
           manifest() {
             cd "$1"
             find . -exec stat -c '%n %u %g %a' {} \\; | sort
             find . -type f -exec sha256sum {} \\; | sort
           }
           manifest /src >/tmp/before
           manifest /dst >/tmp/after
           diff /tmp/before /tmp/after""")
    print(source, "->", target, "offline copy verified (paths, uid/gid, modes, SHA256)")


def main():
    identities = [dict(name=b, credentials=[dict(accessKey=k, secretKey=s)],
                       actions=[a + ":" + b for a in ("Read", "Write", "List")])
                  for b, (k, s) in KEYS.items()]
    Path("config").write_text(json.dumps(dict(identities=identities)))
    with ExitStack() as cleanup:
        docker("network", "create", NAME)
        cleanup.callback(docker, "network", "rm", NAME)
        for role in ("baseline", "backup", "upgrade", "restore"):
            volume = docker("volume", "create", NAME + "-" + role)
            cleanup.callback(docker, "volume", "rm", volume)
        expected = {}
        phase("baseline", OLD, expected)
        copy_data("baseline", "backup")
        for role, image in (("upgrade", NEW), ("restore", OLD)):
            copy_data("backup", role)
            phase(role, image, expected)
    print("Removed test volumes and network")


if __name__ == "__main__":
    signal.signal(signal.SIGTERM, lambda *_: exit(124))
    with tempfile.TemporaryDirectory() as work:
        os.chdir(work)
        main()
