"""Single-version operations shared by the administrator and isolated worker."""
import json
import os
from pathlib import Path
import re
import stat
import struct
import zlib
from decimal import Decimal

import admin
import dataset
import styles
import transfer
from starlit import digest, inventory, pixels, require, verify_copy
from transfer import GENERATE, MAX_MODEL, TRAIN, TRAIN_V2, progress

# v0001 names. Run and manual use styles.data() and previews() for the selected version.
DATA = "dataset/24.zip"
MODEL = "adapter/model.safetensors"
CONFIG_FILE = "adapter/config.json"
# One FLUX.2 LoRA 1024x1024 image is about 1.05 MP x USD 0.021 = 0.022.
GENERATION_LIMIT = Decimal("0.03")
GENERATION_STEPS = 28
SEED = 560056
RAW_LIMIT = 12_000_000
# Root-only local copy of the downloaded preview, kept before any format check.
PREVIEWS = Path("/var/lib/ggyaal-illustrator/preview")
RAW_NAME = "first.raw"
CHECKS = {"install", "fal", "r2", "visual_review", "metadata",
          "private_bucket", "exclusive_writer", "free_storage_and_requests",
          "reviewed_and_merged"}


class Ledger:
    """Administrator side only. Keep the existing exclusive admin lock throughout."""
    @staticmethod
    def path(name, version=None):
        if version is not None:
            # A blend set reads, never writes, the receipts of the versions it combines.
            require(styles.version() == styles.BLEND and version in styles.VERSIONS
                    and name in ("upload.receipt", "archive.receipt"))
            return admin.state_directory() / "ledger" / (styles.ledger_prefix(version) + name)
        require(name in ("train.second.intent", "train.third.intent", "train.accepted", "train-v2.accepted",
                         "preview.raw") or
                re.fullmatch(r"(upload|train|train-v2|generate|archive|preview)\.(intent|receipt)", name) or
                re.fullmatch(r"sample-" + styles.version() + r"-[a-z0-9]+(?:-[a-z0-9]+){0,4}\.(?:intent|manifest\.(?:intent|receipt)|"
                             r"0[1-9]\.(?:intent|receipt|rejected|failed|raw|invalid|store\.(?:intent|receipt)))", name))
        # starlit-v0001-* stays as recorded; every later version has its own names.
        return admin.state_directory() / "ledger" / (styles.ledger_prefix() + name)

    def record(self, name, value):
        data = json.dumps(value, sort_keys=True).encode()
        require(len(data) <= 512)
        admin.save(self.path(name), data)

    def read(self, name, version=None):
        return json.loads(admin.read_record(self.path(name, version)))

    def keep(self, data):
        # Exclusive root-only original. A failed format check never removes it.
        require(type(data) is bytes and 0 < len(data) <= RAW_LIMIT)
        require(not os.path.lexists(self.path("preview.raw")))
        path = preview_folder() / RAW_NAME
        admin.save(path, data)
        info = path.lstat()
        admin.trusted(info, stat.S_IFREG | 0o600)
        require(info.st_nlink == 1 and info.st_size == len(data))
        self.record("preview.raw", dict(sha256=digest(data), size=len(data)))


def previews():
    """v0001 keeps /var/lib/ggyaal-illustrator/preview; later versions use preview-vNNNN beside it."""
    return PREVIEWS if styles.version() == "v0001" else PREVIEWS.with_name("preview-" + styles.version())


def preview_folder():
    # The parent is prepared by the administrator like the rescue directory.
    folder = previews()
    admin.trusted(folder.parent.lstat(), stat.S_IFDIR | 0o700)
    if not os.path.lexists(folder):
        folder.mkdir(mode=0o700)
        fd = os.open(folder.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
        try:
            os.fsync(fd)
        finally:
            os.close(fd)
    admin.trusted(folder.lstat(), stat.S_IFDIR | 0o700)
    return folder


# PNG 3rd ed. 5.4: ancillary chunks never change decoded pixels and may be ignored.
# Only these known ones are accepted. Unknown chunks, PLTE and other critical
# chunks are still rejected. Fixed-size colour and density chunks are kept in the
# stored copy; text, time and ICC data may carry prompts or URLs and are dropped.
KEPT = {b"sRGB": 1, b"gAMA": 4, b"cHRM": 32, b"pHYs": 9}
LENGTHS = KEPT | {b"tIME": 7}
DROPPED = {b"tEXt", b"zTXt", b"iTXt", b"tIME", b"iCCP"}
# Provenance (C2PA caBX) is kept byte for byte in the private copy. Its content is
# never parsed or printed; only its CRC, position and single occurrence are checked.
OPAQUE = {b"caBX"}
# 5.6 ordering: colour space and pHYs precede IDAT. These appear at most once.
BEFORE_IDAT = {b"sRGB", b"gAMA", b"cHRM", b"pHYs", b"iCCP", b"caBX"}
SINGLE = BEFORE_IDAT | {b"tIME"}


def check_preview(data):
    """Validate the PNG and return the private copy: text/time/ICC dropped, caBX kept opaque."""
    # Encoders commonly split PNG scanlines across multiple IDAT chunks.
    require(data[:8] == b"\x89PNG\r\n\x1a\n")
    pos, blocks, idat, kept, seen, count = 8, [], [], [], set(), 0
    while pos < len(data):
        length, kind = struct.unpack_from(">I4s", data, pos)
        end = pos + 8 + length
        # Count every chunk, including repeatable text chunks.
        count += 1
        require(end + 4 <= len(data) and count <= 4096)
        require(zlib.crc32(data[pos+4:end]) == struct.unpack_from(">I", data, end)[0])
        whole, body = data[pos:end+4], data[pos+8:end]
        if kind == b"IHDR":
            require(pos == 8 and body == struct.pack(">II5B", 1024, 1024, 8, 2, 0, 0, 0))
            header = data[:end+4]
        elif kind == b"IDAT":
            # IDAT chunks must be consecutive.
            require(pos >= 33 and (not blocks or previous == b"IDAT"))
            blocks.append(body)
            idat.append(whole)
        elif kind == b"IEND":
            require(not length and blocks and end+4 == len(data))
            require(not {b"sRGB", b"iCCP"} <= seen)
            joined = b"IDAT" + b"".join(blocks)
            merged = struct.pack(">I", len(joined)-4) + joined + struct.pack(">I", zlib.crc32(joined))
            pixels(header + merged + data[pos:])
            return header + b"".join(kept + idat) + data[pos:]
        else:
            require(pos >= 33 and (kind in KEPT or kind in OPAQUE or kind in DROPPED))
            require(kind not in SINGLE or kind not in seen)
            require(kind not in BEFORE_IDAT or not blocks)
            require(kind not in LENGTHS or length == LENGTHS[kind])
            if kind in OPAQUE:
                kept.append(whole)
            if kind in KEPT:
                require(kind != b"sRGB" or body[0] <= 3)
                require(kind != b"pHYs" or body[8] <= 1)
                kept.append(whole)
        seen.add(kind)
        previous = kind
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

    def upload(self, first, second, third, reviewed_hashes, checks):
        require(set(checks) == CHECKS and all(value is True for value in checks.values()))
        if styles.version() == "v0001":
            # starter, delivered 24 pairs, reviewed clean copy
            meta = inventory(first, second)
            hashes = [meta["starter_sha256"], meta["dataset_sha256"], digest(third)]
            require(hashes == reviewed_hashes)
            verify_copy(second, third)
            copy, trigger = third, meta["trigger"]
        else:
            # source ZIP, manifest, built training ZIP: rebuilt here and compared byte for byte.
            # As in v0001, hashes[2] is the uploaded training ZIP.
            hashes = [digest(first), digest(second), digest(third)]
            require(hashes == reviewed_hashes)
            meta = dataset.verify(first, third, second)
            copy, trigger = third, meta["trigger"]
        scope = dict(hashes=hashes, target=self.storage.scope, trigger=trigger)
        require(self.confirm("upload", scope.copy()) is True)
        self.ledger.record("upload.intent", scope)
        require(self.storage.store(styles.data(), copy) == digest(copy))
        self.ledger.record("upload.receipt", scope)

    def scope(self):
        scope = self.ledger.read("upload.receipt")
        require(len(scope["hashes"]) == 3 and scope["target"] == self.storage.scope)
        return scope

    def submit(self, generation=False, *, v2=False):
        transfer.require_new_submission()
        scope = self.scope()
        del scope["trigger"]
        if generation:
            operation, endpoint, name = "generate", GENERATE, MODEL
            receipt = self.ledger.read("archive.receipt")
            # Fixed steps and seed make the single sample reproducible from the intent.
            scope.update(weights=receipt["weights"], endpoint=GENERATE, steps=GENERATION_STEPS,
                         seed=SEED, attempts=1)
            payload = dict(prompt=receipt["trigger"] + ", a moonlit library with an open book",
                           num_images=1, image_size={"width": 1024, "height": 1024},
                           num_inference_steps=GENERATION_STEPS, seed=SEED,
                           output_format="png", enable_safety_checker=True)
            quote = self.confirm("official_usd_now", scope.copy())
            require(isinstance(quote, Decimal) and quote.is_finite()
                    and 0 < quote <= GENERATION_LIMIT)
            scope["usd"] = str(quote)
            require(self.confirm("separate_generation_approval", scope.copy()) is True)
        else:
            operation, endpoint = ("train-v2", TRAIN_V2) if v2 else ("train", TRAIN)
            name = styles.data()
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
        image = self.queue.download(result["images"][0], RAW_LIMIT)
        # X-Fal-Store-IO: 0 means the result expires. Keep the original before checking it.
        self.ledger.keep(image)
        self.store_preview(image)

    def preview_local(self, image, expected):
        """Store the already kept root-only original. No fal request is made."""
        self.scope()
        self.ledger.read("generate.receipt")
        require(type(image) is bytes and 0 < len(image) <= RAW_LIMIT)
        require(dict(sha256=digest(image), size=len(image)) == expected)
        self.store_preview(image)

    def store_preview(self, image):
        stored = check_preview(image)
        receipt = dict(raw=digest(image), stored=digest(stored))
        self.ledger.record("preview.intent", receipt)
        self.storage.store("preview/first.png", stored)
        self.ledger.record("preview.receipt", receipt)
