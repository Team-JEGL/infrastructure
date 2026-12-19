"""Real command dispatch, operator prompts, descriptor passing and per-send permits."""
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import socket
import struct
import tempfile
import unittest
from unittest.mock import patch

import admin
import manual
import test_training


class Manual(unittest.TestCase):
    def setUp(self):
        # Reuse the synthetic transport and private ledger, never a provider.
        test_training.Integration.setUp(self)
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        base = root / "installed"
        base.mkdir()
        self.enterContext(patch.multiple(admin, BASE=base, RUN=root/"run"))
        self.enterContext(patch("admin.validate"))
        self.enterContext(patch("admin.identity", return_value=(os.getuid(), os.getgid())))
        self.enterContext(patch("admin.prop", side_effect=lambda unit, name:
                                str(os.getpid()) if name == "MainPID" else "inactive"))
        self.enterContext(patch("sys.stdin.isatty", return_value=True))
        self.enterContext(patch("sys.stdout.isatty", return_value=True))
        self.enterContext(patch("socket.getaddrinfo", side_effect=AssertionError))
        self.enterContext(patch("builtins.input", side_effect=self.answer))
        self.enterContext(patch("getpass.getpass", side_effect=self.secret))
        self.enterContext(patch("manual.inputs", side_effect=self.files))
        self.enterContext(patch("manual.host_check"))
        self.enterContext(patch("manual.os.geteuid", return_value=1001))
        self.enterContext(patch("manual.os.umask"))
        original = socket.socket.getsockopt

        def credentials(sock, *args):
            if sock.getpeername():
                return struct.pack("3i", os.getpid(), 0, 0)
            return original(sock, *args)

        self.enterContext(patch("socket.socket.getsockopt", credentials))
        self.pool = self.enterContext(ThreadPoolExecutor(max_workers=1))
        self.enterContext(patch("manual.subprocess.Popen", side_effect=self.start))
        self.price = "6.40"
        self.approved = False

    fake = test_training.Integration.fake

    def answer(self, prompt):
        if "total USD" in prompt:
            return self.price
        if "Separate paid" in prompt and not self.approved:
            return ""
        return prompt.split("[")[-1][:8]

    def secret(self, prompt):
        for name, sha in zip(manual.FILES, self.hashes):
            if prompt.startswith(name):
                return sha
        return dict(R2_ACCOUNT_ID="a"*32, R2_BUCKET="test",
                    R2_ACCESS_KEY_ID="dummy", R2_SECRET_ACCESS_KEY="dummy",
                    FAL_KEY="dummy")[prompt.split(":")[0]]

    def files(self, stack):
        result = []
        for data in (self.starter, self.data, self.copy):
            file = stack.enter_context(tempfile.TemporaryFile())
            file.write(data)
            file.seek(0)
            result.append(file.fileno())
        return result

    def start(self, command, **kwargs):
        self.assertNotIn("dummy", " ".join(command))
        self.assertIn("--property=User=ggill", command)
        self.assertIn("--property=ProtectHome=yes", command)
        self.assertTrue(Path(command[-2]).is_file())
        future = self.pool.submit(manual.main, command[-1:])

        class Process:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                future.result(timeout=5)

            def wait(self, timeout):
                future.result(timeout=5)
                return 0

            def poll(self):
                return 0 if future.done() else None

            def terminate(self):
                pass

        return Process()

    def test_end_to_end(self):
        manual.main(["upload"])
        manual.main(["train"])
        with self.assertRaises(ValueError):
            manual.main(["train"])
        manual.main(["archive"])
        with self.assertRaises(ValueError):
            manual.main(["generate"])
        self.assertEqual(len(self.posts), 1)
        with self.assertRaises(ValueError):
            manual.main(["generate", "--generation-approved"])
        self.approved = True
        manual.main(["generate", "--generation-approved"])
        manual.main(["preview"])
        self.assertEqual(len(self.posts), 2)
        self.assertEqual(len(self.objects), 4)
        self.assertFalse(list(admin.BASE.iterdir()))

    def test_wrong_hash(self):
        self.hashes.reverse()
        with self.assertRaises(ValueError):
            manual.main(["upload"])
        self.send.assert_not_called()

    def test_price_and_timeout(self):
        manual.main(["upload"])
        self.price = "6.41"
        with self.assertRaises(ValueError):
            manual.main(["train"])
        self.price = "6.40"
        self.send.side_effect = TimeoutError
        with self.assertRaises(TimeoutError):
            manual.main(["train"])
        count = self.send.call_count
        with self.assertRaises(ValueError):
            manual.main(["train"])
        self.assertEqual(self.send.call_count, count)

    def test_wrong_service(self):
        with patch("admin.prop", side_effect=lambda u, n: "0" if n == "MainPID" else "inactive"):
            with self.assertRaises((ValueError, ConnectionError)):
                manual.main(["upload"])
        self.send.assert_not_called()

    def test_pending_then_archive(self):
        manual.main(["upload"])
        manual.main(["train"])
        self.send.side_effect = [b'{"status":"IN_QUEUE","request_id":"id-1"}']
        with self.assertRaises(manual.Pending):
            manual.main(["archive"])
        self.send.side_effect = self.fake
        manual.main(["archive"])
        self.assertEqual(len(self.posts), 1)

    def test_stale_quote(self):
        manual.main(["upload"])
        with patch("manual.monotonic", side_effect=[0, 121]):
            with self.assertRaises(ValueError):
                manual.main(["train"])
        self.assertFalse(self.posts)
