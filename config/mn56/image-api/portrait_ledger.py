"""Offline fixture authority. Only the private worker may reserve against it."""
import os
import re
import sqlite3
import stat
from time import time
from contextlib import closing
from datetime import datetime, timedelta, timezone
from pathlib import Path

KST = timezone(timedelta(hours=9))
MODELS = ("openai/gpt-image-2.6/flare/edit", "openai/gpt-image-2.6/sunburst/edit")
FIELDS = {"persona_id", "appearance_version", "attempt", "approval_id", "input_ref"}


def require(condition):
    if not condition:
        raise ValueError("denied")


def positive(n):
    return type(n) is int and 0 < n < 2**63


def identifier(s):
    return type(s) is str and re.fullmatch("[A-Za-z0-9_-]{1,96}", s)


def parse(job):
    require(type(job) is dict and job.keys() == FIELDS)
    p, v, a, g, ref = (job[k] for k in
                       ("persona_id", "appearance_version", "attempt", "approval_id", "input_ref"))
    require(identifier(p) and positive(v) and positive(a) and a <= 2
            and identifier(g) and identifier(ref))
    return p, v, a, g, ref


# Neither the job nor the worker configuration selects a database. The pin
# belongs to the provisioning authority, outside the writable state directory.
DATABASE = Path("/var/lib/mn56-image/portrait-ledger.db")
PIN = Path("/etc/mn56-image/portrait-ledger.pin")
PIN_OWNER = 0


def identity():
    require(DATABASE.is_absolute() and DATABASE.resolve(strict=True) == DATABASE)
    parent = DATABASE.parent.stat()
    info = DATABASE.lstat()
    require(parent.st_uid == os.geteuid() and not parent.st_mode & 0o077)
    require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1
            and info.st_uid == os.geteuid() and stat.S_IMODE(info.st_mode) == 0o600)
    return f"{DATABASE}\n{info.st_dev}:{info.st_ino}\n"


class Ledger:
    """Execution only. Never create, migrate, register or repair on worker startup."""
    __slots__ = ()

    def connect(self):
        expected = identity()
        require(PIN.resolve(strict=True) == PIN)
        parent = PIN.parent.stat()
        require(parent.st_uid == PIN_OWNER and not parent.st_mode & 0o022)
        info = PIN.lstat()
        require(stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and info.st_size < 4096
                and info.st_uid == PIN_OWNER and not info.st_mode & 0o222)
        pin = PIN.read_text(encoding="utf-8")
        require(pin.startswith(expected))
        db = sqlite3.connect(DATABASE.as_uri() + "?mode=rw", uri=True, timeout=10)
        try:
            db.execute("PRAGMA synchronous=EXTRA")
            rows = db.execute("SELECT instance FROM authority").fetchmany(2)
            require(len(rows) == 1 and re.fullmatch("[0-9a-f]{64}", rows[0][0])
                    and pin == expected + rows[0][0] and identity() == expected)
            return db
        except BaseException:
            db.close()
            raise

    def reserve(self, key):
        p, v, a, g, ref = key
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = int(time())
            require(positive(now))
            month = datetime.fromtimestamp(now, KST).strftime("%Y-%m")
            row = db.execute("""
                SELECT pictures,amount,ceiling,model,person,monthly
                FROM grants JOIN scope ON id=g CROSS JOIN limits
                WHERE id=? AND p=? AND v=? AND ref=? AND attempts>=?
                AND active=1 AND starts<=? AND expires>?""", (g, p, v, ref, a, now, now)).fetchone()
            require(row)
            pictures, amount, cost, model, person, monthly = row
            require(all(map(positive, (pictures, amount, cost, person, monthly))))
            reason = None
            if a == 2:
                previous = db.execute("""SELECT reason FROM jobs WHERE p=? AND v=? AND a=1
                    AND g=? AND ref=? AND state='redraw'""", (p, v, g, ref)).fetchone()
                require(previous)
                reason = previous[0]
            count, spent = db.execute(
                "SELECT count(*),coalesce(sum(cost),0) FROM jobs WHERE g=?", (g,)).fetchone()
            require(count < pictures and spent + cost <= amount)
            for column, value, limit in (("p", p, person), ("month", month, monthly)):
                used, = db.execute(f"SELECT coalesce(sum(cost),0) FROM jobs WHERE {column}=?",
                                   (value,)).fetchone()
                require(used + cost <= limit)
            db.execute("INSERT INTO jobs VALUES(?,?,?,?,?,?,?,'unknown',NULL)",
                       (*key, month, cost))
        # Confirm the committed reservation through a fresh, pinned connection.
        # A failed check leaves the unknown charge consumed and sends nothing.
        with closing(self.connect()) as db:
            require(db.execute("""SELECT 1 FROM jobs WHERE p=? AND v=? AND a=? AND g=?
                AND ref=? AND state='unknown' AND cost=?""", (*key, cost)).fetchone())
        return model, reason

    def finish(self, key, state):
        require(state in ("review", "quarantine", "refused"))
        with closing(self.connect()) as db, db:
            require(db.execute("""UPDATE jobs SET state=?
                WHERE p=? AND v=? AND a=? AND g=? AND ref=? AND state='unknown'""",
                               (state, *key)).rowcount == 1)

    def review(self, key, safe, reason):
        p, v, a, g, ref = key
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            state = "default_notify"
            if safe and not reason:
                state = "private_preview"
            elif safe and a == 1 and db.execute(
                "SELECT 1 FROM scope WHERE p=? AND v=? AND g=? AND ref=? AND attempts=2",
                (p, v, g, ref)
            ).fetchone():
                state = "redraw"
            require(db.execute("""UPDATE jobs SET state=?,reason=?
                WHERE p=? AND v=? AND a=? AND g=? AND ref=? AND state IN ('review','quarantine')""",
                               (state, reason if state == "redraw" else None, *key)).rowcount == 1)
            if state == "private_preview":
                # Mock private object keys only. No R2 writes, URLs or public transition.
                db.execute("INSERT INTO previews VALUES(?, ?, ?, ?, ?)",
                           (p, v, a, f"private/portraits/{p}/{v}/{a}/cutout.png",
                            f"private/portraits/{p}/{v}/{a}/circle-overflow.png"))
            return state
