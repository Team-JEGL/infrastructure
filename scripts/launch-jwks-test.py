import json
from pathlib import Path
import subprocess
import sys
import tempfile

with tempfile.TemporaryDirectory() as directory:
    root = Path(directory)
    key = dict.fromkeys("n e d p q dp dq qi kid".split(), "fixture")
    key.update(kty="RSA", alg="RS256", use="sig")
    raw = json.dumps(key)
    source = root / "auth-notification.jwk"
    source.write_text(raw)
    (root / "web-bff-signing.jwk").write_text(raw)

    def run(mode, success):
        result = subprocess.run([sys.executable, "scripts/launch-jwks.py", mode, directory],
                                capture_output=True, timeout=5)
        assert (result.returncode == 0) == success and b"fixture" not in result.stderr

    run("generate", True)
    run("check", True)
    public = root / "svc-auth-service.jwks.json"
    clean = public.read_text()
    public.chmod(0o600)
    assert set(json.loads(clean)["keys"][0]) == set("kty kid alg use n e".split())
    for bad in ('{"keys":[{"d":"private"}],' + clean[1:], clean.replace('"n":', '"d":"private","n":'), clean + "{"):
        public.write_text(bad)
        run("check", False)
    public.write_text(clean)
    for bad in ('{"d":"other",' + raw[1:], "{", raw + raw):
        source.write_text(bad)
        run("generate", False)
        assert public.read_text() == clean
