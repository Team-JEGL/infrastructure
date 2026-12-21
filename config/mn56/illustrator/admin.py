"""Administrator-only installer and manual checks. Never source a common environment file."""
from concurrent.futures import ThreadPoolExecutor
import fcntl
import hashlib
import json
import resource
import secrets
import socket
import stat
import struct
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
    # systemd may report the link itself. Bind all spellings to this release.
    require(unit in UNITS.values() and BASE.is_symlink())
    stage = BASE.readlink()
    require(stage.parent == BASE.parent and re.fullmatch(r"\.ggill-stage-[a-z0-9_]{8}", stage.name))
    target, dest = stage / unit, SYSTEM / unit
    for path, kind in ((stage, stat.S_ISDIR), (target, stat.S_ISREG)):
        info = path.lstat()
        require(kind(info.st_mode) and info.st_uid == ROOT[0] and not info.st_mode & 0o022)
    require(dest.is_symlink() and dest.readlink() == target)
    fragment = prop(unit, "FragmentPath")
    require(fragment in (str(BASE / unit), str(target), str(dest)))
    require(dest.samefile(target) and Path(fragment).samefile(target))
    require(not prop(unit, "DropInPaths") and prop(unit, "UnitFileState") == "linked")
    require(prop(unit, "LoadState") == "loaded")


def link(source, dest):
    dest.symlink_to(source)


def install():
    identity()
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
    (state / "ledger").mkdir(mode=0o700)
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
    values = {}
    for name in FIELDS[kind]:
        value = read(name + ": ")
        require(re.fullmatch(r"[A-Za-z0-9._:/+=-]+", value))
        values[name] = value
    return values


ROOT = (0, 0)


def trusted(info, mode):
    require((info.st_uid, info.st_gid) == ROOT and info.st_mode == mode)


CONFIG = Path("/etc/ggyaal-illustrator")


def existing(kind, *additional):
    # Only simple, single-line assignments. Never evaluate shell or dotenv syntax.
    wanted = {name.encode(): name for group in (kind, *additional) for name in FIELDS[group]}
    values = {}
    directory = os.open(CONFIG, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        trusted(os.fstat(directory), stat.S_IFDIR | 0o700)
        fd = os.open("env", os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
    finally:
        os.close(directory)
    with os.fdopen(fd, "rb") as source:
        before = os.fstat(fd)
        trusted(before, stat.S_IFREG | 0o600)
        require(before.st_nlink == 1 and before.st_size <= 65536)
        total = 0
        while line := source.readline(4097):
            total += len(line)
            require(len(line) <= 4096 and total <= 65536)
            line = line.removesuffix(b"\n")
            require(b"\x00" not in line and b"\r" not in line)
            if not line.strip() or line.startswith(b"#"):
                continue
            key, sep, raw = line.partition(b"=")
            require(sep and re.fullmatch(rb"[A-Za-z_][A-Za-z0-9_]*", key))
            require(not any(ch in raw for ch in (b"'", b'"', b"\\")))
            if key in wanted:
                name = wanted[key]
                require(name not in values and re.fullmatch(rb"[A-Za-z0-9._:/+=-]+", raw))
                values[name] = raw.decode("ascii")
        require(total == before.st_size and os.fstat(fd).st_ctime_ns == before.st_ctime_ns)
    require(len(values) == len(wanted))
    return values


def read_record(path):
    info = path.lstat()
    trusted(info, stat.S_IFREG | 0o600)
    require(info.st_nlink == 1 and 0 < info.st_size <= 512)
    with os.fdopen(os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK), "rb") as f:
        current = os.fstat(f.fileno())
        require(current == info)
        return f.read(513)


def save(path, data):
    with os.fdopen(os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600), "wb") as f:
        f.write(data)
        f.flush()
        os.fsync(f.fileno())
    fd = os.open(path.parent, os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def state_directory():
    stage = BASE.readlink()
    require(stage.parent == BASE.parent and re.fullmatch(r"\.ggill-stage-[a-z0-9_]{8}", stage.name))
    link_info = BASE.lstat()
    require(stat.S_ISLNK(link_info.st_mode) and (link_info.st_uid, link_info.st_gid) == ROOT)
    require(link_info.st_nlink == 1)
    trusted(stage.lstat(), stat.S_IFDIR | 0o755)
    state = stage / "state"
    ledger = state / "ledger"
    for directory in (state, ledger):
        trusted(directory.lstat(), stat.S_IFDIR | 0o700)
    return state


def issue(command, scope):
    # An intent is not proof of remote creation or continued ownership.
    state = state_directory()
    ledger = state / "ledger"
    pending = state / "pending.json"
    if command == "r2":
        require(not os.path.lexists(pending))
        token, payload = secrets.token_hex(24), secrets.token_bytes(32)
        ticket = dict(scope=scope, id=token, sha256=hashlib.sha256(payload).hexdigest())
        data = json.dumps(ticket, sort_keys=True).encode()
        save(ledger / token, hashlib.sha256(data).digest())
        save(pending, data)
        return dict(ticket, payload=payload.hex())
    require(command == "recover")
    data = read_record(pending)
    ticket = json.loads(data)
    require(set(ticket) == {"id", "scope", "sha256"} and ticket["scope"] == scope)
    token = ticket["id"]
    require(re.fullmatch("[a-f0-9]{48}", token) and re.fullmatch("[a-f0-9]{64}", ticket["sha256"]))
    require(not os.path.lexists(ledger / (token + ".closed")))
    require(read_record(ledger / token) == hashlib.sha256(data).digest())
    # Consume before authorizing even one GET. No replay after an ambiguous failure.
    save(ledger / (token + ".used"), b"used")
    return ticket


def serve(peer, command, unit, uid, gid, scope):
    peer.settimeout(15)
    pid, user, group = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    require((user, group) == (uid, gid) and pid > 0)
    require(peer.recv(256) == f"{command} {scope}".encode())
    require(prop(unit, "MainPID") == str(pid))
    ticket = issue(command, scope)
    peer.sendall(json.dumps(ticket).encode())
    steps = [b"GET signed"] if command == "recover" else [
        b"PUT signed", b"GET signed", b"GET query", b"GET anonymous"]
    for index, step in enumerate(steps):
        require(peer.recv(256) == step)
        if command == "r2" and index == 1:
            # The pinned client advances only after PUT 200. This is local evidence only.
            save(state_directory() / "ledger" / (ticket["id"] + ".ack"), b"put-200")
        peer.sendall(b"allow " + step)


def authorize(command, unit, uid, gid, nonce, scope):
    # Abstract sockets disappear with the administrator. Never persist a grant.
    with ThreadPoolExecutor(max_workers=1) as pool:
        with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as listener:
            listener.settimeout(15)
            listener.bind("\0ggill-" + nonce)
            listener.listen(1)
            started = pool.submit(run, "systemctl", "start", unit)
            peer, _ = listener.accept()
            with peer:
                serve(peer, command, unit, uid, gid, scope)
        started.result()


def confirm_target(command, scope, *, manual=False):
    # Do not send target fingerprints to redirected stdout/stderr.
    with open("/dev/tty", "w", encoding="ascii") as out, open("/dev/tty", "r", encoding="ascii") as src:
        require(out.isatty() and src.isatty())
        challenge = secrets.token_hex(8)
        prompt = ("Confirm exact private target, exclusive writer and free quota." if manual else
                  "Confirm exact private target, free Standard storage (including residual 32 bytes), "
                  "free Class A/B quota, exclusive probe writer, no events or retention locks, "
                  "and safe cleanup.")
        out.write(f"R2 {command} account/bucket SHA-256: {scope}\n"
                  f"{prompt} Type {challenge} to approve: ")
        out.flush()
        require(src.readline(18) == challenge + "\n")


def check(command):
    uid, gid = identity()
    require(BASE.is_symlink() and not os.path.lexists(BASE / ".installing"))
    unit = UNITS[command]
    validate(unit)
    kind = "fal" if command == "fal" else "r2"
    flags = ["--free-confirmed"] if kind == "r2" else []
    reuse = sys.argv[2:] == ["--reuse-key", *flags]
    require(reuse or sys.argv[2:] == flags)
    if kind == "r2":
        state_directory()
    require(prop(unit, "ActiveState") in ("inactive", "failed"))
    require(sys.stdin.isatty())
    warnings.simplefilter("error", getpass.GetPassWarning)
    if reuse or kind == "r2":
        challenge = secrets.token_hex(4)
        prompt = "Approve reading R2 credentials only" if kind == "r2" else "Approve read-only check"
        mode = "existing key" if reuse else "manual input"
        require(input(f"{prompt} for {command} ({mode})? {challenge}: ") == challenge)
    values = existing(kind) if reuse else environment(kind, getpass.getpass)
    if kind == "r2":
        account, bucket = values["R2_ACCOUNT_ID"], values["R2_BUCKET"]
        require(re.fullmatch("[a-f0-9]{32}", account))
        require(re.fullmatch("[a-z0-9][a-z0-9-]{1,61}[a-z0-9]", bucket))
        scope = hashlib.sha256(f"{account}/{bucket}".encode()).hexdigest()
        confirm_target(command, scope)
        nonce = secrets.token_hex(32)
        values["GGILL_SESSION"] = nonce
    execute(command, kind, unit, values, (uid, gid, nonce, scope) if kind == "r2" else ())


def execute(command, kind, unit, values, session):
    RUN.mkdir(mode=0o700)
    target = RUN / (kind + ".env")
    try:
        with target.open("x") as out:
            for name, value in values.items():
                out.write(f"{name}={value}\n")
        if kind == "fal":
            run("systemctl", "start", unit)
        else:
            authorize(command, unit, *session)
    finally:
        target.unlink(missing_ok=True)
        RUN.rmdir()


def browser(command):
    require(len(sys.argv) == 2 and command in ("fal-register", "fal-once"))
    # -I omits the administrator's reviewed source directory.
    sys.path.insert(0, str(SOURCE))
    import approval
    import signal

    signal.alarm(300)
    if command == "fal-register":
        approval.exchange(True)
        return
    identity()
    state_directory()
    require(not os.path.lexists(BASE / ".installing"))
    unit = UNITS["fal"]
    validate(unit)
    require(prop(unit, "ActiveState") in ("inactive", "failed"))
    approval.exchange(False)
    signal.alarm(0)
    execute("fal", "fal", unit, existing("fal"), ())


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
            resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
            if command in ("fal-register", "fal-once"):
                browser(command)
            else:
                check(command)
    except BaseException:
        print("FAIL")
        sys.exit(1)
    print("PASS")
