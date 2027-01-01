"""Manual worker primitives. No CLI, environment lookup or automatic retries."""
from contextvars import ContextVar
import http.client
import json
import re
from urllib.parse import urlsplit

import styles
from starlit import digest, require

# v0001 historical prefix. Storage uses styles.prefix() for the selected version.
PREFIX = "ggyaal-illustrator/styles/first/v0001/"
TRAIN = "fal-ai/flux-2-trainer"
TRAIN_V2 = "fal-ai/flux-2-trainer-v2"
GENERATE = "fal-ai/flux-2/lora"
MAX_MODEL = 1_000_000_000


# One worker per invocation. Only these constants and an HTTP integer cross
# the diagnostic channel. Zero means no status line was received.
REASONS = {
    "prepare": "사전 검사 실패", "connect": "연결 실패", "timeout": "시간 초과",
    "transport": "통신 실패", "http": "HTTP 거절", "length": "응답 길이 오류",
    "format": "응답 형식 오류", "missing": "접수 번호 없음", "ledger": "원장 기록 실패",
    "balance": "잔액 소진/계정 잠금", "scope": "키 권한·범위", "endpoint": "엔드포인트 접근 제한",
    "auth": "인증 실패", "input": "입력 오류", "unknown_json": "알 수 없는 사유(JSON)",
    "unknown_text": "알 수 없는 사유(비 JSON)", "unknown_limit": "알 수 없는 사유(4096바이트 한도)",
    "unreadable": "알 수 없는 사유(읽기 실패)",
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


# Match only diagnostic fields. Provider text and headers never cross the socket.
FAL_HINTS = {
    "balance": ("exhausted balance", "balance exhausted", "insufficient balance", "insufficient credits",
                "account locked", "locked account", "user is locked", "spending limit", "spend limit",
                "out of credits", "balance depleted", "account is locked", "balance is exhausted", "spending cap"),
    "endpoint": ("endpoint access", "access to this endpoint", "access to the endpoint",
                 "access to model", "access to this model", "model not allowed", "model restriction",
                 "endpoint not allowed", "model access", "cannot access endpoint", "access to endpoint",
                 "access to this application", "model is not allowed", "restricted endpoint"),
    "scope": ("insufficient permission", "missing permission", "insufficient scope", "key scope",
              "invalid scope", "required scope", "key permission", "permission denied for api key"),
    "auth": ("invalid api key", "invalid key", "invalid credentials", "authentication required",
             "unauthorized", "authentication failed"),
    "input": ("validation error", "invalid input", "invalid parameter", "field required"),
}


def fal_rejection(response):
    header = response.headers.get("X-Fal-Error-Type")
    try:
        raw = response.read(4096)
    except (OSError, http.client.HTTPException, ValueError):
        return "unreadable"
    try:
        payload = json.loads(raw.decode("utf-8"))
        unknown = "unknown_json"
    except (ValueError, RecursionError):
        # A partial JSON document can contain unrelated fields or reflected input.
        payload = "" if raw.lstrip().startswith((b"{", b"[")) else raw.decode("utf-8", errors="replace")
        unknown = "unknown_limit" if len(raw) == 4096 else "unknown_text"

    if response.status == 422:
        return "input"

    def fields(value):
        if isinstance(value, str):
            yield value
        elif isinstance(value, list):
            for item in value:
                yield from fields(item)
        elif isinstance(value, dict):
            for key in ("detail", "type", "error_type", "error", "message", "msg", "code"):
                if key in value:
                    yield from fields(value[key])

    try:
        messages = [re.sub(r"[-_ ]+", " ", msg.lower()) for msg in fields([header, payload])]
    except RecursionError:
        return unknown
    for reason, hints in FAL_HINTS.items():
        if any(hint in msg for msg in messages for hint in hints):
            return reason
    return {401: "auth"}.get(response.status, unknown)


def require_new_submission():
    # This standalone tool has no server-reviewed badge/frame registry.
    # No local prompt, sample-set name or operator confirmation grants that scope.
    raise ValueError("R-21: new standalone training and generation are closed")


def exchange(method, url, headers, body, limit):
    if method.upper() == "POST":
        require_new_submission()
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
        if parts.hostname == "queue.fal.run" and 400 <= response.status < 500:
            state.reason = fal_rejection(response)
            raise ValueError
        if method == "POST" and 200 <= response.status < 300 and state.accepted:
            state.accepted(response.status)
        pending_status = (method == "GET" and response.status == 202
                          and parts.hostname == "queue.fal.run"
                          and re.fullmatch(r"/[^/]+/[^/]+/requests/[a-zA-Z0-9_-]{1,128}/status", parts.path))
        require(pending_status or response.status in ((200, 201, 202) if method == "POST" else (200,)))
        state.reason = "length"
        lengths = response.headers.get_all("Content-Length", [])
        if lengths:
            require(len(lengths) == 1 and not response.headers.get("Transfer-Encoding"))
            require(re.fullmatch("[0-9]+", lengths[0]) and int(lengths[0]) <= limit)
        data = response.read(limit + 1)
        require(not lengths or len(data) == int(lengths[0]))
        require(len(data) <= limit)
        state.reason = "format"
        if pending_status:
            # A contradictory 202 must never authorize the result GET.
            require(json.loads(data)["status"] in ("IN_QUEUE", "IN_PROGRESS"))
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
        self.root = f"https://{account}.r2.cloudflarestorage.com/{bucket}/"
        self.base = self.root + styles.prefix()
        self.version = styles.version()
        self.scope = digest(self.base.encode())
        self.credentials = credentials
        self.permit = permit

    def signed(self, name, data=None, share=False):
        # Names belong to the version this storage was created for, never another one.
        require(self.version == styles.version())
        if self.version == styles.BLEND:
            # Only blend-<set>/NN.png and manifest.json under styles/first/blend/.
            require(re.fullmatch(r"blend-[a-z0-9]+(?:-[a-z0-9]+){0,4}/(?:0[1-9]\.png|manifest\.json)", name))
        else:
            require(name == styles.data() or
                    re.fullmatch(r"adapter/model\.safetensors|adapter/config\.json|manifest/result\.json|preview/first\.png"
                                 r"|samples/" + self.version + r"-[a-z0-9]+(?:-[a-z0-9]+){0,4}/(?:0[1-9]\.png|manifest\.json)", name))
        return self._sign(self.base + name, data, share)

    def scope_of(self, version):
        """Upload target digest of a stored version, as its upload.receipt records it."""
        require(version in styles.VERSIONS)
        return digest((self.root + styles.prefix(version)).encode())

    def shared_adapter(self, version):
        # Blend storage only: a 15-minute GET URL for one stored version's weights, never a PUT.
        require(self.version == styles.version() == styles.BLEND and version in styles.VERSIONS)
        return self._sign(self.root + styles.prefix(version) + "adapter/model.safetensors", None, True)

    def _sign(self, url, data, share):
        from botocore.auth import S3SigV4Auth, S3SigV4QueryAuth
        from botocore.awsrequest import AWSRequest
        put = data is not None
        require(not (share and put))
        req = AWSRequest(method="PUT" if put else "GET", url=url,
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
        if payload is not None:
            require_new_submission()
        method = "POST" if payload is not None else "GET"
        headers = {"Authorization": "Key " + self.key, "Content-Type": "application/json",
                   "X-Fal-No-Retry": "1", "X-Fal-Store-IO": "0",
                   "X-Fal-Request-Start-Timeout": "600"}
        body = json.dumps(payload).encode() if payload is not None else None
        require(self.permit(method, path) is True)
        return json.loads(exchange(method, "https://queue.fal.run/" + path,
                                   headers, body, 1_000_000))

    def result(self, endpoint, request_id):
        require(endpoint in (TRAIN, TRAIN_V2, GENERATE) and re.fullmatch("[a-zA-Z0-9_-]{1,128}", request_id))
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
