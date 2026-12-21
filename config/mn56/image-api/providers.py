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


class GenerationFailed(Exception):
    """The queue reported a terminal generation error."""


class Fal:
    def __init__(self, env):
        self.model = env.get("IMAGE_MODEL")
        self.weights = env.get("IMAGE_LORA", "")
        self.key = env.get("FAL_KEY")
        self.http = urllib3.PoolManager()

    def ready(self):
        return (
            self.model == MODEL
            and self.key
            and self.weights.startswith("https://")
            and urlsplit(self.weights).hostname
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

    def submit(self, prompt):
        if not self.ready():
            raise ValueError
        return self.read(
            QUEUE + self.model,
            {
                "prompt": prompt,
                "loras": [{"path": self.weights, "scale": 1}],
                "image_size": "square_hd",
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
        media = self.read(url)["images"][0]["url"]
        parsed = urlsplit(media)
        if (
            parsed.scheme != "https"
            or parsed.username is not None
            or parsed.port
            or not re.fullmatch(r"(?:[a-z0-9-]+\.)*fal\.media", parsed.netloc)
        ):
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

    def store(self, path, data):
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
                Metadata={"sha256": digest},
                IfNoneMatch="*",
            )
        else:
            if obj["Metadata"].get("sha256") != digest or obj["ContentLength"] != len(
                data
            ):
                raise ValueError

    def sign(self, path):
        return self.client.generate_presigned_url(
            "get_object", Params={"Bucket": self.bucket, "Key": path}, ExpiresIn=TTL
        )
