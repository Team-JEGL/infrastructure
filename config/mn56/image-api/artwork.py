"""Pure artwork scope checks shared by image-api and its art-review client."""
import hashlib
import json
import re

TEMPLATES = ("badge", "profile-frame")


def unique_object(pairs):
    result = dict(pairs)
    if len(result) != len(pairs):
        raise ValueError
    return result


def registry(raw):
    entries = json.loads(raw, object_pairs_hook=unique_object)
    if type(entries) is not dict or any(
        not re.fullmatch("[0-9a-f]{64}", key) or value not in TEMPLATES
        for key, value in entries.items()
    ):
        raise ValueError
    return entries


def permits_template(name, text):
    return type(name) is str and name in TEMPLATES and text == ""


def permits_prompt(prompt, entries):
    return (type(prompt) is str and bool(prompt) and prompt == prompt.strip()
            and entries.get(hashlib.sha256(prompt.encode()).hexdigest()) in TEMPLATES)
