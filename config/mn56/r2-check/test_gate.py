import contextlib
import hashlib
import io
import threading
import unittest
from dataclasses import replace
from unittest.mock import Mock

from gate import Gate, Snapshot, Verified
import tempfile
from pathlib import Path
from offline import MockWire
from test_once import provision


class Tests(unittest.TestCase):
    def setUp(self):
        self.now = 0
        self.target = Snapshot("a"*32, "private-bucket", "fake-access", "fake-secret")
        self.read = Mock(return_value=self.target)
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "probe.db"
        provision(self.path)
        self.wire = MockWire()
        self.head = Mock(wraps=self.wire.sendall)
        self.wire.sendall = self.head
        self.verify = Mock(side_effect=lambda c, p: Verified("owner", c) if p == ("owner", c) else None)
        digest = hashlib.sha256(("a"*32 + "/private-bucket").encode()).hexdigest()
        self.g = Gate(digest, self.verify, self.read, self.path, self.wire, lambda: self.now)
        self.first = ("owner", self.g.challenge())

    def stage(self):
        self.assertEqual(self.g.approve(self.first), "confirm_target")
        self.head.assert_not_called()
        return ("owner", self.g.challenge())

    def test_no_admin(self):
        self.assertEqual(self.g.approve(("service", self.first[1])), "denied")
        self.read.assert_not_called()

    def test_expiry(self):
        self.now = 60
        self.assertEqual(self.g.approve(self.first), "denied")
        self.read.assert_not_called()

    def test_second_expiry(self):
        proof = self.stage()
        self.now = 60
        self.assertEqual(self.g.approve(proof), "denied")
        self.head.assert_not_called()

    def test_replay(self):
        self.stage()
        self.assertEqual(self.g.approve(self.first), "denied")
        self.head.assert_not_called()

    def test_changed_target(self):
        self.read.return_value = replace(self.target, bucket="another")
        self.assertEqual(self.g.approve(self.first), "denied")
        self.assertIsNone(self.g.challenge())

    def test_wrong_digest(self):
        owner, c = self.stage()
        self.assertEqual(self.g.approve((owner, replace(c, fingerprint="0"*64))), "denied")
        self.head.assert_not_called()

    def test_same_admin(self):
        _, c = self.stage()
        self.verify.side_effect = lambda *_: Verified("different", c)
        self.assertEqual(self.g.approve(c), "denied")
        self.head.assert_not_called()

    def test_no_verifier(self):
        self.g._verify = None
        self.assertEqual(self.g.approve(self.first), "unknown")
        self.read.assert_not_called()

    def test_bound_context(self):
        _, first = self.first
        _, second = self.stage()
        self.assertEqual(first.transaction, second.transaction)
        self.assertEqual(first.expires_at, second.expires_at)
        self.assertEqual(first.fingerprint, second.fingerprint)
        self.assertNotEqual(first.action, second.action)
        self.assertNotEqual(first.nonce, second.nonce)
        self.verify.side_effect = lambda *_: Verified("owner", first)
        self.assertEqual(self.g.approve(second), "denied")
        self.head.assert_not_called()

    def test_expired_during_verification(self):
        _, c = self.stage()
        def delayed(*args):
            self.now = 60
            return Verified("owner", c)
        self.verify.side_effect = delayed
        self.assertEqual(self.g.approve(c), "denied")
        self.head.assert_not_called()

    def test_once(self):
        proof = self.stage()
        self.read.return_value = replace(self.target, bucket="another")
        self.assertEqual(self.g.approve(proof), "reachable")
        self.assertEqual(self.g.approve(proof), "denied")
        self.read.assert_called_once_with()
        self.head.assert_called_once()

    def test_concurrent(self):
        entered, release = threading.Event(), threading.Event()
        def slow(*args, **kwargs):
            entered.set()
            release.wait(2)
            return 200
        self.head.side_effect = slow
        proof = self.stage()
        thread = threading.Thread(target=self.g.approve, args=(proof,))
        thread.start()
        self.assertTrue(entered.wait(1))
        self.assertEqual(self.g.approve(proof), "denied")
        release.set()
        thread.join(3)
        self.head.assert_called_once()

    def test_redaction(self):
        out = io.StringIO()
        with contextlib.redirect_stdout(out), contextlib.redirect_stderr(out):
            proof = self.stage()
            self.head.side_effect = RuntimeError("fake-secret")
            self.assertEqual(self.g.approve(proof), "unknown")
            self.assertEqual(self.g.approve(proof), "denied")
        self.assertEqual(out.getvalue(), "")
        for value in vars_snapshot(self.target):
            self.assertNotIn(value, repr((proof, self.target)))


def vars_snapshot(snapshot):
    return snapshot.account, snapshot.bucket, snapshot.access, snapshot.secret
