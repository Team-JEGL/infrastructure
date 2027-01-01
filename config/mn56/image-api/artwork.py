"""Pure artwork scope checks shared by image-api and its art-review client."""
import hashlib
import json
import re

TEMPLATES = ("badge", "profile-frame")
CHRONICLE = "chronicle-illustration"
WEAK = {"v0001": 0.5, "v0002": 0.15}


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError
    return result


def registry(raw):
    entries = json.loads(raw, object_pairs_hook=unique_object)
    if type(entries) is not dict or any(
        not re.fullmatch("[0-9a-f]{64}", key) or value not in (*TEMPLATES, CHRONICLE)
        for key, value in entries.items()
    ):
        raise ValueError
    return entries


def permits_template(name, text):
    return type(name) is str and name in TEMPLATES and text == ""


def prompt_scope(prompt, entries, *, look, image_size):
    if type(prompt) is not str or not prompt or prompt != prompt.strip():
        return None
    purpose = entries.get(hashlib.sha256(prompt.encode()).hexdigest())
    if purpose == CHRONICLE:
        # A purpose label never authorizes arbitrary template text or a style override.
        return purpose if look == "weak" and image_size == "landscape_16_9" else None
    return purpose if purpose in TEMPLATES else None


def permits_prompt(prompt, entries, *, look, image_size, weights):
    scope = prompt_scope(prompt, entries, look=look, image_size=image_size)
    return scope is not None and (scope != CHRONICLE or weights == WEAK)
