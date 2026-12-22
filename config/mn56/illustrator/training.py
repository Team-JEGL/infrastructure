"""Single-version operations shared by the administrator and isolated worker."""
import json
import re
import struct
import zlib
from decimal import Decimal

import admin
from starlit import digest, inventory, pixels, require, verify_copy
from transfer import GENERATE, MAX_MODEL, TRAIN, TRAIN_V2, progress

DATA = "dataset/24.zip"
MODEL = "adapter/model.safetensors"
CONFIG_FILE = "adapter/config.json"
CHECKS = {"install", "fal", "r2", "visual_review", "metadata",
          "private_bucket", "exclusive_writer", "free_storage_and_requests",
          "reviewed_and_merged"}


class Ledger:
    """Administrator side only. Keep the existing exclusive admin lock throughout."""
    @staticmethod
    def path(name):
        require(name in ("train.second.intent", "train.third.intent", "train.accepted", "train-v2.accepted") or
                re.fullmatch(r"(upload|train|train-v2|generate|archive|preview)\.(intent|receipt)", name))
        return admin.state_directory() / "ledger" / ("starlit-v0001-" + name)

    def record(self, name, value):
        data = json.dumps(value, sort_keys=True).encode()
        require(len(data) <= 512)
        admin.save(self.path(name), data)

    def read(self, name):
        return json.loads(admin.read_record(self.path(name)))


def check_preview(data):
    # Encoders commonly split PNG scanlines across multiple IDAT chunks.
    require(data[:8] == b"\x89PNG\r\n\x1a\n")
    pos, blocks = 8, []
    while pos < len(data):
        length, kind = struct.unpack_from(">I4s", data, pos)
        end = pos + 8 + length
        require(end + 4 <= len(data) and len(blocks) < 4096)
        require(zlib.crc32(data[pos+4:end]) == struct.unpack_from(">I", data, end)[0])
        if kind == b"IHDR":
            require(pos == 8 and data[pos+8:end] == struct.pack(">II5B", 1024, 1024, 8, 2, 0, 0, 0))
            header = data[:end+4]
        elif kind == b"IDAT":
            require(pos >= 33)
            blocks.append(data[pos+8:end])
        else:
            require(kind == b"IEND" and not length and blocks and end+4 == len(data))
            body = b"IDAT" + b"".join(blocks)
            merged = struct.pack(">I", len(body)-4) + body + struct.pack(">I", zlib.crc32(body))
            pixels(header + merged + data[pos:])
            return
        pos = end + 4
    raise ValueError("missing PNG end")


def private_config(data):
    # Training settings may embed the signed dataset URL, even inside lists.
    def redact(value):
        if isinstance(value, dict):
            return {key: redact(item) for key, item in value.items()}
        if isinstance(value, list):
            return [redact(item) for item in value]
        if isinstance(value, str) and re.search(r"://|x-amz-", value, re.I):
            return "[redacted]"
        return value

    settings = json.loads(data)
    require(isinstance(settings, dict))
    cleaned = json.dumps(redact(settings), allow_nan=False).encode()
    require(not re.search(rb"://|x-amz-", cleaned, re.I))
    return cleaned


def check_weights(data):
    # Reject truncated files, HTML and pickle before retaining opaque weights.
    size, = struct.unpack("<Q", data[:8])
    require(2 <= size <= 10_000_000 and 8 + size < len(data))
    header = json.loads(data[8:8+size].decode())
    require(isinstance(header, dict))
    spans = []
    for key, tensor in header.items():
        if key == "__metadata__":
            continue
        require(isinstance(tensor, dict))
        width = {"F16": 2, "BF16": 2, "F32": 4}.get(tensor.get("dtype"))
        shape = tensor.get("shape")
        require(width is not None and isinstance(shape, list))
        for dimension in shape:
            require(type(dimension) is int and 0 < dimension <= MAX_MODEL // width)
            width *= dimension
        start, end = tensor["data_offsets"]
        require(type(start) is type(end) is int and end - start == width)
        spans.append((start, end))
    cursor = 0
    for start, end in sorted(spans):
        require(start == cursor)
        cursor = end
    require(cursor == len(data) - 8 - size)


class Run:
    def __init__(self, storage, queue, ledger, confirm):
        self.storage = storage
        self.queue = queue
        self.ledger = ledger
        self.confirm = confirm

    def upload(self, starter, dataset, copy, reviewed_hashes, checks):
        meta = inventory(starter, dataset)
        hashes = [meta["starter_sha256"], meta["dataset_sha256"], digest(copy)]
        require(hashes == reviewed_hashes and set(checks) == CHECKS
                and all(value is True for value in checks.values()))
        verify_copy(dataset, copy)
        scope = dict(hashes=hashes, target=self.storage.scope, trigger=meta["trigger"])
        require(self.confirm("upload", scope.copy()) is True)
        self.ledger.record("upload.intent", scope)
        require(self.storage.store(DATA, copy) == hashes[2])
        self.ledger.record("upload.receipt", scope)

    def scope(self):
        scope = self.ledger.read("upload.receipt")
        require(len(scope["hashes"]) == 3 and scope["target"] == self.storage.scope)
        return scope

    def submit(self, generation=False, *, v2=False):
        scope = self.scope()
        del scope["trigger"]
        if generation:
            operation, endpoint, name = "generate", GENERATE, MODEL
            receipt = self.ledger.read("archive.receipt")
            scope["weights"] = receipt["weights"]
            payload = dict(prompt=receipt["trigger"] + ", a moonlit library with an open book",
                           num_images=1, image_size={"width": 1024, "height": 1024},
                           output_format="png", enable_safety_checker=True)
            # No generation grant exists in the current order.
            require(self.confirm("separate_generation_approval", scope.copy()) is True)
        else:
            operation, endpoint = ("train-v2", TRAIN_V2) if v2 else ("train", TRAIN)
            name = DATA
            payload = dict(steps=1000, output_lora_format="fal", enable_safety_checker=True)
            scope.update(endpoint=endpoint, steps=1000, attempts=1)
            quote = self.confirm("official_usd_now", scope.copy())
            require(isinstance(quote, Decimal) and quote.is_finite()
                    and 0 < quote <= Decimal("6.40"))
            scope["usd"] = str(quote)
            require(self.confirm("admin_train_once", scope.copy()) is True)
        self.ledger.record(operation + ".intent", scope)
        url = self.storage.signed(name, share=True).url
        if generation:
            payload["loras"] = [{"path": url, "scale": 1.0}]
        else:
            payload["image_data_url"] = url
        result = self.queue.call(endpoint, payload)
        require(isinstance(result, dict))
        request_id = result.get("request_id")
        if not request_id and progress.get():
            progress.get().reason = "missing"
        require(isinstance(request_id, str))
        require(re.fullmatch("[a-zA-Z0-9_-]{1,128}", request_id))
        self.ledger.record(operation + ".receipt", request_id)

    def archive(self, *, v2=False):
        scope = self.scope()
        trigger = scope["trigger"]
        endpoint = TRAIN_V2 if v2 else TRAIN
        request_id = self.ledger.read("train-v2.receipt" if v2 else "train.receipt")
        result = self.queue.result(endpoint, request_id)
        weights = self.queue.download(result["diffusers_lora_file"], MAX_MODEL)
        check_weights(weights)
        receipt = dict(weights=digest(weights), trigger=trigger)
        self.ledger.record("archive.intent", receipt)
        self.storage.store(MODEL, weights)
        manifest = dict(dataset=scope["hashes"][2], weights=receipt["weights"],
                        endpoint=endpoint, steps=1000, request_id=request_id)
        self.storage.store("manifest/result.json", json.dumps(manifest).encode())
        self.ledger.record("archive.receipt", receipt)

    def archive_rescue(self, weights, config):
        scope = self.scope()
        check_weights(weights)
        cleaned = private_config(config)
        receipt = dict(weights=digest(weights), source_config=digest(config),
                       config=digest(cleaned), trigger=scope["trigger"])
        self.ledger.record("archive.intent", receipt)
        self.storage.store(MODEL, weights)
        self.storage.store(CONFIG_FILE, cleaned)
        manifest = dict(dataset=scope["hashes"][2], weights=receipt["weights"],
                        config=receipt["config"], endpoint=TRAIN_V2, steps=1000)
        self.storage.store("manifest/result.json", json.dumps(manifest).encode())
        self.ledger.record("archive.receipt", receipt)

    def preview(self):
        self.scope()
        result = self.queue.result(GENERATE, self.ledger.read("generate.receipt"))
        require(len(result["images"]) == 1 and result["has_nsfw_concepts"] == [False])
        image = self.queue.download(result["images"][0], 12_000_000)
        check_preview(image)
        self.ledger.record("preview.intent", digest(image))
        self.storage.store("preview/first.png", image)
        self.ledger.record("preview.receipt", digest(image))
