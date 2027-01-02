"""Fixed-seed sample sets for one stored LoRA, or a blend of stored LoRAs. Shared by the
administrator and worker.

The administrator reads sample_sets.json from the reviewed checkout and passes the
definition to the worker. Every per-image intent is rebuilt on both sides and must
match exactly before the administrator records it and permits the POST.
"""
from decimal import Decimal
import json
from pathlib import Path
import re
from time import monotonic, sleep
import struct
import zlib

import styles
import transfer
from starlit import digest, require
from training import RAW_LIMIT, check_preview
from transfer import GENERATE, Pending, progress

DEFINITIONS = Path(__file__).resolve().parent / "sample_sets.json"
# The set id starts with the LoRA version it samples (v0001-people-1, v0002-people-1), or
# with "blend" for an inference-time combination of stored versions (blend-a).
SET_ID = "(?:" + "|".join((*styles.VERSIONS, styles.BLEND)) + r")-[a-z0-9]+(?:-[a-z0-9]+){0,4}"
IMAGE_ID = r"0[1-9]"
# Hard caps independent of the configuration file: USD 0.03 per image, 0.15 per set.
UNIT_LIMIT = Decimal("0.03")
TOTAL_LIMIT = Decimal("0.15")
# v0001 style. Each set must name the style of its own version (styles.style()).
STYLE = "styles/first/v0001"
CONDITIONS = {
    "lora_scale": float, "width": int, "height": int, "output_format": str, "num_images": int,
    "num_inference_steps": int, "guidance_scale": float, "acceleration": str,
    "enable_prompt_expansion": bool, "enable_safety_checker": bool,
}
# fal-ai/flux-2/lora accepts at most 3 loras, each scale 0..4. Ours: 2..3 distinct stored
# versions, each scale in (0, 2] in steps of 0.01, so the ledger tag (s080 = 0.80) is exact.
MAX_LORAS = 3
MAX_SCALE = 2.0
# fal queue status polling inside one worker (RuntimeMaxSec=600).
POLL_SECONDS = 5
POLL_BUDGET = 420
# No new result fetch after POLL_BUDGET and no store intent after STORE_BUDGET, so a
# store PUT and GET (60 s each) still finish before systemd stops the worker.
STORE_BUDGET = 480
MAX_POLLS = 120
APP = "/".join(GENERATE.split("/")[:2])
FINAL = ("stored", "invalid", "failed", "rejected", "unknown", "not_submitted")


def price(text):
    require(type(text) is str and re.fullmatch(r"0\.[0-9]{1,6}", text))
    value = Decimal(text)
    require(value.is_finite() and value > 0)
    return value


def scale(value):
    require(type(value) is float and 0 < value <= MAX_SCALE)
    exact = Decimal(repr(value))
    require(exact == exact.quantize(Decimal("0.01")))
    return value


def blended(definition):
    return "loras" in definition


def tag(definition):
    """Ledger tag of a blend, e.g. v0001s080-v0002s040 for v0001 0.8 + v0002 0.4."""
    return "-".join(f"{item['version']}s{round(item['scale'] * 100):03}" for item in definition["loras"])


def validate(set_id, definition):
    require(type(set_id) is str and len(set_id) <= 40 and re.fullmatch(SET_ID, set_id))
    # A set runs only under the selected version: its ledger names, folder and R2 prefix.
    require(set_id.split("-")[0] == styles.version())
    blend = styles.version() == styles.BLEND
    keys = {"style", "trigger", "endpoint", "conditions", "price_limit_usd", "images"}
    require(type(definition) is dict and set(definition) == (keys | {"loras"} if blend else keys))
    require(definition["style"] == styles.style() and definition["endpoint"] == GENERATE)
    require(type(definition["trigger"]) is str
            and re.fullmatch(r"[\w-]{1,64}", definition["trigger"], re.ASCII))
    kinds = {k: v for k, v in CONDITIONS.items() if not (blend and k == "lora_scale")}
    conditions = definition["conditions"]
    require(type(conditions) is dict and set(conditions) == set(kinds))
    require(all(type(conditions[k]) is kind for k, kind in kinds.items()))
    if blend:
        # Each scale lives with its version; there is no single lora_scale.
        loras = definition["loras"]
        require(type(loras) is list and 2 <= len(loras) <= MAX_LORAS)
        for item in loras:
            require(type(item) is dict and set(item) == {"version", "scale"})
            require(item["version"] in styles.VERSIONS)
            scale(item["scale"])
        require(len({item["version"] for item in loras}) == len(loras))
    else:
        require(0 < conditions["lora_scale"] <= MAX_SCALE)
    # check_preview accepts only 1024x1024 8-bit RGB PNG; one image per request.
    require(conditions["width"] == conditions["height"] == 1024)
    require(conditions["output_format"] == "png" and conditions["num_images"] == 1)
    require(conditions["enable_safety_checker"] is True)
    require(1 <= conditions["num_inference_steps"] <= 50)
    require(0 <= conditions["guidance_scale"] <= 20)
    require(conditions["acceleration"] in ("none", "regular", "high"))
    limits = definition["price_limit_usd"]
    require(type(limits) is dict and set(limits) == {"per_image", "total"})
    require(price(limits["per_image"]) <= UNIT_LIMIT and price(limits["total"]) <= TOTAL_LIMIT)
    images = definition["images"]
    require(type(images) is list and 1 <= len(images) <= 9)
    require(len(images) * price(limits["per_image"]) <= TOTAL_LIMIT)
    seeds = set()
    for number, image in enumerate(images, 1):
        require(type(image) is dict and set(image) == {"id", "seed", "prompt"})
        require(image["id"] == f"{number:02}")
        require(type(image["seed"]) is int and 0 <= image["seed"] < 2**31 and image["seed"] not in seeds)
        seeds.add(image["seed"])
        prompt = image["prompt"]
        require(type(prompt) is str and 0 < len(prompt) <= 400 and prompt == prompt.strip())
        require(prompt.isascii() and prompt.isprintable() and definition["trigger"] not in prompt)
    return definition


def load(set_id, path=None):
    with open(path or DEFINITIONS, "rb") as source:
        data = source.read(65537)
    require(len(data) <= 65536)
    definitions = json.loads(data)
    require(type(definitions) is dict and set_id in definitions)
    return validate(set_id, definitions[set_id])


def fingerprint(definition):
    return digest(json.dumps(definition, sort_keys=True, separators=(",", ":")).encode())


def full_prompt(definition, image):
    return definition["trigger"] + ", " + image["prompt"]


def name(set_id, image=None, kind="intent"):
    require(re.fullmatch(SET_ID, set_id) and set_id.split("-")[0] == styles.version())
    if image is None:
        require(kind in ("intent", "manifest.intent", "manifest.receipt"))
        return f"sample-{set_id}.{kind}"
    require(re.fullmatch(IMAGE_ID, image) and kind in (
        "intent", "receipt", "rejected", "failed", "raw", "invalid", "store.intent", "store.receipt"))
    return f"sample-{set_id}.{image}.{kind}"


def folder(set_id):
    # Under styles.prefix(): samples/v0001-people-1/, or blend-a/ under styles/first/blend/.
    return f"{set_id}/" if styles.version() == styles.BLEND else f"samples/{set_id}/"


def key(set_id, image=None):
    # R2 object under styles.prefix(), e.g. ggyaal-illustrator/styles/first/v0001/.
    return folder(set_id) + (f"{image}.png" if image else "manifest.json")


def combination(definition, receipts):
    """Blend only. receipts[version] holds that version's upload.receipt and archive.receipt.

    Returns the manifest components and the weights and dataset digests the ledger records
    in place of one version's hashes (each ledger record stays under 512 bytes)."""
    components = []
    for item in definition["loras"]:
        upload, archive = receipts[item["version"]]["upload.receipt"], receipts[item["version"]]["archive.receipt"]
        require(type(archive["weights"]) is str and re.fullmatch("[0-9a-f]{64}", archive["weights"]))
        require(archive["trigger"] == definition["trigger"])
        components.append(dict(version=item["version"], scale=item["scale"], weights_sha256=archive["weights"],
                               dataset_sha256=upload["hashes"][2]))
    encoded = json.dumps(components, sort_keys=True, separators=(",", ":")).encode()
    datasets = json.dumps([c["dataset_sha256"] for c in components], separators=(",", ":")).encode()
    return components, digest(encoded), digest(datasets)


def set_intent(set_id, definition, target, dataset, weights, unit, total):
    return dict(set=set_id, definition=fingerprint(definition), weights=weights, target=target,
                dataset=dataset, endpoint=GENERATE, count=len(definition["images"]),
                unit_usd=unit, total_usd=total)


def image_intent(set_id, definition, image, weights, unit):
    return dict(set=set_id, image=image["id"], seed=image["seed"],
                prompt=digest(full_prompt(definition, image).encode()),
                definition=fingerprint(definition), weights=weights, endpoint=GENERATE,
                usd=unit, attempts=1)


def loras(definition, urls):
    # One fresh signed URL per LoRA, in definition order. A single-LoRA set keeps lora_scale.
    if blended(definition):
        require(len(urls) == len(definition["loras"]))
        return [{"path": url, "scale": item["scale"]} for url, item in zip(urls, definition["loras"])]
    require(len(urls) == 1)
    return [{"path": urls[0], "scale": definition["conditions"]["lora_scale"]}]


def payload(definition, image, urls):
    c = definition["conditions"]
    return dict(prompt=full_prompt(definition, image), seed=image["seed"],
                image_size={"width": c["width"], "height": c["height"]},
                num_images=c["num_images"], num_inference_steps=c["num_inference_steps"],
                guidance_scale=c["guidance_scale"], acceleration=c["acceleration"],
                enable_prompt_expansion=c["enable_prompt_expansion"],
                enable_safety_checker=c["enable_safety_checker"], output_format=c["output_format"],
                loras=loras(definition, urls))


def request_path(request_id):
    require(re.fullmatch("[a-zA-Z0-9_-]{1,128}", request_id))
    # fal queue lookups use owner/app only, even for /lora.
    return APP + "/requests/" + request_id


def manifest(set_id, definition, records, components=None):
    """Administrator only. records(name) returns a ledger value or None.

    components lists a blend's {"version", "scale", "weights_sha256", "dataset_sha256"}."""
    require(blended(definition) == (components is not None))
    started = records(name(set_id))
    require(started is not None)
    images = []
    for image in definition["images"]:
        item = dict(id=image["id"], seed=image["seed"], prompt=full_prompt(definition, image))
        get = lambda kind: records(name(set_id, image["id"], kind))
        receipt, stored = get("receipt"), get("store.receipt")
        if receipt is not None and stored is not None:
            raw = get("raw")
            item.update(status="stored", request_id=receipt, key=styles.prefix() + key(set_id, image["id"]),
                        raw_sha256=stored["raw"], stored_sha256=stored["stored"],
                        nsfw_flagged=raw["nsfw"])
        elif receipt is not None and get("invalid") is not None:
            # Paid and kept root-only, but not a PNG the private copy accepts.
            item.update(status="invalid", request_id=receipt, raw_sha256=get("raw")["sha256"])
        elif receipt is not None:
            require(get("failed") is not None)
            item.update(status="failed", request_id=receipt)
        elif get("rejected") is not None:
            item.update(status="rejected", http_status=get("rejected")["status"])
        elif get("intent") is not None:
            # Submitted without a known outcome. It may have been charged and is never retried.
            item.update(status="unknown")
        else:
            item.update(status="not_submitted")
        images.append(item)
    document = dict(set=set_id, style=styles.style(), endpoint=GENERATE, trigger=definition["trigger"],
                    definition_sha256=started["definition"], weights_sha256=started["weights"],
                    dataset_sha256=started["dataset"], conditions=definition["conditions"],
                    pricing=dict(unit_usd=started["unit_usd"], total_usd=started["total_usd"],
                                 limit=definition["price_limit_usd"]),
                    prefix=styles.prefix() + folder(set_id), images=images)
    if components is not None:
        # weights_sha256 and dataset_sha256 above are combination digests of these.
        document.update(loras=components, combination=tag(definition))
    return document


def encode(document):
    return json.dumps(document, sort_keys=True, indent=2, ensure_ascii=True).encode() + b"\n"


def rejected(state, accepted):
    # Only a definite provider refusal of this POST: the request was sent and the fal
    # queue answered 4xx before any 2xx. Everything else is an unknown outcome.
    return (state is not None and not accepted and state.sent == "전송됨"
            and 400 <= state.status < 500)


class Worker:
    """Unprivileged side. ask(packet) must be answered True; fetch(packet) returns a value."""

    def __init__(self, storage, queue, options, ask, fetch, keep, accepted):
        self.storage, self.queue, self.options = storage, queue, options
        self.ask, self.fetch, self.keep, self.accepted = ask, fetch, keep, accepted
        self.set_id = options["sample_set"]
        self.definition = validate(self.set_id, options["definition"])
        self.started = monotonic()
        self.deadline = self.started + POLL_BUDGET

    def submit(self, weights, unit, model):
        transfer.require_new_submission()
        definition, done = self.definition, []
        for image in definition["images"]:
            nn = image["id"]
            state = progress.get()
            state.stage = f"sample/{nn}/의도"
            state.set("prepare", "전송 전", 0)
            self.accepted.clear()
            self.ask(["intent", name(self.set_id, nn),
                      image_intent(self.set_id, definition, image, weights, unit)])
            try:
                # Fresh 15-minute URLs per image. They reach only the fal POST body.
                if blended(definition):
                    urls = [self.storage.shared_adapter(item["version"]).url for item in definition["loras"]]
                else:
                    urls = [self.storage.signed(model, share=True).url]
                state.stage = f"sample/{nn}/POST"
                result = self.queue.call(GENERATE, payload(definition, image, urls))
                require(isinstance(result, dict))
                request_id = result.get("request_id")
                if not isinstance(request_id, str):
                    state.reason = "missing"
                require(isinstance(request_id, str) and re.fullmatch("[a-zA-Z0-9_-]{1,128}", request_id))
            except Exception:
                if rejected(state, self.accepted):
                    # Skip only this image. No retry.
                    self.ask(["rejected", nn, state.reason, state.status])
                    continue
                # Unknown outcome: stop every remaining submission.
                self.ask(["abandon", nn, state.reason, state.sent, state.status])
                break
            self.ask(["receipt", name(self.set_id, nn, "receipt"), request_id])
            done.append(dict(id=nn, request_id=request_id, raw=None))
        self.ask(["submitted"])
        return done

    def collect(self, plan, kept):
        for item in plan:
            nn = item["id"]
            state = progress.get()
            if item["raw"] is not None:
                data = kept[nn]
            else:
                if monotonic() > self.deadline:
                    self.ask(["pending"])
                    return False
                outcome = self.result(nn, item["request_id"])
                if outcome is Pending:
                    self.ask(["pending"])
                    return False
                if outcome is None:
                    continue
                data, nsfw = outcome
                state.stage = f"sample/{nn}/원본 보관"
                self.keep(nn, data, nsfw)
            if monotonic() > self.started + STORE_BUDGET:
                # The original is kept; --collect stores it without a fal request.
                self.ask(["pending"])
                return False
            state.stage = f"sample/{nn}/저장"
            # Validates before any write; caBX stays byte for byte in the private copy.
            try:
                stored = check_preview(data)
            except (ValueError, struct.error, zlib.error):
                # Only this image. The root-only original stays for manual review.
                self.ask(["invalid", nn])
                continue
            record = dict(raw=digest(data), stored=digest(stored))
            self.ask(["intent", name(self.set_id, nn, "store.intent"), record])
            self.storage.store(key(self.set_id, nn), stored)
            self.ask(["receipt", name(self.set_id, nn, "store.receipt"), record])
        if monotonic() > self.started + STORE_BUDGET:
            # Every image is final; --collect writes only the manifest.
            self.ask(["pending"])
            return False
        progress.get().stage = "sample/manifest"
        document = encode(self.fetch(["manifest"]))
        record = dict(sha256=digest(document))
        self.ask(["intent", name(self.set_id, kind="manifest.intent"), record])
        self.storage.store(key(self.set_id), document)
        self.ask(["receipt", name(self.set_id, kind="manifest.receipt"), record])
        return True

    def result(self, nn, request_id):
        path = request_path(request_id)
        progress.get().stage = f"sample/{nn}/상태"
        while True:
            status = self.queue.call(path + "/status")
            require(isinstance(status, dict) and status.get("request_id") == request_id)
            if status.get("status") in ("IN_QUEUE", "IN_PROGRESS"):
                if monotonic() + POLL_SECONDS > self.deadline:
                    return Pending
                sleep(POLL_SECONDS)
                continue
            require(status.get("status") == "COMPLETED")
            break
        if status.get("error"):
            self.ask(["failed", nn])
            return None
        result = self.queue.call(path)
        require(isinstance(result, dict))
        images, flags = result.get("images"), result.get("has_nsfw_concepts")
        require(isinstance(images, list) and len(images) == 1 and isinstance(images[0], dict))
        require(flags in ([False], [True]))
        return self.queue.download(images[0], RAW_LIMIT), flags == [True]
