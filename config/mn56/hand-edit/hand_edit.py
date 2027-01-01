"""hand-edit: fix one hand of one stored illustration with fal-ai/flux-2/lora/edit + local composite.

Commands
  fetch-models --dest DIR                    download the 3 pinned ONNX files (sha256 checked)
  detect  --models DIR --out DIR (--plan P | --image PNG) [--hand N]
                                             local only: hands, mask, crop, comparison sheet
  run     --models DIR --out DIR --plan P    ONE paid edit (cap/budget checked, TTY confirmation)
  collect --out DIR --plan P                 finish a pending edit (status/result GETs only)
  sheet   --out DIR                          rebuild the comparison sheet

Exit codes: 0 done, 1 refused/failed, 2 pending (run `collect` later), 3 outcome unknown (stop).
"""
import argparse
import contextlib
import errno
import fcntl
import hashlib
import io
import json
import os
from pathlib import Path
import secrets
import stat
import sys
import tempfile
import urllib.request

sys.path.insert(0, str(Path(__file__).resolve().parent))

import fal_edit  # noqa: E402
from fal_edit import Stop  # noqa: E402

IMAGE_LIMIT = 40 * 1024 * 1024


# --- files --------------------------------------------------------------------------------

def private_folder(path):
    path = Path(path)
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not path.is_dir() or path.is_symlink() or info.st_uid != os.geteuid() or info.st_mode & 0o077:
        raise Stop(f"output folder must be a private (0700) directory owned by the caller: {path}")
    return path


@contextlib.contextmanager
def folder_lock(out):
    """Exclusive, non-blocking flock on <out>/.lock for the whole command.
    A second run/collect on the same folder stops at once, before any request."""
    fd = os.open(Path(out) / ".lock", os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_CLOEXEC, 0o600)
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            raise Stop("lock file is not a regular file")
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as exc:
            if exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
                raise Stop(f"another run/collect is using {out}; nothing submitted") from None
            raise
        yield
    finally:
        os.close(fd)


def read_image(path, sha256=None):
    from PIL import Image
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise Stop("image is not a regular file")
        data = f.read(IMAGE_LIMIT + 1)
    if len(data) > IMAGE_LIMIT:
        raise Stop("image too large")
    digest = hashlib.sha256(data).hexdigest()
    # Parse only the exact bytes the plan names.
    if sha256 is not None and digest != sha256:
        raise Stop("image sha256 differs from the plan")
    if not data.startswith(b"\x89PNG\r\n\x1a\n"):
        raise Stop("image is not a PNG")
    image = Image.open(io.BytesIO(data))
    image.load()
    return image.convert("RGB"), digest


def load_plan(path):
    with open(path, "rb") as f:
        data = f.read(65537)
    if len(data) > 65536:
        raise Stop("plan too large")
    return fal_edit.check_plan(json.loads(data))


def png_bytes(image):
    buf = io.BytesIO()
    image.save(buf, "PNG")
    return buf.getvalue()


def save_original(out, image):
    if not (Path(out) / "original.png").exists():
        save(out, "original.png", png_bytes(image))


def save(folder, name, data, overwrite=False):
    path = Path(folder) / name
    if overwrite and path.exists():
        path.unlink()
    return fal_edit.write_private(str(path), data)


# --- models -------------------------------------------------------------------------------

def fetch_models(dest):
    import hands
    dest = Path(dest)
    dest.mkdir(mode=0o755, parents=True, exist_ok=True)
    for name, item in hands.model_table().items():
        target = dest / (name + ".onnx")
        if target.exists():
            hands.model_path(dest, name)
            print(f"PASS {name} already present (sha256 ok)")
            continue
        url = f"https://huggingface.co/{item['repo']}/resolve/{item['revision']}/{item['file']}"
        h = hashlib.sha256()
        size = 0
        fd, tmp = tempfile.mkstemp(dir=dest, prefix="." + name + "-")
        try:
            with os.fdopen(fd, "wb") as out, urllib.request.urlopen(url, timeout=60) as r:
                for block in iter(lambda: r.read(1 << 20), b""):
                    size += len(block)
                    if size > item["size"]:
                        raise Stop(f"{name}: larger than pinned size")
                    h.update(block)
                    out.write(block)
                out.flush()
                os.fsync(out.fileno())
            if size != item["size"] or h.hexdigest() != item["sha256"]:
                raise Stop(f"{name}: sha256/size mismatch, discarded")
            os.chmod(tmp, 0o644)
            os.rename(tmp, target)
        finally:
            if os.path.exists(tmp):
                os.unlink(tmp)
        print(f"PASS {name} {item['sha256'][:12]}… ({item['license']})")


# --- detect -------------------------------------------------------------------------------

def prepare(models_dir, image, hand=None):
    """Local detection. A refusal (image too small, no single target hand, mask too large)
    is a Stop with the reason, raised before any key is read or request is made."""
    import hands
    try:
        hands.check_size(image.size)
        return hands.prepare(hands.Models(models_dir), image, hand)
    except ValueError as exc:
        raise Stop(str(exc)) from None


def write_prep(out, prep, image_sha):
    import hands
    record = dict(image_sha256=image_sha, size=list(prep["image"].size), hands=prep["hands"],
                  target=prep["hand"]["id"], mask=prep["mask"], crop=list(prep["crop"]),
                  crop_size=[prep["crop"][2] - prep["crop"][0], prep["crop"][3] - prep["crop"][1]],
                  arms_found=prep["arms"], thresholds=dict(target=hands.HAND_SCORE, report=hands.HAND_REPORT))
    files = {"prep.json": (json.dumps(record, indent=2, sort_keys=True) + "\n").encode(),
             "mask.png": png_bytes(prep["alpha"]),
             "crop.png": png_bytes(prep["crop_image"]),
             "boxes.png": png_bytes(hands.overlay_boxes(prep["image"], prep["hands"])),
             "mask_overlay.png": png_bytes(hands.overlay_mask(prep["image"], prep["alpha"],
                                                               prep["mask"]["arm"], list(prep["crop"])))}
    old = Path(out) / "prep.json"
    if old.exists():
        before = json.loads(old.read_text())
        if (before["image_sha256"] != record["image_sha256"]
                or before["mask"]["sha256"] != record["mask"]["sha256"] or before["crop"] != record["crop"]):
            raise Stop("detection differs from the recorded prep.json; use a new --out folder")
        return before
    for name, data in files.items():
        save(out, name, data)
    return record


def cmd_detect(args):
    out = private_folder(args.out)
    plan = load_plan(args.plan) if args.plan else None
    if plan:
        image, sha = read_image(plan["image"], plan["image_sha256"])
        hand = args.hand or plan.get("hand")
    else:
        image, sha = read_image(args.image)
        hand = args.hand
    prep = prepare(args.models, image, hand)
    record = write_prep(out, prep, sha)
    save_original(out, image)
    build_sheet(out)
    print(f"PASS detect hands={len(record['hands'])} target=#{record['target']} "
          f"mask={record['mask']['method']} crop={record['crop_size'][0]}x{record['crop_size'][1]}")
    return 0


# --- sheet --------------------------------------------------------------------------------

def build_sheet(out):
    import sheet
    from PIL import Image
    out = Path(out)

    def img(name):
        p = out / name
        return Image.open(p).copy() if p.exists() else None

    prep = json.loads((out / "prep.json").read_text())
    ledger = fal_edit.Ledger(str(out))
    panels = [("원본", img("original.png"), "JPEG"),
              ("손 상자 (빨강: 대상 ≥0.5, 노랑: 제외)", img("boxes.png"), "JPEG"),
              ("마스크 (분홍) · 팔 선 (초록) · 잘라낼 영역 (파랑)", img("mask_overlay.png"), "JPEG"),
              ("편집 입력 (잘라낸 그림)", img("crop.png"), "PNG")]
    for k in sorted(ledger.attempts()):
        panels.append((f"편집 결과 #{k} (fal 원본)", img(f"edit-{k}.png"), "PNG"))
        panels.append((f"합성 결과 #{k} (원본 크기)", img(f"composite-{k}.png"), "JPEG"))
        panels.append((f"합성 결과 #{k} (손 부분 확대)",
                       img(f"composite-{k}.png").crop(prep["crop"]) if (out / f"composite-{k}.png").exists() else None,
                       "PNG"))
    facts = dict(prep=prep, ledger=ledger.records(), summary=ledger.summary())
    data = sheet.render("손 부분 편집 비교 시트", panels, facts).encode()
    save(out, "sheet.html", data, overwrite=True)


def cmd_sheet(args):
    build_sheet(private_folder(args.out))
    print("PASS sheet")
    return 0


# --- run ----------------------------------------------------------------------------------

def tty_confirm(message):
    code = secrets.token_hex(4)
    with open("/dev/tty", "w", encoding="utf-8") as out, open("/dev/tty", "r", encoding="utf-8") as src:
        out.write(message + f"\nType {code} to submit ONE paid edit: ")
        out.flush()
        return src.readline().strip() == code


def finish(out, plan, ledger, fal, k, ticket, image):
    """Poll, save the paid PNG at once, then composite. Returns an exit code."""
    import hands
    from PIL import Image
    state, output = fal.wait(ticket)
    if state == "pending":
        ledger.add(k=k, event="pending")
        print(f"PENDING edit {k}: run `collect` later (free status GETs).")
        return 2
    if state == "failed":
        ledger.add(k=k, event="failed")
        print(f"FAIL edit {k}: provider reported failure. Counted against the cap; no retry.")
        return 1
    data, nsfw = fal.download(output)
    digest = save(out, f"edit-{k}.png", data)          # paid result first, before anything else
    ledger.add(k=k, event="result", sha256=digest, nsfw=nsfw, seed=output.get("seed"))
    prep = json.loads((Path(out) / "prep.json").read_text())
    alpha = Image.open(Path(out) / "mask.png").copy()
    edited = Image.open(io.BytesIO(data))
    edited.load()
    result = hands.composite(image, edited, alpha, tuple(prep["crop"]))
    check = hands.verify_outside(image, result, alpha)
    cdigest = save(out, f"composite-{k}.png", png_bytes(result))
    ledger.add(k=k, event="composite", sha256=cdigest, **check)
    print(f"PASS edit {k}: result saved, composite outside-mask pixels identical "
          f"({check['changed_pixels']} changed inside the mask)")
    return 0


def cmd_run(args, confirm=tty_confirm, fal_factory=fal_edit.Fal):
    fal_edit.require_new_artwork()
    out = private_folder(args.out)
    with folder_lock(out):
        return run_locked(out, args, confirm, fal_factory)


def run_locked(out, args, confirm, fal_factory):
    fal_edit.require_new_artwork()
    plan = load_plan(args.plan)
    image, sha = read_image(plan["image"], plan["image_sha256"])
    ledger = fal_edit.Ledger(str(out))
    before = ledger.summary()
    fal_edit.guard(before, args.max_calls, args.max_usd, 0)       # cheap early refusal
    prep = prepare(args.models, image, plan.get("hand"))           # local; refuses before any request
    save_original(out, image)
    record = write_prep(out, prep, sha)
    size = tuple(record["crop_size"])
    key = fal_edit.edit_key(args.edit_env)                        # FAL_EDIT_KEY only
    creds = fal_edit.r2_credentials(args.r2_env) if plan["loras"] else None
    fal = fal_factory(key)
    unit = fal.price()                                            # free pricing GET
    usd = fal_edit.estimate(unit, size)
    fal_edit.guard(before, args.max_calls, args.max_usd, usd)
    k = before["calls"] + 1
    seed = fal_edit.edit_seed(plan["seed"], k)
    message = (f"endpoint {fal_edit.ENDPOINT}, hand #{record['target']}, crop {size[0]}x{size[1]}, seed {seed}\n"
               f"unit ${unit}/MP → this edit ≈ ${usd:.4f} (input and output each rounded up to whole MP)\n"
               f"calls {before['calls']}/{args.max_calls}, spent≈${before['usd']:.4f} of ${args.max_usd:.2f}")
    print(message)
    if not confirm(message):
        print("STOP not confirmed; nothing submitted.")
        return 1
    body = fal_edit.payload(plan, Path(out, "crop.png").read_bytes(), size, seed,
                            fal_edit.lora_list(plan["loras"], creds))
    ledger.add(k=k, event="intent", seed=seed, usd_estimate=usd, unit_usd=unit, size=list(size),
               hand=record["target"], prompt_sha256=hashlib.sha256(body["prompt"].encode()).hexdigest(),
               mask_sha256=record["mask"]["sha256"], loras=plan["loras"])
    outcome, value = fal.submit(body)
    del body
    if outcome == "unsent":
        ledger.add(k=k, event="unsent")
        print(f"FAIL edit {k}: connection failed before sending. Counted; no retry.")
        return 1
    if outcome == "rejected":
        ledger.add(k=k, event="rejected", status=value)
        print(f"FAIL edit {k}: fal refused the request (HTTP {value}). Counted; no retry.")
        return 1
    if outcome == "unknown":
        ledger.add(k=k, event="unknown")
        print(f"STOP edit {k}: submission outcome unknown. Check fal billing by hand; no further submissions.")
        return 3
    ledger.add(k=k, event="submitted", request_id=value["request_id"],
               status_url=value["status_url"], response_url=value["response_url"])
    try:
        return finish(out, plan, ledger, fal, k, value, image)
    finally:
        build_sheet(out)


def cmd_collect(args, fal_factory=fal_edit.Fal):
    out = private_folder(args.out)
    with folder_lock(out):
        return collect_locked(out, args, fal_factory)


def collect_locked(out, args, fal_factory):
    plan = load_plan(args.plan)
    image, _ = read_image(plan["image"], plan["image_sha256"])
    ledger = fal_edit.Ledger(str(out))
    pending = ledger.summary()["pending"]
    if not pending:
        print("PASS nothing pending")
        return 0
    k = pending[0]
    sub = [r for r in ledger.attempts()[k] if r["event"] == "submitted"][-1]
    ticket = fal_edit.ticket(sub)
    fal = fal_factory(fal_edit.edit_key(args.edit_env))
    try:
        return finish(out, plan, ledger, fal, k, ticket, image)
    finally:
        build_sheet(out)


def parser():
    p = argparse.ArgumentParser(prog="hand-edit", description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="command", required=True)
    f = sub.add_parser("fetch-models")
    f.add_argument("--dest", required=True)
    for name in ("detect", "run", "collect", "sheet"):
        s = sub.add_parser(name)
        s.add_argument("--out", required=True)
        if name in ("detect", "run"):
            s.add_argument("--models", required=True)
        if name == "detect":
            g = s.add_mutually_exclusive_group(required=True)
            g.add_argument("--plan")
            g.add_argument("--image")
            s.add_argument("--hand", type=int)
        if name in ("run", "collect"):
            s.add_argument("--plan", required=True)
            s.add_argument("--edit-env", default=fal_edit.EDIT_ENV)
        if name == "run":
            s.add_argument("--r2-env", default=fal_edit.R2_ENV)
            s.add_argument("--max-calls", type=int, default=fal_edit.MAX_CALLS)
            s.add_argument("--max-usd", type=float, default=fal_edit.MAX_USD)
    return p


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        if args.command == "fetch-models":
            fetch_models(args.dest)
            return 0
        return {"detect": cmd_detect, "run": cmd_run, "collect": cmd_collect, "sheet": cmd_sheet}[args.command](args)
    except Stop as exc:
        print(f"STOP {exc}")
        return 1
    except Exception as exc:
        # No message or traceback: provider text and URLs never reach the terminal.
        # A submitted edit stays "submitted" in the ledger; `collect` resumes it.
        print(f"FAIL {type(exc).__name__}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
