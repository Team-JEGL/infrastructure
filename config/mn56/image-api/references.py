"""Private, operator-registered PNG inputs for one fixed-size edit."""
import hashlib
import importlib.util
import json
import math
import os
import stat
import struct
import zlib
from pathlib import Path

SIZE = (1024, 1024)
MAX_BYTES = 5 * 1024**2


def edit_helpers():
    # Production installs the standalone hand-edit module beside this file.
    path = Path(__file__).with_name("fal_edit.py")
    if not path.exists():
        path = path.parent.parent / "hand-edit" / "fal_edit.py"
    spec = importlib.util.spec_from_file_location("fal_edit", path)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


def validate_png(data, *, size=SIZE):
    # Restrict to metadata-free, non-interlaced RGB8. Validate all scanlines
    # with bounded inflation, including filter bytes and the end of the stream.
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise ValueError
    pos = 8
    compressed = bytearray()
    while True:
        length, kind = struct.unpack_from(">I4s", data, pos)
        end = pos + 8 + length
        crc, = struct.unpack_from(">I", data, end)
        if crc != zlib.crc32(data[pos + 4:end]):
            raise ValueError
        chunk = data[pos + 8:end]
        if pos == 8:
            if kind != b"IHDR" or chunk != struct.pack(">IIBBBBB", *size, 8, 2, 0, 0, 0):
                raise ValueError
        elif kind == b"IDAT":
            compressed.extend(chunk)
        elif kind == b"IEND" and not length and end + 4 == len(data):
            break
        else:
            raise ValueError
        pos = end + 4
    stride = 1 + size[0] * 3
    expected = stride * size[1]
    decoder = zlib.decompressobj()
    raw = decoder.decompress(compressed, expected + 1)
    if (len(raw) != expected or not decoder.eof or decoder.unused_data
            or max(raw[::stride]) > 4):
        raise ValueError


def load(root, ref, digest):
    directory = root / "references"
    if directory.is_symlink() or directory.stat().st_mode & 0o077:
        raise ValueError
    fd = os.open(directory / (ref + ".png"), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as source:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                or info.st_mode & 0o077 or not 0 < info.st_size <= MAX_BYTES):
            raise ValueError
        data = source.read(MAX_BYTES + 1)
    if len(data) != info.st_size or hashlib.sha256(data).hexdigest() != digest:
        raise ValueError
    validate_png(data)
    return data


def quote(fal, helpers):
    response = fal.read(helpers.PRICING, edit=True)
    rows = [p for p in response["prices"] if p["endpoint_id"] == helpers.ENDPOINT]
    if len(rows) != 1 or rows[0]["unit"].lower() not in ("megapixel", "megapixels", "processed megapixel", "processed megapixels"):
        raise ValueError
    unit = helpers.parse_price(json.dumps(response))
    if unit != 0.021:
        raise ValueError
    # Official 1 MP input + 1 MP output example. Reserve hand-edit's
    # rounded MP count and the highest documented LoRA multiplier.
    return dict(unit_usd=unit, estimated_usd=2 * unit,
                reserved_cents=math.ceil(helpers.estimate(unit, SIZE) * 250))
