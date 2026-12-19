"""MN56 only. Inspect in memory and write a private inventory. No provider client."""
import hashlib
import io
import json
import os
from pathlib import Path
import re
import stat
import struct
import tempfile
import zipfile
import zlib

STARTER = {"Ggyaal_Illustrator/" + name for name in (
    "CEZAR.md", "README.md", "ggill.py", "manifest.json", "prompts.json",
    "requirements.txt", "review.html", "scene.txt", "test_offline.py")}
IDS = [f"{n:03}" for n in range(1, 25)]
PAIRS = {i + ext for i in IDS for ext in (".png", ".txt")}
LIMIT = 100_000_000


def require(ok):
    if not ok:
        raise ValueError("invalid input")


def digest(data):
    return hashlib.sha256(data).hexdigest()


def archive(data, expected):
    # Only classic ZIPs without comments, multi-disk records or prepended data.
    magic, disk, start, count, total, size, offset, comment = struct.unpack(
        "<4s4H2IH", data[-22:])
    require(magic == b"PK\x05\x06" and disk == start == comment == 0)
    require(count == total == len(expected) and size <= 65536)
    require(offset + size == len(data) - 22 and data.startswith(b"PK\x03\x04"))
    z = zipfile.ZipFile(io.BytesIO(data))
    require(len(z.filelist) == len(expected) and set(z.namelist()) == expected)
    require(sum(i.file_size for i in z.filelist) <= LIMIT)
    for i in z.filelist:
        require(i.orig_filename == i.filename and not i.extra and not i.flag_bits & 1)
        require(stat.S_IFMT(i.external_attr >> 16) in (0, stat.S_IFREG))
        require(not i.external_attr & 0x410)
        require(i.compress_type in (0, 8) and 0 < i.file_size <= 100 * i.compress_size)
        require(i.file_size <= (12_000_000 if i.filename.endswith(".png") else 500_000))
    return z


def read_member(z, data, name):
    info = z.getinfo(name)
    # Let zipfile check the local name and overlapping entries without reading
    # the payload. ZipExtFile.read() can inflate before trimming to file_size.
    with z.open(info):
        name_len, extra_len = struct.unpack_from("<HH", data, info.header_offset + 26)
        start = info.header_offset + 30 + name_len + extra_len
    packed = memoryview(data)[start:start + info.compress_size]
    require(len(packed) == info.compress_size)
    if info.compress_type == zipfile.ZIP_STORED:
        require(len(packed) == info.file_size)
        raw = bytes(packed)
    else:
        dec = zlib.decompressobj(-zlib.MAX_WBITS)
        raw = dec.decompress(packed, info.file_size + 1)
        require(dec.eof and not dec.unused_data and not dec.unconsumed_tail)
    require(len(raw) == info.file_size and zlib.crc32(raw) == info.CRC)
    return raw


def pixels(data):
    # Restricted to the delivered 8-bit RGB, non-interlaced PNG layout.
    require(data[:8] == b"\x89PNG\r\n\x1a\n")
    pos = 8
    chunks = {}
    while pos < len(data):
        length, kind = struct.unpack_from(">I4s", data, pos)
        end = pos + 8 + length
        require(kind not in chunks and end + 4 <= len(data))
        require(zlib.crc32(data[pos+4:end]) == struct.unpack_from(">I", data, end)[0])
        chunks[kind] = data[pos+8:end]
        pos = end + 4
    require(list(chunks) in ([b'IHDR', b'caBX', b'IDAT', b'IEND'],
                             [b'IHDR', b'IDAT', b'IEND']) and not chunks[b'IEND'])
    w, h, mode = struct.unpack(">II5s", chunks[b'IHDR'])
    require(mode == bytes([8, 2, 0, 0, 0]) and 0 < w <= 4096 and 0 < h <= 4096)
    stride = 3*w + 1
    dec = zlib.decompressobj()
    raw = dec.decompress(chunks[b'IDAT'], stride*h + 1)
    require(dec.eof and not dec.unused_data and len(raw) == stride*h)
    require(max(raw[::stride]) <= 4)
    return [w, h], digest(chunks[b'IHDR'] + raw)


def verify_copy(dataset, copy):
    # Called only after inventory validates the exact same immutable original.
    out = io.BytesIO()
    removed = False
    with archive(dataset, PAIRS) as source, zipfile.ZipFile(out, "w") as clean:
        for i in IDS:
            png = read_member(source, dataset, i+".png")
            # Validated layout starts with the signature and a 13-byte IHDR.
            length, kind = struct.unpack_from(">I4s", png, 33)
            if kind == b"caBX":
                png = png[:33] + png[45+length:]
                removed = True
            clean.writestr(zipfile.ZipInfo(i+".png"), png)
            clean.writestr(zipfile.ZipInfo(i+".txt"), read_member(source, dataset, i+".txt"))
    require(removed and out.getvalue() == copy)


def inventory(starter, data):
    with archive(starter, STARTER) as s, archive(data, PAIRS) as z:
        meta = json.loads(read_member(s, starter, "Ggyaal_Illustrator/manifest.json").decode())
        require(meta["sha256"] == digest(data) and len(meta["images"]) == len(IDS))
        trigger = meta["trigger"]
        require(re.fullmatch(r"[\w-]{1,64}", trigger, re.ASCII))
        rows, seen, captions = [], set(), set()
        for i, item in zip(IDS, meta["images"]):
            png, txt = read_member(z, data, i+".png"), read_member(z, data, i+".txt")
            size, fingerprint = pixels(png)
            caption = txt.decode().strip()
            require(item["id"] == i and item["size"] == size and item["sha256"] == digest(png))
            require(caption == item["caption"] and caption.startswith(trigger + ","))
            require(caption.count(trigger) == 1 and caption[len(trigger)+1:].strip())
            require(fingerprint not in seen and caption not in captions)
            seen.add(fingerprint)
            captions.add(caption)
            rows.append(dict(id=i, size=size, png_sha256=digest(png), txt_sha256=digest(txt)))
        return dict(dataset_sha256=digest(data), starter_sha256=digest(starter),
                    trigger=trigger, images=rows, rights_verified=False, dry_run=True,
                    approved=False, budget_cents=0, queue_enabled=False, training_endpoint=None)


def read_zip(path):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
        info = os.fstat(f.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_size <= LIMIT)
        data = f.read(LIMIT + 1)
        require(len(data) == info.st_size)
        return data


def main():
    base = Path.home() / "ggyaal-illustrator"
    incoming = base / "incoming"
    require(incoming.resolve(strict=True) == incoming)
    result = inventory(read_zip(incoming / "Ggyaal_Illustrator_Starter.zip"),
                       read_zip(incoming / "Ggyaal_Starlit_24.zip"))
    folder = Path(tempfile.mkdtemp(dir=base, prefix="starlit-private-"))
    fd = os.open(folder / "manifest.json", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as out:
        json.dump(result, out, indent=2)
    print("PASS dry-run", folder.name)


if __name__ == "__main__":
    try:
        main()
    except Exception:
        raise SystemExit("FAIL")
