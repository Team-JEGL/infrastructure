"""Manual worker primitives. No CLI, environment lookup or automatic retries."""
from contextvars import ContextVar
import http.client
import json
import re
from urllib.parse import urlsplit

from starlit import digest, require

PREFIX = "ggyaal-illustrator/styles/first/v0001/"
TRAIN = "fal-ai/flux-2-trainer"
GENERATE = "fal-ai/flux-2/lora"
MAX_MODEL = 1_000_000_000


# One worker per invocation. Only these constants and an HTTP integer cross
# the diagnostic channel. Zero means no status line was received.
REASONS = {
    "prepare": "사전 검사 실패", "connect": "연결 실패", "timeout": "시간 초과",
    "transport": "통신 실패", "http": "HTTP 거절", "length": "응답 길이 오류",
    "format": "응답 형식 오류", "missing": "접수 번호 없음", "ledger": "원장 기록 실패",
    "worker": "작업자 통신 실패",
}
progress = ContextVar("progress", default=None)


class Progress:
    def __init__(self, accepted=None):
        self.accepted = accepted
        self.stage = "준비"
        self.set("prepare", "전송 전", 0)

    def set(self, reason, sent, status):
        require(type(reason) is str and reason in REASONS and sent in ("전송 전", "전송됨", "불명"))
        require(type(status) is int and (status == 0 or 100 <= status <= 599))
        self.reason, self.sent, self.status = reason, sent, status

    def packet(self):
        self.set(self.reason, self.sent, self.status)
        return ["failure", self.reason, self.sent, self.status]


def exchange(method, url, headers, body, limit):
    parts = urlsplit(url)
    require(parts.scheme == "https" and parts.netloc == parts.hostname)
    conn = http.client.HTTPSConnection(parts.hostname, timeout=60)
    state = progress.get() or Progress()
    state.set("connect", "전송 전", 0)
    try:
        conn.connect()
        state.set("transport", "불명", 0)
        conn.request(method, parts.path + ("?" + parts.query if parts.query else ""),
                     body=body, headers=headers)
        state.sent = "전송됨"
        response = conn.getresponse()
        state.set("http" if not 200 <= response.status < 300 else "format",
                  "전송됨", response.status)
        if method == "POST" and 200 <= response.status < 300 and state.accepted:
            state.accepted(response.status)
        require(response.status in ((200, 201, 202) if method == "POST" else (200,)))
        state.reason = "length"
        lengths = response.headers.get_all("Content-Length", [])
        if lengths:
            require(len(lengths) == 1 and not response.headers.get("Transfer-Encoding"))
            require(re.fullmatch("[0-9]+", lengths[0]) and int(lengths[0]) <= limit)
        data = response.read(limit + 1)
        require(not lengths or len(data) == int(lengths[0]))
        require(len(data) <= limit)
        state.reason = "format"
        return data
    except TimeoutError:
        state.reason = "timeout"
        raise
    except http.client.IncompleteRead:
        state.reason = "length"
        raise
    except OSError:
        if state.reason != "connect":
            state.reason = "transport"
        raise
    except http.client.HTTPException:
        state.reason = "format"
        raise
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
