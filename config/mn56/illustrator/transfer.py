"""Manual worker primitives. No CLI, environment lookup or automatic retries."""
import http.client
import json
import re
from urllib.parse import urlsplit

from starlit import digest, require

PREFIX = "ggyaal-illustrator/styles/first/v0001/"
TRAIN = "fal-ai/flux-2-trainer"
GENERATE = "fal-ai/flux-2/lora"
MAX_MODEL = 1_000_000_000


def exchange(method, url, headers, body, limit):
    parts = urlsplit(url)
    require(parts.scheme == "https" and parts.netloc == parts.hostname)
    conn = http.client.HTTPSConnection(parts.hostname, timeout=60)
    try:
        conn.request(method, parts.path + ("?" + parts.query if parts.query else ""),
                     body=body, headers=headers)
        response = conn.getresponse()
        require(response.status in ((200, 201, 202) if method == "POST" else (200,)))
        lengths = response.headers.get_all("Content-Length", [])
        if lengths:
            require(len(lengths) == 1 and not response.headers.get("Transfer-Encoding"))
            require(re.fullmatch("[0-9]+", lengths[0]) and int(lengths[0]) <= limit)
        data = response.read(limit + 1)
        require(not lengths or len(data) == int(lengths[0]))
        require(len(data) <= limit)
        return data
    finally:
        conn.close()


class Storage:
    def __init__(self, account, bucket, credentials, permit):
        require(re.fullmatch("[a-f0-9]{32}", account))
        require(re.fullmatch("[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", bucket))
        self.base = f"https://{account}.r2.cloudflarestorage.com/{bucket}/{PREFIX}"
        self.scope = digest(self.base.encode())
        self.credentials = credentials
        self.permit = permit

    def signed(self, name, data=None, share=False):
        from botocore.auth import S3SigV4Auth, S3SigV4QueryAuth
        from botocore.awsrequest import AWSRequest
        require(re.fullmatch(r"dataset/24\.zip|adapter/model\.safetensors|manifest/result\.json|preview/first\.png", name))
        put = data is not None
        require(not (share and put))
        req = AWSRequest(method="PUT" if put else "GET", url=self.base + name,
                         data=data, headers={"If-None-Match": "*"} if put else {})
        signer = S3SigV4QueryAuth if share else S3SigV4Auth
        signer(self.credentials, "s3", "auto", **({"expires": 900} if share else {})).add_auth(req)
        return req

    def store(self, name, data):
        for body in (data, None):
            req = self.signed(name, body)
            require(self.permit(self.scope, req.method, name, digest(data)) is True)
            result = exchange(req.method, req.url, dict(req.headers), body,
                              1024 if body is not None else len(data))
        require(digest(result) == digest(data))
        return digest(data)


class Pending(ValueError):
    """The provider accepted the request but has no result yet."""


class Queue:
    def __init__(self, key, permit):
        self.key = key
        self.permit = permit

    def call(self, path, payload=None):
        method = "POST" if payload is not None else "GET"
        headers = {"Authorization": "Key " + self.key, "Content-Type": "application/json",
                   "X-Fal-No-Retry": "1", "X-Fal-Store-IO": "0",
                   "X-Fal-Request-Start-Timeout": "600"}
        body = json.dumps(payload).encode() if payload is not None else None
        require(self.permit(method, path) is True)
        return json.loads(exchange(method, "https://queue.fal.run/" + path,
                                   headers, body, 1_000_000))

    def result(self, endpoint, request_id):
        require(endpoint in (TRAIN, GENERATE) and re.fullmatch("[a-zA-Z0-9_-]{1,128}", request_id))
        # fal queue lookups use owner/app only, even for /lora.
        path = "/".join(endpoint.split("/")[:2]) + "/requests/" + request_id
        status = self.call(path + "/status")
        require(status["request_id"] == request_id and not status.get("error"))
        if status["status"] in ("IN_QUEUE", "IN_PROGRESS"):
            raise Pending
        require(status["status"] == "COMPLETED")
        return self.call(path)

    def download(self, file, limit):
        url = file["url"]
        parts = urlsplit(url)
        require(parts.scheme == "https" and not parts.fragment and
                re.fullmatch(r"(?:[a-z0-9-]+\.)*fal\.media", parts.netloc))
        require(self.permit("GET", parts.netloc) is True)
        data = exchange("GET", url, {}, None, limit)
        require(data and file.get("file_size") in (None, len(data)))
        return data
