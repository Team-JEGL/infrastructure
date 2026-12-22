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
        # signer(key) -> presigned R2 GET URL. Never stored, logged or returned.
        self.signer = signer
        self.key = env.get("FAL_KEY")
        self.http = urllib3.PoolManager()

    def ready(self):
        # D64: inference runs only inside fal. Exactly one LoRA source is allowed:
        # a fal.media URL, or an R2 key handed to fal as a short presigned URL.
        if self.model != MODEL or not self.key:
            return False
        if self.weights and not self.lora_key:
            return fal_media(self.weights)
        return bool(
            self.lora_key
            and not self.weights
            and self.signer is not None
            and LORA_KEY.fullmatch(self.lora_key)
        )

    def read(self, url, payload=None, media=False):
        headers = {} if media else {"Authorization": "Key " + self.key}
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
            limit = (16 if media else 1) * 1024**2
            data = response.read(limit + 1, decode_content=False)
            if response.status not in (200, 201, 202) or len(data) > limit:
                raise ValueError
            return data if media else json.loads(data)

    def submit(self, plan):
        if (
            not self.ready()
            or type(plan.seed) is not int
            or not isinstance(plan.image_size, str)
            or plan.image_size not in SIZES
        ):
            raise ValueError
        return self.read(
            QUEUE + self.model,
            {
                "prompt": plan.prompt,
                "loras": [
                    {"path": self.weights or self.signer(self.lora_key), "scale": 1}
                ],
                "image_size": plan.image_size,
                "seed": plan.seed,
                "enable_safety_checker": True,
                "output_format": "png",
                "num_images": 1,
            },
        )["request_id"]

    def result(self, request_id):
        url = QUEUE + "fal-ai/flux-2/requests/" + request_id
        state = self.read(url + "/status")
        if state["status"] in ("IN_QUEUE", "IN_PROGRESS"):
            return None
        if state["status"] == "FAILED" or state.get("error") or state.get("error_type"):
            raise GenerationFailed
        if state["status"] != "COMPLETED":
            raise ValueError
        output = self.read(url)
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
