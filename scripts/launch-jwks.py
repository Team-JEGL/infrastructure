"""Derive the only two files served by client-jwks. Run before creating containers."""
import json
import os
from pathlib import Path
import re
import sys
import tempfile

PUBLIC = {"kty", "kid", "alg", "use", "n", "e"}
PRIVATE = {"d", "p", "q", "dp", "dq", "qi"}


def unique(pairs):
    if len(dict(pairs)) != len(pairs):
        raise ValueError("duplicate member")
    return dict(pairs)


def derive(raw):
    key = json.loads(raw, object_pairs_hook=unique)
    if not isinstance(key, dict) or set(key) != PUBLIC | PRIVATE:
        raise ValueError("unexpected key fields")
    if (key["kty"], key["alg"], key["use"]) != ("RSA", "RS256", "sig"):
        raise ValueError("unexpected key type")
    if not all(isinstance(v, str) and re.fullmatch(r"[A-Za-z0-9_-]+", v) for v in key.values()):
        raise ValueError("invalid key member")
    return json.dumps({"keys": [{k: key[k] for k in PUBLIC}]}, sort_keys=True).encode() + b"\n"


def publish(directory, write):
    for source, target in (("web-bff-signing", "web-bff"), ("auth-notification", "svc-auth-service")):
        data = derive((directory / (source + ".jwk")).read_bytes())
        path = directory / (target + ".jwks.json")
        if write:
            with tempfile.NamedTemporaryFile(dir=directory, delete=False) as out:
                out.write(data)
            os.chmod(out.name, 0o444)
            os.replace(out.name, path)
        # Compare the exact bytes served by nginx, including duplicate or trailing data.
        if path.is_symlink() or path.read_bytes() != data:
            raise ValueError("unexpected public file")


if __name__ == "__main__":
    try:
        mode, root = sys.argv[1:]
        if mode not in ("generate", "check"):
            raise ValueError()
        publish(Path(root), mode == "generate")
    except (ValueError, OSError, RecursionError):
        sys.exit("Client JWKS generation or verification failed")
