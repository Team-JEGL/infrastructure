"""Ask the local image API for a picture. The service itself is not changed or imported.

The idempotency key is derived from the batch and picture names, so running again never
draws twice: the API answers with the same job.
"""
import hashlib
import http.client
import json
import re
import time
import os
from pathlib import Path
import sys
from urllib.parse import urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "image-api"))
import artwork
import fal_edit
from fal_edit import Stop
from review_files import unique_keys

HOST, PORT, PATH = "127.0.0.1", 8787, "/v1/images"
R2_HOST = re.compile(r"[a-f0-9]{32}\.r2\.cloudflarestorage\.com")
JOB = re.compile(r"[0-9a-f]{32}")
LIMIT = 16 * 1024 * 1024
POLL_SECONDS, POLL_LIMIT = 4, 600


class Unknown(Exception):
    """The image API itself does not know whether fal took the job. It never submits that job again."""


def check_body(body, loras=None):
    # Local preflight only. The service independently checks its own registry.
    try:
        if body.get("mode") == "template" and set(body) <= {"mode", "template", "look"}:
            if artwork.permits_template(body.get("template"), ""):
                return
        if body.get("mode") == "free" and set(body) <= {"mode", "prompt", "image_size", "look"}:
            entries = artwork.registry(os.environ.get("IMAGE_ARTWORK_SHA256", "{}"))
            # The wire body has no LoRA weights. Check the plan before sending,
            # and let image-api verify its own resolved weights independently.
            style = dict(look=body.get("look"), image_size=body.get("image_size"))
            if loras is None:
                if artwork.prompt_scope(body.get("prompt"), entries, **style):
                    return
            else:
                weights = {item["version"]: item["scale"] for item in check_loras(loras)}
                if artwork.permits_prompt(body.get("prompt"), entries, weights=weights, **style):
                    return
    except (ValueError, TypeError, AttributeError):
        pass
    raise Stop("R-21: unregistered artwork")


def request_body(item):
    if "template" in item:
        if item.get("prompt", item["template"]) != item["template"] or "text" in item:
            raise Stop("R-21: template has additional text")
        body = dict(mode="template", template=item["template"])
    else:
        body = dict(mode="free", prompt=item["prompt"], image_size=item["image_size"])
    if "look" in item:
        body["look"] = item["look"]
    check_body(body, check_loras(item.get("loras", [])))
    return body


def post(token, key, body):
    check_body(body)
    conn = http.client.HTTPConnection(HOST, PORT, timeout=60)
    try:
        conn.request("POST", PATH, json.dumps(body).encode(), {
            "Content-Type": "application/json", "Authorization": "Bearer " + token, "Idempotency-Key": key})
        response = conn.getresponse()
        try:
            return response.status, json.loads(response.read(1_000_000), object_pairs_hook=unique_keys)
        except json.JSONDecodeError:
            raise
        except ValueError:
            raise StyleMismatch("ambiguous image API response") from None
    finally:
        conn.close()


def fetch(url):
    parts = urlsplit(url if type(url) is str else "")
    if parts.scheme != "https" or not R2_HOST.fullmatch(parts.netloc):
        raise Stop("image API returned an unexpected storage address")
    conn = http.client.HTTPSConnection(parts.netloc, timeout=60)
    try:
        conn.request("GET", f"{parts.path}?{parts.query}")
        response = conn.getresponse()
        data = response.read(LIMIT + 1)
        if response.status != 200 or len(data) > LIMIT or not data.startswith(b"\x89PNG\r\n\x1a\n"):
            raise Stop("picture download failed")
        return data
    finally:
        conn.close()


class StyleMismatch(Stop):
    """A completed job cannot safely be used or retried."""


def check_loras(entries):
    if not isinstance(entries, list) or len(entries) > 3:
        raise Stop("invalid LoRA list")
    seen = set()
    for entry in entries:
        if not isinstance(entry, dict) or set(entry) != {"version", "scale"}:
            raise Stop("invalid LoRA entry")
        version, scale = entry["version"], entry["scale"]
        if (version not in fal_edit.VERSIONS or version in seen or type(scale) not in (int, float)
                or not 0 < scale <= 2 or not re.fullmatch(r"[0-2](?:\.[0-9]{1,2})?", str(scale))):
            raise Stop("unsupported LoRA version or scale")
        seen.add(version)
    return entries


def check_style(item):
    look = item.get("look")
    if "look" in item and (type(look) is not str or not re.fullmatch(r"[A-Za-z0-9_.-]{1,32}", look)
                           or look == "default"):
        raise Stop("plan: invalid look (omit for default)")
    entries = check_loras(item.get("loras"))
    if (look == "none") != (entries == []):
        raise Stop("plan: empty loras requires look=none and vice versa")
    if not entries:
        # Probe both parts of the no-style contract without credentials or I/O.
        probe = dict(loras=[], trigger="test", prompt="plain", fix="fix")
        try:
            supported = fal_edit.edit_prompt(probe) == "plain, fix" and fal_edit.lora_list([], None) == []
        except (KeyError, TypeError, Stop):
            supported = False
        if not supported:
            raise Stop("plan: installed hand-edit does not support look=none")


def loras(label):
    """Strict compatibility with the pre-look image API."""
    if label == "none":
        return []
    if type(label) is not str or len(label) > 128:
        raise Stop("invalid LoRA label")
    entries = []
    for pair in label.split("+"):
        version, sep, scale = pair.partition(":")
        if sep and not re.fullmatch(r"[0-2](?:\.[0-9]{1,2})?", scale):
            raise Stop("invalid LoRA label")
        entries.append(dict(version=version, scale=float(scale or 1)))
    return check_loras(entries)


def response_style(item, meta):
    try:
        if "look" in item or "look" in meta or "loras" in meta:
            if meta["look"] != item.get("look", "default"):
                raise Stop("wrong look")
            entries = check_loras(meta["loras"])
            if "lora_version" in meta and loras(meta["lora_version"]) != entries:
                raise Stop("inconsistent LoRA label")
        else:
            entries = loras(meta["lora_version"])
        if entries != item["loras"]:
            raise Stop("wrong LoRA list")
        return entries
    except (KeyError, TypeError, Stop):
        raise StyleMismatch("image API look or LoRA metadata differs from plan") from None


def picture(token, batch, item, call=post, get=fetch, sleep=time.sleep, clock=time.monotonic):
    """(png, facts for the edit plan). Raises Unknown, or Stop with the API's own error word."""
    check_style(item)
    key = f"art-review:{batch}:{item['name']}"
    body = request_body(item)
    end = clock() + POLL_LIMIT
    while True:
        status, answer = call(token, key, body)
        if not isinstance(answer, dict):
            raise Stop("invalid image API response")
        if status == 200:
            break
        resumable = status == 202 or (status == 503 and answer.get("id"))
        if status == 409 and answer.get("state") == "submission_unknown":
            raise Unknown
        if not resumable:
            word = answer.get("error") or answer.get("state") or ""
            raise Stop(f"image API {status} {word if re.fullmatch('[a-z_]{0,40}', str(word)) else ''}".strip())
        if clock() + POLL_SECONDS > end:
            raise TimeoutError
        sleep(POLL_SECONDS)
    if type(answer.get("id")) is not str or not JOB.fullmatch(answer["id"]):
        raise Stop("image API returned an unexpected job id")
    meta = answer.get("metadata")
    if "template" in item and (not isinstance(meta, dict) or meta.get("template_id") != item["template"]):
        raise StyleMismatch("image API template differs from plan")
    entries = response_style(item, meta)
    try:
        url = answer["url"]
        generation = {k: meta["generation"][k] for k in ("num_inference_steps", "guidance_scale", "acceleration")}
        facts = dict(seed=meta["seed"], generation=generation, loras=entries, job=answer["id"],
                     look=item.get("look", "default"))
    except (KeyError, TypeError, ValueError, AttributeError):
        raise Stop("image API answer lacks the facts of the picture") from None
    png = get(url)
    return png, dict(facts, image_sha256=hashlib.sha256(png).hexdigest())
