"""art-review: draw one picture, let an AI look at it, redraw only the broken part, look again.

Commands
  look   --plan P --models DIR --out DIR     free: local detection and the sheet, nothing is sent
  run    --plan P --models DIR --out DIR --max-usd X
                                             draw (if needed) -> review -> redraw broken parts -> compare
                                             one TTY confirmation for the whole batch; run again to resume
  label  --out DIR NAME part=ok|broken ... final=accept|reject
                                             what a person saw; the person's word is the final one
  score  --out DIR                           how often the AI agreed with the person
  sheet  --out DIR                           rebuild the sheet

Exit codes: 0 done, 1 refused/failed, 2 pending (run again later), 3 a paid call has no known outcome (stop).
"""
import argparse
import contextlib
import hashlib
import http.client
import json
import os
from pathlib import Path
import re
import stat
import sys
import tempfile

HERE = Path(__file__).resolve().parent
sys.path[:0] = [str(HERE), str(HERE.parent / "hand-edit")]

import fal_edit  # noqa: E402
from fal_edit import Stop  # noqa: E402
import hand_edit  # noqa: E402
import draw  # noqa: E402
import pngmeta  # noqa: E402
import reviewer  # noqa: E402
import sheet  # noqa: E402
from review_files import JSON_LIMIT, check_single_file, is_sha256, load_json_dict, present, read_regular, unique_keys  # noqa: E402

# Hard ceilings independent of the command line.
MAX_PICTURES = 10
MAX_BATCH_USD = 1.00
MAX_PICTURE_USD = 0.25
MAX_EDITS = 2                 # per picture
# https://fal.ai/models/fal-ai/flux-2/lora/llms.txt (2026-12-29): $0.021 per megapixel, up to x2.5 for LoRAs over
# 2 GB in total. One preset picture is at most 1024x1024; counted as 2 MP. Never lowered afterwards: the image API
# answers with LoRA names, and nothing ties a name to a file of a known size.
DRAW_USD = 0.105
SIZES = ("square_hd", "square", "portrait_4_3", "portrait_16_9", "landscape_4_3", "landscape_16_9")
NAME = re.compile(r"[a-z0-9][a-z0-9_-]{0,39}")
FILE_NAME = re.compile(r"[a-z0-9][a-z0-9._-]{0,63}")
STORED = ("image_sha256", "seed", "generation", "loras")
TOKEN_ENV = "/etc/ggyaal-illustrator/image-token.env"


def images_digest(images):
    h = hashlib.sha256()
    for im in images:
        rgb = im.convert("RGB")
        h.update(f"{rgb.size[0]}x{rgb.size[1]}:".encode())
        h.update(rgb.tobytes())
    return h.hexdigest()


class Pending(Exception):
    pass


class Halt(Stop):
    """A refusal that ends the whole batch, not only this picture."""


class Unknown(Exception):
    """A paid submission without a known outcome. Nothing more may be sent in this batch."""


def ascii_text(value, limit, what, empty=False):
    if type(value) is not str or len(value) > limit or not (value or empty) or not value.isascii() or (
            value and not value.isprintable()):
        raise Stop(f"plan: {what}")
    return value


def load_plan(path):
    with open(path, "rb") as f:
        data = f.read(262145)
    if len(data) > 262144:
        raise Stop("plan too large")
    try:
        plan = json.loads(data, object_pairs_hook=unique_keys)
    except ValueError:
        raise Stop("plan: invalid JSON or duplicate key") from None
    if not isinstance(plan, dict) or set(plan) != {"batch", "reviewer", "trigger", "pictures"}:
        raise Stop("plan: wrong fields")
    if type(plan["batch"]) is not str or not NAME.fullmatch(plan["batch"]):
        raise Stop("plan: batch")
    if type(plan["reviewer"]) is not str or plan["reviewer"] not in reviewer.table():
        raise Stop("plan: reviewer is not in reviewers.json")
    pictures = plan["pictures"]
    if not isinstance(pictures, list) or not 1 <= len(pictures) <= MAX_PICTURES:
        raise Stop(f"plan: 1..{MAX_PICTURES} pictures")
    names = set()
    for item in pictures:
        if not isinstance(item, dict) or not NAME.fullmatch(str(item.get("name"))) or item["name"] in names:
            raise Stop("plan: picture name")
        names.add(item["name"])
        common = {"name", "prompt", "subject", "hands", "look"}
        if "template" in item:
            if set(item) - {"name", "template", "loras", "look", "subject", "hands"}:
                raise Stop("plan: fixed artwork template only")
            draw.check_body(dict(mode="template", template=item["template"]))
            # A local label for historical metadata checks. No prompt goes on the wire.
            item["prompt"] = item["template"]
            common.add("template")
        stored = {"image", *STORED}
        if not {"name", "prompt"} <= set(item) or not (
                {"loras"} <= set(item) <= common | {"image_size", "loras"} or stored <= set(item) <= common | stored):
            raise Stop(f"plan: {item['name']}: wrong fields")
        draw.check_style(item)
        ascii_text(item["prompt"], 600, f"{item['name']}: prompt")
        item["subject"] = ascii_text(item.get("subject", ""), 300, f"{item['name']}: subject", empty=True)
        item["hands"] = ascii_text(item.get("hands", reviewer.HANDS_DEFAULT), 120, f"{item['name']}: hands")
        if "image" in item:
            fal_edit.check_plan(edit_plan(plan, item, item))
        else:
            item.setdefault("image_size", "square_hd")
            if item["image_size"] not in SIZES:
                raise Stop(f"plan: {item['name']}: image_size")
            # What the image API is expected to draw with. Checked here, before anything is paid.
            fal_edit.check_plan(edit_plan(plan, item, dict(
                image_sha256="0" * 64, seed=0, loras=item["loras"],
                generation=dict(num_inference_steps=28, guidance_scale=2.5, acceleration="regular"))))
    if type(plan["trigger"]) is not str or not re.fullmatch(r"[a-z0-9_]{1,64}", plan["trigger"]):
        raise Stop("plan: trigger")
    return plan


def edit_plan(plan, item, source, fix=None):
    out = dict(image=str(source.get("image", "original.png")), prompt=item["prompt"], trigger=plan["trigger"],
               **{k: source[k] for k in STORED})
    return out if fix is None else dict(out, fix=fix)


def fingerprint(plan, item):
    """What a picture's paid results belong to. The file path is left out: image_sha256 names the picture."""
    content = dict({k: plan[k] for k in ("batch", "reviewer", "trigger")},
                   picture={k: v for k, v in item.items() if k != "image"})
    return hashlib.sha256(json.dumps(content, sort_keys=True).encode()).hexdigest()


def check_fingerprints(out, plan):
    """The pictures without a fingerprint yet. Raises Stop when a known name has other content now."""
    new = []
    for item in plan["pictures"]:
        folder = Path(out) / item["name"]
        if present(folder) and folder.is_symlink():
            raise Stop(f"{item['name']}: symlink is not allowed in output folder")
        path = folder / "plan.sha256"
        if present(path):
            if read_regular(path, f"{item['name']}: plan.sha256", limit=128) != fingerprint(plan, item).encode():
                raise Stop(f"{item['name']}: the plan changed since the first run; use a new --out folder")
        elif present(folder / "ledger.jsonl") or present(folder / "source.json"):
            raise Stop(f"{item['name']}: records without a plan fingerprint; use a new --out folder")
        else:
            new.append(item)
    return new


def save_fingerprint(out, plan, item):
    hand_edit.save(hand_edit.private_folder(Path(out) / item["name"]), "plan.sha256", fingerprint(plan, item).encode())


def read_png(path):
    """The bytes of a regular file, not decoded yet."""
    fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as f:
        if not stat.S_ISREG(os.fstat(f.fileno()).st_mode):
            raise Stop("image is not a regular file")
        data = f.read(hand_edit.IMAGE_LIMIT + 1)
    if len(data) > hand_edit.IMAGE_LIMIT:
        raise Stop("image too large")
    return data


# --- money --------------------------------------------------------------------------------

def spent(records):
    """Dollars counted for one picture: the estimate, or the provider's own figure when higher."""
    usd, actual = {}, {}
    for r in records:
        if r.get("event") == "intent":
            usd[r["k"]] = max(r["usd_estimate"], DRAW_USD) if r["k"] == "draw" else r["usd_estimate"]
        if r.get("event") == "result" and type(r.get("usd_actual")) is float:
            actual[r["k"]] = r["usd_actual"]
    return round(sum(max(v, actual.get(k, 0)) for k, v in usd.items()), 6)


class Budget:
    """Counts every ledger in the output folder, also of pictures the plan no longer names."""

    def __init__(self, out, limit):
        # Positive range tests, so NaN, inf and negative caps are refused.
        if not 0 < limit <= MAX_BATCH_USD:
            raise Stop(f"--max-usd must be above 0 and at most ${MAX_BATCH_USD:.2f}")
        self.out, self.limit = Path(out), limit

    def ledgers(self):
        if not self.out.exists():
            return []
        out = []
        for child in sorted(self.out.iterdir(), key=lambda p: p.name):
            if child.name in (".lock", "sheet.html"):
                continue
            info = child.lstat()
            if stat.S_ISLNK(info.st_mode):
                raise Stop(f"{child.name}: symlink is not allowed in output folder")
            if not stat.S_ISDIR(info.st_mode):
                continue
            ledger_path = child / "ledger.jsonl"
            if not present(ledger_path):
                continue
            check_single_file(ledger_path, f"{child.name}: ledger.jsonl")
            out.append(fal_edit.Ledger(str(child)))
        return out

    def total(self):
        return round(sum(spent(l.records()) for l in self.ledgers()), 6)

    def check(self):
        """Before anything is resumed: this run's cap may be lower than the one the money was counted under."""
        if self.total() > self.limit + 1e-9:
            raise Halt(f"counted ${self.total():.4f}, above this run's --max-usd ${self.limit:.2f}; nothing sent")

    def check_actual(self):
        """Any review in the folder that cost more than its price table entry allows stops everything,
        whatever the plan names or in which order, until reviewers.json covers it."""
        prices = reviewer.table()
        for ledger in self.ledgers():
            for step, records in ledger.attempts().items():
                paid = max((r["usd_actual"] for r in records if type(r.get("usd_actual")) is float), default=None)
                if paid is None:
                    continue
                price = prices.get(records[0].get("model"))
                if price is None or paid > reviewer.estimate(price, records[0]["images"]):
                    raise Halt(f"{Path(ledger.path).parent.name} {step}: review cost ${paid:.4f}, above the estimate; "
                               "update reviewers.json first; nothing sent")

    def allows(self, ledger, usd):
        return (0 < usd <= MAX_PICTURE_USD and spent(ledger.records()) + usd <= MAX_PICTURE_USD + 1e-9
                and self.total() + usd <= self.limit + 1e-9)


class NoBudget(Exception):
    pass


class Damaged(Exception):
    """A paid edit that is not a readable picture. It is not bought again."""


# --- one picture --------------------------------------------------------------------------

class Picture:
    """All steps of one picture. Every paid step has a name; a finished step is read back from
    disk, a submitted one is only polled, so running again never pays twice."""

    def __init__(self, out, plan, item, tools):
        self.dir = hand_edit.private_folder(Path(out) / item["name"])
        check_single_file(self.dir / "ledger.jsonl", f"{item['name']}: ledger.jsonl", err=Halt)
        self.plan, self.item, self.tools = plan, item, tools
        self.ledger = fal_edit.Ledger(str(self.dir))

    def save(self, name, data):
        check_single_file(self.dir / name, f"{self.item['name']}: {name}", err=Halt)
        return hand_edit.save(self.dir, name, data, overwrite=True)

    def paid(self, step, usd, submit, keep, facts, reserve=0, legacy_ok=None):
        """The bytes of one paid result, or None if the provider refused or failed it. No retries.
        reserve is money that must still be there afterwards, so an edit is never bought without its check."""
        records = self.ledger.attempts().get(step, [])
        last = records[-1]["event"] if records else None
        if last in ("intent", "unknown"):
            raise Unknown(step)
        if records:
            intent = records[0]
            if intent.get("event") != "intent":
                raise Halt(f"{self.item['name']} {step}: recorded inputs differ; use a new --out folder")
            for k, v in facts.items():
                if k == "images_sha256" and k not in intent and legacy_ok is not None:
                    if not legacy_ok():
                        raise Halt(f"{self.item['name']} {step}: recorded inputs differ; use a new --out folder")
                elif intent.get(k) != v:
                    raise Halt(f"{self.item['name']} {step}: recorded inputs differ; use a new --out folder")
        if last == "result":
            return self.saved(records[-1])
        if last in ("unsent", "rejected", "failed", "unsafe"):
            return None
        client = self.tools["client"]
        if last is None:
            if step.startswith("edit-"):
                fal_edit.require_new_artwork()
            if not self.tools["budget"].allows(self.ledger, usd + reserve):
                raise NoBudget
            self.ledger.add(k=step, event="intent", usd_estimate=usd, **facts)
            outcome, value = submit()
            if outcome == "unknown":
                self.ledger.add(k=step, event="unknown")
                raise Unknown(step)
            if outcome != "submitted":
                self.ledger.add(k=step, event=outcome, **({"status": value} if value else {}))
                return None
            self.ledger.add(k=step, event="submitted", **value)
            ticket = value
        else:
            self.tools["budget"].check()
            sub = [r for r in records if r["event"] == "submitted"][-1]
            check = reviewer.ticket if step.startswith(("review", "compare")) else fal_edit.ticket
            ticket = check(sub)
        state, output = client.wait(ticket)
        if state == "pending":
            self.ledger.add(k=step, event="pending")
            raise Pending
        if state == "failed":
            self.ledger.add(k=step, event="failed")
            return None
        kept = keep(output)
        if kept is None:
            self.ledger.add(k=step, event="unsafe")
            return None
        name, data, extra = kept
        digest = self.save(name, data)          # the paid result is on disk before anything uses it
        return self.saved(self.ledger.add(k=step, event="result", file=name, sha256=digest, **extra))

    def saved(self, record):
        """The bytes of a saved result, only while they are still the ones in the ledger."""
        fname = record.get("file")
        if type(fname) is not str or not FILE_NAME.fullmatch(fname):
            raise Halt(f"{self.item['name']}: invalid ledger file name")
        data = read_regular(self.dir / fname, f"{self.item['name']}: {fname}",
                            limit=hand_edit.IMAGE_LIMIT, err=Halt)
        if hashlib.sha256(data).hexdigest() != record["sha256"]:
            raise Halt(f"{self.item['name']}: {fname} differs from the ledger; check this computer's memory and disk")
        return data

    # source

    def source(self):
        """(png bytes, facts). Draws through the image API once when the plan has no image."""
        facts_path = self.dir / "source.json"
        drawn = [r for r in self.ledger.attempts().get("draw", []) if r["event"] == "result"]
        if present(facts_path):
            facts = load_json_dict(facts_path, f"{self.item['name']}: source.json", Halt)
            if bool(facts.get("drawn")) == ("image" in self.item) or bool(facts.get("drawn")) != bool(drawn):
                raise Stop(f"{self.item['name']}: the folder holds another kind of picture; use a new --out folder")
            if not is_sha256(facts.get("image_sha256")):
                raise Halt(f"{self.item['name']}: source.json is invalid")
            png = self.saved(dict(file="original.png", sha256=drawn[0]["sha256"] if drawn else facts["image_sha256"]))
            if "image" in self.item and any(self.item[k] != facts.get(k) for k in STORED):
                raise Stop(f"{self.item['name']}: the plan names another picture; use a new --out folder")
            return png, facts
        if "image" in self.item:
            png = read_png(self.item["image"])
            if hashlib.sha256(png).hexdigest() != self.item["image_sha256"]:
                raise Stop(f"{self.item['name']}: image sha256 differs from the plan")
            facts = {k: self.item[k] for k in STORED}
        else:
            draw.check_style(self.item)
            draw.request_body(self.item)
            if any(r["event"] == "style_mismatch" for r in self.ledger.attempts().get("draw", [])):
                raise Halt("recorded image API LoRA mismatch; nothing sent")
            if self.ledger.attempts().get("draw"):
                self.tools["budget"].check()
            elif not self.tools["budget"].allows(self.ledger, DRAW_USD):
                raise NoBudget
            else:
                self.ledger.add(k="draw", event="intent", usd_estimate=DRAW_USD)
            try:
                png, facts = draw.picture(self.tools["token"], self.plan["batch"], self.item,
                                          **self.tools.get("draw", {}))
            except draw.StyleMismatch as exc:
                self.ledger.add(k="draw", event="style_mismatch")
                raise Halt(str(exc)) from None
            except draw.Unknown:
                self.ledger.add(k="draw", event="unknown")
                raise Unknown("draw") from None
            except (OSError, http.client.HTTPException, json.JSONDecodeError):
                # No usable answer. The API keeps the job under the same key, so asking again never draws twice.
                raise Pending from None
            if not drawn:
                self.ledger.add(k="draw", event="result", sha256=facts["image_sha256"], job=facts["job"])
            elif drawn[0]["sha256"] != facts["image_sha256"]:
                raise Halt(f"{self.item['name']}: the image API returned another picture than before")
            facts["drawn"] = True
        self.save("original.png", png)
        self.save("source.json", json.dumps(facts, sort_keys=True).encode())
        return png, facts

    # paid questions

    def ask(self, step, prompt, images, parse, legacy_ok=None):
        """The parsed answer, or None when the AI gave nothing usable. Never asked twice."""
        price = reviewer.table()[self.plan["reviewer"]]
        usd = reviewer.estimate(price, len(images))
        uris = [sheet.data_uri(i, "JPEG") for i in images]

        def keep(output):
            # Only fixed words and the cost are saved; the rest of the answer is dropped here.
            actual = reviewer.cost(output)
            try:
                answer = parse(output["output"])
            except (ValueError, KeyError, TypeError, RecursionError):
                answer = None
            return (step + ".json", json.dumps(dict(answer=answer, cost=actual), sort_keys=True).encode(),
                    {} if actual is None else {"usd_actual": actual})
        data = self.paid(step, usd, lambda: self.tools["client"].submit_review(
            reviewer.body(self.plan["reviewer"], prompt, uris)), keep,
            dict(model=self.plan["reviewer"], images=len(images),
                 prompt_sha256=hashlib.sha256(prompt.encode()).hexdigest(),
                 images_sha256=images_digest(images)),
            legacy_ok=legacy_ok)
        if data is None:
            return None
        kept = json.loads(data)
        if not isinstance(kept, dict) or set(kept) != {"answer", "cost"}:
            raise Halt(f"{self.item['name']}: {step}.json was saved by an older version; use a new --out folder")
        if kept["cost"] is not None and kept["cost"] > usd:
            raise Halt(f"review cost ${kept['cost']:.4f}, above the ${usd:.4f} estimate; update reviewers.json first")
        return kept["answer"]

    # redraw

    def redraw(self, step, k, image, facts, part, issues, arms):
        """The composite, or None. Pixels outside the mask are checked to be unchanged."""
        import hands
        import parts
        if step not in self.ledger.attempts():
            fal_edit.require_new_artwork()
        alpha, box, record = parts.region(image, part, arms)
        size = (box[2] - box[0], box[3] - box[1])
        plan = edit_plan(self.plan, self.item, facts, reviewer.fix_text(part["kind"], issues, self.item["hands"]))
        fal_edit.check_plan(plan)
        seed = fal_edit.edit_seed(facts["seed"], k)
        client = self.tools["client"]
        if self.tools.get("unit") is None and step not in self.ledger.attempts():
            self.tools["unit"] = client.price()
        # No LoRA surcharge: hand-edit names the files itself, two at most, and illustrator stores at most 1 GB each.
        usd = fal_edit.estimate(self.tools.get("unit") or 0, size)

        def submit():
            return client.submit(fal_edit.payload(plan, hand_edit.png_bytes(image.crop(box)), size, seed,
                                                  fal_edit.lora_list(plan["loras"], self.tools["r2"])))

        def keep(output):
            flags = output.get("has_nsfw_concepts")
            if type(flags) is not list or len(flags) != 1 or flags[0] is not False:
                return None                     # not downloaded
            return step + ".png", client.download(output)[0], {}
        input_sha256 = hashlib.sha256(image.crop(box).convert("RGB").tobytes()).hexdigest()
        image_sha256 = hashlib.sha256(image.convert("RGB").tobytes()).hexdigest()
        prompt_sha256 = hashlib.sha256(fal_edit.edit_prompt(plan).encode()).hexdigest()
        data = self.paid(step, usd, submit, keep,
                         dict(part=part["id"], part_box=list(part["box"]), box=list(box), seed=seed, size=list(size),
                              mask_sha256=record["sha256"], input_sha256=input_sha256, image_sha256=image_sha256,
                              prompt_sha256=prompt_sha256),
                         reserve=reviewer.estimate(reviewer.table()[self.plan["reviewer"]], 2))
        if data is None:
            return None
        try:
            edited = parts.decode(data, size)
        except Exception:                       # Pillow raises many types for a broken file
            raise Damaged from None
        for attempt in (1, 2):                  # local and free; MN56 has shown single-bit memory errors
            try:
                return hands.composite(image, edited, alpha, box)
            except ValueError:
                if attempt == 2:
                    raise Halt(f"{self.item['name']}: pixels outside the mask changed twice; check this computer's memory")

    # the whole flow

    def process(self):
        """The result record, also saved as result.json, with final.png beside it."""
        import parts
        png, facts = self.source()
        try:
            entries = draw.check_loras(facts.get("loras"))
        except Stop as exc:
            raise Halt(f"{self.item['name']}: invalid LoRAs in source.json") from exc
        if (entries != self.item["loras"]
                or (facts.get("drawn") and facts.get("look", "default") != self.item.get("look", "default"))):
            raise Halt(f"{self.item['name']}: drawn with other LoRAs than the plan says; nothing reviewed")
        fal_edit.check_plan(edit_plan(self.plan, self.item, facts))
        try:
            image = parts.decode(png)
        except ValueError as exc:
            raise Stop(f"{self.item['name']}: {exc}") from None
        result = dict(name=self.item["name"], size=list(image.size), marked=pngmeta.marked(png),
                      original_sha256=hashlib.sha256(png).hexdigest(), parts={},
                      whole=None, edits=[], reasons=[], edited=False)
        found, left_out, arms = [], [], []
        if parts.flat(image):
            result["reasons"].append("empty_picture")
        else:
            found, left_out, arms = parts.find(self.tools["models"], image)
            if left_out:
                result["reasons"].append("too_many_parts")
            result["parts"] = {p["id"]: dict(p, before=None, after=None, state="not_reviewed") for p in found}
            if self.tools.get("client"):
                image = self.review_and_fix(image, facts, found, arms, result)
        result["status"] = self.status(result) if self.tools.get("client") else "looked"
        result["usd"] = spent(self.ledger.records())
        if result["status"] != "looked":
            final = png
            if result["edited"]:
                final = hand_edit.png_bytes(image)
                summary = {k: result[k] for k in ("status", "reasons")}
                summary["edits"] = [e["part"] for e in result["edits"] if e["kept"]]
                final = pngmeta.carry(png, final, summary)
            self.save("final.png", final)
            result["final_sha256"] = hashlib.sha256(final).hexdigest()
        self.save("result.json", json.dumps(result, ensure_ascii=False, sort_keys=True).encode())
        return result

    def review_and_fix(self, image, facts, found, arms, result):
        import parts
        whole = image.copy()
        whole.thumbnail((parts.WHOLE_SIDE, parts.WHOLE_SIDE))
        try:
            answer = self.ask("review", reviewer.review_prompt(found, self.item["subject"], self.item["hands"]),
                              [whole] + [parts.view(image, p["box"]) for p in found],
                              lambda text: reviewer.parse_review(text, found),
                              legacy_ok=lambda: not found)
        except NoBudget:
            result["reasons"].append("budget")
            return image
        if answer is None or set(answer["parts"]) != {p["id"] for p in found}:
            result["reasons"].append("no_review")
            return image
        result["whole"] = answer["whole"]
        for part in found:
            verdict = answer["parts"][part["id"]]
            result["parts"][part["id"]].update(before=verdict, state=verdict["verdict"])
        # One face and one hand come first, so a face that stays broken cannot use up the hand's try.
        order = sorted(found, key=lambda p: (p["kind"] != "face", p["id"]))
        order = [p for p in order if result["parts"][p["id"]]["state"] == "broken" and not p["stop"]]
        first = [next(p for p in order if p["kind"] == kind) for kind in ("face", "hand")
                 if any(p["kind"] == kind for p in order)]
        k = 0
        for part in (first + [p for p in order if p not in first]) * MAX_EDITS:
            entry = result["parts"][part["id"]]
            if entry["state"] != "broken" or k == MAX_EDITS:
                continue
            k += 1
            # Existing tickets may still be collected. Never start another edit.
            if not fal_edit.new_artwork_allowed() and f"edit-{k}" not in self.ledger.attempts():
                return image
            try:
                candidate = self.redraw(f"edit-{k}", k, image, facts, part, entry["before"]["issues"], arms)
            except NoBudget:
                result["reasons"].append("budget")
                return image
            except Damaged:
                result["reasons"].append("damaged_edit")
                result["edits"].append(dict(part=part["id"], step=k, kept=False, why="damaged_edit", verdict=None))
                return image
            if candidate is None:
                result["edits"].append(dict(part=part["id"], step=k, kept=False, why="edit_failed", verdict=None))
                continue
            if f"compare-{k}" in self.ledger.attempts():
                verdict = self.compare(k, part, image, candidate)
                self.save(f"candidate-{k}.png", hand_edit.png_bytes(candidate))
            else:
                self.save(f"candidate-{k}.png", hand_edit.png_bytes(candidate))
                verdict = self.compare(k, part, image, candidate)
            kept = bool(verdict and verdict["same_style"] and verdict["better"] == "after"
                        and verdict["after"]["verdict"] != "broken")
            result["edits"].append(dict(part=part["id"], step=k, kept=kept,
                                        why=None if kept else "not_better" if verdict else "no_review",
                                        verdict=verdict))
            if kept:
                image, result["edited"] = candidate, True
                entry.update(after=verdict["after"],
                             state="fixed" if verdict["after"]["verdict"] == "ok" else "unsure")
        return image

    def compare(self, k, part, before, after):
        """Both versions under neutral letters; which one comes first depends on the step only."""
        import parts
        letter = "AB"[hashlib.sha256(f"{self.item['name']}:{k}".encode()).digest()[0] & 1]
        pair = [parts.view(after, part["box"]), parts.view(before, part["box"])]
        return self.ask(f"compare-{k}", reviewer.compare_prompt(part["kind"], self.item["subject"], self.item["hands"]),
                        pair if letter == "A" else pair[::-1],
                        lambda text: reviewer.parse_compare(text, part["kind"], letter))

    @staticmethod
    def status(result):
        """clean / fixed: the AI found nothing left. person: someone must look at the named reasons.
        Every picture still ends with a person's yes; this only says where to look first."""
        states = {p["state"] for p in result["parts"].values()}
        if result["whole"] and result["whole"]["verdict"] != "ok":
            result["reasons"].append("whole_" + result["whole"]["verdict"])
        for state in ("broken", "unsure"):
            if state in states:
                result["reasons"].append("part_" + state)
        if result["reasons"]:
            return "person"
        return "fixed" if result["edited"] else "clean"


# --- commands -----------------------------------------------------------------------------

def picture_folder(out, name):
    """Verified picture directory directly inside out (no traversal, no symlinks)."""
    if type(name) is not str or not NAME.fullmatch(name):
        raise Stop("no such picture")
    out_path = Path(out)
    out_real = out_path.resolve(strict=True)
    folder = out_path / name
    if not present(folder):
        raise Stop("no such picture")
    if folder.is_symlink():
        raise Stop(f"{name}: symlink is not allowed in output folder")
    if not folder.is_dir() or folder.resolve(strict=True).parent != out_real:
        raise Stop(f"{name}: picture directory is invalid")
    return folder


def result_entries(out):
    """[(result, folder)] for every picture folder in out. Validates directory name,
    containment inside out, regular files (no symlinks), and result['name'] == folder.name."""
    out_path = Path(out)
    if any(present(out_path / f) for f in (JOURNAL, RESERVE, READY)):
        raise Stop("unfinished label transaction: run sheet to recover")
    out_real = out_path.resolve(strict=True)
    entries = []
    for child in sorted(out_path.iterdir(), key=lambda p: p.name):
        if child.name in (".lock", "sheet.html"):
            continue
        try:
            info = child.lstat()
        except OSError:
            raise Stop(f"{child.name}: unreadable entry in output folder") from None
        if stat.S_ISLNK(info.st_mode):
            raise Stop(f"{child.name}: symlink is not allowed in output folder")
        if not stat.S_ISDIR(info.st_mode):
            if NAME.fullmatch(child.name):
                raise Stop(f"{child.name}: picture directory is invalid")
            continue
        result_path = child / "result.json"
        if not present(result_path):
            if any(present(child / name) for name in ("person.json", "final.png", "original.png", "source.json")):
                raise Stop(f"{child.name}: result.json missing")
            continue
        if not NAME.fullmatch(child.name):
            raise Stop(f"{child.name}: invalid picture directory name")
        if child.resolve(strict=True).parent != out_real:
            raise Stop(f"{child.name}: picture directory escapes output folder")
        r = load_json_dict(result_path, f"{child.name}: result.json")
        if type(r.get("name")) is not str or not NAME.fullmatch(r["name"]) or r["name"] != child.name:
            raise Stop(f"{child.name}: result.json name does not match directory")
        entries.append((r, child))
    return entries


def results(out):
    return [r for r, _ in result_entries(out)]


def cmd_look(args, models=None):
    import hands
    plan = load_plan(args.plan)
    out = hand_edit.private_folder(args.out)
    with hand_edit.folder_lock(out):
        try:
            new = check_fingerprints(out, plan)
        except Exception as exc:
            invalidate_sheet(out, exc)
            raise
        tools = dict(models=models or hands.Models(args.models))
        try:
            for item in plan["pictures"]:
                if "image" not in item and not (out / item["name"] / "source.json").exists():
                    print(f"SKIP {item['name']}: not drawn yet")
                    continue
                if item in new:
                    save_fingerprint(out, plan, item)
                picture = Picture(out, plan, item, tools)
                if "review" in picture.ledger.attempts():
                    print(f"SKIP {item['name']}: already reviewed")
                    continue
                r = picture.process()
                print(f"PASS look {r['name']} parts={len(r['parts'])} "
                      f"not redrawable={sum(bool(p['stop']) for p in r['parts'].values())} marked={r['marked']}")
        except Exception:
            try:
                build_sheet(out)
            except Exception:
                pass
            raise
        build_sheet(out)
    return 0


def confirm_text(plan, budget, out):
    todo = [p for p in plan["pictures"] if "image" not in p and not (Path(out) / p["name"] / "source.json").exists()]
    if not fal_edit.new_artwork_allowed():
        return f"{len(todo)} approved artwork requests and review. No new edits. Budget ${budget.limit:.2f}."
    return (f"batch {plan['batch']}: {len(plan['pictures'])} picture(s), {len(todo)} to draw, reviewer {plan['reviewer']}\n"
            f"counted so far ${budget.total():.4f}; this batch stops at an estimated ${budget.limit:.2f} "
            f"(${MAX_PICTURE_USD:.2f} and {MAX_EDITS} redraws per picture)")


def tty_confirm(message):
    import secrets
    code = secrets.token_hex(4)
    # A terminal cannot seek, so one text file opened "r+" fails; read and write are opened separately.
    with open("/dev/tty", "w", encoding="utf-8") as out, open("/dev/tty", encoding="utf-8") as answer:
        out.write(message + f"\nType {code} to allow these paid calls: ")
        out.flush()
        return answer.readline().strip() == code


def cmd_run(args, confirm=tty_confirm, client_factory=reviewer.Client, models=None, drawing=None):
    import hands
    plan = load_plan(args.plan)
    out = hand_edit.private_folder(args.out)
    with hand_edit.folder_lock(out):
        budget = Budget(out, args.max_usd)
        try:
            ledgers = budget.ledgers()
        except Exception as exc:
            invalidate_sheet(out, exc)
            raise
        for ledger in ledgers:
            # A drawing without an answer is not here: the image API answers for the same key (see draw.py).
            open_ = [k for k, rs in ledger.attempts().items()
                     if rs[-1]["event"] == "unknown" or (k != "draw" and rs[-1]["event"] == "intent")]
            if open_:
                print(f"STOP {Path(ledger.path).parent.name} {open_[0]}: outcome unknown. Check fal billing by hand.")
                return 3
        try:
            new = check_fingerprints(out, plan)
        except Exception as exc:
            invalidate_sheet(out, exc)
            raise
        budget.check()
        budget.check_actual()
        pending_draws = [p for p in plan["pictures"] if "image" not in p
                         and not (out / p["name"] / "source.json").exists()]
        for item in pending_draws:
            draw.request_body(item)
        tools = dict(models=models or hands.Models(args.models), budget=budget, draw=drawing or {}, r2=None)
        if fal_edit.new_artwork_allowed() and any(p["loras"] for p in plan["pictures"]):
            tools["r2"] = fal_edit.r2_credentials(args.r2_env)
        if pending_draws:
            tools["token"] = fal_edit.read_env(args.token_env, ("IMAGE_TOKEN",))["IMAGE_TOKEN"]
        tools["client"] = client_factory(fal_edit.edit_key(args.edit_env))
        message = confirm_text(plan, budget, out)
        print(message)
        if not confirm(message):
            print("STOP not confirmed; nothing submitted.")
            return 1
        for item in new:
            save_fingerprint(out, plan, item)
        code = 0
        try:
            for item in plan["pictures"]:
                try:
                    r = Picture(out, plan, item, tools).process()
                    print(f"{'LOOK' if r['status'] == 'person' else 'PASS'} {r['name']} {r['status']} "
                          f"{','.join(r['reasons']) or '-'} ${r['usd']:.4f}")
                except NoBudget:
                    print(f"STOP {item['name']}: budget reached before drawing")
                    code = code or 1
                except Halt:
                    raise
                except Stop as exc:
                    print(f"STOP {item['name']}: {exc}")
                    code = code or 1
                except Pending:
                    print(f"PENDING {item['name']}: run again later (nothing is paid twice)")
                    code = 2
        except Unknown as exc:
            print(f"STOP {item['name']} {exc}: outcome unknown. Check fal billing by hand; nothing more is sent.")
            code = 3
        finally:
            try:
                build_sheet(out)
            except Exception as exc:            # a broken file must not hide why the batch stopped
                print(f"FAIL sheet.html not rebuilt: {exc if isinstance(exc, Stop) else type(exc).__name__}")
                code = code or 1
        print(f"counted ${budget.total():.4f} of ${budget.limit:.2f}")
        return code


def cmd_label(args):
    out = hand_edit.private_folder(args.out)
    with hand_edit.folder_lock(out):            # a run could change the picture meanwhile
        return label_locked(out, args)


JOURNAL = ".label-undo"
RESERVE = ".label-reserve"
READY = ".label-ready"
NEUTRAL = """<!doctype html><html lang="ko"><meta charset="utf-8">
<title>그림 검수 시트</title><p>판정 저장 중입니다. 중단되었다면 sheet 명령으로 복구해 주세요.</p></html>""".encode()


def sync_directory(folder):
    fd = os.open(folder, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


@contextlib.contextmanager
def staged(path, data):
    fd, name = tempfile.mkstemp(dir=path.parent, prefix=".review-")
    tmp = Path(name)
    try:
        try:
            remaining = memoryview(data)
            while remaining:
                written = os.write(fd, remaining)
                if not written:
                    raise OSError("short write")
                remaining = remaining[written:]
            os.fsync(fd)
        finally:
            os.close(fd)
        yield tmp
    finally:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            # A private, unreferenced scratch file never constitutes a verdict.
            print("WARN temporary review file cleanup failed", file=sys.stderr)


def publish(tmp, path):
    os.replace(tmp, path)
    sync_directory(path.parent)


def save_atomic(path, data):
    with staged(path, data) as tmp:
        publish(tmp, path)


def undo_record(name, previous, page):
    header = name.encode() + b" " + hashlib.sha256(page).hexdigest().encode()
    body = header + b"\n" + (previous or b"")
    return hashlib.sha256(body).digest() + body


def read_undo(path):
    record = read_regular(path, path.name, JSON_LIMIT + 256)
    body = record[32:]
    header, sep, previous = body.partition(b"\n")
    if not sep or hashlib.sha256(body).digest() != record[:32]:
        raise Stop("damaged label recovery record")
    # Legacy undo records did not contain a page digest.
    name, _, digest = header.decode("ascii").partition(" ")
    if not NAME.fullmatch(name) or (digest and not is_sha256(digest)):
        raise Stop("invalid label recovery record")
    return name, previous, digest


def finish_published(out):
    reserve = out / RESERVE
    if present(out / JOURNAL) or not present(reserve) or present(out / READY):
        return False
    # Missing READY alone cannot prove publication. Require the exact page
    # that was staged for this transaction before retiring its last backup.
    _, _, digest = read_undo(reserve)
    fd = os.open(out / "sheet.html", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    with os.fdopen(fd, "rb") as stream:
        info = os.fstat(fd)
        if (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1
                or hashlib.file_digest(stream, "sha256").hexdigest() != digest):
            raise Stop("cannot verify label publication")
    sync_directory(out)
    reserve.unlink()
    sync_directory(out)
    return True


def recover_label(out):
    journal, reserve, ready = out / JOURNAL, out / RESERVE, out / READY
    if not present(journal):
        if not present(reserve):
            if present(ready):
                raise Stop("missing label recovery record")
            return
        if finish_published(out):
            return
        # Do not clean this fixed-name backup on a failed restore.
        read_undo(reserve)
        publish(reserve, journal)

    name, previous, digest = read_undo(journal)
    if present(reserve) and read_undo(reserve) != (name, previous, digest):
        raise Stop("inconsistent label recovery records")
    check_single_file(ready, READY)
    path = picture_folder(out, name) / "person.json"
    check_single_file(path, "person.json")
    # Also neutralize an interrupted transaction from the older writer.
    if not digest:
        save_atomic(out / "sheet.html", NEUTRAL)
    if previous:
        save_atomic(path, previous)
    else:
        path.unlink(missing_ok=True)
        sync_directory(path.parent)
    # Keep the primary record until rollback and removal of both auxiliary
    # files are durable. Repeating any prefix of recovery is safe.
    reserve.unlink(missing_ok=True)
    ready.unlink(missing_ok=True)
    sync_directory(out)
    journal.unlink()
    sync_directory(out)


def commit_label(out, folder, previous, data, page):
    person, sheet_path = folder / "person.json", out / "sheet.html"
    journal, reserve, ready = out / JOURNAL, out / RESERVE, out / READY
    record = undo_record(folder.name, previous, page)
    with staged(person, data) as new_person, staged(sheet_path, page) as new_page:
        save_atomic(sheet_path, NEUTRAL)
        try:
            save_atomic(journal, record)
            publish(new_page, ready)
            save_atomic(reserve, record)
            publish(new_person, person)
            journal.unlink()
            sync_directory(out)
            # Commit point. READY disappears exactly when the verdict appears.
            # Before this rename the fixed reserve is always sufficient to undo.
            os.replace(ready, sheet_path)
        except Exception:
            try:
                recover_label(out)
            except Exception:
                if (data != previous and present(person)
                        and read_regular(person, "person.json", JSON_LIMIT) == data):
                    os.replace(person, new_person)
                    sync_directory(folder)
                raise
            raise
        # Never report a rollback after publication. A remaining reserve
        # blocks further labels until sheet finishes syncing the commit.
        try:
            sync_directory(out)
            reserve.unlink()
            sync_directory(out)
        except OSError:
            print("WARN label committed; run sheet to verify durability", file=sys.stderr)


def label_locked(out, args):
    try:
        return apply_label(out, args)
    except Exception as exc:
        invalidate_sheet(out, exc)
        raise


def apply_label(out, args):
    folder = picture_folder(out, args.name)
    result = load_json_dict(folder / "result.json", f"label: {args.name} result.json")
    if result.get("name") != args.name:
        raise Stop("result.json name does not match directory")
    known = result["parts"]
    path = folder / "person.json"
    prev_person_bytes = read_regular(path, "person.json", JSON_LIMIT) if present(path) else None
    seen = json.loads(prev_person_bytes.decode()) if prev_person_bytes is not None else {}
    for pair in args.pairs:
        key, _, value = pair.partition("=")
        if (key == "final" and value in ("accept", "reject")) or (key in known and value in ("ok", "broken")):
            if key == "final":                  # the word is about this file only, see review_sheet.py
                if result.get("status") == "looked" or not is_sha256(result.get("final_sha256")):
                    raise Stop(f"label: {args.name} has no final picture that matches result.json")
                # validated_review checks the actual files against these hashes before commit.
                seen["final_sha256"] = result["final_sha256"]
            seen[key] = value
        else:
            build_sheet(out)
            print(f"STOP label: {pair!r} is not part=ok|broken or final=accept|reject")
            return 1
    # Validate the whole output folder and render sheet.html BEFORE mutating person.json.
    page, _ = validated_review(out, {args.name: seen})
    data = json.dumps(seen, sort_keys=True).encode()
    if len(data) > JSON_LIMIT:
        raise Stop("person.json too large")
    commit_label(out, folder, prev_person_bytes, data, page)
    print(f"PASS label {args.name} {len(seen.keys() - {'final_sha256'})}")
    return 0


def score_rows(rows, overrides):
    table = {}
    for r, folder in rows:
        path = folder / "person.json"
        person = load_json_dict(path, f"{r['name']}: person.json") if present(path) else {}
        if r["name"] in overrides:
            person = overrides[r["name"]]
        for pid, part in r["parts"].items():
            if pid not in person or not part["before"]:
                continue
            row = table.setdefault(part["kind"], dict(caught=0, missed=0, false_alarm=0, agreed_ok=0, unsure=0))
            ai, truth = part["before"]["verdict"], person[pid]
            row["unsure" if ai == "unsure" else {("broken", "broken"): "caught", ("ok", "broken"): "missed",
                ("broken", "ok"): "false_alarm", ("ok", "ok"): "agreed_ok"}[ai, truth]] += 1
    return table


def scores(out):
    try:
        return validated_review(out)[1]
    except Exception as exc:
        invalidate_sheet(out, exc)
        raise


def cmd_score(args):
    out = hand_edit.private_folder(args.out)
    with hand_edit.folder_lock(out):
        table = scores(out)
    if not table:
        print("no labels yet")
    for kind, row in sorted(table.items()):
        print(kind, " ".join(f"{k}={v}" for k, v in row.items()))
    return 0


def invalidate_sheet(out, exc):
    import review_sheet
    reason = str(exc) if isinstance(exc, Stop) else type(exc).__name__
    sheet_path = Path(out) / "sheet.html"
    # A command other than sheet may be the first after a crash. Retire
    # verified publication evidence before replacing the page with an error.
    try:
        finish_published(Path(out))
    except (OSError, Stop, ValueError):
        pass  # Unverifiable reserve stays in place and blocks further approvals.
    try:
        save_atomic(sheet_path, review_sheet.render_error(reason).encode())
    except Exception:
        sheet_path.unlink(missing_ok=True)
        sync_directory(out)


def validated_review(out, overrides=None):
    import review_sheet
    check_single_file(Path(out) / "sheet.html", "sheet.html")
    rows = result_entries(out)
    table = score_rows(rows, overrides or {})
    return review_sheet.render(rows, table, person_overrides=overrides).encode(), table


def build_sheet(out):
    try:
        page, _ = validated_review(out)
        save_atomic(Path(out) / "sheet.html", page)
    except Exception as exc:
        invalidate_sheet(out, exc)
        raise


def cmd_sheet(args):
    out = hand_edit.private_folder(args.out)
    with hand_edit.folder_lock(out):
        try:
            recover_label(out)
        except Exception as exc:
            invalidate_sheet(out, exc)
            raise
        build_sheet(out)
    print("PASS sheet")
    return 0


def parser():
    p = argparse.ArgumentParser(prog="art-review", description=__doc__.split("\n")[0])
    sub = p.add_subparsers(dest="command", required=True)
    for name in ("look", "run", "label", "score", "sheet"):
        s = sub.add_parser(name)
        s.add_argument("--out", required=True)
        if name in ("look", "run"):
            s.add_argument("--plan", required=True)
            s.add_argument("--models", required=True)
        if name == "run":
            s.add_argument("--max-usd", type=float, required=True)
            s.add_argument("--edit-env", default=fal_edit.EDIT_ENV)
            s.add_argument("--r2-env", default=fal_edit.R2_ENV)
            s.add_argument("--token-env", default=TOKEN_ENV)
        if name == "label":
            s.add_argument("name")
            s.add_argument("pairs", nargs="+")
    return p


def main(argv=None):
    args = parser().parse_args(argv)
    try:
        return dict(look=cmd_look, run=cmd_run, label=cmd_label, score=cmd_score, sheet=cmd_sheet)[args.command](args)
    except Stop as exc:
        print(f"STOP {exc}")
        return 1
    except Exception as exc:
        # No message or traceback: provider text, prompts and URLs never reach the terminal.
        print(f"FAIL {type(exc).__name__}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
