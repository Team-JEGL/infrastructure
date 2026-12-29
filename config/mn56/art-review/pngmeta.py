"""Keep the AI-origin marks: a composite is a new file, so the source's text chunks are copied."""
import json
import struct
import zlib

SIGNATURE = b"\x89PNG\r\n\x1a\n"
KEEP = (b"XML:com.adobe.xmp", b"MN56-Metadata")
REVIEW = b"MN56-Review"


MAX_SIDE, MAX_PIXELS = 2048, 2048 * 2048      # the largest picture fal draws


def size(png):
    """(width, height) from the header alone. ValueError when it is not a PNG of an allowed size."""
    if not png.startswith(SIGNATURE) or png[8:16] != b"\0\0\0\rIHDR" or len(png) < 33:
        raise ValueError("not a PNG")
    w, h = struct.unpack(">II", png[16:24])
    if not (1 <= w <= MAX_SIDE and 1 <= h <= MAX_SIDE and w * h <= MAX_PIXELS):
        raise ValueError(f"picture size {w}x{h} is outside the limit")
    return w, h


def chunks(png):
    if not png.startswith(SIGNATURE):
        raise ValueError("not a PNG")
    at = 8
    while at + 12 <= len(png):
        (length,) = struct.unpack(">I", png[at:at + 4])
        end = at + 12 + length
        if end > len(png):
            raise ValueError("truncated PNG")
        yield png[at + 4:at + 8], png[at + 8:end - 4], png[at:end]
        at = end


def marks(png):
    """The raw iTXt chunks written by the image API, in order."""
    return [raw for kind, data, raw in chunks(png) if kind == b"iTXt" and data.split(b"\0", 1)[0] in KEEP]


def marked(png):
    return any(b"trainedAlgorithmicMedia" in raw for raw in marks(png))


def carry(source, result, review):
    """result with the marks of source and the review summary right after IHDR."""
    data = REVIEW + b"\0\0\0\0\0" + json.dumps(review, ensure_ascii=False, sort_keys=True).encode()
    body = b"iTXt" + data
    extra = struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body))
    kind, _, header = next(chunks(result))
    if kind != b"IHDR":
        raise ValueError("no IHDR")
    end = len(SIGNATURE) + len(header)
    return result[:end] + b"".join(marks(source)) + extra + result[end:]
