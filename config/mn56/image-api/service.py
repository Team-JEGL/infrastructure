import fcntl
import hmac
import json
import logging
import os
import re
import sqlite3
import threading
import time
import uuid
from contextlib import closing
from dataclasses import replace
from http import HTTPStatus
from pathlib import Path

import images
import references
from providers import (
    LORA_TTL,
    R2,
    TTL,
    DownloadFailed,
    Fal,
    GenerationFailed,
    OutputUnavailable,
    UnsafeContent,
)

IDENT = re.compile(r"[a-zA-Z0-9_.:-]{1,128}")


def reference_expired(queued_at, now):
    return queued_at is not None and now - queued_at >= 3600


class Service:
    def __init__(self, root, fal, storage, tokens, budget=0, cost=0, policy=None, registry=None):
        if (
            not tokens
            or len(set(tokens.values())) != len(tokens)
            or any(
                not IDENT.fullmatch(name) or not re.fullmatch(r"[!-~]{32,256}", token)
                for name, token in tokens.items()
            )
        ):
            raise ValueError
        self.tokens = tokens
        self.root = Path(root)
        self.fal, self.storage = fal, storage
        self.budget, self.cost = budget, cost
        # None closes generate() entirely (503 model_unavailable).
        self.policy = policy
        self.registry = registry or {}
        if not isinstance(self.registry, dict) or any(
            not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", name)
            or not re.fullmatch(r"[0-9a-f]{64}", digest)
            for name, digest in self.registry.items()
        ):
            raise ValueError
        with closing(self.connect()) as db:
            db.execute("""CREATE TABLE IF NOT EXISTS jobs(
                caller TEXT, idem TEXT, digest TEXT, id TEXT UNIQUE, cost INTEGER,
                state TEXT, fal_id TEXT UNIQUE, image BLOB,
                PRIMARY KEY(caller, idem))""")
            columns = {r["name"] for r in db.execute("PRAGMA table_info(jobs)")}
            for column in ("day TEXT", "meta TEXT", "fal_queue TEXT", "reference_queued_at INTEGER"):
                if column.split()[0] not in columns:
                    db.execute("ALTER TABLE jobs ADD COLUMN " + column)

    def connect(self):
        db = sqlite3.connect(self.root / "jobs.db", isolation_level=None)
        db.execute("PRAGMA synchronous=EXTRA")
        db.row_factory = sqlite3.Row
        return db

    def warn_uncollected(self):
        with closing(self.connect()) as db:
            count = db.execute(
                "SELECT count(*) FROM jobs WHERE state='queued' AND reference_queued_at < ?",
                (int(time.time()) - 1800,),
            ).fetchone()[0]
        if count:
            print("warning reference_uncollected", count, flush=True)

    def monitor_references(self):
        while True:
            try:
                self.warn_uncollected()
            except sqlite3.Error:
                print("warning reference_check_failed", flush=True)
            time.sleep(300)

    def generate(self, caller, key, request):
        """Shared by every entry point (HTTP now, MCP later)."""
        policy = self.policy
        if policy is None:
            return 503, {"error": "model_unavailable"}
        # Entry points other than route() must still pass known callers and keys.
        if (
            not isinstance(caller, str)
            or caller not in self.tokens
            or not isinstance(key, str)
            or not IDENT.fullmatch(key)
        ):
            return 400, {}
        lookup_only = False
        try:
            if policy.blocked(request):
                raise images.Rejected("blocked")
        except images.Rejected as exc:
            if exc.code == "artwork_only" and not policy.blocklist.blocks(request.user_text()):
                # Legacy jobs can be polled only by the original caller, key and digest.
                # Do not load references, request pricing or plan a new job.
                lookup_only = True
            else:
                if exc.code == "blocked":
                    print("blocked", caller, flush=True)
                return 400, {"error": exc.code}
        digest = policy.digest(request)
        with closing(self.connect()) as db:
            # Do file and pricing I/O outside the SQLite writer lock. Recheck
            # the key under lock so concurrent requests can only submit once.
            ref = getattr(request, "reference_id", None)
            reference = None
            cost = self.cost
            if not lookup_only and ref and not db.execute(
                "SELECT 1 FROM jobs WHERE caller=? AND idem=?", (caller, key)
            ).fetchone():
                if ref not in self.registry:
                    return 400, {"error": "unknown_reference"}
                if not self.fal.edit_key:
                    return 503, {"error": "edit_key_unavailable"}
                if not self.fal.ready(edit=True) or not policy.ready():
                    return 503, {"error": "model_unavailable"}
                if list(policy.default_loras().values()) != [1.0, 0.3]:
                    return 503, {"error": "blend_unavailable"}
                try:
                    reference = references.load(self.root, ref, self.registry[ref])
                except Exception:
                    return 503, {"error": "reference_unavailable"}
                try:
                    helpers = references.edit_helpers()
                    quote = references.quote(self.fal, helpers)
                    cost = quote["reserved_cents"]
                except Exception:
                    return 503, {"error": "price_unavailable"}
            db.execute("BEGIN IMMEDIATE")
            row = db.execute(
                "SELECT id,digest FROM jobs WHERE caller=? AND idem=?", (caller, key)
            ).fetchone()
            plan = None
            if lookup_only and (not row or row["digest"] != digest):
                code = "unknown_reference" if ref and ref not in self.registry else "artwork_only"
                return 400, {"error": code}
            if row:
                if row["digest"] != digest:
                    return 409, {"error": "key_conflict"}
                job = row["id"]
            else:
                ready = self.fal.ready(edit=True) if ref else self.fal.ready()
                if not ready or not policy.ready():
                    return 503, {"error": "model_unavailable"}
                try:
                    plan = policy.plan(request)
                except images.Rejected as exc:
                    if exc.code == "blocked":
                        print("blocked", caller, flush=True)
                    return 400, {"error": exc.code}
                if ref:
                    if reference is None:
                        return 503, {"error": "reference_unavailable"}
                    plan = replace(plan, reference=reference)
                    plan.meta.update(reference_id=ref, model=helpers.ENDPOINT, **quote)
                used = db.execute("SELECT coalesce(sum(cost),0) FROM jobs").fetchone()[
                    0
                ]
                if cost < 6 or used + cost > self.budget:
                    return 403, {"error": "budget_denied"}
                day = policy.day()
                per_caller, total = policy.limits()
                count = "SELECT count(*) FROM jobs WHERE day=?"
                if (
                    total is not None
                    and db.execute(count, (day,)).fetchone()[0] >= total
                ) or (
                    per_caller is not None
                    and db.execute(count + " AND caller=?", (day, caller)).fetchone()[0]
                    >= per_caller
                ):
                    return 429, {"error": "daily_limit"}
                job = uuid.uuid4().hex
                db.execute(
                    "INSERT INTO jobs(caller,idem,digest,id,cost,state,day,meta)"
                    " VALUES(?,?,?,?,?,'submission_unknown',?,?)",
                    (
                        caller,
                        key,
                        digest,
                        job,
                        cost,
                        day,
                        json.dumps(plan.meta, ensure_ascii=False),
                    ),
                )
            # Local MN56 filesystem. Process death releases the lock automatically.
            with (self.root / job).open("a") as lock:
                try:
                    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                except BlockingIOError:
                    return 202, {"id": job, "state": "busy"}
                db.commit()
                return self.advance(db, job, plan)

    def advance(self, db, job, plan):
        path = f"illustrations/{job}.png"
        state = "submission_unknown"
        try:
            if plan is not None:
                # request_id plus fal's own status/response URLs (queue.fal.run only).
                ticket = self.fal.submit(plan)
                rid = ticket["request_id"]
                if not IDENT.fullmatch(rid) or rid in (".", ".."):
                    raise ValueError
                db.execute(
                    "UPDATE jobs SET state='queued',fal_id=?,fal_queue=?,"
                    "reference_queued_at=? WHERE id=?",
                    (rid, json.dumps(ticket), time.time() if plan.reference else None, job),
                )
            row = db.execute("SELECT * FROM jobs WHERE id=?", (job,)).fetchone()
            state, image = row["state"], row["image"]
            meta = json.loads(row["meta"] or "{}")
            if state == "queued":
                # The ledger, not the current flag or registry, decides which key
                # polls a job, so this also holds after a restart.
                edit = "reference_id" in meta or row["reference_queued_at"] is not None
                if edit and not self.fal.edit_key:
                    return 503, {"id": job, "state": state, "error": "edit_key_unavailable"}
                try:
                    # A row without stored queue URLs is never polled by guesswork.
                    queued = json.loads(row["fal_queue"] or "null")
                    image = self.fal.result(queued, edit=True) if edit else self.fal.result(queued)
                except DownloadFailed as exc:
                    print("download_failed", job, exc.status, flush=True)
                    queued_at = row["reference_queued_at"]
                    if (
                        not isinstance(exc, OutputUnavailable)
                        or not reference_expired(queued_at, time.time())
                    ):
                        raise
                    state = "reference_output_gone"
                    db.execute("UPDATE jobs SET state=? WHERE id=?", (state, job))
                except GenerationFailed:
                    db.execute("UPDATE jobs SET state='failed' WHERE id=?", (job,))
                    state = "failed"
                except UnsafeContent:
                    db.execute("UPDATE jobs SET state='unsafe' WHERE id=?", (job,))
                    state = "unsafe"
            if state == "reference_output_gone":
                return 410, {"id": job, "state": state}
            if state in ("failed", "unsafe"):
                return 422, {"id": job, "state": state}
            if state == "queued":
                if image is None:
                    return 202, {"id": job, "state": state}
                if not image.startswith(b"\x89PNG\r\n\x1a\n"):
                    raise ValueError
                # AI marking and metadata are baked in once; recovery reuses these bytes.
                image = self.policy.finish(image, meta)
                db.execute(
                    "UPDATE jobs SET state='storage_pending',image=? WHERE id=?",
                    (image, job),
                )
                state = "storage_pending"
            if state == "storage_pending":
                self.storage.store(path, image, self.policy.object_metadata(meta))
                db.execute(
                    "UPDATE jobs SET state='stored',image=NULL WHERE id=?", (job,)
                )
                state = "stored"
            if state == "stored":
                result = {
                    "id": job,
                    "state": state,
                    "path": path,
                    "url": self.storage.sign(path),
                    "expires_in": TTL,
                    # Internal: only the Asset service fetches the new image with
                    # it. Never shown on the site. Public delivery is separate work.
                    "url_use": "asset_ingest_only",
                }
                if meta:
                    result.update(ai_generated=True, metadata=meta)
                return 200, result
        except Exception:  # noqa: BLE001 - redact all provider and config errors
            # Never expose provider errors, bearer tokens, prompts or signed URLs.
            print("operation_failed", job, state, flush=True)
        return (409 if state == "submission_unknown" else 503), {
            "id": job,
            "state": state,
        }

    def route(self, env):
        if env["PATH_INFO"] != "/v1/images" or env["REQUEST_METHOD"] != "POST":
            return 404, {}
        auth = env.get("HTTP_AUTHORIZATION", "").encode("latin1")
        caller = next(
            (
                name
                for name, token in self.tokens.items()
                if hmac.compare_digest(auth, ("Bearer " + token).encode())
            ),
            None,
        )
        if not caller:
            return 401, {}
        key = env.get("HTTP_IDEMPOTENCY_KEY", "")
        try:
            length = int(env.get("CONTENT_LENGTH") or 0)
            if (
                not IDENT.fullmatch(key)
                or not 0 < length <= 16384
                or env.get("CONTENT_TYPE", "").split(";")[0] != "application/json"
            ):
                raise ValueError
            request = images.parse(json.loads(env["wsgi.input"].read(length)))
        except (ValueError, TypeError, KeyError, RecursionError):
            return 400, {}
        return self.generate(caller, key, request)

    def __call__(self, env, start):
        try:
            code, result = self.route(env)
        except Exception:  # noqa: BLE001 - redact all provider and config errors
            code, result = 503, {"error": "unavailable"}
        print(code, result.get("id", "-"), result.get("state", "-"), flush=True)
        start(
            f"{code} {HTTPStatus(code).phrase}",
            [("Content-Type", "application/json"), ("Cache-Control", "no-store")],
        )
        return [json.dumps(result).encode()]


def build_app(env):
    try:
        required = (
            "STATE_DIRECTORY",
            "IMAGE_CALLERS",
            "FAL_KEY",
            "R2_ACCOUNT_ID",
            "R2_BUCKET",
            "R2_ACCESS_KEY_ID",
            "R2_SECRET_ACCESS_KEY",
            "IMAGE_BLOCKLIST",
        )
        if any(not env.get(key, "").strip() for key in required):
            raise ValueError
        storage = R2(env)
        return Service(
            env["STATE_DIRECTORY"],
            Fal(env, lambda key: storage.sign(key, LORA_TTL)),
            storage,
            json.loads(env["IMAGE_CALLERS"]),
            int(env.get("IMAGE_BUDGET_CENTS", 0)),
            int(env.get("IMAGE_COST_CENTS", 0)),
            images.Policy.from_env(env),
            json.loads(env["IMAGE_REFERENCES"], object_pairs_hook=images.unique_object)
            if env.get("IMAGE_REFERENCE_ENABLED") == "true" else None,
        )
    except Exception:  # noqa: BLE001 - redact all provider and config errors
        raise SystemExit("Invalid service configuration") from None


if __name__ == "__main__":
    from waitress import serve

    logging.disable(logging.CRITICAL)
    app = build_app(os.environ)
    threading.Thread(target=app.monitor_references, daemon=True).start()
    serve(
        app,
        host="127.0.0.1",
        port=8787,
        max_request_body_size=16384,
        expose_tracebacks=False,
    )
