"""fal-ai/flux-2/lora/edit, one submission at a time. No retries, no key output.

- The key is FAL_EDIT_KEY from a dedicated file (default /etc/ggyaal-illustrator/edit.env).
  FAL_KEY is never read and never a fallback. A missing file or key is an error.
- LoRA weights reach fal only as short presigned R2 GET URLs (stdlib SigV4, no PUT).
- The edit input is a PNG data URI, so nothing is written to R2.
- Every paid step is recorded in an append-only, fsynced ledger before and after it happens.
  An intent without a definite outcome stops every later submission.
"""
import base64
import datetime
import hashlib
import hmac
import http.client
import json
import os
import re
import stat
import time
from urllib.parse import quote, urlsplit

ENDPOINT = "fal-ai/flux-2/lora/edit"
QUEUE_HOST = "queue.fal.run"
QUEUE_PATH = re.compile(r"/fal-ai/flux-2(?:/[a-z0-9-]+)*/requests/([a-zA-Z0-9_-]{1,128})(/status)?")
PRICING = "https://api.fal.ai/v1/models/pricing?endpoint_id=" + quote(ENDPOINT, safe="")
EDIT_ENV = "/etc/ggyaal-illustrator/edit.env"
R2_ENV = "/etc/ggyaal-illustrator/env"
R2_FIELDS = ("R2_ACCOUNT_ID", "R2_ACCESS_KEY_ID", "R2_SECRET_ACCESS_KEY", "R2_BUCKET")
LORA_KEY = "ggyaal-illustrator/styles/first/{}/adapter/model.safetensors"
LORA_TTL = 600
VERSIONS = ("v0001", "v0002")
# Hard ceilings independent of the command line.
MAX_CALLS = 3
MAX_USD = 0.20
MAX_UNIT_USD = 0.03          # per processed megapixel; anything above stops the run
POLL_SECONDS = 5
POLL_LIMIT = 600
RESULT_LIMIT = 32 * 1024 * 1024
DEFAULT_FIX = ("fix the hand only: one anatomically correct hand with five fingers, natural wrist "
               "angle, thumb on the correct side, holding the object naturally; keep the same art "
               "style, colors, lighting and everything else unchanged")


class Stop(Exception):
    """A refusal. The message never contains a key, URL or provider text."""


class Unsent(Exception):
    """The request never left this host (connect failed before any byte was sent)."""


# --- secrets ------------------------------------------------------------------------------

def read_env(path, wanted, forbidden=()):
    """Only the wanted NAME=value lines of a private regular file. Nothing is printed."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        raise Stop(f"key file missing: {path}") from None
    except OSError:
        raise Stop(f"key file unreadable: {path}") from None
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise Stop(f"key file is not a single regular file: {path}")
        if info.st_mode & 0o077 or info.st_uid != os.geteuid():
            raise Stop(f"key file must be owned by the caller and mode 0600: {path}")
        data = f.read(65537)
    if len(data) > 65536:
        raise Stop(f"key file too large: {path}")
    values = {}
    for line in data.decode("ascii", errors="strict").split("\n"):
        if not line.strip() or line.startswith("#"):
            continue
        name, sep, value = line.partition("=")
        if not sep or not re.fullmatch(r"[A-Z][A-Z0-9_]*", name) or "\r" in value or "\0" in value:
            raise Stop(f"key file has a malformed line: {path}")
        if name in forbidden:
            continue
        if name in wanted:
            if name in values:
                raise Stop(f"key file repeats {name}: {path}")
            if not re.fullmatch(r"[\x21-\x7e]{1,512}", value) or value[0] in "\"'":
                raise Stop(f"key file has an invalid {name}: {path}")
            values[name] = value
    missing = [n for n in wanted if n not in values]
    if missing:
        raise Stop(f"key file lacks {', '.join(missing)}: {path}")
    return values


def edit_key(path=EDIT_ENV):
    # FAL_KEY is skipped even if present: the edit key is never substituted.
    return read_env(path, ("FAL_EDIT_KEY",), forbidden=("FAL_KEY",))["FAL_EDIT_KEY"]


def r2_credentials(path=R2_ENV):
    values = read_env(path, R2_FIELDS, forbidden=("FAL_KEY", "FAL_EDIT_KEY"))
    if not re.fullmatch("[a-f0-9]{32}", values["R2_ACCOUNT_ID"]):
        raise Stop("R2 account id has an unexpected format")
    if not re.fullmatch("[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", values["R2_BUCKET"]):
        raise Stop("R2 bucket has an unexpected format")
    return values


# --- R2 presign (AWS SigV4 query auth, GET only) ------------------------------------------

def presign_get(host, path, access_key, secret_key, expires, now=None, region="auto"):
    now = now or datetime.datetime.now(datetime.timezone.utc)
    stamp, day = now.strftime("%Y%m%dT%H%M%SZ"), now.strftime("%Y%m%d")
    scope = f"{day}/{region}/s3/aws4_request"
    query = {
        "X-Amz-Algorithm": "AWS4-HMAC-SHA256",
        "X-Amz-Credential": f"{access_key}/{scope}",
        "X-Amz-Date": stamp,
        "X-Amz-Expires": str(expires),
        "X-Amz-SignedHeaders": "host",
    }
    canonical_query = "&".join(f"{quote(k, safe='-_.~')}={quote(v, safe='-_.~')}" for k, v in sorted(query.items()))
    canonical_path = quote(path, safe="/-_.~")
    request = "\n".join(["GET", canonical_path, canonical_query, f"host:{host}\n", "host", "UNSIGNED-PAYLOAD"])
    to_sign = "\n".join(["AWS4-HMAC-SHA256", stamp, scope, hashlib.sha256(request.encode()).hexdigest()])
    key = ("AWS4" + secret_key).encode()
    for part in (day, region, "s3", "aws4_request"):
        key = hmac.new(key, part.encode(), hashlib.sha256).digest()
    signature = hmac.new(key, to_sign.encode(), hashlib.sha256).hexdigest()
    return f"https://{host}{canonical_path}?{canonical_query}&X-Amz-Signature={signature}"


def lora_list(loras, creds, now=None):
    """[{path, scale}] in plan order. URLs live only in the request body."""
    if loras == []:
        return []
    host = f"{creds['R2_ACCOUNT_ID']}.r2.cloudflarestorage.com"
    return [{"path": presign_get(host, f"/{creds['R2_BUCKET']}/" + LORA_KEY.format(item["version"]),
                                 creds["R2_ACCESS_KEY_ID"], creds["R2_SECRET_ACCESS_KEY"], LORA_TTL, now),
             "scale": item["scale"]} for item in loras]


# --- plan ---------------------------------------------------------------------------------

def check_plan(plan):
    keys = {"image", "image_sha256", "prompt", "trigger", "seed", "generation", "loras"}
    if not isinstance(plan, dict) or not keys <= set(plan) or not set(plan) <= keys | {"fix", "hand"}:
        raise Stop("plan: wrong fields")
    if not re.fullmatch("[0-9a-f]{64}", str(plan["image_sha256"])):
        raise Stop("plan: image_sha256")
    for name in ("prompt", "fix"):
        text = plan.get(name, DEFAULT_FIX)
        if type(text) is not str or not 0 < len(text) <= 600 or not text.isascii() or not text.isprintable():
            raise Stop(f"plan: {name}")
    if type(plan["trigger"]) is not str or not re.fullmatch(r"[a-z0-9_]{1,64}", plan["trigger"]):
        raise Stop("plan: trigger")
    if type(plan["seed"]) is not int or not 0 <= plan["seed"] < 2**31:
        raise Stop("plan: seed")
    g = plan["generation"]
    if (not isinstance(g, dict) or set(g) != {"num_inference_steps", "guidance_scale", "acceleration"}
            or type(g["num_inference_steps"]) is not int or not 4 <= g["num_inference_steps"] <= 50
            or type(g["guidance_scale"]) not in (int, float) or not 0 <= g["guidance_scale"] <= 20
            or g["acceleration"] not in ("none", "regular", "high")):
        raise Stop("plan: generation")
    loras = plan["loras"]
    if (not isinstance(loras, list) or len(loras) > 3
            or len({i.get("version") for i in loras if isinstance(i, dict)}) != len(loras)):
        raise Stop("plan: loras")
    for item in loras:
        if (set(item) != {"version", "scale"} or item["version"] not in VERSIONS
                or type(item["scale"]) not in (int, float) or not 0 < item["scale"] <= 2):
            raise Stop("plan: loras")
    if plan.get("hand") is not None and (type(plan["hand"]) is not int or plan["hand"] < 1):
        raise Stop("plan: hand")
    return plan


def edit_prompt(plan):
    """Same prompt as the generation (trigger first) plus the hand correction."""
    if plan.get("loras") == []:
        return f"{plan['prompt']}, {plan.get('fix', DEFAULT_FIX)}"
    return f"{plan['trigger']}, {plan['prompt']}, {plan.get('fix', DEFAULT_FIX)}"


def edit_seed(seed, k):
    """Deterministic seed of edit k (1-based): H(seed, "edit", k) mod 2^31."""
    return int.from_bytes(hashlib.sha256(f"{seed}:edit:{k}".encode()).digest()[:8], "big") % 2**31


def payload(plan, crop_png, size, seed, loras):
    g = plan["generation"]
    return {
        "prompt": edit_prompt(plan),
        "image_urls": ["data:image/png;base64," + base64.b64encode(crop_png).decode()],
        "loras": loras,
        "seed": seed,
        "image_size": {"width": size[0], "height": size[1]},
        "num_inference_steps": g["num_inference_steps"],
        "guidance_scale": g["guidance_scale"],
        "acceleration": g["acceleration"],
        "enable_prompt_expansion": False,
        "enable_safety_checker": True,
        "output_format": "png",
        "num_images": 1,
        "sync_mode": False,
    }


# --- cost ---------------------------------------------------------------------------------

def billed_mp(width, height):
    """Conservative: the input (same size as the output) and the output are each rounded up
    to whole MP, at least 1 MP each. 768² -> 1 + 1 = 2 MP; 1008²..1024² -> 2 + 2 = 4 MP."""
    return 2 * max(1, -(-(width * height) // 1_000_000))


def estimate(unit_usd, size):
    return round(unit_usd * billed_mp(*size), 6)


def parse_price(data):
    try:
        prices = json.loads(data)["prices"]
        match = [p for p in prices if p.get("endpoint_id") == ENDPOINT]
        price = match[0]
        unit, value, currency = str(price["unit"]).lower(), float(price["unit_price"]), price["currency"]
    except (ValueError, KeyError, IndexError, TypeError):
        raise Stop("pricing API: unexpected response") from None
    if currency != "USD" or "megapixel" not in unit.replace(" ", ""):
        raise Stop(f"pricing API: unexpected unit {unit!r} {currency!r}")
    if not 0 < value <= MAX_UNIT_USD:
        raise Stop(f"pricing API: unit price {value} above the hard ceiling {MAX_UNIT_USD}")
    return value


# --- HTTP ---------------------------------------------------------------------------------

def new_artwork_allowed():
    # These standalone tools cannot attest to an approved badge or frame.
    return False


def require_new_artwork():
    if not new_artwork_allowed():
        raise Stop("R-21: standalone drawing and edits are closed")


def https(method, url, headers, body, limit):
    """(status, bytes). No redirects, no retries. Raises Unsent only if nothing was sent."""
    if method.upper() == "POST" and url != f"https://{QUEUE_HOST}/openrouter/router/vision":
        require_new_artwork()
    parts = urlsplit(url)
    if parts.scheme != "https" or parts.netloc != parts.hostname:
        raise Stop("refusing a non-https or user/port URL")
    conn = http.client.HTTPSConnection(parts.hostname, timeout=60)
    try:
        try:
            conn.connect()
        except OSError:
            raise Unsent from None
        conn.request(method, parts.path + ("?" + parts.query if parts.query else ""), body=body, headers=headers)
        response = conn.getresponse()
        data = response.read(limit + 1)
        if len(data) > limit:
            raise Stop("response too large")
        return response.status, data
    finally:
        conn.close()


class Fal:
    def __init__(self, key, transport=https):
        self._key = key
        self.transport = transport

    def __repr__(self):
        return "Fal(<key hidden>)"

    def _headers(self, json_body=False):
        h = {"Authorization": "Key " + self._key, "X-Fal-No-Retry": "1"}
        if json_body:
            h["Content-Type"] = "application/json"
        return h

    def price(self):
        """Free pricing GET. Any failure stops before a submission."""
        try:
            status, data = self.transport("GET", PRICING, self._headers(), None, 1_000_000)
        except Stop:
            raise
        except Exception:
            raise Stop("pricing API unreachable") from None
        if status != 200:
            raise Stop(f"pricing API HTTP {status}")
        return parse_price(data)

    def submit(self, body):
        """("submitted", ticket) | ("rejected", status) | ("unsent", None) | ("unknown", None)."""
        require_new_artwork()
        try:
            status, data = self.transport("POST", f"https://{QUEUE_HOST}/{ENDPOINT}", self._headers(True),
                                          json.dumps(body).encode(), 1_000_000)
        except Unsent:
            return "unsent", None
        except Exception:
            return "unknown", None
        if 400 <= status < 500:
            return "rejected", status
        if status not in (200, 201, 202):
            return "unknown", None
        try:
            return "submitted", ticket(json.loads(data))
        except (ValueError, Stop):
            return "unknown", None

    def wait(self, ticket_, poll=POLL_SECONDS, limit=POLL_LIMIT, sleep=time.sleep, clock=time.monotonic):
        """("completed", output) | ("failed", None) | ("pending", None). GETs only, no charge."""
        end = clock() + limit
        while True:
            status, data = self.transport("GET", ticket_["status_url"], self._headers(), None, 1_000_000)
            if status not in (200, 202):
                raise Stop(f"status HTTP {status}")
            state = json.loads(data)
            if state.get("status") in ("IN_QUEUE", "IN_PROGRESS"):
                if clock() + poll > end:
                    return "pending", None
                sleep(poll)
                continue
            if state.get("status") != "COMPLETED":
                raise Stop("unexpected queue status")
            if state.get("error") or state.get("error_type"):
                return "failed", None
            break
        status, data = self.transport("GET", ticket_["response_url"], self._headers(), None, 1_000_000)
        if status != 200:
            if status == 422:
                return "failed", None
            raise Stop(f"result HTTP {status}")
        return "completed", json.loads(data)

    def download(self, output):
        images = output.get("images")
        if not isinstance(images, list) or len(images) != 1 or not isinstance(images[0], dict):
            raise Stop("result has no single image")
        url = images[0].get("url")
        parts = urlsplit(url if isinstance(url, str) else "")
        if parts.scheme != "https" or parts.username or parts.port or \
                not re.fullmatch(r"(?:[a-z0-9-]+\.)*fal\.media", parts.netloc):
            raise Stop("result image is not a fal.media URL")
        status, data = self.transport("GET", url, {}, None, RESULT_LIMIT)
        if status != 200 or not data.startswith(b"\x89PNG\r\n\x1a\n"):
            raise Stop("result image download failed")
        return data, output.get("has_nsfw_concepts") == [True]


def ticket(data):
    """request_id with status/response URLs on queue.fal.run for that id only."""
    if not isinstance(data, dict) or not isinstance(data.get("request_id"), str):
        raise Stop("submit response without request_id")
    rid = data["request_id"]
    out = {"request_id": rid}
    for name, tail in (("status_url", "/status"), ("response_url", None)):
        url = data.get(name)
        parts = urlsplit(url if isinstance(url, str) else "")
        m = QUEUE_PATH.fullmatch(parts.path)
        if (parts.scheme != "https" or parts.netloc != QUEUE_HOST or parts.query or not m
                or m.group(1) != rid or m.group(2) != tail):
            raise Stop("submit response has unexpected queue URLs")
        out[name] = url
    return out


# --- ledger -------------------------------------------------------------------------------

class Ledger:
    """Append-only JSON lines in the run folder, fsynced per record."""

    def __init__(self, folder):
        self.path = os.path.join(folder, "ledger.jsonl")

    def records(self):
        try:
            with open(self.path, encoding="utf-8") as f:
                return [json.loads(line) for line in f if line.strip()]
        except FileNotFoundError:
            return []

    def add(self, **record):
        record["at"] = datetime.datetime.now(datetime.timezone.utc).isoformat(timespec="seconds")
        fd = os.open(self.path, os.O_WRONLY | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, "a", encoding="utf-8") as f:
            f.write(json.dumps(record, sort_keys=True) + "\n")
            f.flush()
            os.fsync(f.fileno())
        return record

    def attempts(self):
        """{k: [records]} for every edit intent."""
        out = {}
        for r in self.records():
            if "k" in r:
                out.setdefault(r["k"], []).append(r)
        return out

    def summary(self):
        attempts = self.attempts()
        spent = sum(r["usd_estimate"] for rs in attempts.values() for r in rs if r["event"] == "intent")
        open_ = [k for k, rs in attempts.items() if rs[-1]["event"] in ("intent", "unknown")]
        pending = [k for k, rs in attempts.items() if rs[-1]["event"] in ("submitted", "pending")]
        return dict(calls=len(attempts), usd=round(spent, 6), unknown=open_, pending=pending)


def write_private(path, data):
    """Create a new 0600 file; never overwrite. fsync before returning."""
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    return hashlib.sha256(data).hexdigest()


def guard(summary, max_calls, max_usd, next_usd):
    """Raise Stop unless one more call stays inside every cap.

    Every check is a positive range test, so NaN, inf and negative values are refused too."""
    if not (0 <= max_calls <= MAX_CALLS) or not (0 <= max_usd <= MAX_USD):
        raise Stop(f"caps outside 0..hard ceiling ({MAX_CALLS} calls, ${MAX_USD})")
    if not (0 <= next_usd <= MAX_USD):
        raise Stop(f"cost estimate outside 0..${MAX_USD}")
    if summary["unknown"]:
        raise Stop(f"edit {summary['unknown']} has no known outcome; check fal billing by hand. No new submission.")
    if summary["pending"]:
        raise Stop(f"edit {summary['pending']} is still pending; run `collect` first.")
    if not (summary["calls"] + 1 <= max_calls):
        raise Stop(f"call cap reached ({summary['calls']}/{max_calls})")
    if not (summary["usd"] + next_usd <= max_usd + 1e-9):
        raise Stop(f"budget cap: spent≈${summary['usd']:.4f} + next≈${next_usd:.4f} > ${max_usd:.2f}")
