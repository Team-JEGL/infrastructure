"""Offline integration of the real local handshake with a synthetic HTTPS transport."""
import hashlib
import json
import os
from pathlib import Path
import secrets
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch

import admin
import verify
from test_checks import ENV


class Boundary(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        base = root / "base"
        self.stage = root / ".ggill-stage-abcdefgh"
        self.stage.mkdir(mode=0o755)
        base.symlink_to(self.stage)
        self.state = self.stage / "state"
        self.state.mkdir(mode=0o700)
        self.ledger = self.state / "ledger"
        self.ledger.mkdir(mode=0o700)
        self.pending = self.state / "pending.json"
        self.enterContext(patch.multiple(admin, BASE=base, ROOT=(os.getuid(), os.getgid())))
        self.enterContext(patch.dict(os.environ, ENV, clear=True))
        self.enterContext(patch("socket.getaddrinfo", side_effect=AssertionError))
        self.client = self.enterContext(patch("http.client.HTTPSConnection")).return_value
        self.scope = hashlib.sha256((ENV["R2_ACCOUNT_ID"] + "/synthetic").encode()).hexdigest()
        self.enterContext(patch("admin.prop", return_value=str(os.getpid())))
        self.addCleanup(self.no_delete)

    def no_delete(self):
        self.assertFalse(any(c.args[0] == "DELETE" for c in self.client.request.call_args_list))

    def session(self, mode, statuses, changed=False):
        nonce = secrets.token_hex(32)
        os.environ["GGILL_SESSION"] = nonce
        original = socket.socket.getsockopt
        # Only the simulated administrator's UID is mapped to root in the client.
        def credentials(sock, *args):
            if sock.getpeername() == b"\0ggill-" + nonce.encode():
                return struct.pack("3i", os.getpid(), 0, 0)
            return original(sock, *args)

        def start(*args):
            if not verify.r2(mode == "recover"):
                raise RuntimeError

        def respond():
            value = next(results)
            if isinstance(value, BaseException):
                raise value
            data = b"x"*32 if changed else b"z"*32
            return Mock(status=value, read=Mock(return_value=data))

        results = iter(statuses)
        self.client.getresponse.side_effect = respond
        with (patch("admin.run", side_effect=start),
              patch("socket.socket.getsockopt", credentials),
              patch("secrets.token_bytes", side_effect=lambda n: b"z"*n)):
            admin.authorize(mode, admin.UNITS[mode], os.getuid(), os.getgid(), nonce, self.scope)

    def test_normal_and_replay(self):
        self.session("r2", [200, 200, 200, 403])
        token = json.loads(self.pending.read_bytes())["id"]
        self.assertTrue((self.ledger / (token + ".ack")).exists())
        self.session("recover", [200])
        self.assertEqual(self.client.request.call_count, 5)
        for action in ("recover", "r2"):
            with self.assertRaises(FileExistsError if action == "recover" else RuntimeError):
                self.session(action, [])
        self.assertEqual(self.client.request.call_count, 5)

    def test_interrupted_put_and_replaced_object(self):
        with self.assertRaises(RuntimeError):
            self.session("r2", [TimeoutError()])
        self.assertFalse(list(self.ledger.glob("*.ack")))
        with self.assertRaises(RuntimeError):
            self.session("recover", [200], changed=True)
        self.assertEqual(self.client.request.call_count, 2)

    def test_lost_response_read_only_match(self):
        with self.assertRaises(RuntimeError):
            self.session("r2", [TimeoutError()])
        self.session("recover", [200])
        self.assertEqual(self.client.request.call_count, 2)

    def test_tampering_and_foreign_scope(self):
        original = admin.issue("r2", self.scope)
        data = self.pending.read_bytes()
        for key, value in (("sha256", "0"*64), ("id", "1"*48), ("scope", "2"*64)):
            self.pending.write_text(json.dumps({**json.loads(data), key: value}))
            with self.assertRaises((OSError, RuntimeError)):
                self.session("recover", [])
        self.pending.write_bytes(data)
        (self.ledger / original["id"]).write_bytes(b"forged")
        with self.assertRaises(RuntimeError):
            self.session("recover", [])
        self.client.request.assert_not_called()

    def test_archived_record_cannot_be_reactivated(self):
        ticket = admin.issue("r2", self.scope)
        archived = self.ledger / (ticket["id"] + ".closed")
        self.pending.rename(archived)
        admin.save(self.pending, archived.read_bytes())
        with self.assertRaises(RuntimeError):
            self.session("recover", [])
        self.client.request.assert_not_called()

    def test_state_metadata(self):
        admin.issue("r2", self.scope)
        for path in (self.stage, self.state, self.ledger, self.pending, next(self.ledger.iterdir())):
            actual = path.lstat()
            for index, value in ((0, actual.st_mode | 0o002), (4, actual.st_uid + 1),
                                 (5, actual.st_gid + 1), (0, stat.S_IFLNK | 0o777)):
                fields = list(actual)
                fields[index] = value
                original = Path.lstat
                with patch.object(Path, "lstat", lambda p: os.stat_result(fields)
                                  if p == path else original(p)), self.assertRaises(RuntimeError):
                    admin.issue("recover", self.scope)
        os.link(self.pending, self.state / "alias")
        with self.assertRaises(RuntimeError):
            admin.issue("recover", self.scope)
        self.client.request.assert_not_called()

    def test_wrong_service_pid(self):
        with patch("admin.prop", return_value="0"), self.assertRaises(RuntimeError):
            self.session("r2", [])
        self.assertFalse(self.pending.exists())
        self.client.request.assert_not_called()

    def test_dead_admin_and_stale_environment(self):
        # A real abstract listener exits without cleanup. Its address cannot authorize a retry.
        nonce = secrets.token_hex(32)
        program = """
import os, socket, sys
s = socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET)
s.bind('\\0ggill-' + sys.argv[1])
s.listen()
os._exit(71)
"""
        child = subprocess.run([sys.executable, "-IB", "-c", program, nonce],
                               capture_output=True, timeout=5)
        self.assertEqual(child.returncode, 71)
        os.environ["GGILL_SESSION"] = nonce
        for recover in (True, False):
            with self.assertRaises(ConnectionRefusedError):
                verify.r2(recover)
        self.client.request.assert_not_called()
