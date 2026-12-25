"""Local, deterministic hand finding, masking, cropping and compositing. CPU only, no network.

Models (pinned in models.json, verified by sha256 before loading):
- deepghs anime_hand_detection hand_detect_v1.0_s (YOLOv8 ONNX): hand boxes.
- deepghs anime_person_detection person_detect_v1.1_m (YOLOv8 ONNX): person boxes for DWPose.
- yzd-v DWPose dw-ll_ucoco_384 (RTMPose ONNX): elbow and wrist points.

Pre- and post-processing follow dghs-imgutils 0.19 (yolo_predict, dwpose_estimate) so the
service never downloads anything at run time. Review AI coordinates are never an input.
"""
import hashlib
import json
import math
import os
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw, ImageFilter

MODELS = Path(__file__).resolve().parent / "models.json"
HAND_SCORE = 0.5          # target hands only at or above this score
HAND_REPORT = 0.3         # 0.3..0.5 shown as "uncertain", never edited
HAND_IOU = 0.7
PERSON_SCORE = 0.3
PERSON_IOU = 0.5
KEYPOINT_SCORE = 0.3
YOLO_SIZE = 640
POSE_SIZE = (288, 384)    # DWPose input (w, h)
# COCO-WholeBody (mmpose order) indices of the model output.
LEFT, RIGHT = (7, 9), (8, 10)   # (elbow, wrist)

# Mask parameters (DESIGN.md "마스크 만들기"). Recorded with every mask.
MASK = dict(box_scale=1.35, wrist_reach=0.5, forearm=0.45, capsule=0.6,
            fallback_scale=1.8, dilate=16, feather=24)
CROP = dict(factor=1.6, minimum=768, maximum=1024, align=16)


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for block in iter(lambda: f.read(1 << 20), b""):
            h.update(block)
    return h.hexdigest()


def model_table(path=MODELS):
    with open(path, "rb") as f:
        table = json.load(f)
    for name, item in table.items():
        if set(item) != {"repo", "revision", "file", "sha256", "size", "license"}:
            raise ValueError("models.json: unexpected fields for " + name)
    return table


def model_path(folder, name, table=None):
    """Path of a verified model file. Raises if missing or the hash differs."""
    item = (table or model_table())[name]
    path = Path(folder) / (name + ".onnx")
    info = os.stat(path, follow_symlinks=False)
    if not os.path.isfile(path) or os.path.islink(path) or info.st_size != item["size"]:
        raise ValueError(f"model {name}: missing or wrong size")
    if sha256_file(path) != item["sha256"]:
        raise ValueError(f"model {name}: sha256 mismatch")
    return path


class Models:
    """Lazy onnxruntime sessions on CPU, one thread pool per process."""

    def __init__(self, folder, table=None):
        import onnxruntime as ort
        options = ort.SessionOptions()
        options.log_severity_level = 3
        self.sessions = {}
        for name in ("hand", "person", "dwpose"):
            path = model_path(folder, name, table)
            self.sessions[name] = ort.InferenceSession(
                str(path), sess_options=options, providers=["CPUExecutionProvider"])

    def run(self, name, data):
        session = self.sessions[name]
        return session.run(None, {session.get_inputs()[0].name: data})


# --- YOLO ---------------------------------------------------------------------------------

def nms(boxes, scores, iou):
    x1, y1, x2, y2 = boxes.T
    areas = (x2 - x1 + 1) * (y2 - y1 + 1)
    order = scores.argsort()[::-1]
    keep = []
    while order.size:
        i = order[0]
        keep.append(int(i))
        xx1, yy1 = np.maximum(x1[i], x1[order[1:]]), np.maximum(y1[i], y1[order[1:]])
        xx2, yy2 = np.minimum(x2[i], x2[order[1:]]), np.minimum(y2[i], y2[order[1:]])
        inter = np.maximum(0.0, xx2 - xx1 + 1) * np.maximum(0.0, yy2 - yy1 + 1)
        overlap = inter / (areas[i] + areas[order[1:]] - inter)
        order = order[np.where(overlap <= iou)[0] + 1]
    return keep


def yolo(models, name, image, conf, iou):
    """[(x0, y0, x1, y1), score] in image pixels, sorted by score (highest first)."""
    w, h = image.size
    data = np.asarray(image.resize((YOLO_SIZE, YOLO_SIZE)), dtype=np.float32) / 255.0
    output = models.run(name, data.transpose(2, 0, 1)[None])[0][0]
    if output.shape[0] != 5:
        raise ValueError("unexpected detector output")
    keep = output[4] > conf
    found = output[:, keep].T
    if not found.size:
        return []
    cx, cy, bw, bh, score = found.T
    boxes = np.stack([cx - bw / 2, cy - bh / 2, cx + bw / 2, cy + bh / 2], axis=1)
    rows = []
    for i in nms(boxes, score, iou):
        x0, y0, x1, y1 = boxes[i]
        sx, sy = w / YOLO_SIZE, h / YOLO_SIZE
        box = (max(0, round(x0 * sx)), max(0, round(y0 * sy)), min(w, round(x1 * sx)), min(h, round(y1 * sy)))
        rows.append((box, float(score[i])))
    return rows


# --- DWPose -------------------------------------------------------------------------------

def pose(models, image, person_box):
    """133 x (x, y, score) keypoints for one person box (imgutils _dwpose_* equivalent)."""
    pw, ph = POSE_SIZE
    x0, y0, x1, y1 = person_box
    center = np.array([(x0 + x1) / 2, (y0 + y1) / 2])
    scale = np.array([(x1 - x0) * 1.25, (y1 - y0) * 1.25])
    if scale[0] > scale[1] * pw / ph:
        scale = np.array([scale[0], scale[0] * ph / pw])
    else:
        scale = np.array([scale[1] * pw / ph, scale[1]])
    # rot = 0: a pure scale + translate. PIL AFFINE maps output -> input pixels.
    k = scale[0] / pw
    ox, oy = center[0] - scale[0] / 2, center[1] - scale[1] / 2
    crop = image.transform((pw, ph), Image.Transform.AFFINE, (k, 0, ox, 0, k, oy),
                           resample=Image.Resampling.BILINEAR)
    data = (np.asarray(crop, dtype=np.float32) - [123.675, 116.28, 103.53]) / [58.395, 57.12, 57.375]
    simcc_x, simcc_y = models.run("dwpose", data.transpose(2, 0, 1)[None].astype(np.float32))
    sx, sy = simcc_x[0], simcc_y[0]
    locs = np.stack([sx.argmax(1), sy.argmax(1)], axis=1).astype(np.float64) / 2.0
    vals = np.minimum(sx.max(1), sy.max(1))
    points = locs / [pw, ph] * scale + center - scale / 2
    return np.concatenate([points, vals[:, None]], axis=1)


def arms(models, image):
    """[(elbow, wrist)] for every detected person and side with both points confident."""
    found = []
    for box, _ in yolo(models, "person", image, PERSON_SCORE, PERSON_IOU):
        if box[2] - box[0] < 2 or box[3] - box[1] < 2:
            continue
        keypoints = pose(models, image, box)
        for elbow, wrist in (LEFT, RIGHT):
            if keypoints[elbow, 2] > KEYPOINT_SCORE and keypoints[wrist, 2] > KEYPOINT_SCORE:
                found.append((tuple(map(float, keypoints[elbow, :2])), tuple(map(float, keypoints[wrist, :2]))))
    return found


# --- Hands --------------------------------------------------------------------------------

def find_hands(models, image):
    """Hands numbered #1.. left to right. Only score >= HAND_SCORE are edit targets."""
    rows = yolo(models, "hand", image, HAND_REPORT, HAND_IOU)
    rows.sort(key=lambda r: ((r[0][0] + r[0][2]) / 2, r[0][1]))
    return [dict(id=n, box=list(box), score=round(score, 4), target=score >= HAND_SCORE)
            for n, (box, score) in enumerate(rows, 1)]


def scaled(box, factor, size):
    x0, y0, x1, y1 = box
    cx, cy, hw, hh = (x0 + x1) / 2, (y0 + y1) / 2, (x1 - x0) * factor / 2, (y1 - y0) * factor / 2
    w, h = size
    return [max(0.0, cx - hw), max(0.0, cy - hh), min(float(w), cx + hw), min(float(h), cy + hh)]


def rect_distance(point, box):
    x, y = point
    dx = max(box[0] - x, 0, x - box[2])
    dy = max(box[1] - y, 0, y - box[3])
    return math.hypot(dx, dy)


def nearest_arm(box, arm_list):
    """The arm whose wrist lies within wrist_reach x box diagonal of the box, else None."""
    diag = math.hypot(box[2] - box[0], box[3] - box[1])
    best = None
    for elbow, wrist in arm_list:
        d = rect_distance(wrist, box)
        if d <= MASK["wrist_reach"] * diag and (best is None or d < best[0]):
            best = (d, elbow, wrist)
    return None if best is None else best[1:]


def capsule(draw, a, b, radius):
    draw.line([a, b], fill=255, width=max(1, int(round(2 * radius))))
    for x, y in (a, b):
        draw.ellipse([x - radius, y - radius, x + radius, y + radius], fill=255)


def build_mask(size, hand, arm_list):
    """(alpha L image, record). alpha is 0 outside, 255 fully replaced, feathered between."""
    box = hand["box"]
    hard = Image.new("L", size, 0)
    draw = ImageDraw.Draw(hard)
    arm = nearest_arm(box, arm_list)
    grow = MASK["dilate"]   # dilation drawn exactly: every shape grows by `grow` pixels

    def rectangle(r):
        draw.rounded_rectangle([r[0] - grow, r[1] - grow, r[2] + grow, r[3] + grow], radius=grow, fill=255)

    if arm is not None:
        elbow, wrist = arm
        rectangle(scaled(box, MASK["box_scale"], size))
        radius = MASK["capsule"] * min(box[2] - box[0], box[3] - box[1]) / 2 + grow
        reach = (wrist[0] + MASK["forearm"] * (elbow[0] - wrist[0]),
                 wrist[1] + MASK["forearm"] * (elbow[1] - wrist[1]))
        centre = ((box[0] + box[2]) / 2, (box[1] + box[3]) / 2)
        capsule(draw, centre, wrist, radius)   # joins the hand to the wrist
        capsule(draw, wrist, reach, radius)    # wrist and part of the forearm
        method = "pose"
    else:
        rectangle(scaled(box, MASK["fallback_scale"], size))
        method = "heuristic"
    alpha = hard.filter(ImageFilter.GaussianBlur(MASK["feather"] / 2))
    # Fully inside the dilated hard mask stays fully replaced; the feather only extends out.
    alpha = Image.fromarray(np.maximum(np.asarray(alpha), np.asarray(hard)))
    record = dict(method=method, params=MASK, hand=hand["id"],
                  arm=None if arm is None else dict(elbow=[round(v, 1) for v in arm[0]],
                                                     wrist=[round(v, 1) for v in arm[1]]),
                  bbox=list(alpha.getbbox() or (0, 0, 0, 0)),
                  sha256=hashlib.sha256(alpha.tobytes()).hexdigest())
    return alpha, record


def check_size(size):
    """Refuse an image smaller than the minimum crop. Runs before any model or paid call."""
    w, h = size
    if min(w, h) < CROP["minimum"]:
        raise ValueError(f"image {w}x{h} is smaller than the minimum crop {CROP['minimum']}px; refused")


def crop_box(size, mask_bbox):
    """Square crop around the mask: CROP factor x mask extent, clamped to 768..1024 and to the
    image, multiple of 16. Always fully inside the image; an image below 768px is refused."""
    check_size(size)
    w, h = size
    x0, y0, x1, y1 = mask_bbox
    side = CROP["factor"] * max(x1 - x0, y1 - y0)
    side = min(max(CROP["minimum"], min(CROP["maximum"], side)), w, h)
    side = int(side) // CROP["align"] * CROP["align"]
    if side < CROP["minimum"] or x1 - x0 > side or y1 - y0 > side:
        raise ValueError("mask does not fit a crop of the allowed size")
    cx, cy = (x0 + x1) / 2, (y0 + y1) / 2
    left = int(round(min(max(cx - side / 2, 0), w - side)))
    top = int(round(min(max(cy - side / 2, 0), h - side)))
    box = (left, top, left + side, top + side)
    if not (0 <= box[0] and 0 <= box[1] and box[2] <= w and box[3] <= h):
        raise ValueError("crop outside the image")
    if not (box[0] <= x0 and box[1] <= y0 and box[2] >= x1 and box[3] >= y1):
        raise ValueError("mask not inside the crop")
    return box


def color_match(edited, original, alpha):
    """Per-channel mean/std transfer measured on the feather ring (0 < alpha < 255)."""
    ring = (alpha > 0) & (alpha < 255)
    if ring.sum() < 64:
        return edited
    out = edited.astype(np.float64)
    for c in range(3):
        e, o = out[..., c][ring], original[..., c][ring].astype(np.float64)
        es = e.std()
        gain = o.std() / es if es > 1e-6 else 1.0
        gain = min(max(gain, 0.8), 1.25)
        out[..., c] = (out[..., c] - e.mean()) * gain + o.mean()
    return np.clip(np.rint(out), 0, 255).astype(np.uint8)


def composite(original, edited_crop, alpha, box, match=True):
    """Paste edited_crop (crop size) into original through alpha. Outside alpha stays byte-equal."""
    base = np.asarray(original.convert("RGB"), dtype=np.uint8)
    x0, y0, x1, y1 = box
    a = np.asarray(alpha, dtype=np.uint8)
    if a[:y0].any() or a[y1:].any() or a[:, :x0].any() or a[:, x1:].any():
        raise ValueError("mask extends outside the crop")
    edit = np.asarray(edited_crop.convert("RGB").resize((x1 - x0, y1 - y0), Image.Resampling.LANCZOS)
                      if edited_crop.size != (x1 - x0, y1 - y0) else edited_crop.convert("RGB"), dtype=np.uint8)
    region, ra = base[y0:y1, x0:x1], a[y0:y1, x0:x1]
    if match:
        edit = color_match(edit, region, ra)
    w = ra.astype(np.uint32)[..., None]
    mixed = ((region.astype(np.uint32) * (255 - w) + edit.astype(np.uint32) * w + 127) // 255).astype(np.uint8)
    out = base.copy()
    out[y0:y1, x0:x1] = mixed
    result = Image.fromarray(out)
    verify_outside(original, result, alpha)
    return result


def verify_outside(original, result, alpha):
    """Every pixel where alpha == 0 is identical to the original. Raises otherwise."""
    a = np.asarray(alpha) == 0
    o = np.asarray(original.convert("RGB"))
    r = np.asarray(result.convert("RGB"))
    if o.shape != r.shape or not np.array_equal(o[a], r[a]):
        raise ValueError("pixels outside the mask changed")
    changed = int(np.any(o != r, axis=2).sum())
    return dict(outside_equal=True, outside_pixels=int(a.sum()), changed_pixels=changed)


def overlay_boxes(image, hands):
    out = image.convert("RGB").copy()
    draw = ImageDraw.Draw(out)
    for hand in hands:
        color = (255, 40, 40) if hand["target"] else (255, 200, 0)
        draw.rectangle(hand["box"], outline=color, width=4)
        label = f"#{hand['id']} {hand['score']:.2f}" + ("" if hand["target"] else " (<0.5 제외)")
        draw.text((hand["box"][0] + 4, max(0, hand["box"][1] - 14)), label, fill=color)
    return out


def overlay_mask(image, alpha, arm=None, box=None):
    out = image.convert("RGB").copy()
    tint = Image.new("RGB", out.size, (255, 0, 160))
    out = Image.composite(tint, out, alpha.point(lambda v: v * 6 // 10))
    draw = ImageDraw.Draw(out)
    if arm:
        draw.line([tuple(arm["elbow"]), tuple(arm["wrist"])], fill=(0, 255, 0), width=5)
    if box:
        draw.rectangle(box, outline=(0, 160, 255), width=3)
    return out


def prepare(models, image, hand_id=None):
    """Detection -> mask -> crop for one image. Returns a dict with images and a JSON record."""
    image = image.convert("RGB")
    check_size(image.size)
    hands = find_hands(models, image)
    targets = [h for h in hands if h["target"]]
    if hand_id is None:
        if len(targets) != 1:
            raise ValueError(f"{len(targets)} target hands (score >= {HAND_SCORE}); choose one with --hand")
        hand = targets[0]
    else:
        match = [h for h in targets if h["id"] == hand_id]
        if not match:
            raise ValueError(f"hand #{hand_id} is not a target (score >= {HAND_SCORE})")
        hand = match[0]
    arm_list = arms(models, image)
    alpha, mask = build_mask(image.size, hand, arm_list)
    box = crop_box(image.size, alpha.getbbox())
    return dict(image=image, hands=hands, hand=hand, alpha=alpha, crop=box,
                crop_image=image.crop(box), mask=mask, arms=len(arm_list))
