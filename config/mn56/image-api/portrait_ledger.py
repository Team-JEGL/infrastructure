"""Offline fixture authority. Only the private worker may reserve against it."""
import re
import sqlite3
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


class Ledger:
    def __init__(self, path):
        self.path = Path(path).absolute()

    def connect(self):
        return sqlite3.connect(self.path.as_uri() + "?mode=rw", uri=True, timeout=10)

    def initialize(self, person_usd_micro, month_usd_micro):
        require(positive(person_usd_micro) and positive(month_usd_micro))
        self.path.touch(mode=0o600, exist_ok=False)
        with closing(self.connect()) as db, db:
            db.executescript("""
                CREATE TABLE previews(p TEXT,v INTEGER,a INTEGER,cutout TEXT,avatar TEXT,PRIMARY KEY(p,v,a));
                CREATE TABLE limits(person INTEGER, monthly INTEGER);
                CREATE TABLE grants(id TEXT PRIMARY KEY, starts INTEGER, expires INTEGER,
                    pictures INTEGER, amount INTEGER, ceiling INTEGER, model TEXT, active INTEGER);
                CREATE TABLE scope(g TEXT, p TEXT, v INTEGER, ref TEXT, attempts INTEGER,
                    PRIMARY KEY(g,p,v));
                CREATE TABLE jobs(p TEXT, v INTEGER, a INTEGER, g TEXT, ref TEXT,
                    month TEXT, cost INTEGER, state TEXT, reason TEXT,
                    PRIMARY KEY(p,v,a));
            """)
            db.execute("INSERT INTO limits VALUES(?,?)", (person_usd_micro, month_usd_micro))

    def register(self, grant, scope, *, starts, expires, pictures, amount, ceiling,
                 model=MODELS[0]):
        """Trusted fixture setup only. No replace/upsert or implicit grant creation."""
        require(identifier(grant) and model in MODELS and scope
                and all(map(positive, (starts, expires, pictures, amount, ceiling)))
                and starts < expires)
        with closing(self.connect()) as db, db:
            db.execute("INSERT INTO grants VALUES(?,?,?,?,?,?,?,1)",
                       (grant, starts, expires, pictures, amount, ceiling, model))
            for p, v, ref, attempts in scope:
                require(identifier(p) and positive(v) and identifier(ref)
                        and positive(attempts) and attempts <= 2)
                db.execute("INSERT INTO scope VALUES(?,?,?,?,?)", (grant, p, v, ref, attempts))

    def revoke(self, grant):
        with closing(self.connect()) as db, db:
            db.execute("UPDATE grants SET active=0 WHERE id=?", (grant,))

    def reserve(self, key, clock):
        p, v, a, g, ref = key
        with closing(self.connect()) as db, db:
            db.execute("BEGIN IMMEDIATE")
            now = clock()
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
