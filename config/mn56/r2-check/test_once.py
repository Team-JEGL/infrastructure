import multiprocessing
import os
import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import patch

from gate import Gate, Snapshot, Verified
from offline import MockWire

TARGET = Snapshot("a"*32, "private-bucket", "fake-access", "fake-secret")


def provision(path):
    with closing(sqlite3.connect(path)) as db:
        db.execute("""CREATE TABLE probe (
            id INTEGER PRIMARY KEY CHECK(id=1), target TEXT NOT NULL,
            consumed TEXT DEFAULT NULL)""")
        db.execute("INSERT INTO probe(id,target) VALUES(1,?)", (TARGET.fingerprint(),))
        db.commit()


def ready(path, wire, clock=lambda: 0):
    gate = Gate(TARGET.fingerprint(), lambda c, p: Verified("owner", c) if p == c else None, lambda: TARGET,
                path, wire, clock)
    if gate.approve(gate.challenge()) != "confirm_target":
        raise AssertionError
    return gate


def race(path, barrier, count):
    wire = MockWire()
    gate = ready(path, wire)
    barrier.wait(8)
    gate.approve(gate.challenge())
    with count.get_lock():
        count.value += len(wire.requests)


def crash(path):
    class CrashWire(MockWire):
        def sendall(self, data):
            os._exit(23)
    gate = ready(path, CrashWire())
    gate.approve(gate.challenge())


class Once(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.path = Path(tmp.name) / "probe.db"
        provision(self.path)
        self.ctx = multiprocessing.get_context("spawn")

    def run_workers(self, workers, expected):
        try:
            for p in workers:
                p.start()
            for p in workers:
                p.join(12)
                self.assertEqual(p.exitcode, expected)
        finally:
            for p in workers:
                if p.is_alive():
                    p.terminate()
                    p.join(2)

    def restart(self):
        wire = MockWire()
        gate = ready(self.path, wire)
        self.assertEqual(gate.approve(gate.challenge()), "denied")
        self.assertFalse(wire.requests)

    def test_race(self):
        args = self.path, self.ctx.Barrier(4), self.ctx.Value("i", 0)
        self.run_workers([self.ctx.Process(target=race, args=args) for _ in range(4)], 0)
        self.assertEqual(args[2].value, 1)
        self.restart()

    def test_crash(self):
        self.run_workers([self.ctx.Process(target=crash, args=(self.path,))], 23)
        self.restart()

    def test_missing(self):
        path = self.path.with_name("missing")
        wire = MockWire()
        gate = ready(path, wire)
        self.assertEqual(gate.approve(gate.challenge()), "unknown")
        self.assertFalse(path.exists())
        self.assertFalse(wire.requests)

    def test_wrong_pin(self):
        with closing(sqlite3.connect(self.path)) as db:
            db.execute("UPDATE probe SET target='wrong'")
            db.commit()
        self.restart()

    def test_wire(self):
        for status, result in [(200,"reachable"), (403,"forbidden"), (404,"not_found"),
                               (301,"unknown"), (307,"unknown"), (429,"unknown"),
                               (503,"unknown"), (None,"unknown")]:
            with self.subTest(status=status), patch("socket.create_connection") as network:
                self.path = self.path.with_name(str(status))
                provision(self.path)
                wire = MockWire(status)
                gate = ready(self.path, wire)
                self.assertEqual(gate.approve(gate.challenge()), result)
                network.assert_not_called()
                self.assertEqual(wire.requests, [
                    b"HEAD /private-bucket HTTP/1.1\r\nHost: " + b"a"*32 +
                    b".r2.cloudflarestorage.com\r\nAccept-Encoding: identity\r\n\r\n"])
                self.restart()
                data = self.path.read_bytes()
                for value in (TARGET.account, TARGET.bucket, TARGET.secret, TARGET.access):
                    self.assertNotIn(value.encode(), data)
