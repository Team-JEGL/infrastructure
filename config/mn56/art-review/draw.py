"""Ask the local image API for a picture. The service itself is not changed or imported.

The idempotency key is derived from the batch and picture names, so running again never
draws twice: the API answers with the same job.
"""
import hashlib
import http.client
import json
import re
import time
from urllib.parse import urlsplit

from fal_edit import Stop

HOST, PORT, PATH = "127.0.0.1", 8787, "/v1/images"
R2_HOST = re.compile(r"[a-f0-9]{32}\.r2\.cloudflarestorage\.com")
JOB = re.compile(r"[0-9a-f]{32}")
LIMIT = 16 * 1024 * 1024
POLL_SECONDS, POLL_LIMIT = 4, 600


class Unknown(Exception):
    """The image API itself does not know whether fal took the job. It never submits that job again."""


def post(token, key, body):
    conn = http.client.HTTPConnection(HOST, PORT, timeout=60)
    try:
        conn.request("POST", PATH, json.dumps(body).encode(), {
            "Content-Type": "application/json", "Authorization": "Bearer " + token, "Idempotency-Key": key})
        response = conn.getresponse()
        return response.status, json.loads(response.read(1_000_000))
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


def loras(label):
    """[{version, scale}] from the lora_version of a finished job ("v0001" or "v0001:1+v0002:0.3")."""
    out = []
    for item in label.split("+"):
        version, _, scale = item.partition(":")
        out.append(dict(version=version, scale=float(scale or 1)))
    return out


def picture(token, batch, item, call=post, get=fetch, sleep=time.sleep, clock=time.monotonic):
    """(png, facts for the edit plan). Raises Unknown, or Stop with the API's own error word."""
    key = f"art-review:{batch}:{item['name']}"
    body = dict(mode="free", prompt=item["prompt"], image_size=item["image_size"])
    end = clock() + POLL_LIMIT
    while True:
        status, answer = call(token, key, body)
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
    try:
        meta, url = answer["metadata"], answer["url"]
        generation = {k: meta["generation"][k] for k in ("num_inference_steps", "guidance_scale", "acceleration")}
        facts = dict(seed=meta["seed"], generation=generation, loras=loras(meta["lora_version"]), job=answer["id"])
    except (KeyError, TypeError, ValueError, AttributeError):
        raise Stop("image API answer lacks the facts of the picture") from None
    png = get(url)
    return png, dict(facts, image_sha256=hashlib.sha256(png).hexdigest())
