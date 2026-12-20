"""Offline path conversion and aggregate-only continuity checks."""
import json
import os
import mmap
import re
import tempfile
from pathlib import Path
import sys


def projects(home):
    ai = home / "AI"
    for item in json.loads((home / ".cezar/config.json").read_bytes())["projects"]:
        root = Path(item["root"])
        if not root.resolve().is_relative_to(ai.resolve()) or not root.is_dir():
            raise ValueError("project outside selection")
        yield root


def inventory(home, idle=False):
    result = {}
    trees = []
    ai = home / "AI"
    for repo in [ai / "ai-team", *(ai / "projects").glob("*"), *(ai / "tools").glob("*")]:
        for marker in (repo / ".git/worktrees").glob("*/gitdir"):
            path = Path(marker.read_text().strip())
            rel = path.resolve().relative_to(home)
            if not (rel.is_relative_to("AI/projects") or rel.is_relative_to("AI/tools")
                    or rel.is_relative_to("AI/ai-team") or rel.match(".local/state/*-e2e-*/pr*/.git")):
                raise ValueError("unselected worktree")
            if path.read_text().strip() != "gitdir: " + str(marker.parent):
                raise ValueError("broken worktree")
            trees.append(str(rel))
    for root in projects(home):
        folder = root / ".ai/cezar"
        rows = json.loads((folder / "runs.json").read_bytes())
        if idle and any(r["status"] in ("running", "starting", "stopping") for r in rows):
            raise ValueError("busy")
        result[str(root.relative_to(home))] = {
            "advanced": sorted(r["id"] for r in rows if r["status"] in ("running", "done")),
            "ids": sorted(r["id"] for r in rows),
            "pending": sorted(r["id"] for r in rows if r["status"] in
                              ("waiting", "pending", "queued", "scheduled", "parked")),
        }
    chats = {p.parent.name: len(p.read_bytes().splitlines())
             for p in (home / ".cezar/managers").glob("*/chat.ndjson")}
    if not chats or not result:
        raise ValueError("empty inventory")
    return {"chats": chats, "runs": result, "worktrees": sorted(trees)}


def walk_error(error):
    raise error


def clean_unit(data):
    lines = []
    for line in data.splitlines(keepends=True):
        key, _, value = line.partition(b"=")
        if key.strip() in (b"Requires", b"Wants", b"After") and b"ssh-agent." in value:
            rest = [v for v in value.split() if v not in (b"ssh-agent.service", b"ssh-agent.socket")]
            if rest:
                lines.append(key + b"=" + b" ".join(rest) + b"\n")
        elif key.strip() in (b"Environment", b"UnsetEnvironment") and b"SSH_AUTH_SOCK" in value:
            if len(value.split()) != 1:
                raise ValueError("mixed SSH environment directive")
        else:
            lines.append(line)
    return b"".join(lines)


def convert(home, old):
    pattern = re.compile(re.escape(os.fsencode(old)) + rb"""(?=[/"'\s:;,)]|$)""")
    targets = {
        ".cezar/config.json", ".cezar/managers.json", ".cezar/managers/bin/cez-manager",
        ".cezar/usage-windows.json", ".codex/config.toml", ".claude/settings.json",
        ".claude.json", ".claude/plugins/known_marketplaces.json",
        ".gemini/antigravity-cli/settings.json", ".ssh/config", ".gitconfig",
        ".config/git/config", ".bashrc", ".profile",
    }
    prefix = "-home-" + Path(old).name
    leftovers = []
    for base, dirs, files in os.walk(home, onerror=walk_error):
        parent = Path(base)
        rel = parent.relative_to(home)
        if rel == Path(".claude/projects"):
            for i, name in enumerate(dirs):
                if name.startswith(prefix + "-") or name == prefix:
                    new = "-home-" + home.name + name[len(prefix):]
                    if new == name or (parent / name).is_symlink():
                        continue
                    if os.path.lexists(parent / new):
                        raise ValueError("Claude project collision")
                    (parent / name).rename(parent / new)
                    dirs[i] = new
        file_names = set(files)
        for name in dirs + files:
            p = parent / name
            if p.is_symlink():
                link = os.readlink(p)
                if link == old or link.startswith(old + "/"):
                    p.unlink()
                    p.symlink_to(str(home) + link[len(old):])
                continue
            if name not in file_names or not p.is_file():
                continue
            path = rel / name
            key = str(path)
            unit = key == ".config/systemd/user/cezar.service" or (
                rel == Path(".config/systemd/user/cezar.service.d") and name.endswith(".conf"))
            repo = r"AI/(?:ai-team|(?:projects|tools)/[^/]+)"
            runtime = (unit or key in targets
                       or rel == Path(".gemini/antigravity-cli/bin")
                       or re.fullmatch(r"\.cezar/managers/[^/]+/state\.json", key)
                       or re.fullmatch(repo + r"/\.git/(?:config|worktrees/[^/]+/gitdir)", key)
                       or re.fullmatch(repo + r"/\.ai/cezar/worktrees/[^/]+/\.git", key)
                       or re.fullmatch(r"\.local/state/[^/]+-e2e-[^/]+/pr[^/]*/\.git", key)
                       or re.fullmatch(repo + r"/\.ai/cezar/(?:config|automations|queue|runs|dispatch/[^/]+)\.json", key)
                       or re.fullmatch(repo + r"/\.ai/cezar/(?:workflows|automations|lifecycle|webhooks)/.+\.json", key))
            with p.open("rb") as stream:
                info = os.fstat(stream.fileno())
                if not info.st_size:
                    continue
                with mmap.mmap(stream.fileno(), 0, access=mmap.ACCESS_READ) as data:
                    found = data.find(os.fsencode(old)) >= 0 and pattern.search(data)
                    if data.find(b"\0") >= 0:
                        if runtime and found:
                            leftovers.append(key)
                        continue
                    if not runtime:
                        if found and info.st_mode & 0o111:
                            leftovers.append(key)
                        elif found:
                            print("Preserved path:", ascii(key), file=sys.stderr)
                        continue
                    if not unit and not found:
                        continue
                    updated = pattern.sub(lambda _: os.fsencode(home), data)
                    if unit:
                        updated = clean_unit(updated)
                    if updated == data[:]:
                        continue
            with tempfile.TemporaryDirectory(dir=parent) as temp:
                tmp = Path(temp) / "converted"
                tmp.write_bytes(updated)
                tmp.chmod(p.stat().st_mode & 0o777)
                tmp.replace(p)
            if pattern.search(updated):
                leftovers.append(key)
    if leftovers:
        for key in leftovers:
            print("Residual path:", ascii(key), file=sys.stderr)
        raise ValueError("unapproved source references")
    inventory(home, True)


def verify(before, after, strict):
    if strict and before["worktrees"] != after["worktrees"]:
        raise ValueError("worktree mismatch")
    for k, n in before["chats"].items():
        if after["chats"].get(k, -1) < n:
            raise ValueError("chat loss")
    for root, data in before["runs"].items():
        current = after["runs"][root]
        if not set(data["pending"]) <= set(current["pending"]) | set(current["advanced"]):
            raise ValueError("pending run lost or failed")
        for key in ("ids", "pending") if strict else ("ids",):
            if not set(data[key]).issubset(after["runs"][root][key]):
                raise ValueError("run loss")


if __name__ == "__main__":
    mode, arg = sys.argv[1:]
    if mode == "convert":
        convert(Path.home(), arg)
    elif mode in ("snapshot", "idle"):
        print(json.dumps(inventory(Path(arg), mode == "idle"), sort_keys=True))
    else:
        verify(json.loads(Path(arg).read_bytes()), json.load(sys.stdin), mode == "strict")
