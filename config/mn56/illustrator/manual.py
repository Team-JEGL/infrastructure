"""MN56 operator and one transient, unprivileged worker. Never print exceptions."""
import fcntl
import getpass
import json
import logging
import os
from pathlib import Path
import pwd
import re
import secrets
import shutil
import socket
import stat
import struct
import subprocess
import sys
import tempfile
import warnings
from contextlib import ExitStack
from decimal import Decimal
from time import monotonic

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import admin
from starlit import LIMIT, digest, require
from training import CHECKS, DATA, MODEL, Ledger, Run
from transfer import GENERATE, TRAIN, Pending, Queue, Storage

ACTIONS = ("upload", "train", "archive", "generate", "preview")
REUSABLE = ("upload", "train", "archive")
FILES = ("Ggyaal_Illustrator_Starter.zip", "Ggyaal_Starlit_24.zip",
         "Ggyaal_Starlit_24_clean.zip")
SOURCES = ("manual.py", "admin.py", "training.py", "transfer.py", "starlit.py")
PROPERTIES = (
    "User=ggill", "Group=ggill", "UMask=0077", "NoNewPrivileges=yes",
    "CapabilityBoundingSet=", "ProtectSystem=strict", "ProtectHome=yes",
    "PrivateTmp=yes", "PrivateDevices=yes", "ProtectKernelTunables=yes",
    "ProtectControlGroups=yes", "RestrictSUIDSGID=yes", "LimitCORE=0",
    "RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6", "SocketBindDeny=any",
    "StandardOutput=null", "StandardError=null", "RuntimeMaxSec=600", "Restart=no",
)


def send(peer, value):
    packet = json.dumps(value).encode()
    require(len(packet) < 8192 and peer.send(packet) == len(packet))


def receive(peer):
    data = peer.recv(8192)
    require(0 < len(data) < 8192)
    return json.loads(data)


def inputs(stack):
    # Never follow a user-controlled link, read a device or parse ZIP data as root.
    owner = pwd.getpwnam("ggyaal").pw_uid
    parent = None
    for name in ("/home", "ggyaal", "ggyaal-illustrator", "incoming"):
        parent = os.open(name, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY, dir_fd=parent)
        stack.callback(os.close, parent)
    files = []
    for name in FILES:
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        stack.callback(os.close, fd)
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == owner and info.st_nlink == 1
                and 0 < info.st_size <= LIMIT)
        files.append(fd)
    return files


def challenge(message):
    token = secrets.token_hex(4)
    require(input(f"{message} [{token}] ") == token)


def operator(action, *, reuse=False):
    require(action in ACTIONS and sys.stdin.isatty() and sys.stdout.isatty())
    warnings.simplefilter("error", getpass.GetPassWarning)
    require(not os.path.lexists(admin.BASE / ".installing") and not os.path.lexists(admin.RUN))
    admin.state_directory()
    for unit in admin.UNITS.values():
        admin.validate(unit)
        require(admin.prop(unit, "ActiveState") in ("inactive", "failed"))
    require(not os.path.lexists(Ledger.path(action + ".intent")))
    if reuse:
        require(action in REUSABLE)
        kinds = ("r2",) if action == "upload" else ("r2", "fal")
        challenge(f"Approve reading stored {' and '.join(kinds)} credentials once for {action}?")
        values = admin.existing(*kinds)
    else:
        values = admin.environment("r2", getpass.getpass)
        if action != "upload":
            values.update(admin.environment("fal", getpass.getpass))
    storage = Storage(values["R2_ACCOUNT_ID"], values["R2_BUCKET"], None, None)
    records = {}
    if action != "upload":
        records["upload.receipt"] = Ledger().read("upload.receipt")
        require(records["upload.receipt"]["target"] == storage.scope)
    previous = {"archive": "train", "generate": "archive", "preview": "generate"}.get(action)
    if previous:
        name = previous + ".receipt"
        records[name] = Ledger().read(name)
    if reuse:
        scope = digest(f"{values['R2_ACCOUNT_ID']}/{values['R2_BUCKET']}".encode())
        admin.confirm_target(action, scope, manual=True)
    challenge("Install/fal/R2 PASS, same accounts, reviewed merge, private exclusive R2, free quota?")
    options = dict(action=action, records=records, target=storage.scope)
    if action == "upload":
        hashes = [getpass.getpass(name + " reviewed SHA-256: ") for name in FILES]
        require(all(re.fullmatch("[0-9a-f]{64}", h) for h in hashes))
        challenge("24 pairs visually reviewed, metadata cleared for transfer, upload once?")
        options.update(hashes=hashes, checks=dict.fromkeys(CHECKS, True))
    elif action == "train":
        price = input("Official fal-ai/flux-2-trainer 1000 steps total USD now: ")
        require(re.fullmatch(r"[0-6](?:\.[0-9]{1,6})?", price))
        require(0 < Decimal(price) <= Decimal("6.40"))
        options.update(price=price, checked=monotonic())
        challenge("Starlit v0001 1000 steps once, no top-up or extras, submit now?")
    elif action == "generate":
        challenge("Separate paid approval obtained for one FLUX.2 LoRA 1024x1024 image?")
    else:
        challenge(f"Check {action} once and store completed result privately?")
    return options, values


def steps(options):
    action = options["action"]
    records = options["records"]
    if action in ("train", "generate"):
        return [["POST", TRAIN if action == "train" else GENERATE]]
    if action == "upload":
        return [["PUT", DATA], ["GET", DATA]]
    model = action == "archive"
    key = "train.receipt" if model else "generate.receipt"
    path = (TRAIN if model else "fal-ai/flux-2") + "/requests/" + records[key]
    names = [MODEL, "manifest/result.json"] if model else ["preview/first.png"]
    return [["GET", path + "/status"], ["GET", path], ["GET", "media"]] + [
        [method, name] for name in names for method in ("PUT", "GET")]


def serve(peer, unit, identity, options, values, files):
    peer.settimeout(300)
    pid, uid, gid = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    require((uid, gid) == identity and pid > 0 and admin.prop(unit, "MainPID") == str(pid))
    send(peer, [options, values])
    if files:
        socket.send_fds(peer, [b"zip"], files)
    action = options["action"]
    ledger = Ledger()
    # Downloads are read-only. Consume the write slot just before the first mutation.
    for index, (method, path) in enumerate(steps(options)):
        if method in ("PUT", "POST") and path != "manifest/result.json":
            kind, intent = receive(peer)
            require(kind == "intent")
            if action == "train":
                require(0 <= monotonic() - options["checked"] <= 120)
                require(intent["steps"] == 1000 and intent["endpoint"] == TRAIN
                        and intent["attempts"] == 1 and Decimal(intent["usd"]) == Decimal(options["price"]))
            if action == "upload":
                require(intent["hashes"] == options["hashes"] and intent["target"] == options["target"])
            ledger.record(action + ".intent", intent)
            send(peer, True)
        packet = receive(peer)
        if index == 1 and action in ("archive", "preview") and packet == ["pending"]:
            send(peer, True)
            return False
        require(packet == [method, path])
        if action == "train":
            require(0 <= monotonic() - options["checked"] <= 120)
        send(peer, True)
    kind, receipt = receive(peer)
    require(kind == "receipt")
    if action == "upload":
        require(receipt == intent)
    elif action in ("train", "generate"):
        require(re.fullmatch("[a-zA-Z0-9_-]{1,128}", receipt))
    ledger.record(action + ".receipt", receipt)
    send(peer, True)
    return True


class RemoteLedger:
    def __init__(self, peer, options):
        self.peer = peer
        self.options = options

    def read(self, name):
        value = self.options["records"][name]
        return value.copy() if isinstance(value, dict) else value

    def record(self, name, value):
        action, kind = name.split(".")
        require(action == self.options["action"])
        self.ask(kind, value)

    def ask(self, method, path):
        send(self.peer, [method, path])
        require(receive(self.peer) is True)
        return True


def work(peer):
    from botocore.credentials import Credentials
    peer.settimeout(60)
    require(struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1:] == (0, 0))
    options, values = receive(peer)
    action = options["action"]
    ledger = RemoteLedger(peer, options)
    creds = Credentials(values["R2_ACCESS_KEY_ID"], values["R2_SECRET_ACCESS_KEY"])
    storage = Storage(values["R2_ACCOUNT_ID"], values["R2_BUCKET"], creds,
                      lambda scope, method, name, sha: scope == options["target"]
                      and ledger.ask(method, name))
    queue = Queue(values.get("FAL_KEY"), lambda method, path: ledger.ask(
        method, "media" if path.endswith(".fal.media") or path == "fal.media" else path))

    def confirm(kind, scope):
        require(scope["target"] == options["target"])
        if kind == "official_usd_now":
            return Decimal(options["price"])
        return kind == {"upload": "upload", "train": "admin_train_once",
                        "generate": "separate_generation_approval"}[action]

    run = Run(storage, queue, ledger, confirm)
    if action == "upload":
        message, fds, flags, _ = socket.recv_fds(peer, 8, len(FILES))
        with ExitStack() as stack:
            files = [stack.enter_context(os.fdopen(fd, "rb")) for fd in fds]
            require(message == b"zip" and len(files) == len(FILES) and not flags & socket.MSG_CTRUNC)
            blobs = [file.read(LIMIT + 1) for file in files]
            require(all(len(blob) <= LIMIT for blob in blobs))
            require([digest(blob) for blob in blobs] == options["hashes"])
            run.upload(*blobs, options["hashes"], options["checks"])
    elif action in ("train", "generate"):
        run.submit(action == "generate")
    else:
        try:
            {"archive": run.archive, "preview": run.preview}[action]()
        except Pending:
            send(peer, ["pending"])
            require(receive(peer) is True)


def host_check():
    require(os.geteuid() == 0 and Path("/sys/class/dmi/id/product_name").read_text().strip() == "MN56")


def launch(action, *, reuse=False):
    host_check()
    os.umask(0o077)
    with ExitStack() as stack:
        lock = os.open(admin.BASE.parent, os.O_DIRECTORY)
        stack.callback(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        identity = admin.identity()
        options, values = operator(action, reuse=reuse)
        files = inputs(stack) if action == "upload" else []
        nonce = secrets.token_hex(24)
        unit = "ggill-starlit-" + nonce + ".service"
        listener = stack.enter_context(socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET))
        listener.settimeout(30)
        listener.bind("\0" + unit)
        listener.listen(1)
        # Only code is staged. The administrator checkout may be inaccessible to ggill.
        stage = admin.BASE.resolve(strict=True) / ("manual-" + nonce)
        stage.mkdir(mode=0o700)
        stack.callback(shutil.rmtree, stage)
        for name in SOURCES:
            shutil.copyfile(admin.SOURCE / name, stage / name)
            (stage / name).chmod(0o644)
        stage.chmod(0o755)
        command = ["/usr/bin/systemd-run", "--quiet", "--collect", "--wait",
                   "--service-type=exec", "--unit=" + unit,
                   *("--property=" + prop for prop in PROPERTIES),
                   str(admin.BASE / "venv/bin/python"), "-IB", str(stage / "manual.py"), unit]
        with subprocess.Popen(command, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                              stderr=subprocess.DEVNULL) as proc:
            try:
                peer, _ = listener.accept()
                with peer:
                    complete = serve(peer, unit, identity, options, values, files)
                require(proc.wait(timeout=30) == 0)
                if not complete:
                    raise Pending
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()


def main(args):
    if len(args) == 2 and args[0] in REUSABLE and args[1] == "--reuse-key":
        return launch(args[0], reuse=True)
    if args == ["generate", "--generation-approved"]:
        return launch("generate")
    require(len(args) == 1 and args[0] != "generate")
    action, = args
    if re.fullmatch(r"ggill-starlit-[0-9a-f]{48}\.service", action):
        require(os.geteuid() != 0)
        with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as peer:
            peer.settimeout(30)
            peer.connect("\0" + action)
            work(peer)
    else:
        require(action in ACTIONS)
        launch(action)


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    try:
        main(sys.argv[1:])
    except Pending:
        print("PENDING")
        sys.exit(2)
    except BaseException:
        print("FAIL")
        sys.exit(1)
    print("PASS")
