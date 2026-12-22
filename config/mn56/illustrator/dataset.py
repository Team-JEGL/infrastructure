"""Training ZIP and manifest for starlit v0002 and later. Pure and deterministic.

The same build runs twice: once as the ordinary user in the private prep folder, and
again in memory by the upload worker, which uploads only when the rebuilt ZIP and
manifest equal the reviewed files byte for byte. No provider client, no network.

  python3 -IB dataset.py build [--style-version v0002]

reads ~/ggyaal-illustrator/incoming/<source> and the caption drafts in
~/.local/share/ggyaal-illustrator/<version>-prep/captions/NN.txt (original numbers),
and creates <version>-prep/dataset/NN.zip and manifest.json there without overwriting.
"""
import io
import json
import os
from pathlib import Path
import re
import stat
import struct
import sys
import zipfile
import zlib

if __name__ == "__main__":
    # -I leaves the script folder off sys.path, as in manual.py.
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import styles
from starlit import LIMIT, archive, digest, read_member, require

SIGNATURE = b"\x89PNG\r\n\x1a\n"
# Provenance (C2PA) removed before transfer, like v0001. No other ancillary chunk is accepted.
REMOVED = (b"caBX",)
CONVERTED = "rgba-on-white"
PNG_LIMIT = 12_000_000
CAPTION_LIMIT = 2000


def chunks(png):
    """Yield (kind, whole chunk bytes, body). Strict order: IHDR, caBX?, IDAT+, IEND."""
    require(png[:8] == SIGNATURE)
    pos, order, count = 8, [], 0
    while pos < len(png):
        require(pos + 8 <= len(png))
        length, kind = struct.unpack_from(">I4s", png, pos)
        end = pos + 8 + length
        count += 1
        require(end + 4 <= len(png) and count <= 4096)
        require(zlib.crc32(png[pos+4:end]) == struct.unpack_from(">I", png, end)[0])
        order.append(kind)
        yield kind, png[pos:end+4], png[pos+8:end]
        pos = end + 4
    # Encoders split scanlines across many consecutive IDAT chunks; that is accepted.
    shape = re.fullmatch(rb"IHDR(?:caBX)?(?:IDAT)+IEND", b"".join(order))
    require(shape is not None)


def decode(png, *, alpha=False):
    """Validate an 8-bit non-interlaced RGB (or RGBA when allowed) PNG.

    Returns (width, height, channels, filtered scanlines, chunks without caBX).
    """
    require(type(png) is bytes and 0 < len(png) <= PNG_LIMIT)
    header, idat, kept = None, [], []
    for kind, whole, body in chunks(png):
        if kind == b"IHDR":
            require(len(body) == 13)
            header = body
        elif kind == b"IDAT":
            idat.append(body)
        elif kind == b"IEND":
            require(not body)
        if kind not in REMOVED:
            kept.append(whole)
    width, height, depth, colour, compression, filtering, interlace = struct.unpack(">IIBBBBB", header)
    require(0 < width <= 4096 and 0 < height <= 4096 and depth == 8)
    require(compression == filtering == interlace == 0)
    require(colour == 2 or (alpha and colour == 6))
    channels = 3 if colour == 2 else 4
    stride = channels * width + 1
    dec = zlib.decompressobj()
    raw = dec.decompress(b"".join(idat), stride * height + 1)
    require(dec.eof and not dec.unused_data and not dec.unconsumed_tail and len(raw) == stride * height)
    require(max(raw[::stride]) <= 4)
    return width, height, channels, raw, kept


def unfilter(raw, width, height, channels):
    """Reverse PNG filters 0-4 (PNG 3rd ed. 7.3, 9) to plain pixel rows."""
    size = width * channels
    rows, prior = [], bytearray(size)
    for y in range(height):
        start = y * (size + 1)
        kind, line = raw[start], bytearray(raw[start+1:start+1+size])
        if kind == 1:
            for i in range(channels, size):
                line[i] = (line[i] + line[i-channels]) & 255
        elif kind == 2:
            for i in range(size):
                line[i] = (line[i] + prior[i]) & 255
        elif kind == 3:
            for i in range(size):
                left = line[i-channels] if i >= channels else 0
                line[i] = (line[i] + ((left + prior[i]) >> 1)) & 255
        elif kind == 4:
            for i in range(size):
                a = line[i-channels] if i >= channels else 0
                b = prior[i]
                c = prior[i-channels] if i >= channels else 0
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                line[i] = (line[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        rows.append(bytes(line))
        prior = line
    return rows


def png_chunk(kind, body):
    return struct.pack(">I", len(body)) + kind + body + struct.pack(">I", zlib.crc32(kind + body))


# White background: out = (c*a + 255*(255-a)) / 255, rounded half up.
BLEND = [bytes((c * a + 255 * (255 - a) + 127) // 255 for c in range(256)) for a in range(256)]


def flatten(png):
    """RGBA composited over white, written as a single-IDAT 8-bit RGB PNG."""
    width, height, channels, raw, _ = decode(png, alpha=True)
    require(channels == 4)
    out = bytearray()
    for row in unfilter(raw, width, height, 4):
        out.append(0)
        for i in range(0, len(row), 4):
            table = BLEND[row[i+3]]
            out += bytes((table[row[i]], table[row[i+1]], table[row[i+2]]))
    header = struct.pack(">IIBBBBB", width, height, 8, 2, 0, 0, 0)
    return SIGNATURE + png_chunk(b"IHDR", header) + png_chunk(b"IDAT", zlib.compress(bytes(out), 9)) \
        + png_chunk(b"IEND", b"")


def clean(png, *, alpha=False):
    """Return (training PNG, converted flag, fingerprint). Metadata removed as in v0001."""
    width, height, channels, raw, kept = decode(png, alpha=alpha)
    if channels == 4:
        png = flatten(png)
        width, height, channels, raw, kept = decode(png)
        converted = True
    else:
        converted = False
    stored = SIGNATURE + b"".join(kept)
    # The stored copy holds IHDR, IDAT and IEND only.
    require({kind for kind, _, _ in chunks(stored)} == {b"IHDR", b"IDAT", b"IEND"})
    return stored, converted, (width, height), digest(kept[0] + raw)


def source_archive(data, config):
    """The delivered source ZIP: one folder entry and NN.png members, nothing else."""
    source = config["source"]
    require(type(data) is bytes and len(data) <= LIMIT and digest(data) == source["sha256"])
    folder = source["folder"]
    expected = {folder} | {f"{folder}{i}.png" for i in styles.ids(source["count"])}
    magic, disk, start, count, total, size, offset, comment = struct.unpack("<4s4H2IH", data[-22:])
    require(magic == b"PK\x05\x06" and disk == start == comment == 0)
    require(count == total == len(expected) and size <= 65536)
    require(offset + size == len(data) - 22 and data.startswith(b"PK\x03\x04"))
    z = zipfile.ZipFile(io.BytesIO(data))
    require(len(z.filelist) == len(expected) and set(z.namelist()) == expected)
    require(sum(i.file_size for i in z.filelist) <= LIMIT)
    for i in z.filelist:
        require(i.orig_filename == i.filename and not i.flag_bits & 1)
        if i.filename == folder:
            require(i.file_size == 0 and stat.S_IFMT(i.external_attr >> 16) in (0, stat.S_IFDIR))
            continue
        require(stat.S_IFMT(i.external_attr >> 16) in (0, stat.S_IFREG) and not i.external_attr & 0x400)
        require(i.compress_type in (0, 8) and 0 < i.file_size <= 100 * i.compress_size)
        require(i.file_size <= PNG_LIMIT)
    return z


def check_caption(text, trigger):
    require(type(text) is str and 0 < len(text) <= CAPTION_LIMIT and text == text.strip())
    require(text.isascii() and text.isprintable())
    require(text.startswith(trigger + ", ") and text.count(trigger) == 1 and text[len(trigger)+2:].strip())
    return text


def encode(document):
    return json.dumps(document, sort_keys=True, indent=2, ensure_ascii=True).encode() + b"\n"


def build(source, captions, name=None):
    """captions: original NN -> caption text. Returns (zip bytes, manifest bytes)."""
    name = name or styles.version()
    require(name != "v0001")
    config = styles.dataset(name)
    trigger = config["trigger"]
    require(type(captions) is dict and set(captions) == {item[0] for item in config["images"]})
    out, rows, seen, texts = io.BytesIO(), [], set(), set()
    with source_archive(source, config) as z, zipfile.ZipFile(out, "w") as packed:
        for excluded in config["excluded"]:
            png = read_member(z, source, config["source"]["folder"] + excluded["source"] + ".png")
            require(digest(png) == excluded["sha256"])
        for number, (original, expected) in zip(styles.ids(config["count"]), config["images"]):
            png = read_member(z, source, config["source"]["folder"] + original + ".png")
            require(digest(png) == expected)
            stored, converted, size, fingerprint = clean(png, alpha=original in config["flatten_alpha"])
            # Only the configured pictures may be RGBA; each of them must be converted.
            require(converted == (original in config["flatten_alpha"]))
            caption = check_caption(captions[original], trigger)
            require(fingerprint not in seen and caption not in texts)
            seen.add(fingerprint)
            texts.add(caption)
            txt = (caption + "\n").encode()
            packed.writestr(zipfile.ZipInfo(number + ".png"), stored)
            packed.writestr(zipfile.ZipInfo(number + ".txt"), txt)
            rows.append(dict(id=number, source=original, source_sha256=expected, png_sha256=digest(stored),
                             txt_sha256=digest(txt), size=list(size),
                             converted=CONVERTED if converted else None, caption=caption))
    data = out.getvalue()
    names = {n + ext for n in styles.ids(config["count"]) for ext in (".png", ".txt")}
    archive(data, names).close()
    manifest = dict(version=name, style=config["style"], trigger=trigger, data=config["data"],
                    dataset_sha256=digest(data), count=config["count"],
                    source=dict(name=config["source"]["name"], sha256=config["source"]["sha256"]),
                    excluded=config["excluded"], metadata_removed=[k.decode() for k in REMOVED],
                    converted=[row["id"] for row in rows if row["converted"]], images=rows)
    return data, encode(manifest)


def verify(source, data, manifest, name=None):
    """Worker side. Rebuild from the source and the manifest captions; both must match."""
    require(type(manifest) is bytes and len(manifest) <= 1_000_000)
    document = json.loads(manifest)
    require(type(document) is dict and type(document.get("images")) is list)
    captions = {}
    for row in document["images"]:
        require(type(row) is dict and type(row.get("source")) is str and row["source"] not in captions)
        captions[row["source"]] = row.get("caption")
    rebuilt = build(source, captions, name)
    require(rebuilt == (data, manifest))
    return dict(trigger=document["trigger"], count=document["count"], dataset_sha256=digest(data))


def prep_folder(name):
    return Path.home() / ".local/share/ggyaal-illustrator" / f"{name}-prep"


def read_private(path, limit):
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
        info = os.fstat(f.fileno())
        require(stat.S_ISREG(info.st_mode) and info.st_size <= limit and info.st_uid == os.getuid())
        data = f.read(limit + 1)
        require(len(data) == info.st_size)
        return data


def write_new(path, data):
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, "wb") as out:
        out.write(data)
        out.flush()
        os.fsync(out.fileno())


def main(args):
    name = "v0002"
    if args[1:2] == ["--style-version"]:
        require(len(args) == 3)
        name = args[2]
    require(args[:1] == ["build"] and len(args) in (1, 3) and name in styles.VERSIONS and name != "v0001")
    config = styles.dataset(name)
    prep = prep_folder(name)
    require(prep.resolve(strict=True) == prep)
    source = read_private(Path.home() / "ggyaal-illustrator/incoming" / config["source"]["name"], LIMIT)
    captions = {}
    for original, _ in config["images"]:
        text = read_private(prep / "captions" / (original + ".txt"), CAPTION_LIMIT + 2).decode()
        require(text.endswith("\n") and not text.endswith("\n\n"))
        captions[original] = text[:-1]
    data, manifest = build(source, captions, name)
    folder = prep / "dataset"
    if not os.path.lexists(folder):
        folder.mkdir(mode=0o700)
    info = folder.lstat()
    require(stat.S_ISDIR(info.st_mode) and stat.S_IMODE(info.st_mode) == 0o700 and info.st_uid == os.getuid())
    names = config["inputs"]
    # Same order as the upload prompts: source, manifest, training ZIP.
    write_new(folder / names[2], data)
    write_new(folder / names[1], manifest)
    for label, blob in zip(names, (source, manifest, data)):
        print(f"{label} {digest(blob)}")
    print("PASS build", folder)


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
    except Exception:
        raise SystemExit("FAIL")
