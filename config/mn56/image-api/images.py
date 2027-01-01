"""Transport-independent image request model and generation policy.

HTTP (service.route) and a future MCP adapter both build a FreeRequest or
TemplateRequest with parse() and hand it to Service.generate(). Everything a
request must pass through (style LoRA, blocklist, composition, metadata, AI
marking, daily limits) lives in Policy so no entry point can skip it.
"""

import hashlib
import json
import re
import secrets
import struct
import unicodedata
import zlib
from dataclasses import dataclass, field
from datetime import datetime, timedelta, timezone
from pathlib import Path

from providers import GENERATION, LORA_LABEL, LORA_SCALE, MODEL, SIZES, generation, lora_label, parse_loras

IDENT = re.compile(r"[a-zA-Z0-9_.:-]{1,128}")
# lora_version of an IMAGE_LORAS blend, e.g. v0001:0.8+v0002:0.4.
BLEND_VERSION = re.compile(r"[A-Za-z0-9_.-]{1,32}:[0-9.]{1,4}(?:\+[A-Za-z0-9_.-]{1,32}:[0-9.]{1,4}){1,2}")
TRIGGER = re.compile(r"[a-z0-9_]{1,64}")
AXES = ("viewpoint", "pose", "distance", "lighting")
PROMPT_BYTES = 8000
TEXT_BYTES = 2000
KST = timezone(timedelta(hours=9))  # Korea has no DST.
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"
XMP = (
    '<?xpacket begin="" id="W5M0MpCehiHzreSzNTczkc9d"?>'
    '<x:xmpmeta xmlns:x="adobe:ns:meta/">'
    '<rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">'
    '<rdf:Description rdf:about="" '
    'xmlns:Iptc4xmpExt="http://iptc.org/std/Iptc4xmpExt/2008-02-29/" '
    'Iptc4xmpExt:DigitalSourceType="http://cv.iptc.org/newscodes/'
    'digitalsourcetype/trainedAlgorithmicMedia"/>'
    '</rdf:RDF></x:xmpmeta><?xpacket end="r"?>'
)


class Rejected(ValueError):
    """A request the caller must change. code is safe to return."""

    def __init__(self, code):
        super().__init__(code)
        self.code = code


def _text(value, limit, *, required):
    if not isinstance(value, str) or len(value.encode()) > limit:
        raise Rejected("invalid")
    if any(unicodedata.category(c) == "Cc" and c not in "\n\t" for c in value):
        raise Rejected("invalid")
    value = value.strip()
    if required and not value:
        raise Rejected("invalid")
    return value


# Requests validate themselves so callers that skip parse() (a future MCP
# adapter, scripts) cannot construct one that breaks the size or text limits.
@dataclass(frozen=True)
class FreeRequest:
    prompt: str
    image_size: str = "square_hd"
    look: str | None = None

    reference_id: str | None = None

    mode = "free"

    def __post_init__(self):
        if self.reference_id is not None and (
            not isinstance(self.reference_id, str)
            or not re.fullmatch(r"[A-Za-z0-9_-]{1,64}", self.reference_id)
            or self.look is not None or self.image_size != "square_hd"
        ):
            raise Rejected("invalid")
        if self.look is not None and (not isinstance(self.look, str) or not LORA_LABEL.fullmatch(self.look)):
            raise Rejected("invalid")
        if (
            _text(self.prompt, PROMPT_BYTES, required=True) != self.prompt
            or not isinstance(self.image_size, str)
            or self.image_size not in SIZES
        ):
            raise Rejected("invalid")

    def user_text(self):
        return self.prompt


@dataclass(frozen=True)
class TemplateRequest:
    template: str
    text: str = ""
    look: str | None = None

    mode = "template"

    def __post_init__(self):
        if self.look is not None and (not isinstance(self.look, str) or not LORA_LABEL.fullmatch(self.look)):
            raise Rejected("invalid")
        if (
            not isinstance(self.template, str)
            or not IDENT.fullmatch(self.template)
            or _text(self.text, TEXT_BYTES, required=False) != self.text
        ):
            raise Rejected("invalid")

    def user_text(self):
        return self.text


def parse(body):
    """Strictly parse a JSON object. Unknown keys (model, price, bucket...) fail."""
    if not isinstance(body, dict):
        raise Rejected("invalid")
    if "look" in body and body["look"] is None:
        raise Rejected("invalid")
    if "reference_id" in body and body["reference_id"] is None:
        raise Rejected("invalid")
    mode = body.get("mode", "free")
    if mode == "free" and set(body) <= {"mode", "prompt", "image_size", "look", "reference_id"}:
        return FreeRequest(
            _text(body.get("prompt"), PROMPT_BYTES, required=True),
            body.get("image_size", "square_hd"),
            body.get("look"),
            body.get("reference_id"),
        )
    if mode == "template" and set(body) <= {"mode", "template", "text", "look"}:
        return TemplateRequest(
            body.get("template"),
            _text(body.get("text", ""), TEXT_BYTES, required=False),
            body.get("look"),
        )
    raise Rejected("invalid")


def digest(request):
    """Idempotency fingerprint of what the caller asked, not of server choices."""
    fields = {"mode": request.mode, **request.__dict__}
    if request.look is None:
        del fields["look"]
    if fields.get("reference_id") is None:
        fields.pop("reference_id", None)
    canonical = json.dumps(fields, sort_keys=True, ensure_ascii=False)
    return hashlib.sha256(canonical.encode()).hexdigest()


# Hangul fillers are invisible letters (Lo) and would survive an L/N filter.
FILLERS = dict.fromkeys(map(ord, "\u115f\u1160\u3164\uffa0"))


def forms(text):
    """Two folded views of text; a term matches if it appears in either.

    Both start from NFKD + casefold with combining marks and Hangul fillers
    removed. "kept" recomposes before dropping separators, so syllables stay
    as typed ("누드 ㄳ" keeps "누드"). "joined" drops separators first, so
    spaced jamo recompose ("ㄴ ㅜ ㄷ ㅡ" -> "누드").
    """
    base = "".join(
        c
        for c in unicodedata.normalize("NFKD", text).casefold().translate(FILLERS)
        if unicodedata.category(c)[0] != "M"
    )

    def letters(value):
        return "".join(c for c in value if unicodedata.category(c)[0] in "LN")

    return (
        letters(unicodedata.normalize("NFC", base)),
        unicodedata.normalize("NFC", letters(base)),
    )


def normalize(text):
    return forms(text)[0]


@dataclass(frozen=True)
class Blocklist:
    terms: tuple
    combinations: tuple

    @classmethod
    def load(cls, path):
        data = json.loads(Path(path).read_text(encoding="utf-8"))
        if not isinstance(data, dict):
            raise TypeError
        terms, groups = data.get("terms", []), data.get("combinations", [])
        if (
            set(data) - {"version", "terms", "combinations"}
            or not isinstance(data.get("version", ""), str)
            or not isinstance(terms, list)
            or not isinstance(groups, list)
            or any(not isinstance(t, str) for t in terms)
            or any(
                not isinstance(g, list) or any(not isinstance(t, str) for t in g)
                for g in groups
            )
        ):
            raise ValueError
        terms = tuple(normalize(t) for t in terms)
        combos = tuple(tuple(normalize(t) for t in group) for group in groups)
        if any(not t for t in terms) or any(len(g) < 2 or not all(g) for g in combos):
            raise ValueError
        return cls(terms, combos)

    def blocks(self, text):
        views = forms(text)

        def found(term):
            return any(term in view for view in views)

        return any(map(found, self.terms)) or any(
            all(map(found, group)) for group in self.combinations
        )


def _candidates(values):
    if (
        not isinstance(values, list)
        or not 2 <= len(values) <= 32
        or len(set(values)) != len(values)
        or any(not isinstance(v, str) or not v.strip() or len(v) > 200 for v in values)
    ):
        raise ValueError
    return tuple(values)


@dataclass(frozen=True)
class Template:
    image_size: str
    conditions: tuple
    composition: dict


def load_templates(path):
    """Return (version, {id: Template}). Content lives in config, never in code."""
    data = json.loads(Path(path).read_text(encoding="utf-8"))
    version, templates = data["version"], data["templates"]
    if set(data) != {"version", "templates"} or not IDENT.fullmatch(version):
        raise ValueError
    result = {}
    for name, spec in templates.items():
        if (
            not IDENT.fullmatch(name)
            or set(spec) - {"title", "image_size", "conditions", "composition"}
            or not isinstance(spec["image_size"], str)
            or spec["image_size"] not in SIZES
            or set(spec["composition"]) != set(AXES)
            or not isinstance(spec["conditions"], list)
            or any(
                not isinstance(c, str) or not c.strip() or len(c) > 200
                for c in spec["conditions"]
            )
        ):
            raise ValueError
        result[name] = Template(
            spec["image_size"],
            tuple(spec["conditions"]),
            {axis: _candidates(spec["composition"][axis]) for axis in AXES},
        )
    return version, result


def lora_version(env):
    """IMAGE_LORA_VERSION, or the IMAGE_LORAS combination. "" (not ready) if they disagree."""
    configured = env.get("IMAGE_LORA_VERSION", "")
    if not env.get("IMAGE_LORAS", ""):
        # A combination label is never accepted for a single LoRA.
        return configured if IDENT.fullmatch(configured) else ""
    try:
        label = lora_label(parse_loras(env["IMAGE_LORAS"]))
    except ValueError:
        return ""
    return label if configured in ("", label) else ""


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError
    return result


def load_looks(raw, defaults):
    # A subset of the existing files cannot increase the size surcharge.
    data = json.loads(raw or "{}", object_pairs_hook=unique_object)
    if not isinstance(data, dict):
        raise ValueError
    for name, weights in data.items():
        if (not LORA_LABEL.fullmatch(name) or name in ("none", "default")
                or not isinstance(weights, dict) or not weights):
            raise ValueError
        for version, scale in weights.items():
            if (not version or version not in defaults or type(scale) not in (int, float)
                    or not LORA_SCALE.fullmatch(str(scale)) or not 0 < scale <= 2):
                raise ValueError
    return data


@dataclass(frozen=True)
class Plan:
    prompt: str
    image_size: object
    seed: object
    meta: dict = field(default_factory=dict)
    params: dict = field(default_factory=lambda: dict(GENERATION))
    selection: tuple | None = None
    reference: bytes | None = field(default=None, repr=False)
    # Detect accidental raw submissions or prompt/reference changes after planning.
    reviewed: tuple | None = field(default=None, repr=False)


@dataclass
class Policy:
    """Everything both request modes share. Missing style => not ready."""

    blocklist: Blocklist
    style_id: str = ""
    lora_version: str = ""
    trigger: str = ""
    templates: dict = field(default_factory=dict)
    templates_version: str = ""
    daily_caller: int = 0
    daily_total: int = 0
    generation: dict = field(default_factory=lambda: dict(GENERATION))

    looks: dict = field(default_factory=dict)

    # Installed policies accept only reviewed server templates or exact artwork briefs.
    artwork: dict = field(default_factory=dict)

    def permits_artwork(self, request):
        if type(request) is TemplateRequest:
            return request.template in ("badge", "profile-frame") and not request.text
        return (type(request) is FreeRequest and request.reference_id is None
                and hashlib.sha256(request.prompt.encode()).hexdigest() in self.artwork)

    @classmethod
    def from_env(cls, env):
        version, templates = (
            load_templates(env["IMAGE_TEMPLATES"])
            if env.get("IMAGE_TEMPLATES", "").strip()
            else ("", {})
        )
        policy = cls(
            Blocklist.load(env["IMAGE_BLOCKLIST"]),
            env.get("IMAGE_STYLE_ID", ""),
            lora_version(env),
            env.get("IMAGE_LORA_TRIGGER", ""),
            templates,
            version,
            int(env.get("IMAGE_DAILY_PER_CALLER", 0)),
            int(env.get("IMAGE_DAILY_TOTAL", 0)),
            generation(env),
        )
        policy.artwork = json.loads(env.get("IMAGE_ARTWORK_SHA256", "{}"),
                                    object_pairs_hook=unique_object)
        if type(policy.artwork) is not dict or any(
            not re.fullmatch("[0-9a-f]{64}", key) or value not in ("badge", "profile-frame")
            for key, value in policy.artwork.items()
        ):
            raise ValueError
        policy.looks = load_looks(env.get("IMAGE_LOOKS"), policy.default_loras())
        if policy.daily_caller < 0 or policy.daily_total < 0:
            raise ValueError
        return policy

    def default_loras(self):
        if BLEND_VERSION.fullmatch(self.lora_version):
            return {v: float(s) for v, s in (part.split(":") for part in self.lora_version.split("+"))}
        return {self.lora_version: 1}

    def ready(self):
        return bool(
            IDENT.fullmatch(self.style_id)
            and (IDENT.fullmatch(self.lora_version) or BLEND_VERSION.fullmatch(self.lora_version))
            and TRIGGER.fullmatch(self.trigger)
        )

    digest = staticmethod(digest)

    def blocked(self, request):
        if type(request) not in (FreeRequest, TemplateRequest):
            raise Rejected("invalid")
        if not self.permits_artwork(request):
            raise Rejected("artwork_only")
        return self.blocklist.blocks(request.user_text())

    def limits(self):
        return self.daily_caller, self.daily_total

    @staticmethod
    def day():
        return datetime.now(KST).date().isoformat()

    def plan(self, request):
        """Choose seed and composition once per job; stored for every retry."""
        if type(request) not in (FreeRequest, TemplateRequest) or not self.permits_artwork(request):
            raise Rejected("invalid")
        defaults = self.default_loras()
        selection = None
        weights = defaults
        if request.look is not None:
            weights = {} if request.look == "none" else self.looks.get(request.look)
            if weights is None:
                raise Rejected("unknown_look")
            versions = list(defaults)
            selection = tuple((versions.index(v), scale) for v, scale in weights.items())
        seed = secrets.randbelow(2**31)
        if type(request) is TemplateRequest:
            template = self.templates.get(request.template)
            if template is None:
                raise Rejected("unknown_template")
            # Derive picks from the seed so seed + template version reproduce them.
            rng = _Seeded(seed)
            composition = {
                axis: rng.choice(template.composition[axis]) for axis in AXES
            }
            parts = [*template.conditions, *composition.values(), request.text]
            size, template_id = template.image_size, request.template
        else:
            composition, parts = {}, [request.prompt]
            size, template_id = request.image_size, None
        meta = {
            "ai_generated": True,
            "training_use": "prohibited",
            "mode": request.mode,
            "model": MODEL,
            "style_id": self.style_id,
            "look": request.look or "default",
            "loras": [{"version": v, "scale": scale} for v, scale in weights.items()],
            "lora_version": self.lora_version if selection is None else (
                "+".join(f"{v}:{scale:g}" for v, scale in weights.items()) or "none"
            ),
            "seed": seed,
            "template_id": template_id,
            "template_version": self.templates_version if template_id else None,
            "composition": composition,
            "generation": dict(self.generation),
        }
        prompt = ", ".join(p for p in [self.trigger if weights else "", *parts] if p)
        # Template conditions/picks + user text can form a blocked combination.
        if self.blocklist.blocks(prompt):
            raise Rejected("blocked")
        return Plan(prompt, size, seed, meta, dict(self.generation), selection,
                    reviewed=(prompt, getattr(request, "reference_id", None) is not None))

    @staticmethod
    def finish(png, meta):
        return tag_png(png, meta) if meta else png

    @staticmethod
    def object_metadata(meta):
        """ASCII-only R2 user metadata. Free text and picks stay in PNG and DB."""
        if not meta:
            return {}
        return {
            "ai-generated": "true",
            "training-use": "prohibited",
            "mode": meta["mode"],
            "style-id": meta["style_id"],
            "lora-version": meta["lora_version"],
            **({"look": meta["look"], "loras": json.dumps(meta["loras"])}
               if "look" in meta else {}),
            "seed": str(meta["seed"]),
            "template-id": meta["template_id"] or "none",
        }


class _Seeded:
    """Tiny deterministic picker (no global random state)."""

    def __init__(self, seed):
        self.state = hashlib.sha256(str(seed).encode()).digest()

    def choice(self, values):
        self.state = hashlib.sha256(self.state).digest()
        return values[int.from_bytes(self.state[:8], "big") % len(values)]


def _chunk(kind, data):
    return (
        struct.pack(">I", len(data))
        + kind
        + data
        + struct.pack(">I", zlib.crc32(kind + data))
    )


def _itxt(keyword, text):
    return _chunk(b"iTXt", keyword.encode("latin-1") + b"\0\0\0\0\0" + text.encode())


def tag_png(png, meta):
    """Insert AI-origin XMP and MN56 metadata iTXt chunks right after IHDR."""
    if not png.startswith(PNG_SIGNATURE) or png[12:16] != b"IHDR":
        raise ValueError
    (length,) = struct.unpack(">I", png[8:12])
    end = 8 + 12 + length
    if length != 13 or len(png) < end:
        raise ValueError
    extra = _itxt("XML:com.adobe.xmp", XMP) + _itxt(
        "MN56-Metadata", json.dumps(meta, ensure_ascii=False, sort_keys=True)
    )
    return png[:end] + extra + png[end:]
