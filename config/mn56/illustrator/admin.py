"""Administrator-only installer and manual checks. No common environment file."""
import fcntl
import getpass
import grp
import os
from pathlib import Path
import pwd
import re
import shutil
import subprocess
import sys
import tempfile
import warnings

BASE = Path("/opt/ggill-check")
SYSTEM = Path("/etc/systemd/system")
RUN = Path("/run/ggill-check")
SOURCE = Path(__file__).resolve().parent
FIELDS = {
    "fal": ("FAL_KEY",),
    "r2": ("R2_ACCOUNT_ID", "R2_ACCESS_KEY_ID", "R2_SECRET_ACCESS_KEY", "R2_BUCKET"),
}
UNITS = {name: f"ggill-check-{name}.service" for name in ("fal", "r2", "recover")}


def require(condition):
    if not condition:
        raise RuntimeError


def identity():
    user = pwd.getpwnam("ggill")
    uid, gid = user.pw_uid, user.pw_gid
    require(uid > 0 and gid > 0 and user.pw_shell == "/usr/sbin/nologin")
    require(grp.getgrnam("ggill").gr_gid == gid and os.getgrouplist("ggill", gid) == [gid])
    require(pwd.getpwuid(uid).pw_name == "ggill")
    require([p.pw_name for p in pwd.getpwall() if p.pw_uid == uid] == ["ggill"])
    return uid, gid


def run(*args):
    return subprocess.run(args, check=True, timeout=180, stderr=subprocess.DEVNULL,
                          stdout=subprocess.PIPE, text=True).stdout.strip()


def prop(unit, name):
    return run("systemctl", "show", "-p", name, "--value", unit)


def validate(unit):
    require(prop(unit, "FragmentPath") in (str(BASE / unit), str((BASE / unit).resolve())))
    require(not prop(unit, "DropInPaths") and prop(unit, "UnitFileState") == "linked")
    require(prop(unit, "LoadState") == "loaded")


def link(source, dest):
    dest.symlink_to(source)


def install():
    uid, gid = identity()
    require(not os.path.lexists(BASE))
    for unit in UNITS.values():
        require(not os.path.lexists(SYSTEM / unit) and prop(unit, "LoadState") == "not-found")
    # A private staging directory is never reused, even after a power loss.
    stage = Path(tempfile.mkdtemp(prefix=".ggill-stage-", dir=BASE.parent))
    (stage / ".installing").touch(exist_ok=False)
    link(stage, BASE)
    python = stage / "venv/bin/python"
    run("/usr/bin/python3", "-I", "-m", "venv", stage / "venv")
    run(python, "-I", "-m", "pip", "--isolated", "install", "--require-hashes",
        "--only-binary=:all:", "--no-deps", "-r", SOURCE / "requirements.txt")
    run(python, "-I", "-m", "pip", "check")
    for name in ("verify.py", "plan.json", *UNITS.values()):
        shutil.copyfile(SOURCE / name, stage / name)
    for name in ("dataset", "manifest", "adapter"):
        (stage / "styles/first/v0001" / name).mkdir(parents=True)
    state = stage / "state"
    state.mkdir(mode=0o700)
    os.chown(state, uid, gid)
    stage.chmod(0o755)
    run("systemd-analyze", "verify", *(stage / unit for unit in UNITS.values()))
    for unit in UNITS.values():
        link(stage / unit, SYSTEM / unit)
    run("systemctl", "daemon-reload")
    for unit in UNITS.values():
        validate(unit)
    (stage / ".installing").unlink()


def rollback():
    # Only detach links into this incomplete release. Never remove a release tree.
    stage = BASE.readlink()
    require(stage.parent == BASE.parent and re.fullmatch(r"\.ggill-stage-[a-z0-9_]{8}", stage.name))
    require(not stage.is_symlink() and stage.is_dir() and stage.stat().st_uid == os.geteuid())
    marker = stage / ".installing"
    require(marker.is_file() and not marker.is_symlink() and marker.stat().st_uid == os.geteuid())
    links = []
    for unit in UNITS.values():
        dest = SYSTEM / unit
        if os.path.lexists(dest):
            require(dest.is_symlink() and dest.readlink() == stage / unit)
            require(prop(unit, "ActiveState") in ("inactive", "failed"))
            links.append(dest)
    for dest in links:
        dest.unlink()
    run("systemctl", "daemon-reload")
    BASE.unlink()


def environment(kind, read):
    lines = []
    for name in FIELDS[kind]:
        value = read(name + ": ")
        require(re.fullmatch(r"[A-Za-z0-9._:/+=-]+", value))
        lines.append(f"{name}={value}\n")
    return "".join(lines)


def check(command):
    uid, gid = identity()
    state = BASE / "state"
    require(BASE.is_symlink() and not os.path.lexists(BASE / ".installing"))
    require(not state.is_symlink() and state.is_dir())
    require((state.stat().st_uid, state.stat().st_gid) == (uid, gid))
    unit = UNITS[command]
    validate(unit)
    kind = "fal" if command == "fal" else "r2"
    if kind == "r2":
        require(sys.argv[2:] == ["--free-confirmed"])
    require(prop(unit, "ActiveState") in ("inactive", "failed"))
    require(sys.stdin.isatty())
    warnings.simplefilter("error", getpass.GetPassWarning)
    content = environment(kind, getpass.getpass)
    RUN.mkdir(mode=0o700)
    target = RUN / (kind + ".env")
    try:
        with target.open("x") as out:
            out.write(content)
        run("systemctl", "start", unit)
    finally:
        target.unlink(missing_ok=True)
        RUN.rmdir()


if __name__ == "__main__":
    try:
        require(os.geteuid() == 0 and Path("/sys/class/dmi/id/product_name").read_text().strip() == "MN56")
        lock = os.open(BASE.parent, os.O_DIRECTORY)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        command = sys.argv[1]
        os.umask(0o022 if command == "install" else 0o077)
        if command == "install":
            install()
        elif command == "rollback":
            rollback()
        else:
            check(command)
    except BaseException:
        print("FAIL")
        sys.exit(1)
    print("PASS")
