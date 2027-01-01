import base64
import hashlib
import json
import re
from urllib.parse import urlsplit

import botocore.session
import urllib3
from botocore.config import Config
from botocore.exceptions import ClientError

MODEL = "fal-ai/flux-2/lora"
QUEUE = "https://queue.fal.run/"
TTL = 300
# fal presets only. Each is at most 1 MP, so the per-job cost reservation holds.
SIZES = frozenset(
    (
        "square_hd",
        "square",
        "portrait_4_3",
        "portrait_16_9",
        "landscape_4_3",
        "landscape_16_9",
    )
)
# D64 (user-approved): an R2 LoRA reaches fal only as a short presigned GET.
LORA_TTL = 600
LORA_KEY = re.compile(r"(?:[A-Za-z0-9_-]+/)*[A-Za-z0-9_.-]+\.safetensors")
# IMAGE_LORAS: one style blending 2-3 R2 LoRAs, each "version:scale:key", comma separated,
# e.g. v0001:0.8:<v0001 key>,v0002:0.4:<v0002 key>. fal takes at most 3 loras (scale
# 0-4); ours are (0, 2] in steps of 0.01. Exclusive with IMAGE_LORA and IMAGE_LORA_R2_KEY.
MAX_LORAS = 3
LORA_LABEL = re.compile(r"[A-Za-z0-9_.-]{1,32}")
LORA_SCALE = re.compile(r"[0-2](?:\.[0-9]{1,2})?")


# Sent explicitly so a fal default change cannot silently change output for a seed.
# Values come from IMAGE_STEPS, IMAGE_GUIDANCE, IMAGE_ACCELERATION and
# IMAGE_PROMPT_EXPANSION (schema ranges checked) and are recorded in metadata.
GENERATION = {
    "num_inference_steps": 28,
    "guidance_scale": 2.5,
    "acceleration": "regular",
    "enable_prompt_expansion": False,
}
ACCELERATION = frozenset(("none", "regular", "high"))
REQUEST_ID = re.compile(r"[a-zA-Z0-9_.:-]{1,128}")
# Queue URLs carry the fal key, so only this exact host is ever polled.
QUEUE_HOST = "queue.fal.run"
QUEUE_PATH = re.compile(r"/fal-ai/flux-2(?:/[a-z0-9-]+)*/requests/")


def parse_loras(text):
    """[(version, scale, key)] from IMAGE_LORAS; ValueError if malformed."""
    if not isinstance(text, str):
        raise ValueError
    loras = []
    for item in text.split(","):
        parts = item.split(":")
        if len(parts) != 3:
            raise ValueError
        version, scale, key = parts
        if (
            not LORA_LABEL.fullmatch(version)
            or not LORA_SCALE.fullmatch(scale)
            or not 0 < float(scale) <= 2
            or not LORA_KEY.fullmatch(key)
        ):
            raise ValueError
        loras.append((version, float(scale), key))
    if not 2 <= len(loras) <= MAX_LORAS or len({v for v, _, _ in loras}) != len(loras) \
            or len({k for _, _, k in loras}) != len(loras):
        raise ValueError
    return loras


def lora_label(loras):
    """Combination shown as lora_version, e.g. v0001:0.8+v0002:0.4."""
    return "+".join(f"{version}:{scale:g}" for version, scale, _ in loras)


def generation(env):
    """Explicit FLUX.2 inference settings from env; ValueError if out of range."""
    steps = env.get("IMAGE_STEPS", "").strip() or "28"
    guidance = env.get("IMAGE_GUIDANCE", "").strip() or "2.5"
    acceleration = env.get("IMAGE_ACCELERATION", "").strip() or "regular"
    expansion = env.get("IMAGE_PROMPT_EXPANSION", "").strip() or "false"
    if (
        not re.fullmatch(r"[0-9]{1,2}", steps)
        or not re.fullmatch(r"[0-9]{1,2}(?:\.[0-9]{1,3})?", guidance)
        or expansion not in ("true", "false")
    ):
        raise ValueError
    params = {
        "num_inference_steps": int(steps),
        "guidance_scale": float(guidance),
        "acceleration": acceleration,
        "enable_prompt_expansion": expansion == "true",
    }
    if not valid_generation(params):
        raise ValueError
    return params


def valid_generation(params):
    return (
        isinstance(params, dict)
        and set(params) == set(GENERATION)
        and type(params["num_inference_steps"]) is int
        and 4 <= params["num_inference_steps"] <= 50
        and type(params["guidance_scale"]) in (int, float)
        and 0 <= params["guidance_scale"] <= 20
        and params["acceleration"] in ACCELERATION
        and type(params["enable_prompt_expansion"]) is bool
    )


def queue_ticket(data):
    """request_id + status_url/response_url from a queue submit; ValueError if
    the URLs are not plain https://queue.fal.run URLs for that request id."""
    if not isinstance(data, dict):
        raise ValueError
    rid, status, response = (
        data.get("request_id"),
        data.get("status_url"),
        data.get("response_url"),
    )
    if (
        not isinstance(rid, str)
        or not REQUEST_ID.fullmatch(rid)
        or rid in (".", "..")
        or not isinstance(status, str)
        or not isinstance(response, str)
        or status != response + "/status"
    ):
        raise ValueError
    parsed = urlsplit(response)
    if (
        parsed.scheme != "https"
        or parsed.netloc != QUEUE_HOST
        or parsed.query
        or parsed.fragment
        # urlsplit drops tabs/newlines and empty ?/# - require the exact rebuilt form.
        or response != "https://" + QUEUE_HOST + parsed.path
        or not parsed.path.endswith("/requests/" + rid)
        or not QUEUE_PATH.fullmatch(parsed.path[: -len(rid)])
    ):
        raise ValueError
    return {"request_id": rid, "status_url": status, "response_url": response}


class StatusError(ValueError):
    """A refused fal response. Only the HTTP status, never a URL or body."""

    def __init__(self, status):
        super().__init__(status)
        self.status = status


class DownloadFailed(StatusError):
    """The result file itself, not the queue, was refused."""


class OutputUnavailable(DownloadFailed):
    pass


class GenerationFailed(Exception):
    """The queue reported a terminal generation error."""


class UnsafeContent(Exception):
    """fal's safety checker flagged the output, or did not report on it."""


def fal_media(url, query=False):
    parsed = urlsplit(url)
    return (
        parsed.scheme == "https"
        and parsed.username is None
        and not parsed.port
        and (query or not parsed.query)
        and re.fullmatch(r"(?:[a-z0-9-]+\.)*fal\.media", parsed.netloc) is not None
    )


class Fal:
    def __init__(self, env, signer=None):
        self.model = env.get("IMAGE_MODEL")
        self.weights = env.get("IMAGE_LORA", "")
        self.lora_key = env.get("IMAGE_LORA_R2_KEY", "")
        self.loras = env.get("IMAGE_LORAS", "")
        # signer(key) -> presigned R2 GET URL. Never stored, logged or returned.
        self.signer = signer
        # Text generation uses FAL_KEY and reference edits FAL_EDIT_KEY. Neither
        # ever stands in for the other.
        self.key = env.get("FAL_KEY")
        self.edit_key = env.get("FAL_EDIT_KEY", "").strip()
        self.http = urllib3.PoolManager()

    def ready(self, edit=False):
        # D64: inference runs only inside fal. Exactly one LoRA source is allowed:
        # a fal.media URL, or an R2 key handed to fal as a short presigned URL.
        if self.model != MODEL or not (self.edit_key if edit else self.key):
            return False
        if self.loras:
            # A blend: R2 keys only, each signed per submit like IMAGE_LORA_R2_KEY.
            if self.weights or self.lora_key or self.signer is None:
                return False
            try:
                parse_loras(self.loras)
            except ValueError:
                return False
            return True
        if self.weights and not self.lora_key:
            return fal_media(self.weights)
        return bool(
            self.lora_key
            and not self.weights
            and self.signer is not None
            and LORA_KEY.fullmatch(self.lora_key)
        )

    def read(self, url, payload=None, media=False, edit=False):
        if payload is not None and not (self.model == "fal-ai/flux-2" and url == QUEUE + self.model):
            raise ValueError
        return self._request(url, payload, media, edit)

    def _request(self, url, payload=None, media=False, edit=False):
        headers = {}
        if not media:
            key = self.edit_key if edit else self.key
            if not key:
                raise ValueError
            headers["Authorization"] = "Key " + key
        if payload and url == QUEUE + MODEL + "/edit":
            headers.update({
                "X-Fal-No-Retry": "1",
                "X-Fal-Store-IO": "0",
                "X-Fal-Object-Lifecycle-Preference": '{"expiration_duration_seconds":3600}',
            })
        response = self.http.request(
            "POST" if payload else "GET",
            url,
            headers=headers,
            json=payload,
            retries=False,
            redirect=False,
            preload_content=False,
            timeout=urllib3.Timeout(connect=5, read=25),
        )
        with response:
            if media and response.status in (403, 404, 410):
                raise OutputUnavailable(response.status)
            if media and response.status != 200:
                raise DownloadFailed(response.status)
            limit = (16 if media else 1) * 1024**2
            data = response.read(limit + 1, decode_content=False)
            if response.status not in (200, 201, 202) or len(data) > limit:
                raise (DownloadFailed if media else StatusError)(response.status)
            return data if media else json.loads(data)

    def submit(self, plan):
        edit = plan.reference is not None
        if (
            plan.reviewed != (plan.prompt, edit)
            or not self.ready(edit)
            or type(plan.seed) is not int
            or not isinstance(plan.image_size, str)
            or plan.image_size not in SIZES
            or not valid_generation(plan.params)
        ):
            raise ValueError
        # Same inline PNG transport as hand-edit. Never persist input bytes.
        extra = {}
        endpoint = self.model
        if edit:
            endpoint = MODEL + "/edit"
            extra["image_urls"] = [
                "data:image/png;base64," + base64.b64encode(plan.reference).decode()
            ]
        return queue_ticket(self._request(
            QUEUE + endpoint,
            {
                "prompt": plan.prompt,
                "loras": self.lora_list(plan.selection),
                "image_size": plan.image_size,
                "seed": plan.seed,
                "enable_safety_checker": True,
                "output_format": "png",
                "num_images": 1,
                **plan.params,
                **extra,
            },
            edit=edit,
        ))

    def lora_list(self, selection=None):
        # Fresh presigned URLs per submit, never stored on the object.
        sources = parse_loras(self.loras) if self.loras else [("", 1, self.lora_key)]
        if selection is None:
            selection = enumerate(scale for _, scale, _ in sources)
        return [{"path": self.weights or self.signer(sources[index][2]), "scale": scale}
                for index, scale in selection]

    def result(self, ticket, edit=False):
        # Only URLs fal returned for this request, re-checked after the DB round trip.
        ticket = queue_ticket(ticket)
        state = self.read(ticket["status_url"], edit=edit)
        if state["status"] in ("IN_QUEUE", "IN_PROGRESS"):
            return None
        if state["status"] == "FAILED" or state.get("error") or state.get("error_type"):
            raise GenerationFailed
        if state["status"] != "COMPLETED":
            raise ValueError
        output = self.read(ticket["response_url"], edit=edit)
        if output.get("has_nsfw_concepts") != [False]:
            raise UnsafeContent
        media = output["images"][0]["url"]
        if not fal_media(media, query=True):
            raise ValueError
        return self.read(media, media=True)


class R2:
    def __init__(self, env):
        account = env["R2_ACCOUNT_ID"]
        if not re.fullmatch("[a-f0-9]{32}", account):
            raise ValueError
        self.bucket = env["R2_BUCKET"]
        self.client = botocore.session.get_session().create_client(
            "s3",
            region_name="auto",
            endpoint_url=f"https://{account}.r2.cloudflarestorage.com",
            aws_access_key_id=env["R2_ACCESS_KEY_ID"],
            aws_secret_access_key=env["R2_SECRET_ACCESS_KEY"],
            config=Config(
                signature_version="s3v4",
                s3={"addressing_style": "path"},
                connect_timeout=5,
                read_timeout=25,
                retries={"max_attempts": 0},
                request_checksum_calculation="when_required",
            ),
        )

    def store(self, path, data, metadata=None):
        target = {"Bucket": self.bucket, "Key": path}
        digest = hashlib.sha256(data).hexdigest()
        try:
            obj = self.client.head_object(**target)
        except ClientError as exc:
            if exc.response["Error"]["Code"] not in ("404", "NoSuchKey"):
                raise
            self.client.put_object(
                **target,
                Body=data,
                ContentType="image/png",
                Metadata={**(metadata or {}), "sha256": digest},
                IfNoneMatch="*",
            )
        else:
            if obj["Metadata"].get("sha256") != digest or obj["ContentLength"] != len(
                data
            ):
                raise ValueError

    def sign(self, path, ttl=TTL):
        if type(ttl) is not int or not 0 < ttl <= 900:
            raise ValueError
        return self.client.generate_presigned_url(
            "get_object", Params={"Bucket": self.bucket, "Key": path}, ExpiresIn=ttl
        )
