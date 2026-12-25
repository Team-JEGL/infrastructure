"""Offline check for an IMAGE_TEMPLATES file before it is installed.

    python -EsB check_templates.py TEMPLATES.json [--blocklist BLOCKLIST.json]

Runs the service's own loader (images.load_templates), so a file that passes
also lets the service start. It then applies rules the loader does not:
duplicate JSON keys, an empty template set, a non-text title, control
characters or surrounding spaces in a phrase, and a worst-case prompt over the
free-prompt limit. With --blocklist it also rejects a template whose fixed
conditions, or conditions plus any one composition candidate, are blocked.

It reads only the given files and makes no network call. Output names template
IDs, fields and positions, never the wording, so a private file can be checked
without copying its text into a log. Exit 0 valid, 1 invalid, 2 usage.
"""

import json
import sys
import unicodedata

import images

USAGE = "usage: check_templates.py TEMPLATES.json [--blocklist BLOCKLIST.json]"
# Longest trigger the service accepts (images.TRIGGER).
TRIGGER_BYTES = 64


class Duplicate(ValueError):
    pass


def _no_duplicates(pairs):
    keys = [key for key, _ in pairs]
    if len(keys) != len(set(keys)):
        # json.loads silently keeps the last value; refuse instead.
        raise Duplicate(sorted({k for k in keys if keys.count(k) > 1}))
    return dict(pairs)


def _phrase_ok(value):
    return (
        isinstance(value, str)
        and value == value.strip()
        and not any(unicodedata.category(c) == "Cc" for c in value)
    )


def _strict(data):
    """Rules beyond load_templates. Returns error strings without template text."""
    errors = []
    templates = data.get("templates") if isinstance(data, dict) else None
    if not isinstance(templates, dict) or not templates:
        return ["templates: must be a non-empty object"]
    for n, (name, spec) in enumerate(templates.items()):
        # An ID the loader would reject may hold arbitrary text; do not echo it.
        name = name if images.IDENT.fullmatch(name) else f"<invalid id #{n}>"
        if not isinstance(spec, dict):
            errors.append(f"{name}: must be an object")
            continue
        missing = {"image_size", "conditions", "composition"} - set(spec)
        if missing:
            errors.append(f"{name}: missing {', '.join(sorted(missing))}")
            continue
        title = spec.get("title", "")
        if not isinstance(title, str) or len(title) > 200 or not _phrase_ok(title):
            errors.append(f"{name}.title: one line of text, at most 200 characters")
        conditions = spec["conditions"]
        if isinstance(conditions, list):
            for i, value in enumerate(conditions):
                if not _phrase_ok(value):
                    errors.append(f"{name}.conditions[{i}]: control character or surrounding space")
        composition = spec["composition"]
        if not isinstance(composition, dict):
            continue
        for axis, values in composition.items():
            if isinstance(values, list):
                for i, value in enumerate(values):
                    if not _phrase_ok(value):
                        errors.append(
                            f"{name}.composition.{axis}[{i}]: control character or surrounding space"
                        )
        try:
            longest = [
                max(len(v.encode()) for v in composition[axis]) for axis in images.AXES
            ]
            fixed = sum(len(c.encode()) for c in conditions)
            parts = 1 + len(conditions) + len(images.AXES) + 1
            worst = TRIGGER_BYTES + fixed + sum(longest) + images.TEXT_BYTES + 2 * (parts - 1)
        except (KeyError, TypeError, ValueError, AttributeError):
            continue  # The loader reports the shape error.
        if worst > images.PROMPT_BYTES:
            errors.append(
                f"{name}: worst-case prompt {worst} bytes exceeds {images.PROMPT_BYTES}"
            )
    return errors


def _blocked(templates, blocklist):
    errors = []
    for name, template in templates.items():
        fixed = list(template.conditions)
        if fixed and blocklist.blocks(", ".join(fixed)):
            errors.append(f"{name}.conditions: blocked, every request would be rejected")
            continue
        for axis in images.AXES:
            for i, value in enumerate(template.composition[axis]):
                if blocklist.blocks(", ".join([*fixed, value])):
                    errors.append(f"{name}.composition.{axis}[{i}]: blocked with the conditions")
    return errors


def check(path, blocklist_path=None):
    """Return (version, {id: image_size}, errors). Empty errors means valid."""
    try:
        with open(path, encoding="utf-8") as f:
            data = json.load(f, object_pairs_hook=_no_duplicates)
    except Duplicate as exc:
        shown = [k for k in exc.args[0] if images.IDENT.fullmatch(k)] or ["<not shown>"]
        return None, {}, [f"duplicate keys: {', '.join(shown)}"]
    except (OSError, UnicodeDecodeError, ValueError):
        return None, {}, ["file: cannot be read as UTF-8 JSON"]
    errors = _strict(data)
    try:
        version, templates = images.load_templates(path)
    except (KeyError, TypeError, ValueError, AttributeError):
        return None, {}, [*errors, "loader: images.load_templates rejected the file"]
    if blocklist_path is not None:
        try:
            blocklist = images.Blocklist.load(blocklist_path)
        except (OSError, KeyError, TypeError, ValueError):
            return version, {}, [*errors, "blocklist: cannot be loaded"]
        errors += _blocked(templates, blocklist)
    return version, {name: t.image_size for name, t in templates.items()}, errors


def main(argv):
    if len(argv) == 1:
        path, blocklist = argv[0], None
    elif len(argv) == 3 and argv[1] == "--blocklist":
        path, blocklist = argv[0], argv[2]
    else:
        print(USAGE, file=sys.stderr)
        return 2
    version, sizes, errors = check(path, blocklist)
    for error in errors:
        print("error:", error)
    if errors:
        return 1
    listed = ", ".join(f"{name}({size})" for name, size in sorted(sizes.items()))
    checked = "with blocklist" if blocklist else "without blocklist"
    print(f"ok version={version} templates={len(sizes)} {checked}: {listed}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv[1:]))
