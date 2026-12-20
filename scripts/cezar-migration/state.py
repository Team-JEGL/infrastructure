"""Offline path conversion and aggregate-only continuity checks."""
import json
import os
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
            "ids": sorted(r["id"] for r in rows),
            "pending": sorted(r["id"] for r in rows if r["status"] in
                              ("waiting", "pending", "queued", "scheduled", "parked")),
        }
    chats = {p.parent.name: len(p.read_bytes().splitlines())
             for p in (home / ".cezar/managers").glob("*/chat.ndjson")}
    if not chats or not result:
        raise ValueError("empty inventory")
    return {"chats": chats, "runs": result, "worktrees": sorted(trees)}


def convert(home, old):
    # Run as the new user. Never follow links into the source tree.
    def rewrite(p):
        if p.is_file() and not p.is_symlink() and p.resolve().is_relative_to(home):
            data = p.read_bytes()
            if old.encode() in data:
                p.write_bytes(data.replace(old.encode(), str(home).encode()))

    units = home / ".config/systemd/user"
    for p in [home / ".cezar/config.json", home / ".cezar/managers.json",
              home / ".codex/config.toml", home / ".claude/settings.json",
              home / ".ssh/config", home / ".gitconfig", home / ".config/git/config",
              *units.rglob("*"), *(home / ".cezar/managers").glob("*/state.json")]:
        rewrite(p)
    for base, dirs, files in os.walk(home):
        parent = Path(base)
        for name in dirs + files:
            p = parent / name
            if p.is_symlink():
                link = os.readlink(p)
                if link.startswith(old + "/"):
                    p.unlink()
                    p.symlink_to(str(home) + link[len(old):])
        if ".git" in files:
            rewrite(parent / ".git")
        if parent.name == ".git":
            rewrite(parent / "config")
            for p in parent.glob("worktrees/*/gitdir"):
                rewrite(p)
            dirs.clear()
        if parent.parts[-2:] == (".ai", "cezar"):
            for name in ("config.json", "runs.json", "automations.json", "queue.json"):
                rewrite(parent / name)
            for sub in ("workflows", "dispatch", "automations"):
                for p in (parent / sub).rglob("*.json"):
                    rewrite(p)
    # File-based SSH identities are used instead of the source agent socket.
    drop = units / "cezar.service.d"
    if drop.is_dir() and drop.resolve().is_relative_to(home):
        (drop / "99-cutover.conf").write_text(
            "[Service]\nUnsetEnvironment=SSH_AUTH_SOCK\n")
    inventory(home, True)


def verify(before, after, strict):
    if strict and before["worktrees"] != after["worktrees"]:
        raise ValueError("worktree mismatch")
    for k, n in before["chats"].items():
        if after["chats"].get(k, -1) < n:
            raise ValueError("chat loss")
    for root, data in before["runs"].items():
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
