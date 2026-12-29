"""Free, local steps: find hands and faces, cut the enlarged views, build the edit mask."""
import hashlib
import io
import math

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

import hands
import pngmeta

FACE_POINTS = slice(23, 91)      # COCO-WholeBody face landmarks in the DWPose output
FACE_MIN = 30                    # of 68; fewer means the face is turned away or not human-like
MAX_PARTS = 6                    # enlarged views per review
VIEW_SCALE, VIEW_SIDE, WHOLE_SIDE = 1.7, 768, 1024
FACE_SCALE = 1.25


def decode(png, expected=None):
    """The RGB picture. ValueError unless its header names an allowed (and the expected) size, before any pixel is read."""
    size = pngmeta.size(png)
    if expected is not None and size != tuple(expected):
        raise ValueError(f"picture size {size[0]}x{size[1]} is not the requested one")
    try:
        image = Image.open(io.BytesIO(png), formats=["PNG"])
        if image.size == size:
            return image.convert("RGB")
    except Exception:                           # Pillow raises many types for a broken file
        pass
    raise ValueError("broken PNG")


def look(models, image):
    """(hands, faces, arms). Only the local detectors decide where a part is."""
    found = hands.find_hands(models, image)
    arms, faces = [], []
    for box, _ in hands.yolo(models, "person", image, hands.PERSON_SCORE, hands.PERSON_IOU):
        if box[2] - box[0] < 2 or box[3] - box[1] < 2:
            continue
        points = hands.pose(models, image, box)
        for elbow, wrist in (hands.LEFT, hands.RIGHT):
            if points[elbow, 2] > hands.KEYPOINT_SCORE and points[wrist, 2] > hands.KEYPOINT_SCORE:
                arms.append((tuple(map(float, points[elbow, :2])), tuple(map(float, points[wrist, :2]))))
        face = points[FACE_POINTS]
        face = face[face[:, 2] > hands.KEYPOINT_SCORE]
        if len(face) >= FACE_MIN:
            x0, y0 = np.floor(face[:, :2].min(0)).astype(int)
            x1, y1 = np.ceil(face[:, :2].max(0)).astype(int)
            w, h = image.size
            area = [max(0, int(x0)), max(0, int(y0)), min(w, int(x1)), min(h, int(y1))]
            if area[2] - area[0] >= 16 and area[3] - area[1] >= 16:
                faces.append(dict(box=area, score=round(float(face[:, 2].mean()), 4)))
    faces.sort(key=lambda f: f["box"][0])
    return found, faces, arms


def region(image, part, arms):
    """(alpha, crop box, mask record) for one part, or ValueError when it cannot be edited."""
    hands.check_size(image.size)
    if part["kind"] == "hand":
        alpha, record = hands.build_mask(image.size, part, arms)
    else:
        grow = hands.MASK["dilate"]
        x0, y0, x1, y1 = hands.scaled(part["box"], FACE_SCALE, image.size)
        hard = Image.new("L", image.size, 0)
        ImageDraw.Draw(hard).ellipse([x0 - grow, y0 - grow, x1 + grow, y1 + grow], fill=255)
        soft = hard.filter(ImageFilter.GaussianBlur(hands.MASK["feather"] / 2))
        alpha = Image.fromarray(np.maximum(np.asarray(soft), np.asarray(hard)))
        record = dict(method="face", params=dict(scale=FACE_SCALE, dilate=grow, feather=hands.MASK["feather"]),
                      bbox=list(alpha.getbbox()), sha256=hashlib.sha256(alpha.tobytes()).hexdigest())
    return alpha, hands.crop_box(image.size, alpha.getbbox()), record


def find(models, image):
    """(parts to review, ids left out, arms). A part that cannot be redrawn carries the reason."""
    found, faces, arms = look(models, image)
    parts = [dict(id=f"hand-{h['id']}", kind="hand", box=h["box"], score=h["score"],
                  stop=None if h["target"] else "low_score") for h in found]
    parts += [dict(id=f"face-{n}", kind="face", box=f["box"], score=f["score"], stop=None)
              for n, f in enumerate(faces, 1)]
    for part in parts:
        if part["stop"] is None:
            try:
                region(image, part, arms)
            except ValueError:
                part["stop"] = "too_small_picture" if min(image.size) < hands.CROP["minimum"] else "too_large_part"
    by_size = sorted(parts, key=lambda p: -(p["box"][2] - p["box"][0]) * (p["box"][3] - p["box"][1]))
    kept = {p["id"] for p in by_size[:MAX_PARTS]}
    return [p for p in parts if p["id"] in kept], [p["id"] for p in parts if p["id"] not in kept], arms


def view(image, box):
    """The part with some surroundings, enlarged for the reviewer."""
    x0, y0, x1, y1 = hands.scaled(box, VIEW_SCALE, image.size)
    crop = image.crop((math.floor(x0), math.floor(y0), math.ceil(x1), math.ceil(y1)))
    k = VIEW_SIDE / max(crop.size)
    return crop.resize((max(1, round(crop.width * k)), max(1, round(crop.height * k))), Image.Resampling.LANCZOS)


def flat(image):
    """True for an empty or single-colour picture, which needs no paid look."""
    return float(np.asarray(image.convert("L").resize((64, 64)), dtype=np.float32).std()) < 2.0
