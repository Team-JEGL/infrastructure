"""Per-version names for the starlit LoRA. One version per process.

The administrator selects the version from --style-version before reading any ledger,
folder or R2 name; the worker selects the version the administrator passed. v0001 is
the default and keeps every historical name. Only hashes and format rules live in
datasets.json; images and captions never enter the repository.
"""
import json
from pathlib import Path
import re

from starlit import require

VERSIONS = ("v0001", "v0002")
DEFAULT = "v0001"
# Inference-time combination of stored LoRAs, used only by blend-* sample sets. It has no
# dataset, training or archive of its own; select() needs the combination tag
# (for example v0001s080-v0002s040) that its ledger names carry.
BLEND = "blend"
TAG = re.compile(r"(?:v[0-9]{4}s[0-9]{3})(?:-v[0-9]{4}s[0-9]{3}){1,2}")
CONFIG = Path(__file__).resolve().parent / "datasets.json"
HEX = re.compile("[0-9a-f]{64}")
_current = [DEFAULT]
_combination = [None]
_loaded = {}


def select(version, combination=None):
    require(type(version) is str and version in (*VERSIONS, BLEND))
    require(combination is None or (version == BLEND and type(combination) is str
                                    and TAG.fullmatch(combination)))
    _current[0] = version
    _combination[0] = combination
    return version


def version():
    return _current[0]


def style(name=None):
    return "styles/first/" + (name or version())


def prefix(name=None):
    """R2 key prefix. v0001 stays ggyaal-illustrator/styles/first/v0001/."""
    return "ggyaal-illustrator/" + style(name) + "/"


def ledger_prefix(name=None):
    name = name or version()
    if name == BLEND:
        # starlit-blend-v0001s080-v0002s040-: the combination and scales are in every name.
        require(_combination[0] is not None)
        return f"starlit-{BLEND}-{_combination[0]}-"
    return f"starlit-{name}-"


def ids(count):
    return [f"{n:02}" for n in range(1, count + 1)]


def _check(name, entry):
    common = {"style", "trigger", "data", "count", "inputs", "flatten_alpha"}
    extra = {"source", "excluded", "images"} if name != "v0001" else set()
    require(type(entry) is dict and set(entry) == common | extra)
    require(entry["style"] == style(name))
    require(type(entry["trigger"]) is str and re.fullmatch(r"[\w-]{1,64}", entry["trigger"], re.ASCII))
    count = entry["count"]
    require(type(count) is int and 1 <= count <= 99)
    require(entry["data"] == f"dataset/{count}.zip")
    inputs = entry["inputs"]
    require(type(inputs) is list and len(inputs) == 3 and len(set(inputs)) == 3)
    require(all(type(i) is str and re.fullmatch(r"[A-Za-z0-9_.-]{1,64}", i) for i in inputs))
    alpha = entry["flatten_alpha"]
    require(type(alpha) is list and all(type(i) is str for i in alpha))
    if name == "v0001":
        # The 24-pair flow keeps its own starter-manifest inventory (starlit.py).
        require(not alpha)
        return entry
    source = entry["source"]
    require(type(source) is dict and set(source) == {"name", "sha256", "folder", "count"})
    # Upload order: source ZIP, manifest, training ZIP (the uploaded copy last, as in v0001).
    require(source["name"] == inputs[0] and inputs[1] == "manifest.json")
    require(inputs[2] == f"{count}.zip" and HEX.fullmatch(source["sha256"]))
    require(re.fullmatch(r"[a-z0-9_-]{1,32}/", source["folder"]))
    total = source["count"]
    require(type(total) is int and count <= total <= 99)
    known = set(ids(total))
    images = entry["images"]
    require(type(images) is list and len(images) == count)
    used = []
    for item in images:
        require(type(item) is list and len(item) == 2 and item[0] in known and HEX.fullmatch(item[1]))
        used.append(item[0])
    # Original order is kept; new numbers are 01..count in that order.
    require(used == sorted(set(used)))
    excluded = entry["excluded"]
    require(type(excluded) is list)
    for item in excluded:
        require(type(item) is dict and set(item) == {"source", "sha256", "reason"})
        require(item["source"] in known and item["source"] not in used and HEX.fullmatch(item["sha256"]))
        require(type(item["reason"]) is str and 0 < len(item["reason"]) <= 80)
        used.append(item["source"])
    # Every delivered picture is either used or excluded with a reason.
    require(sorted(used) == sorted(known))
    hashes = [item[1] for item in images] + [item["sha256"] for item in excluded]
    require(len(set(hashes)) == len(hashes))
    require(set(alpha) <= {item[0] for item in images} and len(set(alpha)) == len(alpha))
    return entry


def dataset(name=None, path=None):
    name = name or version()
    require(name in VERSIONS)
    key = (name, path)
    if key not in _loaded:
        with open(path or CONFIG, "rb") as source:
            data = source.read(65537)
        require(len(data) <= 65536)
        document = json.loads(data)
        require(type(document) is dict and set(document) == set(VERSIONS))
        _loaded[key] = _check(name, document[name])
    return json.loads(json.dumps(_loaded[key]))


def data(name=None):
    return dataset(name)["data"]


def inputs(name=None):
    return tuple(dataset(name)["inputs"])
