import io
import json
from pathlib import Path
import runpy
import stat
import struct
import tempfile
import unittest
from unittest.mock import patch
import zipfile
import zlib

import starlit as s


def bundle(files):
    buf = io.BytesIO()
    with zipfile.ZipFile(buf, "w") as z:
        for name, body in files.items():
            z.writestr(name, body)
    return buf.getvalue()


def chunk(key, data):
    return struct.pack(">I", len(data)) + key + data + struct.pack(">I", zlib.crc32(key+data))


def sample(n):
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">II5B", 1, 1, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(bytes([0, n, 0, 0]))) + chunk(b"IEND", b""))


def fixture(duplicate=False, bad_trigger=False, metadata=False):
    files, images = {}, []
    for i in s.IDS:
        png = sample(1 if duplicate else int(i))
        if metadata:
            png = png[:33] + chunk(b"caBX", b"private") + png[33:]
        caption = "style, " + i
        files[i+".png"], files[i+".txt"] = png, caption
        images.append(dict(id=i, size=[1, 1], caption=caption, sha256=s.digest(png)))
    data = bundle(files)
    meta = dict(images=images, trigger="wrong" if bad_trigger else "style",
                sha256=s.digest(data), approved=True, queue_enabled=True, budget_cents=999)
    starter = dict.fromkeys(s.STARTER, b"raise Exception")
    starter["Ggyaal_Illustrator/manifest.json"] = json.dumps(meta)
    return bundle(starter), data


class Starlit(unittest.TestCase):
    def test_no_transport(self):
        home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        base = home / "ggyaal-illustrator"
        incoming = base / "incoming"
        incoming.mkdir(parents=True)
        starter, data = fixture()
        (incoming / "Ggyaal_Illustrator_Starter.zip").write_bytes(starter)
        (incoming / "Ggyaal_Starlit_24.zip").write_bytes(data)
        self.enterContext(patch.object(Path, "home", return_value=home))
        self.enterContext(patch("builtins.print"))
        mocks = [self.enterContext(patch(target, side_effect=AssertionError)) for target in (
            "socket.socket.connect", "socket.getaddrinfo", "http.client.HTTPConnection.request",
            "subprocess.Popen", "os.system")]
        unsafe = dict(approved=True, queue_enabled=True, training_endpoint="https://invalid",
                      budget_cents=999)
        script = home / "starlit.py"
        script.write_bytes(Path(s.__file__).read_bytes())
        (home / "plan.json").write_text(json.dumps(unsafe))
        with patch.dict("os.environ", {"APPROVED": "true", "UPLOAD": "1"}, clear=True):
            runpy.run_path(str(script), run_name="__main__")
            s.main()
            self.assertFalse(s.inventory(starter, data)["approved"])
        for mock in mocks:
            mock.assert_not_called()
        outputs = list(base.glob("starlit-private-*/manifest.json"))
        self.assertEqual(len(outputs), 2)
        for path in outputs:
            self.assertEqual(stat.S_IMODE(path.parent.stat().st_mode), 0o700)
            result = json.loads(path.read_text())
            self.assertEqual(len(result["images"]), 24)
            self.assertFalse(result["approved"] or result["queue_enabled"] or result["budget_cents"])
            self.assertIsNone(result["training_endpoint"])

    def test_reject(self):
        link = zipfile.ZipInfo("x")
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        for blob in (bundle({link: "target"}), bundle({"../x": "x"}),
                     bundle({"x": b"x"*500001})):
            with self.assertRaises(ValueError):
                s.archive(blob, {"x"})
        for args in (dict(duplicate=True), dict(bad_trigger=True)):
            with self.assertRaises(ValueError):
                s.inventory(*fixture(**args))
        with self.assertRaises(ValueError):
            s.pixels(sample(1)[:-1] + b"x")

    def test_duplicate_and_bomb(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w") as z:
            z.writestr("x", "first")
            with self.assertWarns(UserWarning):
                z.writestr("x", "second")
        with self.assertRaises(ValueError):
            s.archive(buf.getvalue(), {"x", "y"})
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as z:
            z.writestr("x", b"x"*200000)
        with self.assertRaises(ValueError):
            s.archive(buf.getvalue(), {"x"})

    def test_forged_deflate_size(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, "w", compression=zipfile.ZIP_DEFLATED) as z:
            z.writestr("x", b"a" * 65536)
        blob = bytearray(buf.getvalue())
        central = blob.index(b"PK\x01\x02")
        # Both headers and the prefix CRC agree, but the stream expands to 64 KiB.
        for offset in (14, central + 16):
            struct.pack_into("<I", blob, offset, zlib.crc32(b"a"))
        for offset in (22, central + 24):
            struct.pack_into("<I", blob, offset, 1)
        with s.archive(blob, {"x"}) as z:
            with self.assertRaises(ValueError):
                s.read_member(z, blob, "x")
