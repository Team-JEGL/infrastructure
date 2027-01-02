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
from contextlib import ExitStack, suppress
from decimal import Decimal
from time import monotonic

if __name__ == "__main__":
    sys.path.insert(0, str(Path(__file__).resolve().parent))

import admin
import samples
import styles
import transfer
import training
from starlit import LIMIT, digest, require
from training import (CHECKS, CONFIG_FILE, GENERATION_LIMIT, GENERATION_STEPS, MODEL,
                      RAW_LIMIT, RAW_NAME, SEED, Ledger, Run, preview_folder)
from transfer import GENERATE, MAX_MODEL, TRAIN, TRAIN_V2, Pending, Queue, Storage, Progress, progress, REASONS

ACTIONS = ("upload", "train", "train-v2", "archive", "generate", "preview")
REUSABLE = ("upload", "train", "train-v2", "archive", "preview")
LOCAL = (["preview", "--local"], ["preview", "--local", "--reuse-key"],
         ["preview", "--reuse-key", "--local"])
APPROVED = (["generate", "--generation-approved"], ["generate", "--generation-approved", "--reuse-key"],
            ["generate", "--reuse-key", "--generation-approved"])
SEALS = fcntl.F_SEAL_SEAL | fcntl.F_SEAL_SHRINK | fcntl.F_SEAL_GROW | fcntl.F_SEAL_WRITE
# v0001 upload inputs. styles.inputs() gives the selected version's names (datasets.json).
FILES = ("Ggyaal_Illustrator_Starter.zip", "Ggyaal_Starlit_24.zip",
         "Ggyaal_Starlit_24_clean.zip")
SOURCES = ("manual.py", "admin.py", "training.py", "transfer.py", "starlit.py", "samples.py",
           "styles.py", "dataset.py", "datasets.json")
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


INCOMING = ("/home", "ggyaal", "ggyaal-illustrator", "incoming")


def input_folders():
    """Folder of each upload input. v0001: all three in incoming. Later versions: the
    delivered source in incoming, the built manifest and ZIP in the private prep folder."""
    if styles.version() == "v0001":
        return [INCOMING] * 3
    prep = ("/home", "ggyaal", ".local", "share", "ggyaal-illustrator", styles.version() + "-prep", "dataset")
    return [INCOMING, prep, prep]


def inputs(stack):
    # Never follow a user-controlled link, read a device or parse ZIP data as root.
    owner = pwd.getpwnam("ggyaal").pw_uid
    files = []
    for folder, name in zip(input_folders(), styles.inputs()):
        parent = None
        for part in folder:
            parent = os.open(part, os.O_DIRECTORY | os.O_NOFOLLOW | os.O_RDONLY, dir_fd=parent)
            stack.callback(os.close, parent)
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=parent)
        stack.callback(os.close, fd)
        info = os.fstat(fd)
        require(stat.S_ISREG(info.st_mode) and info.st_uid == owner and info.st_nlink == 1
                and 0 < info.st_size <= LIMIT)
        files.append(fd)
    return files


RESCUE = Path("/var/lib/ggyaal-illustrator/rescue")
RESCUE_FILES = (("model.safetensors", MAX_MODEL), ("config.json", 10_000_000))


def rescue_folder():
    # v0001 keeps rescue/; later versions use rescue-vNNNN beside it.
    return RESCUE if styles.version() == "v0001" else RESCUE.with_name("rescue-" + styles.version())


def rescue_inputs(stack, options):
    folder = rescue_folder()
    admin.trusted(folder.parent.lstat(), stat.S_IFDIR | 0o700)
    admin.trusted(folder.lstat(), stat.S_IFDIR | 0o700)
    record = json.loads(admin.read_record(folder / "verified.json"))
    require(record["receipt_sha256"] == options["receipt_sha256"])
    files, hashes = [], []
    for name, limit in RESCUE_FILES:
        fd = os.open(folder / name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        stack.callback(os.close, fd)
        info = os.fstat(fd)
        admin.trusted(info, stat.S_IFREG | 0o600)
        require(info.st_nlink == 1 and 0 < info.st_size == record[name]["size"] <= limit)
        require(re.fullmatch("[0-9a-f]{64}", record[name]["sha256"]))
        hashes.append(record[name]["sha256"])
        files.append(fd)
    options["rescue_hashes"] = hashes
    return files


def local_inputs(stack, options):
    # Only the root-only original kept by an earlier preview, never a fal download.
    folder = training.previews()
    admin.trusted(folder.parent.lstat(), stat.S_IFDIR | 0o700)
    admin.trusted(folder.lstat(), stat.S_IFDIR | 0o700)
    expected = options["local"]
    fd = os.open(folder / RAW_NAME, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    stack.callback(os.close, fd)
    info = os.fstat(fd)
    admin.trusted(info, stat.S_IFREG | 0o600)
    require(info.st_nlink == 1 and 0 < info.st_size == expected["size"] <= RAW_LIMIT)
    chunks, offset = [], 0
    while offset <= info.st_size:
        piece = os.pread(fd, 1 << 20, offset)
        if not piece:
            break
        chunks.append(piece)
        offset += len(piece)
    # A changed original is refused before any worker or R2 request starts.
    require(offset == expected["size"] and digest(b"".join(chunks)) == expected["sha256"])
    return [fd]


def challenge(message):
    token = secrets.token_hex(4)
    require(input(f"{message} [{token}] ") == token)


TRAIN_INTENTS = ("train.intent", "train.second.intent", "train.third.intent")


TRAINERS = {"train": TRAIN, "train-v2": TRAIN_V2}


def v2_slot():
    for name in ("train.receipt", "train.accepted", "train-v2.intent",
                 "train-v2.accepted", "train-v2.receipt"):
        require(not os.path.lexists(Ledger.path(name)))
    if styles.version() != "v0001":
        # Later versions use train-v2 only, once, with no earlier attempt of any trainer.
        require(not any(os.path.lexists(Ledger.path(name)) for name in TRAIN_INTENTS))
        return []
    require(all(os.path.lexists(Ledger.path(name)) for name in TRAIN_INTENTS))
    return [admin.read_record(Ledger.path(name)) for name in TRAIN_INTENTS]


def train_slot(attempt):
    require(attempt in (1, 2, 3))
    for name in ("train.receipt", "train.accepted", *TRAIN_INTENTS[attempt-1:]):
        require(not os.path.lexists(Ledger.path(name)))
    for name in TRAIN_INTENTS[:attempt-1]:
        require(os.path.lexists(Ledger.path(name)))
    return [admin.read_record(Ledger.path(name)) for name in TRAIN_INTENTS[:attempt-1]]


def operator(action, *, reuse=False, attempt=1, rescue=False, local=False):
    if action in (*TRAINERS, "generate"):
        transfer.require_new_submission()
    require(action in ACTIONS and sys.stdin.isatty() and sys.stdout.isatty())
    warnings.simplefilter("error", getpass.GetPassWarning)
    require(not os.path.lexists(admin.BASE / ".installing") and not os.path.lexists(admin.RUN))
    admin.state_directory()
    for unit in admin.UNITS.values():
        admin.validate(unit)
        require(admin.prop(unit, "ActiveState") in ("inactive", "failed"))
    require(attempt == 1 or action == "train")
    version = styles.version()
    # The first trainer and its retries belong to the v0001 history only.
    require(action != "train" or version == "v0001")
    if action == "train-v2":
        prior = v2_slot()
        if version == "v0001":
            challenge("제공자 화면에서 기존 세 시도 합계 요청 0건, 청구 0 확인?")
        else:
            challenge(f"제공자 화면에서 {version} 학습 요청 0건, 청구 0 확인?")
        challenge("조직과 키 모두 v2 API 접근 허용 확인?")
        challenge("train-v2 단 한 번 별도 유료 승인 확인?")
    elif action == "train":
        prior = train_slot(attempt)
        if attempt == 3:
            challenge("제공자 화면에서 앞선 두 시도 합계 요청 0건, 청구 0 확인?")
            challenge("앞선 거절 원인 해결 확인?")
            challenge("세 번째이자 마지막 학습 1회 별도 유료 승인 확인?")
        elif attempt == 2:
            challenge("제공자 화면에서 요청 0건, 청구 0 확인 및 두 번째 시도 별도 승인?")
    else:
        require(not os.path.lexists(Ledger.path(action + ".intent")))
    if local:
        # Only the R2 copy of an original that an earlier preview already kept.
        require(action == "preview" and attempt == 1 and not rescue)
        require(not os.path.lexists(Ledger.path("preview.receipt")))
        folder = training.previews()
        admin.trusted(folder.parent.lstat(), stat.S_IFDIR | 0o700)
        admin.trusted(folder.lstat(), stat.S_IFDIR | 0o700)
        require(os.path.lexists(folder / RAW_NAME))
        kept = Ledger().read("preview.raw")
        require(type(kept) is dict and set(kept) == {"sha256", "size"}
                and type(kept["sha256"]) is str and re.fullmatch("[0-9a-f]{64}", kept["sha256"])
                and type(kept["size"]) is int and 0 < kept["size"] <= RAW_LIMIT)
    elif action in ("generate", "preview"):
        # Refuse to pay or fetch unless the private original can still be kept once.
        require(not os.path.lexists(Ledger.path("preview.raw")))
        require(not os.path.lexists(preview_folder() / RAW_NAME))
    if rescue:
        require(action == "archive" and attempt == 1
                and not os.path.lexists(Ledger.path("archive.receipt")))
    if reuse:
        require(action in (*REUSABLE, "generate"))
        # Rescue stores local files only and never needs the provider key.
        kinds = ("r2",) if action == "upload" or rescue or local else ("r2", "fal")
        challenge(f"Approve reading stored {' and '.join(kinds)} credentials once for {action}?")
        values = admin.existing(*kinds)
    else:
        values = admin.environment("r2", getpass.getpass)
        if action != "upload" and not rescue and not local:
            values.update(admin.environment("fal", getpass.getpass))
    storage = Storage(values["R2_ACCOUNT_ID"], values["R2_BUCKET"], None, None)
    records = {}
    if action != "upload":
        records["upload.receipt"] = Ledger().read("upload.receipt")
        require(records["upload.receipt"]["target"] == storage.scope)
    previous = {"archive": "train", "generate": "archive", "preview": "generate"}.get(action)
    if action == "archive" and os.path.lexists(Ledger.path("train-v2.receipt")):
        require(not os.path.lexists(Ledger.path("train.receipt")))
        previous = "train-v2"
    if previous:
        name = previous + ".receipt"
        records[name] = Ledger().read(name)
    if rescue:
        require(previous == "train-v2")
        receipt_hash = digest(admin.read_record(Ledger.path("train-v2.receipt")))
        del records["train-v2.receipt"]
    if rescue or local or reuse or attempt > 1 or action in ("train-v2", "generate"):
        scope = digest(f"{values['R2_ACCOUNT_ID']}/{values['R2_BUCKET']}".encode())
        admin.confirm_target(action, scope, manual=True)
    challenge("Install/fal/R2 PASS, same accounts, reviewed merge, private exclusive R2, free quota?")
    options = dict(action=action, records=records, target=storage.scope, style_version=version)
    if local:
        challenge("Store the kept local preview original as the private R2 copy once, no fal request?")
        options["local"] = kept
    elif rescue:
        challenge("Store verified local rescue weights and configuration in private R2 once?")
        options["receipt_sha256"] = receipt_hash
    elif action == "upload":
        hashes = [getpass.getpass(name + " reviewed SHA-256: ") for name in styles.inputs()]
        require(all(re.fullmatch("[0-9a-f]{64}", h) for h in hashes))
        count = styles.dataset()["count"]
        challenge(f"{count} pairs visually reviewed, metadata cleared for transfer, upload once?")
        options.update(hashes=hashes, checks=dict.fromkeys(CHECKS, True))
    elif action in TRAINERS:
        links = {}
        for number, raw in enumerate(prior, 1):
            record = json.loads(raw)
            require(record["target"] == storage.scope and record["attempts"] == number
                    and record["endpoint"] == TRAIN and record["steps"] == 1000)
            if number == 1:
                require(record["hashes"] == records["upload.receipt"]["hashes"])
                links["first_sha256"] = digest(raw)
            else:
                require(record["first_sha256"] == links["first_sha256"])
                if number == 3:
                    require(record["second_sha256"] == links["second_sha256"])
                    links["third_sha256"] = digest(raw)
                else:
                    links["second_sha256"] = digest(raw)
        options.update(attempt=attempt, links=links)
        price = input(f"Official {TRAINERS[action]} 1000 steps total USD now: ")
        require(re.fullmatch(r"[0-6](?:\.[0-9]{1,6})?", price))
        require(0 < Decimal(price) <= Decimal("6.40"))
        options.update(price=price, checked=monotonic())
        challenge(f"Starlit {version} 1000 steps once, no top-up or extras, submit now?")
    elif action == "generate":
        challenge("Separate paid approval obtained for one FLUX.2 LoRA 1024x1024 image?")
        price = input(f"Official {GENERATE} 1024x1024 one image total USD now: ")
        require(re.fullmatch(r"0(?:\.[0-9]{1,6})?", price))
        require(0 < Decimal(price) <= GENERATION_LIMIT)
        options.update(price=price, checked=monotonic())
        challenge(f"One image, {GENERATION_STEPS} steps, seed {SEED}, no retry, submit now?")
    else:
        challenge(f"Check {action} once and store completed result privately?")
    return options, values


def steps(options):
    action = options["action"]
    records = options["records"]
    if action in (*TRAINERS, "generate"):
        return [["POST", TRAINERS.get(action, GENERATE)]]
    if action == "upload":
        return [["PUT", styles.data()], ["GET", styles.data()]]
    if "local" in options:
        return [["PUT", "preview/first.png"], ["GET", "preview/first.png"]]
    if "rescue_hashes" in options:
        return [[method, name] for name in (MODEL, CONFIG_FILE, "manifest/result.json")
                for method in ("PUT", "GET")]
    model = action == "archive"
    trainer = "train-v2" if "train-v2.receipt" in records else "train"
    key = trainer + ".receipt" if model else "generate.receipt"
    path = (TRAINERS[trainer] if model else "fal-ai/flux-2") + "/requests/" + records[key]
    names = [MODEL, "manifest/result.json"] if model else ["preview/first.png"]
    return [["GET", path + "/status"], ["GET", path], ["GET", "media"]] + [
        [method, name] for name in names for method in ("PUT", "GET")]


def serve(peer, unit, identity, options, values, files):
    peer.settimeout(300)
    pid, uid, gid = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    require((uid, gid) == identity and pid > 0 and admin.prop(unit, "MainPID") == str(pid))
    send(peer, [options, values])
    if files:
        label = b"rescue" if "rescue_hashes" in options else b"local" if "local" in options else b"zip"
        socket.send_fds(peer, [label], files)
    action = options["action"]
    ledger = Ledger()
    state = progress.get() or Progress()
    state.stage = "작업자 준비"
    state.reason = "worker"

    def next_packet(packet=None):
        packet = receive(peer) if packet is None else packet
        require(type(packet) is list)
        if packet[:1] == ["failure"]:
            require(len(packet) == 4)
            if 200 <= state.status < 300:
                require(packet[3] == state.status and packet[2] == "전송됨")
            state.set(*packet[1:])
            raise ValueError
        return packet

    # Downloads are read-only. Consume the write slot just before the first mutation.
    paid = action in (*TRAINERS, "generate")
    for index, (method, path) in enumerate(steps(options)):
        if action == "preview" and index == 3 and "local" not in options:
            keep(peer, ledger, state, next_packet)
            send(peer, True)
        if method in ("PUT", "POST") and path not in (CONFIG_FILE, "manifest/result.json"):
            kind, intent = next_packet()
            require(kind == "intent")
            if paid:
                require(0 <= monotonic() - options["checked"] <= 120)
            if action in TRAINERS:
                require(intent["steps"] == 1000 and intent["endpoint"] == TRAINERS[action]
                        and intent["attempts"] == 1 and Decimal(intent["usd"]) == Decimal(options["price"]))
            if action == "generate":
                upload, archive = options["records"]["upload.receipt"], options["records"]["archive.receipt"]
                require(type(intent) is dict)
                require(intent == dict(hashes=upload["hashes"], target=options["target"],
                                       weights=archive["weights"], endpoint=GENERATE,
                                       steps=GENERATION_STEPS, seed=SEED, attempts=1,
                                       usd=options["price"]))
            if action == "preview":
                require(type(intent) is dict and set(intent) == {"raw", "stored"})
                require(all(type(v) is str and re.fullmatch("[0-9a-f]{64}", v) for v in intent.values()))
                require(intent["raw"] == ledger.read("preview.raw")["sha256"])
            if "rescue_hashes" in options:
                require([intent["weights"], intent["source_config"]] == options["rescue_hashes"])
            if action == "upload":
                require(intent["hashes"] == options["hashes"] and intent["target"] == options["target"])
            state.stage, state.reason = "의도 기록", "ledger"
            if action in TRAINERS:
                attempt = options["attempt"]
                v2 = action == "train-v2"
                prior = v2_slot() if v2 else train_slot(attempt)
                require([digest(raw) for raw in prior] == list(options["links"].values()))
                require(intent["target"] == options["target"]
                        and intent["hashes"] == options["records"]["upload.receipt"]["hashes"])
                record = intent if not prior else dict(
                    options["links"], attempts=attempt, usd=options["price"],
                    steps=1000, endpoint=TRAINERS[action], target=options["target"])
                ledger.record("train-v2.intent" if v2 else TRAIN_INTENTS[attempt-1], record)
            else:
                ledger.record(action + ".intent", intent)
            send(peer, True)
            state.stage, state.reason = "전송 준비", "worker"
        packet = next_packet()
        if index == 1 and action in ("archive", "preview") and "local" not in options \
                and packet == ["pending"]:
            send(peer, True)
            return False
        require(packet == [method, path])
        if paid:
            state.stage, state.reason = "전송 승인", "prepare"
            require(0 <= monotonic() - options["checked"] <= 120)
        state.stage = f"{action}/{index + 1}/{method}"
        state.set("worker", "불명", 0)
        send(peer, True)
    packet = next_packet()
    if action in (*TRAINERS, "generate") and packet[:1] == ["accepted"]:
        require(len(packet) == 2 and type(packet[1]) is int and 200 <= packet[1] < 300)
        state.set("ledger", "전송됨", packet[1])
        if action in TRAINERS:
            ledger.record(action + ".accepted", True)
        state.reason = "worker"
        send(peer, True)
        packet = next_packet()
    kind, receipt = packet
    require(kind == "receipt")
    if action in ("upload", "preview") or "rescue_hashes" in options:
        require(receipt == intent)
    elif action in (*TRAINERS, "generate"):
        require(re.fullmatch("[a-zA-Z0-9_-]{1,128}", receipt))
    state.stage, state.reason = "접수 기록", "ledger"
    ledger.record(action + ".receipt", receipt)
    send(peer, True)
    return True


def keep(peer, ledger, state, check):
    # The worker cannot write root files. It passes a sealed memfd, which cannot change.
    with ExitStack() as owned:
        data, fds, flags, _ = socket.recv_fds(peer, 8192, 1)
        for fd in fds:
            owned.callback(os.close, fd)
        require(0 < len(data) < 8192 and not flags & (socket.MSG_CTRUNC | socket.MSG_TRUNC))
        kind, sha, size = check(json.loads(data))
        require(kind == "raw" and len(fds) == 1 and type(size) is int and 0 < size <= RAW_LIMIT)
        raw = sealed(fds[0], sha, size)
        state.stage, state.reason = "원본 보관", "ledger"
        ledger.keep(raw)
        state.stage, state.reason = "원본 보관 완료", "worker"


def sealed(fd, sha, size):
    # Seals first: only then is the size observed by fstat final.
    require(fcntl.fcntl(fd, fcntl.F_GET_SEALS) & SEALS == SEALS)
    info = os.fstat(fd)
    require(stat.S_ISREG(info.st_mode) and info.st_size == size)
    chunks, offset = [], 0
    while offset < size:
        piece = os.pread(fd, min(1 << 20, size - offset), offset)
        require(piece)
        chunks.append(piece)
        offset += len(piece)
    raw = b"".join(chunks)
    require(digest(raw) == sha)
    return raw


def memfd(data):
    fd = os.memfd_create("sample", os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING)
    try:
        view = memoryview(data)
        while view:
            view = view[os.write(fd, view):]
        fcntl.fcntl(fd, fcntl.F_ADD_SEALS, SEALS)
    except BaseException:
        os.close(fd)
        raise
    return fd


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

    def keep(self, data):
        fd = os.memfd_create("preview", os.MFD_CLOEXEC | os.MFD_ALLOW_SEALING)
        try:
            view = memoryview(data)
            while view:
                view = view[os.write(fd, view):]
            fcntl.fcntl(fd, fcntl.F_ADD_SEALS, SEALS)
            packet = json.dumps(["raw", digest(data), len(data)]).encode()
            require(socket.send_fds(self.peer, [packet], [fd]) == len(packet))
        finally:
            os.close(fd)
        require(receive(self.peer) is True)


def work(peer):
    from botocore.credentials import Credentials
    peer.settimeout(60)
    require(struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))[1:] == (0, 0))
    options, values = receive(peer)
    # Every name below (R2 prefix, dataset key, sample keys) follows the administrator's version.
    styles.select(options["style_version"], options.get("combination"))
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
                        "train-v2": "admin_train_once",
                        "generate": "separate_generation_approval"}[action]

    if action == "sample-set":
        return sample_work(peer, options, storage, queue)
    run = Run(storage, queue, ledger, confirm)
    if "rescue_hashes" in options:
        message, fds, flags, _ = socket.recv_fds(peer, 8, len(RESCUE_FILES))
        with ExitStack() as stack:
            files = [stack.enter_context(os.fdopen(fd, "rb")) for fd in fds]
            require(message == b"rescue" and len(files) == len(RESCUE_FILES) and not flags & socket.MSG_CTRUNC)
            blobs = [file.read(limit + 1) for file, (_, limit) in zip(files, RESCUE_FILES)]
            require(all(0 < len(blob) <= limit for blob, (_, limit) in zip(blobs, RESCUE_FILES)))
            require([digest(blob) for blob in blobs] == options["rescue_hashes"])
            run.archive_rescue(*blobs)
    elif "local" in options:
        message, fds, flags, _ = socket.recv_fds(peer, 8, 1)
        with ExitStack() as stack:
            files = [stack.enter_context(os.fdopen(fd, "rb")) for fd in fds]
            require(action == "preview" and message == b"local" and len(files) == 1
                    and not flags & socket.MSG_CTRUNC)
            run.preview_local(files[0].read(RAW_LIMIT + 1), options["local"])
    elif action == "upload":
        message, fds, flags, _ = socket.recv_fds(peer, 8, len(styles.inputs()))
        with ExitStack() as stack:
            files = [stack.enter_context(os.fdopen(fd, "rb")) for fd in fds]
            require(message == b"zip" and len(files) == len(styles.inputs()) and not flags & socket.MSG_CTRUNC)
            blobs = [file.read(LIMIT + 1) for file in files]
            require(all(len(blob) <= LIMIT for blob in blobs))
            require([digest(blob) for blob in blobs] == options["hashes"])
            run.upload(*blobs, options["hashes"], options["checks"])
    elif action in (*TRAINERS, "generate"):
        run.submit(action == "generate", v2=action == "train-v2")
    else:
        try:
            if action == "archive":
                run.archive(v2="train-v2.receipt" in options["records"])
            else:
                run.preview()
        except Pending:
            send(peer, ["pending"])
            require(receive(peer) is True)


HEX = "[0-9a-f]{64}"


def sample_folder(set_id):
    # Root-only originals: /var/lib/ggyaal-illustrator/samples/<set>/NN.raw, prepared like preview.
    folder = training.PREVIEWS.parent
    admin.trusted(folder.lstat(), stat.S_IFDIR | 0o700)
    for part in ("samples", set_id):
        parent, folder = folder, folder / part
        if not os.path.lexists(folder):
            folder.mkdir(mode=0o700)
            fd = os.open(parent, os.O_DIRECTORY | os.O_NOFOLLOW)
            try:
                os.fsync(fd)
            finally:
                os.close(fd)
        admin.trusted(folder.lstat(), stat.S_IFDIR | 0o700)
    return folder


def sample_records(ledger):
    return lambda name: ledger.read(name) if os.path.lexists(Ledger.path(name)) else None


def sample_plan(set_id, definition, ledger):
    """Collect plan from the ledger. A store intent without receipt blocks the whole set."""
    plan = []
    for image in definition["images"]:
        nn = image["id"]
        exists = lambda kind: os.path.lexists(Ledger.path(samples.name(set_id, nn, kind)))
        require(not exists("store.intent") or exists("store.receipt"))
        if not exists("receipt") or exists("failed") or exists("invalid") or exists("store.receipt"):
            continue
        raw = ledger.read(samples.name(set_id, nn, "raw")) if exists("raw") else None
        if raw is not None:
            require(type(raw) is dict and set(raw) == {"sha256", "size", "nsfw"}
                    and type(raw["sha256"]) is str and re.fullmatch(HEX, raw["sha256"])
                    and type(raw["size"]) is int and 0 < raw["size"] <= RAW_LIMIT
                    and type(raw["nsfw"]) is bool)
            raw = dict(sha256=raw["sha256"], size=raw["size"])
        plan.append(dict(id=nn, request_id=ledger.read(samples.name(set_id, nn, "receipt")), raw=raw))
    return plan


def sample_operator(set_id, *, reuse=False, collect=False):
    if collect is not True:
        transfer.require_new_submission()
    require(sys.stdin.isatty() and sys.stdout.isatty())
    warnings.simplefilter("error", getpass.GetPassWarning)
    require(not os.path.lexists(admin.BASE / ".installing") and not os.path.lexists(admin.RUN))
    admin.state_directory()
    for unit in admin.UNITS.values():
        admin.validate(unit)
        require(admin.prop(unit, "ActiveState") in ("inactive", "failed"))
    # Only the reviewed checkout's definition. Prompts and seeds are never typed in.
    definition = samples.load(set_id)
    blend = samples.blended(definition)
    if blend:
        # The ledger names of a blend carry its versions and scales (starlit-blend-v0001s080-...).
        styles.select(styles.BLEND, samples.tag(definition))
        # A set id runs under one combination only: editing its scales never reopens it.
        for path in (admin.state_directory() / "ledger").iterdir():
            require(not (path.name.startswith(f"starlit-{styles.BLEND}-")
                         and f"-sample-{set_id}." in path.name
                         and not path.name.startswith(styles.ledger_prefix())))
    ledger = Ledger()
    count = len(definition["images"])
    if blend:
        # Read-only: each combined version's own upload and archive receipts.
        records = {item["version"]: {name: ledger.read(name, item["version"])
                                     for name in ("upload.receipt", "archive.receipt")}
                   for item in definition["loras"]}
        components, weights, dataset = samples.combination(definition, records)
    else:
        records = {name: ledger.read(name) for name in ("upload.receipt", "archive.receipt")}
        components, weights = None, records["archive.receipt"]["weights"]
        require(type(weights) is str and re.fullmatch(HEX, weights))
        require(records["archive.receipt"]["trigger"] == definition["trigger"])
        dataset = records["upload.receipt"]["hashes"][2]
    folder = sample_folder(set_id)
    started = os.path.lexists(Ledger.path(samples.name(set_id)))
    for kind in ("manifest.intent", "manifest.receipt"):
        require(not os.path.lexists(Ledger.path(samples.name(set_id, kind=kind))))
    if collect:
        require(started)
        plan = sample_plan(set_id, definition, ledger)
        for item in plan:
            require(item["raw"] is not None or not os.path.lexists(folder / (item["id"] + ".raw")))
    else:
        # The same set is submitted at most once, whatever happened before.
        require(not started)
        for image in definition["images"]:
            for kind in ("intent", "receipt", "rejected", "failed", "raw", "invalid", "store.intent",
                         "store.receipt"):
                require(not os.path.lexists(Ledger.path(samples.name(set_id, image["id"], kind))))
            require(not os.path.lexists(folder / (image["id"] + ".raw")))
        plan = None
    fal = not collect or any(item["raw"] is None for item in plan)
    kinds = ("r2", "fal") if fal else ("r2",)
    if reuse:
        challenge(f"Approve reading stored {' and '.join(kinds)} credentials once for sample-set?")
        values = admin.existing(*kinds)
    else:
        values = admin.environment("r2", getpass.getpass)
        if fal:
            values.update(admin.environment("fal", getpass.getpass))
    storage = Storage(values["R2_ACCOUNT_ID"], values["R2_BUCKET"], None, None)
    if blend:
        for version, receipts in records.items():
            require(receipts["upload.receipt"]["target"] == storage.scope_of(version))
    else:
        require(records["upload.receipt"]["target"] == storage.scope)
    scope = digest(f"{values['R2_ACCOUNT_ID']}/{values['R2_BUCKET']}".encode())
    admin.confirm_target("sample-set", scope, manual=True)
    challenge("Install/fal/R2 PASS, same accounts, reviewed merge, private exclusive R2, free quota?")
    options = dict(action="sample-set", sample_set=set_id, definition=definition, records=records,
                   target=storage.scope, style_version=styles.version(),
                   lora=dict(weights=weights, dataset=dataset, components=components))
    if blend:
        options["combination"] = samples.tag(definition)
    if collect:
        challenge(f"Fetch {set_id} results and store private copies once, no fal POST?")
        options.update(mode="collect", plan=plan)
        return options, values
    seeds = [image["seed"] for image in definition["images"]]
    challenge(f"Separate paid approval obtained for {set_id}: {count} FLUX.2 LoRA images, no retry?")
    limits = definition["price_limit_usd"]
    unit = input(f"Official {GENERATE} 1024x1024 one image USD now: ")
    total = input(f"Official total USD for {count} images now: ")
    unit_usd, total_usd = samples.price(unit), samples.price(total)
    require(unit_usd <= min(samples.price(limits["per_image"]), samples.UNIT_LIMIT))
    require(total_usd <= min(samples.price(limits["total"]), samples.TOTAL_LIMIT))
    require(total_usd == unit_usd * count)
    options.update(mode="submit", unit=unit, total=total, checked=monotonic())
    c = definition["conditions"]
    if blend:
        lora = " + ".join(f"{item['version']} {item['scale']}" for item in definition["loras"])
    else:
        lora = c["lora_scale"]
    challenge(f"{count} images, seeds {seeds[0]}-{seeds[-1]}, {c['num_inference_steps']} steps, "
              f"guidance {c['guidance_scale']}, LoRA {lora}, no retry, submit now?")
    return options, values


def sample_inputs(stack, options):
    # Originals kept by an earlier run, opened without following links, never a fal download.
    folder = sample_folder(options["sample_set"])
    files = []
    for item in options["plan"]:
        if item["raw"] is None:
            continue
        fd = os.open(folder / (item["id"] + ".raw"), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
        stack.callback(os.close, fd)
        info = os.fstat(fd)
        admin.trusted(info, stat.S_IFREG | 0o600)
        require(info.st_nlink == 1 and info.st_size == item["raw"]["size"])
        data = os.pread(fd, RAW_LIMIT + 1, 0)
        require(len(data) == item["raw"]["size"] and digest(data) == item["raw"]["sha256"])
        files.append(fd)
    return files


def keep_sample(ledger, set_id, nn, packet, fds):
    require(len(packet) == 5 and packet[:2] == ["raw", nn] and len(fds) == 1)
    sha, size, nsfw = packet[2:]
    require(type(sha) is str and re.fullmatch(HEX, sha) and type(size) is int
            and 0 < size <= RAW_LIMIT and type(nsfw) is bool)
    raw = sealed(fds[0], sha, size)
    name = samples.name(set_id, nn, "raw")
    require(not os.path.lexists(Ledger.path(name)))
    path = sample_folder(set_id) / (nn + ".raw")
    # Kept before any format check. A later failure never removes it.
    admin.save(path, raw)
    info = path.lstat()
    admin.trusted(info, stat.S_IFREG | 0o600)
    require(info.st_nlink == 1 and info.st_size == size)
    ledger.record(name, dict(sha256=sha, size=size, nsfw=nsfw))
    return dict(sha256=sha, size=size)


def sample_flow(options, ledger):
    """Administrator generator: receives (packet, fds), yields the reply to send."""
    set_id, definition = options["sample_set"], options["definition"]
    state = progress.get() or Progress()
    packet, fds = yield None
    outcome, abandoned = "complete", None

    def write(name, value):
        state.stage, state.reason = "의도 기록" if name.endswith("intent") else "접수 기록", "ledger"
        ledger.record(name, value)
        state.reason = "worker"

    if options["mode"] == "submit":
        lora = options["lora"]
        weights, unit = lora["weights"], options["unit"]
        require(0 <= monotonic() - options["checked"] <= 120)
        write(samples.name(set_id), samples.set_intent(set_id, definition, options["target"], lora["dataset"],
                                                       weights, unit, options["total"]))
        plan = []
        for index, image in enumerate(definition["images"]):
            nn = image["id"]
            # The first POST within 120 s of the price check, the whole set within 300 s.
            window = 120 if index == 0 else 300
            expected = samples.image_intent(set_id, definition, image, weights, unit)
            require(not fds and packet == ["intent", samples.name(set_id, nn), expected])
            require(0 <= monotonic() - options["checked"] <= window)
            write(samples.name(set_id, nn), expected)
            packet, fds = yield True
            if packet == ["POST", GENERATE] and not fds:
                state.stage = f"sample/{nn}/전송 승인"
                require(0 <= monotonic() - options["checked"] <= window)
                state.stage = f"sample/{nn}/POST"
                state.set("worker", "불명", 0)
                packet, fds = yield True
            accepted = False
            if packet[:1] == ["accepted"]:
                require(len(packet) == 2 and type(packet[1]) is int and 200 <= packet[1] < 300)
                accepted = True
                state.set("ledger", "전송됨", packet[1])
                packet, fds = yield True
            if accepted and packet[:2] == ["receipt", samples.name(set_id, nn, "receipt")]:
                require(len(packet) == 3 and type(packet[2]) is str)
                samples.request_path(packet[2])
                write(packet[1], packet[2])
                plan.append(dict(id=nn, request_id=packet[2], raw=None))
            elif not accepted and packet[:2] == ["rejected", nn]:
                require(len(packet) == 4 and packet[2] in REASONS and type(packet[3]) is int
                        and 400 <= packet[3] < 500)
                write(samples.name(set_id, nn, "rejected"), dict(reason=packet[2], status=packet[3]))
            else:
                # Unknown outcome. The intent alone stays; nothing after it is submitted.
                require(packet[:2] == ["abandon", nn] and len(packet) == 5)
                state.set(*packet[2:])
                outcome, abandoned = "aborted", (nn, packet[2:])
                packet, fds = yield True
                break
            packet, fds = yield True
        require(packet == ["submitted"] and not fds)
        # Collection failures report their own status, not the last accepted POST.
        state.set("worker", "전송 전", 0)
        packet, fds = yield True
    else:
        plan = options["plan"]

    records = sample_records(ledger)
    for item in plan:
        nn = item["id"]
        raw = item["raw"]
        if packet == ["pending"] and not fds:
            break
        if raw is None:
            path = samples.request_path(item["request_id"])
            polls = 0
            while packet == ["GET", path + "/status"] and polls < samples.MAX_POLLS and not fds:
                polls += 1
                state.stage = f"sample/{nn}/상태"
                packet, fds = yield True
            require(polls)
            if packet == ["pending"]:
                break
            if packet == ["failed", nn]:
                write(samples.name(set_id, nn, "failed"), True)
                packet, fds = yield True
                continue
            for step, label in ((["GET", path], "결과"), (["GET", "media"], "다운로드")):
                require(packet == step and not fds)
                state.stage = f"sample/{nn}/{label}"
                packet, fds = yield True
            state.stage, state.reason = f"sample/{nn}/원본 보관", "ledger"
            raw = keep_sample(ledger, set_id, nn, packet, fds)
            state.reason = "worker"
            packet, fds = yield True
        if packet == ["pending"] and not fds:
            break
        if packet == ["invalid", nn] and not fds:
            write(samples.name(set_id, nn, "invalid"), True)
            packet, fds = yield True
            continue
        name = samples.name(set_id, nn, "store.intent")
        require(not fds and len(packet) == 3 and packet[:2] == ["intent", name])
        record = packet[2]
        require(type(record) is dict and set(record) == {"raw", "stored"}
                and all(type(v) is str and re.fullmatch(HEX, v) for v in record.values())
                and record["raw"] == raw["sha256"])
        write(name, record)
        for method in ("PUT", "GET"):
            packet, fds = yield True
            require(packet == [method, samples.key(set_id, nn)] and not fds)
        packet, fds = yield True
        require(packet == ["receipt", samples.name(set_id, nn, "store.receipt"), record])
        write(packet[1], record)
        packet, fds = yield True

    else:
        if packet != ["pending"] or fds:
            require(packet == ["manifest"] and not fds)
            yield from sample_manifest(set_id, definition, records, ledger, write,
                                       options["lora"]["components"])
            state.stage = "sample/완료"
    if abandoned:
        # Report the submission that stopped the set, not the later collection.
        state.stage = f"sample/{abandoned[0]}/POST"
        state.set(*abandoned[1])
        return "aborted"
    return outcome if packet != ["pending"] else "pending"


def sample_manifest(set_id, definition, records, ledger, write, components):
    document = samples.manifest(set_id, definition, records, components)
    require(all(item["status"] in samples.FINAL for item in document["images"]))
    packet, fds = yield document
    record = dict(sha256=digest(samples.encode(document)))
    require(packet == ["intent", samples.name(set_id, kind="manifest.intent"), record] and not fds)
    write(packet[1], record)
    for method in ("PUT", "GET"):
        packet, fds = yield True
        require(packet == [method, samples.key(set_id)] and not fds)
    packet, fds = yield True
    require(packet == ["receipt", samples.name(set_id, kind="manifest.receipt"), record])
    write(packet[1], record)


def serve_samples(peer, unit, identity, options, values, files):
    peer.settimeout(300)
    pid, uid, gid = struct.unpack("3i", peer.getsockopt(socket.SOL_SOCKET, socket.SO_PEERCRED, 12))
    require((uid, gid) == identity and pid > 0 and admin.prop(unit, "MainPID") == str(pid))
    send(peer, [options, values])
    if files:
        socket.send_fds(peer, [b"samples"], files)
    state = progress.get() or Progress()
    state.stage, state.reason = "작업자 준비", "worker"
    flow = sample_flow(options, Ledger())
    next(flow)
    while True:
        with ExitStack() as owned:
            data, fds, flags, _ = socket.recv_fds(peer, 8192, 1)
            for fd in fds:
                owned.callback(os.close, fd)
            require(0 < len(data) < 8192 and not flags & (socket.MSG_CTRUNC | socket.MSG_TRUNC))
            packet = json.loads(data)
            require(type(packet) is list and packet)
            if packet[0] == "failure":
                require(len(packet) == 4)
                if 200 <= state.status < 300:
                    require(packet[3] == state.status and packet[2] == "전송됨")
                state.set(*packet[1:])
                raise ValueError
            try:
                reply = flow.send((packet, fds))
            except StopIteration as stop:
                send(peer, True)
                return stop.value
        send(peer, reply)


def sample_work(peer, options, storage, queue):
    blend = samples.blended(options["definition"])
    require(options.get("combination") == (samples.tag(options["definition"]) if blend else None))
    plan = options["plan"] if options["mode"] == "collect" else []
    kept = {}
    expected = [item for item in plan if item["raw"] is not None]
    if expected:
        message, fds, flags, _ = socket.recv_fds(peer, 16, len(expected))
        with ExitStack() as stack:
            files = [stack.enter_context(os.fdopen(fd, "rb")) for fd in fds]
            require(message == b"samples" and len(files) == len(expected) and not flags & socket.MSG_CTRUNC)
            for item, file in zip(expected, files):
                data = file.read(RAW_LIMIT + 1)
                require(len(data) == item["raw"]["size"] and digest(data) == item["raw"]["sha256"])
                kept[item["id"]] = data
    state = progress.get()
    accepted, hook = [], state.accepted

    def note(status):
        accepted.append(status)
        if hook:
            hook(status)

    state.accepted = note

    def ask(packet):
        send(peer, packet)
        require(receive(peer) is True)

    def fetch(packet):
        send(peer, packet)
        return receive(peer)

    def keep(nn, data, nsfw):
        fd = memfd(data)
        try:
            packet = json.dumps(["raw", nn, digest(data), len(data), nsfw]).encode()
            require(socket.send_fds(peer, [packet], [fd]) == len(packet))
        finally:
            os.close(fd)
        require(receive(peer) is True)

    worker = samples.Worker(storage, queue, options, ask, fetch, keep, accepted)
    if options["mode"] == "submit":
        plan = worker.submit(options["lora"]["weights"], options["unit"], MODEL)
    worker.collect(plan, kept)


def host_check():
    require(os.geteuid() == 0 and Path("/sys/class/dmi/id/product_name").read_text().strip() == "MN56")


def launch(action, *, reuse=False, attempt=1, rescue=False, local=False, sample=None):
    if action in (*TRAINERS, "generate") or (action == "sample-set" and not (sample and sample[1] is True)):
        transfer.require_new_submission()
    host_check()
    os.umask(0o077)
    with ExitStack() as stack:
        lock = os.open(admin.BASE.parent, os.O_DIRECTORY)
        stack.callback(os.close, lock)
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        identity = admin.identity()
        state = progress.get()
        state.stage = "승인 및 입력 검사"
        if sample:
            options, values = sample_operator(sample[0], reuse=reuse, collect=sample[1])
        else:
            options, values = operator(action, reuse=reuse, attempt=attempt, rescue=rescue, local=local)
        state.stage = "작업자 시작"
        files = inputs(stack) if action == "upload" else []
        if sample and sample[1]:
            files = sample_inputs(stack, options)
        if rescue:
            files = rescue_inputs(stack, options)
        if local:
            files = local_inputs(stack, options)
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
                    if sample:
                        outcome = serve_samples(peer, unit, identity, options, values, files)
                        complete = outcome == "complete"
                    else:
                        complete = serve(peer, unit, identity, options, values, files)
                if not sample or outcome != "aborted":
                    state.stage, state.reason = "작업자 종료", "worker"
                require(proc.wait(timeout=30) == 0)
                if sample and outcome == "aborted":
                    # Submission stopped on an unknown outcome. Results already accepted were kept.
                    raise ValueError("sample submission stopped")
                if not complete:
                    raise Pending
            finally:
                if proc.poll() is None:
                    proc.terminate()
                    try:
                        proc.wait(timeout=5)
                    except subprocess.TimeoutExpired:
                        proc.kill()


def style_option(args):
    """Remove --style-version vNNNN (default v0001) and select it for this process."""
    version = styles.DEFAULT
    if "--style-version" in args:
        index = args.index("--style-version")
        require(args.count("--style-version") == 1 and index + 1 < len(args))
        version = args[index + 1]
        args = args[:index] + args[index+2:]
    styles.select(version)
    return args


def main(args):
    # botocore DEBUG records include canonical signed requests. Never emit any record.
    logging.disable(logging.CRITICAL)
    state = Progress()
    progress.set(state)
    explicit = "--style-version" in args
    if not (len(args) == 1 and re.fullmatch(r"ggill-starlit-[0-9a-f]{48}\.service", args[0])):
        # The worker takes its version from the administrator's options instead.
        args = style_option(args)
    for attempt, flag in ((2, "--second-attempt"), (3, "--third-attempt")):
        if args in (["train", flag], ["train", flag, "--reuse-key"], ["train", "--reuse-key", flag]):
            return launch("train", reuse="--reuse-key" in args, attempt=attempt)
    if args in (["archive", "--rescue"], ["archive", "--rescue", "--reuse-key"],
                ["archive", "--reuse-key", "--rescue"]):
        return launch("archive", reuse="--reuse-key" in args, rescue=True)
    if args[:1] == ["sample-set"]:
        flags = args[3:]
        require(len(args) >= 3 and args[1] == "--set" and len(set(flags)) == len(flags)
                and set(flags) <= {"--reuse-key", "--collect"})
        if type(args[2]) is str and args[2].startswith(styles.BLEND + "-"):
            # A blend names its versions in sample_sets.json; --style-version is refused.
            require(not explicit)
            styles.select(styles.BLEND)
        return launch("sample-set", reuse="--reuse-key" in flags,
                      sample=(args[2], "--collect" in flags))
    require("--rescue" not in args)
    if args in LOCAL:
        return launch("preview", reuse="--reuse-key" in args, local=True)
    require("--local" not in args)
    if len(args) == 2 and args[0] in REUSABLE and args[1] == "--reuse-key":
        return launch(args[0], reuse=True)
    if args in APPROVED:
        return launch("generate", reuse="--reuse-key" in args)
    require(len(args) == 1 and args[0] != "generate")
    action, = args
    if re.fullmatch(r"ggill-starlit-[0-9a-f]{48}\.service", action):
        require(os.geteuid() != 0)
        with socket.socket(socket.AF_UNIX, socket.SOCK_SEQPACKET) as peer:
            peer.settimeout(30)
            peer.connect("\0" + action)

            def accepted(status):
                send(peer, ["accepted", status])
                require(receive(peer) is True)

            state.accepted = accepted
            try:
                work(peer)
            except BaseException:
                with suppress(OSError):
                    send(peer, state.packet())
                raise
    else:
        require(action in ACTIONS)
        launch(action)


def failure():
    if os.geteuid() == 0 and sys.stdin.isatty() and sys.stdout.isatty():
        state = progress.get() or Progress()
        warning = " 접수됐을 수 있음" if 200 <= state.status < 300 and (
            "/POST" in state.stage or state.stage in ("접수 기록", "작업자 종료")) else ""
        print(f"FAIL 단계={state.stage} 전송={state.sent} HTTP={state.status or '-'} "
              f"원인={REASONS[state.reason]}{warning}")


if __name__ == "__main__":
    logging.disable(logging.CRITICAL)
    try:
        main(sys.argv[1:])
    except Pending:
        print("PENDING")
        sys.exit(2)
    except BaseException:
        failure()
        sys.exit(1)
    print("PASS")
