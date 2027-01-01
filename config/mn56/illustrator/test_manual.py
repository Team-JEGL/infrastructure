"""Real command dispatch, operator prompts, descriptor passing and per-send permits."""
import http.client
import json
import logging
from concurrent.futures import ThreadPoolExecutor
import os
from pathlib import Path
import socket
import struct
import tempfile
import unittest
from unittest.mock import MagicMock, call, patch

import transfer
from transfer import exchange
import admin
import manual
import test_training
from test_starlit import chunk


class Manual(unittest.TestCase):
    def setUp(self):
        # Exercise historical receipt/recovery logic with the exchange mocked.
        self.enterContext(patch("transfer.require_new_submission"))
        # Reuse the synthetic transport and private ledger, never a provider.
        test_training.Integration.setUp(self)
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        base = root / "installed"
        base.mkdir()
        self.enterContext(patch.multiple(admin, BASE=base, RUN=root/"run"))
        self.enterContext(patch("admin.validate"))
        self.enterContext(patch("admin.identity", return_value=(os.getuid(), os.getgid())))
        self.enterContext(patch("admin.prop", side_effect=lambda unit, name:
                                str(os.getpid()) if name == "MainPID" else "inactive"))
        self.enterContext(patch("sys.stdin.isatty", return_value=True))
        self.enterContext(patch("sys.stdout.isatty", return_value=True))
        self.enterContext(patch("socket.getaddrinfo", side_effect=AssertionError))
        self.enterContext(patch("builtins.input", side_effect=self.answer))
        self.enterContext(patch("getpass.getpass", side_effect=self.secret))
        self.enterContext(patch("manual.inputs", side_effect=self.files))
        self.enterContext(patch("manual.host_check"))
        self.enterContext(patch("manual.os.geteuid", return_value=1001))
        self.enterContext(patch("manual.os.umask"))
        original = socket.socket.getsockopt

        def credentials(sock, *args):
            if sock.getpeername():
                return struct.pack("3i", os.getpid(), 0, 0)
            return original(sock, *args)

        self.enterContext(patch("socket.socket.getsockopt", credentials))
        self.pool = self.enterContext(ThreadPoolExecutor(max_workers=1))
        self.enterContext(patch("manual.subprocess.Popen", side_effect=self.start))
        self.price = "6.40"
        self.image_price = "0.022"
        self.approved = False

    fake = test_training.Integration.fake

    def answer(self, prompt):
        if "one image total USD" in prompt:
            return self.image_price
        if "total USD" in prompt:
            return self.price
        if "Separate paid" in prompt and not self.approved:
            return ""
        return prompt.split("[")[-1][:8]

    def secret(self, prompt):
        for name, sha in zip(manual.FILES, self.hashes):
            if prompt.startswith(name):
                return sha
        return dict(R2_ACCOUNT_ID="a"*32, R2_BUCKET="test",
                    R2_ACCESS_KEY_ID="dummy", R2_SECRET_ACCESS_KEY="dummy",
                    FAL_KEY="dummy")[prompt.split(":")[0]]

    def files(self, stack):
        result = []
        for data in (self.starter, self.data, self.copy):
            file = stack.enter_context(tempfile.TemporaryFile())
            file.write(data)
            file.seek(0)
            result.append(file.fileno())
        return result

    def start(self, command, **kwargs):
        self.assertNotIn("dummy", " ".join(command))
        self.assertIn("--property=User=ggill", command)
        self.assertIn("--property=ProtectHome=yes", command)
        self.assertTrue(Path(command[-2]).is_file())
        future = self.pool.submit(manual.main, command[-1:])

        class Process:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                future.result(timeout=5)

            def wait(self, timeout):
                future.result(timeout=5)
                return 0

            def poll(self):
                return 0 if future.done() else None

            def terminate(self):
                pass

        return Process()

    def stored(self):
        folder = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(patch.object(admin, "CONFIG", folder))
        path = folder / "env"
        path.touch(mode=0o600)
        path.write_text("".join(f"{name}={self.secret(name)}\n" for name in admin.FIELDS["r2"]))
        return path

    def test_reuse(self):
        path = self.stored()
        terminal = MagicMock()
        terminal.__enter__.return_value = terminal
        terminal.readline.side_effect = lambda size: terminal.write.call_args.args[0].split()[-3] + "\n"
        opened = self.enterContext(patch("admin.open", create=True, return_value=terminal))
        read = self.enterContext(patch("admin.existing", wraps=admin.existing))
        self.enterContext(patch("admin.environment", side_effect=AssertionError))
        manual.main(["upload", "--reuse-key"])
        original = path.read_text()
        with self.assertRaises(RuntimeError):
            manual.main(["train", "--reuse-key"])
        path.write_text(original.replace("=test", "=other") + "FAL_KEY=dummy\n")
        with self.assertRaises(ValueError):
            manual.main(["train", "--reuse-key"])
        self.assertEqual(terminal.write.call_count, 1)
        path.write_text(original + "FAL_KEY=dummy\n")
        manual.main(["train", "--reuse-key"])
        with self.assertRaises(ValueError):
            manual.main(["train", "--reuse-key"])
        manual.main(["archive", "--reuse-key"])
        self.assertEqual(read.call_args_list, [call("r2")] + [call("r2", "fal")] * 4)
        self.assertEqual(len(self.posts), 1)
        self.assertEqual(opened.call_args_list, [call("/dev/tty", mode, encoding="ascii")
                                                 for mode in ("w", "r")] * 3)
        for item in terminal.write.call_args_list:
            self.assertIn(manual.digest(b"a"*32 + b"/test"), item.args[0])
            self.assertNotIn("dummy", item.args[0])

    def test_reuse_denied(self):
        with patch("admin.existing") as read, patch("builtins.input", return_value=""):
            for action in manual.REUSABLE:
                with self.assertRaises(ValueError):
                    manual.main([action, "--reuse-key"])
            read.assert_not_called()
        with patch("manual.launch") as launch:
            for args in (["generate"], ["preview", "--reuse-key"], ["upload", "--reuse-key"],
                         ["--reuse-key", "generate", "--generation-approved"],
                         ["generate", "--generation-approved", "--reuse-key"]):
                with self.assertRaises(ValueError):
                    manual.main([*args, "--reuse-key"])
            launch.assert_not_called()

    def test_reuse_invalid_file_and_target_denial(self):
        path = self.stored()
        with patch("admin.open", create=True) as tty:
            tty.return_value.__enter__.return_value.readline.return_value = "\n"
            with self.assertRaises(RuntimeError):
                manual.main(["upload", "--reuse-key"])
            tty.reset_mock()
            saved = path.rename(path.with_name("saved"))
            path.symlink_to(saved)
            with self.assertRaises(OSError):
                manual.main(["upload", "--reuse-key"])
            path.unlink()
            path.hardlink_to(saved)
            with self.assertRaises(RuntimeError):
                manual.main(["upload", "--reuse-key"])
            path.unlink()
            with os.fdopen(os.open(path, os.O_CREAT | os.O_WRONLY, 0o400), "wb") as out:
                out.write(saved.read_bytes())
            with self.assertRaises(RuntimeError):
                manual.main(["upload", "--reuse-key"])
            tty.assert_not_called()
        manual.subprocess.Popen.assert_not_called()

    def test_end_to_end(self):
        target = self.enterContext(patch("admin.confirm_target"))
        manual.main(["upload"])
        manual.main(["train"])
        with self.assertRaises(ValueError):
            manual.main(["train"])
        manual.main(["archive"])
        with self.assertRaises(ValueError):
            manual.main(["generate"])
        self.assertEqual(len(self.posts), 1)
        with self.assertRaises(ValueError):
            manual.main(["generate", "--generation-approved"])
        self.approved = True
        target.reset_mock()
        manual.main(["generate", "--generation-approved"])
        target.assert_called_once_with("generate", manual.digest(b"a"*32 + b"/test"), manual=True)
        manual.main(["preview"])
        self.assertEqual(len(self.posts), 2)
        self.assertEqual(len(self.objects), 4)
        self.assertFalse(list(admin.BASE.iterdir()))

    def test_wrong_hash(self):
        self.hashes.reverse()
        with self.assertRaises(ValueError):
            manual.main(["upload"])
        self.send.assert_not_called()

    def test_price_and_timeout(self):
        manual.main(["upload"])
        self.price = "6.41"
        with self.assertRaises(ValueError):
            manual.main(["train"])
        self.price = "6.40"
        self.send.side_effect = TimeoutError
        with self.assertRaises(TimeoutError):
            manual.main(["train"])
        count = self.send.call_count
        with self.assertRaises(ValueError):
            manual.main(["train"])
        self.assertEqual(self.send.call_count, count)

    def test_wrong_service(self):
        with patch("admin.prop", side_effect=lambda u, n: "0" if n == "MainPID" else "inactive"):
            with self.assertRaises((ValueError, ConnectionError)):
                manual.main(["upload"])
        self.send.assert_not_called()

    def test_pending_then_archive(self):
        manual.main(["upload"])
        manual.main(["train"])
        self.send.side_effect = [b'{"status":"IN_QUEUE","request_id":"id-1"}']
        with self.assertRaises(manual.Pending):
            manual.main(["archive"])
        self.send.side_effect = self.fake
        manual.main(["archive"])
        self.assertEqual(len(self.posts), 1)

    def test_stale_quote(self):
        manual.main(["upload"])
        with patch("manual.monotonic", side_effect=[0, 121]):
            with self.assertRaises(ValueError):
                manual.main(["train"])
        self.assertFalse(self.posts)

    def test_signing_failure_before_post(self):
        manual.main(["upload"])
        self.send.reset_mock()
        with patch("transfer.Storage.signed", side_effect=ValueError("SENSITIVE")):
            with self.assertRaises(ValueError):
                manual.main(["train"])
        self.assertTrue(manual.Ledger.path("train.intent").exists())
        self.send.assert_not_called()
        self.assertEqual(transfer.progress.get().packet(), ["failure", "prepare", "전송 전", 0])

    def test_second_reuse(self):
        path = self.stored()
        path.write_text(path.read_text() + "FAL_KEY=dummy\n")
        manual.main(["upload"])
        self.send.side_effect = TimeoutError
        with self.assertRaises(TimeoutError):
            manual.main(["train"])
        self.send.side_effect = self.fake
        with patch("admin.existing", wraps=admin.existing) as read, patch("admin.confirm_target") as target:
            manual.main(["train", "--reuse-key", "--second-attempt"])
            read.assert_called_once_with("r2", "fal")
            target.assert_called_once_with("train", manual.digest(b"a"*32 + b"/test"), manual=True)
        self.assertEqual(len(self.posts), 1)
        payload = self.posts[0][1]
        self.assertEqual(set(payload), {"image_data_url", "steps", "output_lora_format", "enable_safety_checker"})
        self.assertIs(payload["enable_safety_checker"], True)
        self.assertEqual(payload["output_lora_format"], "fal")
        self.assertEqual(payload["steps"], 1000)

    def test_second(self):
        second = ["train", "--second-attempt"]
        for other in ("upload", "archive", "generate", "preview", "train"):
            with self.assertRaises(ValueError):
                manual.main([other, "--second-attempt"])
        manual.main(["upload"])
        self.send.side_effect = TimeoutError
        with self.assertRaises(TimeoutError):
            manual.main(["train"])
        ledger = manual.Ledger()
        first = ledger.path("train.intent").read_bytes()
        self.send.side_effect = self.fake
        with patch("builtins.input", return_value="") as prompt, self.assertRaises(ValueError):
            manual.main(second)
        self.assertIn("요청 0건", prompt.call_args.args[0])
        with patch("admin.confirm_target") as target:
            self.price = "6.41"
            with self.assertRaises(ValueError):
                manual.main(second)
            self.price = "6.40"
            with patch("manual.monotonic", side_effect=[0, 121]), self.assertRaises(ValueError):
                manual.main(second)
            self.assertFalse(self.posts)
            manual.main(second)
            self.assertEqual(target.call_count, 3)
        self.assertEqual(ledger.path("train.intent").read_bytes(), first)
        self.assertEqual(ledger.read("train.second.intent")["first_sha256"], manual.digest(first))
        self.assertEqual(ledger.read("train.receipt"), "id-1")
        manual.main(["archive"])
        with self.assertRaises(ValueError):
            manual.main(second)
        self.assertEqual(len(self.posts), 1)

    def failed_twice(self):
        manual.main(["upload"])
        self.send.side_effect = TimeoutError
        with patch("admin.confirm_target"):
            for args in (["train"], ["train", "--second-attempt"]):
                with self.assertRaises(TimeoutError):
                    manual.main(args)
        for args in (["train"], ["train", "--second-attempt"]):
            with self.assertRaises(ValueError):
                manual.main(args)
        self.assertEqual(self.send.call_count, 4)

    def failed_three(self):
        self.enterContext(patch("admin.confirm_target"))
        self.failed_twice()
        with self.assertRaises(TimeoutError):
            manual.main(["train", "--third-attempt"])
        return manual.v2_slot()

    def rescue_fixture(self):
        manual.main(["upload"])
        ledger = manual.Ledger()
        ledger.record("train-v2.receipt", "id-1")
        parent = Path(self.enterContext(tempfile.TemporaryDirectory()))
        root = parent / "rescue"
        root.mkdir(mode=0o700)
        self.enterContext(patch.object(manual, "RESCUE", root))
        self.enterContext(patch("admin.confirm_target"))
        record = dict(receipt_sha256=manual.digest(ledger.path("train-v2.receipt").read_bytes()))
        model = self.fake("GET", "/model", {}, None, 1000)
        for name, data in (("model.safetensors", model), ("config.json", b'{"steps":1000,"nested":["https://example.invalid/?X-Amz-Signature=SECRET"]}')):
            admin.save(root / name, data)
            record[name] = dict(size=len(data), sha256=manual.digest(data))
        admin.save(root / "verified.json", json.dumps(record).encode())
        self.send.reset_mock()
        return root

    def test_rescue_archive_once(self):
        root = self.rescue_fixture()
        with patch("admin.existing", side_effect=AssertionError), patch(
                "getpass.getpass", side_effect=lambda p: self.secret(p) if p.startswith("R2_") else self.fail()):
            manual.main(["archive", "--rescue"])
        self.assertEqual([c.args[0] for c in self.send.call_args_list], ["PUT", "GET"] * 3)
        self.assertTrue(all(".r2.cloudflarestorage.com/" in c.args[1] for c in self.send.call_args_list))
        self.assertEqual(self.send.call_args_list[0].args[3], (root / "model.safetensors").read_bytes())
        config = self.send.call_args_list[2].args[3]
        self.assertEqual(json.loads(config), {"steps": 1000, "nested": ["[redacted]"]})
        self.assertIn(b"SECRET", (root / "config.json").read_bytes())
        self.assertNotIn(b"SECRET", repr(self.send.call_args_list).encode())
        self.assertEqual(json.loads(self.send.call_args_list[4].args[3])["config"], manual.digest(config))
        self.assertNotIn(b"id-1", self.send.call_args_list[4].args[3])
        self.assertEqual(manual.Ledger().read("archive.receipt"), manual.Ledger().read("archive.intent"))
        for args in (["archive"], ["archive", "--rescue"]):
            with self.assertRaises(ValueError):
                manual.main(args)
        self.assertEqual(self.send.call_count, 6)

    def test_rescue_rejects_changes_before_put(self):
        root = self.rescue_fixture()
        for name in ("model.safetensors", "config.json"):
            path = root / name
            original = path.read_bytes()
            path.write_bytes(b"x" * len(original))
            with self.assertRaises((ValueError, ConnectionError)):
                manual.main(["archive", "--rescue"])
            path.write_bytes(original)
        with patch.object(manual, "digest", return_value="0"*64), self.assertRaises(ValueError):
            manual.main(["archive", "--rescue"])
        self.assertFalse(manual.Ledger.path("archive.intent").exists())
        self.send.assert_not_called()

    def test_rescue_lost_put_blocks_both_paths(self):
        self.rescue_fixture()
        self.send.side_effect = TimeoutError
        with self.assertRaises((TimeoutError, ConnectionError, ValueError)):
            manual.main(["archive", "--rescue"])
        self.assertTrue(manual.Ledger.path("archive.intent").exists())
        self.assertFalse(manual.Ledger.path("archive.receipt").exists())
        for args in (["archive"], ["archive", "--rescue"]):
            with self.assertRaises(ValueError):
                manual.main(args)
        self.send.assert_called_once()

    def rescue_reuse(self, args):
        root = self.rescue_fixture()
        path = self.stored()
        path.write_text(path.read_text() + "FAL_KEY=stored-fal\n")
        prompts = []

        def answer(prompt):
            prompts.append(prompt)
            return self.answer(prompt)

        values = []
        serve = manual.serve
        with (patch("admin.existing", wraps=admin.existing) as read,
              patch("admin.environment", side_effect=AssertionError),
              patch("getpass.getpass", side_effect=AssertionError),
              patch("builtins.input", side_effect=answer),
              patch("manual.serve", side_effect=lambda *a: values.append(a[4]) or serve(*a))):
            manual.main(args)
        read.assert_called_once_with("r2")
        self.assertEqual(set(values[0]), set(admin.FIELDS["r2"]))
        self.assertNotIn("stored-fal", repr(self.send.call_args_list))
        self.assertIn("Approve reading stored r2 credentials once for archive?", prompts[0])
        self.assertEqual(sum("credentials" in p for p in prompts), 1)
        admin.confirm_target.assert_called_once_with(
            "archive", manual.digest(b"a"*32 + b"/test"), manual=True)
        self.assertEqual([c.args[0] for c in self.send.call_args_list], ["PUT", "GET"] * 3)
        self.assertEqual(self.send.call_args_list[0].args[3], (root / "model.safetensors").read_bytes())
        self.assertEqual(manual.Ledger().read("archive.receipt"), manual.Ledger().read("archive.intent"))
        with patch("admin.existing") as read:
            for again in (["archive"], ["archive", "--rescue"], ["archive", "--reuse-key"],
                          ["archive", "--rescue", "--reuse-key"], ["archive", "--reuse-key", "--rescue"]):
                with self.assertRaises(ValueError):
                    manual.main(again)
            read.assert_not_called()
        self.assertEqual(self.send.call_count, 6)

    def test_rescue_reuse_key(self):
        self.rescue_reuse(["archive", "--rescue", "--reuse-key"])

    def test_rescue_reuse_key_reversed(self):
        self.rescue_reuse(["archive", "--reuse-key", "--rescue"])

    def test_rescue_reuse_denied_before_read(self):
        self.rescue_fixture()
        self.stored()
        manual.subprocess.Popen.reset_mock()
        with (patch("admin.existing") as read, patch("builtins.input", return_value=""),
              self.assertRaises(ValueError)):
            manual.main(["archive", "--rescue", "--reuse-key"])
        read.assert_not_called()
        admin.confirm_target.assert_not_called()
        self.assertFalse(manual.Ledger.path("archive.intent").exists())
        manual.subprocess.Popen.assert_not_called()

    def test_rescue_reuse_lost_put_blocks_retry(self):
        self.rescue_fixture()
        self.stored()
        self.send.side_effect = TimeoutError
        with self.assertRaises((TimeoutError, ConnectionError, ValueError)):
            manual.main(["archive", "--reuse-key", "--rescue"])
        self.assertTrue(manual.Ledger.path("archive.intent").exists())
        self.assertFalse(manual.Ledger.path("archive.receipt").exists())
        with patch("admin.existing") as read, patch("getpass.getpass") as secret:
            for args in (["archive"], ["archive", "--rescue"], ["archive", "--reuse-key"],
                         ["archive", "--rescue", "--reuse-key"]):
                with self.assertRaises(ValueError):
                    manual.main(args)
            read.assert_not_called()
            secret.assert_not_called()
        self.send.assert_called_once()

    def test_rescue_rejects_mixing(self):
        with patch("manual.launch") as launch:
            for args in (["--rescue", "archive"], ["--rescue", "archive", "--reuse-key"],
                         ["--reuse-key", "archive", "--rescue"], ["--rescue"],
                         ["archive", "--rescue", "--rescue"], ["archive", "--rescue", "--reuse-key", "--reuse-key"],
                         ["archive", "--rescue", "--reuse-key", "--second-attempt"],
                         ["archive", "--rescue", "--generation-approved"],
                         ["archive", "--rescue", "--free-confirmed"],
                         ["upload", "--rescue"], ["upload", "--rescue", "--reuse-key"],
                         ["train", "--rescue", "--reuse-key"], ["train", "--second-attempt", "--rescue"],
                         ["train-v2", "--rescue"], ["generate", "--rescue"], ["preview", "--rescue"],
                         ["generate", "--generation-approved", "--rescue"]):
                with self.assertRaises(ValueError, msg=args):
                    manual.main(args)
            launch.assert_not_called()
        with self.assertRaises(ValueError):
            manual.operator("upload", reuse=True, rescue=True)
        with self.assertRaises(ValueError):
            manual.operator("archive", attempt=2, rescue=True)

    def queued_once(self):
        # The first status GET goes through the real exchange as HTTP 202 IN_QUEUE.
        calls = []

        def send(method, url, headers, body, limit):
            if url.endswith("/flux-2/requests/id-1/status") and not calls:
                calls.append(url)
                with patch("http.client.HTTPSConnection") as client:
                    reply = client.return_value.getresponse.return_value
                    reply.status = 202
                    reply.headers.get_all.return_value = []
                    reply.read.return_value = b'{"status":"IN_QUEUE","request_id":"id-1"}'
                    return exchange(method, url, headers, body, limit)
            return self.fake(method, url, headers, body, limit)
        return send

    def generated(self, *, reuse=False, prepared=False):
        flag = ["--reuse-key"] if reuse else []
        if not prepared:
            self.prepare()
        manual.main(["archive", "--rescue", *flag])
        manual.main(["generate", *flag, "--generation-approved"])
        self.send.reset_mock()

    def prepare(self):
        self.rescue_fixture()
        self.stored().write_text("".join(f"{n}={self.secret(n)}\n" for n in admin.FIELDS["r2"])
                                 + "FAL_KEY=stored-fal\n")
        self.approved = True

    def test_rescue_generate_preview_flow(self):
        self.prepare()
        self.text = chunk(b"tEXt", b"parameters\x00https://example.invalid/?X-Amz-Signature=SECRET")
        self.image = self.image[:33] + chunk(b"sRGB", b"\x00") + self.text + self.image[33:]
        with patch("admin.existing", wraps=admin.existing) as read, \
                patch("admin.environment", side_effect=AssertionError):
            self.generated(reuse=True, prepared=True)
            self.assertEqual(len(self.posts), 1)
            url, payload = self.posts[0]
            self.assertEqual(url, "https://queue.fal.run/fal-ai/flux-2/lora")
            self.assertEqual((payload["num_inference_steps"], payload["seed"], payload["num_images"]),
                             (28, manual.SEED, 1))
            self.assertNotIn("stored-fal", json.dumps(payload))
            intent = manual.Ledger().read("generate.intent")
            self.assertEqual((intent["usd"], intent["steps"], intent["seed"], intent["attempts"]),
                             ("0.022", 28, manual.SEED, 1))
            self.assertEqual(intent["weights"], manual.Ledger().read("archive.receipt")["weights"])
            self.send.side_effect = self.queued_once()
            with self.assertRaises(manual.Pending):
                manual.main(["preview", "--reuse-key"])
            self.assertEqual(len(self.send.call_args_list), 1)
            self.assertFalse(manual.Ledger.path("preview.raw").exists())
            manual.main(["preview", "--reuse-key"])
            self.assertEqual(read.call_args_list, [call("r2"), call("r2", "fal"),
                                                   call("r2", "fal"), call("r2", "fal")])
        self.assertEqual(admin.confirm_target.call_count, 4)
        raw = self.previews / "first.raw"
        self.assertEqual(raw.read_bytes(), self.image)
        self.assertEqual((raw.stat().st_mode & 0o777, self.previews.stat().st_mode & 0o777), (0o600, 0o700))
        self.assertEqual(manual.Ledger().read("preview.raw"),
                         dict(sha256=manual.digest(self.image), size=len(self.image)))
        stored = next(v for k, v in self.objects.items() if k.endswith("preview/first.png"))
        self.assertEqual(stored, self.image.replace(self.text, b""))
        self.assertEqual(manual.Ledger().read("preview.receipt"),
                         dict(raw=manual.digest(self.image), stored=manual.digest(stored)))
        self.assertEqual(sum(c.args[1].endswith("fal.media/img") for c in self.send.call_args_list), 1)
        count = self.send.call_count
        with patch("admin.existing") as read:
            for args in (["generate", "--generation-approved"], ["generate", "--generation-approved", "--reuse-key"],
                         ["preview"], ["preview", "--reuse-key"]):
                with self.assertRaises(ValueError, msg=args):
                    manual.main(args)
            read.assert_not_called()
        self.assertEqual((len(self.posts), self.send.call_count), (1, count))

    def test_signed_url_never_recorded(self):
        # The 15-minute signed LoRA URL may reach only the fal POST body.
        self.prepare()
        manual.main(["archive", "--rescue"])
        packets, printed, records = [], [], []
        receive = manual.receive
        self.addCleanup(logging.disable, logging.NOTSET)
        handler = logging.Handler(logging.DEBUG)
        handler.emit = lambda record: records.append(record.getMessage())
        root = logging.getLogger()
        self.addCleanup(root.setLevel, root.level)
        root.setLevel(logging.DEBUG)
        root.addHandler(handler)
        self.addCleanup(root.removeHandler, handler)

        def recorded(peer):
            packet = receive(peer)
            packets.append(json.dumps(packet))
            return packet

        def failing(method, url, headers, body, limit):
            if method == "POST":
                self.posts.append((url, json.loads(body)))
                state = transfer.progress.get()
                state.set("http", "전송됨", 403)
                raise ValueError(json.loads(body)["loras"][0]["path"])
            return self.fake(method, url, headers, body, limit)

        for send in (self.fake, failing):
            with self.subTest(send=send.__name__):
                for name in ("generate.intent", "generate.receipt"):
                    if manual.Ledger.path(name).exists():
                        manual.Ledger.path(name).unlink()
                self.send.side_effect = send
                logging.disable(logging.NOTSET)
                with patch("manual.receive", recorded), patch("builtins.print", side_effect=printed.append):
                    try:
                        manual.main(["generate", "--generation-approved"])
                    except ValueError:
                        with patch("os.geteuid", return_value=0):
                            manual.failure()
                url = self.posts[-1][1]["loras"][0]["path"]
                self.assertIn("X-Amz-Expires=900", url)
                signature = url.split("X-Amz-Signature=")[1]
                self.assertGreater(len(signature), 32)
                stored = [path.read_bytes() for folder in (manual.Ledger.path("generate.intent").parent,
                                                           self.previews.parent)
                          for path in folder.rglob("*") if path.is_file()]
                for blob in (*stored, *self.objects.values()):
                    self.assertNotIn(signature.encode(), blob)
                    self.assertNotIn(b"X-Amz-Signature", blob)
                for text in (*packets, *map(str, printed), *records):
                    self.assertNotIn(signature, text)
                    self.assertNotIn("X-Amz-", text)
        self.assertTrue(any("FAIL" in str(line) for line in printed))
        self.assertEqual(len(self.posts), 2)
        self.assertFalse(records)

    def test_generate_intent_must_match_exactly(self):
        self.prepare()
        manual.main(["archive", "--rescue"])
        record = manual.RemoteLedger.record
        for forge in (lambda v: [[k, x] for k, x in v.items()][:1] + [["usd", "9"]] + [[k, x] for k, x in v.items()],
                      lambda v: dict(v, usd=" " + v["usd"]), lambda v: dict(v, usd="2.2E-2"),
                      lambda v: dict(v, seed=1), lambda v: dict(v, extra=1)):
            def forged(ledger, name, value, forge=forge):
                return record(ledger, name, forge(value) if name == "generate.intent" else value)
            with self.subTest(), patch("manual.RemoteLedger.record", forged), self.assertRaises(ValueError):
                manual.main(["generate", "--generation-approved"])
            self.assertFalse(manual.Ledger.path("generate.intent").exists())
        self.assertFalse(self.posts)
        manual.main(["generate", "--generation-approved"])
        self.assertEqual(manual.Ledger().read("generate.intent")["usd"], "0.022")
        self.assertEqual(len(self.posts), 1)

    def test_generate_price_and_timeout(self):
        self.rescue_fixture()
        manual.main(["archive", "--rescue"])
        self.approved = True
        for price in ("0.031", "0.0300001", "1", "0", "", "0.03 ", "nan"):
            self.image_price = price
            with self.assertRaises(ValueError, msg=price):
                manual.main(["generate", "--generation-approved"])
        self.image_price = "0.022"
        with patch("builtins.input", side_effect=lambda m: "" if "submit now" in m else self.answer(m)):
            with self.assertRaises(ValueError):
                manual.main(["generate", "--generation-approved"])
        with patch("manual.monotonic", side_effect=[0, 121]), self.assertRaises(ValueError):
            manual.main(["generate", "--generation-approved"])
        self.assertFalse(manual.Ledger.path("generate.intent").exists())
        with patch("manual.monotonic", side_effect=[0, 120, 121]), self.assertRaises(ValueError):
            manual.main(["generate", "--generation-approved"])
        self.assertTrue(manual.Ledger.path("generate.intent").exists())
        with self.assertRaises(ValueError):
            manual.main(["generate", "--generation-approved"])
        self.assertFalse(self.posts)
        self.assertEqual([c.args[0] for c in self.send.call_args_list], ["PUT", "GET"] * 3)

    def test_generate_lost_response_no_retry(self):
        self.rescue_fixture()
        manual.main(["archive", "--rescue"])
        self.approved = True
        self.send.reset_mock()
        self.send.side_effect = TimeoutError
        with self.assertRaises(TimeoutError):
            manual.main(["generate", "--generation-approved"])
        self.send.side_effect = self.fake
        for args in (["generate", "--generation-approved"], ["preview"]):
            with self.assertRaises((ValueError, FileNotFoundError)):
                manual.main(args)
        self.send.assert_called_once()

    def test_preview_keeps_original_on_format_failure(self):
        self.generated()
        self.image = self.image[:-12] + chunk(b"zzZz", b"unknown") + self.image[-12:]
        with self.assertRaises(ValueError):
            manual.main(["preview"])
        self.assertEqual((self.previews / "first.raw").read_bytes(), self.image)
        self.assertEqual(manual.Ledger().read("preview.raw")["sha256"], manual.digest(self.image))
        self.assertFalse(manual.Ledger.path("preview.intent").exists())
        self.assertFalse(any(k.endswith("preview/first.png") for k in self.objects))
        self.send.reset_mock()
        with self.assertRaises(ValueError):
            manual.main(["preview"])
        self.send.assert_not_called()
        self.assertEqual((self.previews / "first.raw").read_bytes(), self.image)

    def kept_with_provenance(self):
        # The provider PNG carries C2PA provenance, which the earlier preview rejected.
        self.prepare()
        self.cabx = chunk(b"caBX", b"\x00\x00\x00\x10jumbopaque")
        self.image = self.image[:33] + self.cabx + self.image[33:]
        with patch("training.OPAQUE", set()):
            self.generated(reuse=True, prepared=True)
            with self.assertRaises(ValueError):
                manual.main(["preview", "--reuse-key"])
        self.assertTrue(manual.Ledger.path("preview.raw").exists())
        self.assertFalse(manual.Ledger.path("preview.intent").exists())
        self.assertFalse(any(k.endswith("preview/first.png") for k in self.objects))
        self.send.reset_mock()
        admin.confirm_target.reset_mock()
        return self.previews / "first.raw"

    def test_local_preview_stores_kept_original(self):
        raw = self.kept_with_provenance()
        posts = len(self.posts)
        with patch("admin.existing", wraps=admin.existing) as read, \
                patch("admin.environment", side_effect=AssertionError):
            manual.main(["preview", "--reuse-key", "--local"])
        read.assert_called_once_with("r2")
        admin.confirm_target.assert_called_once()
        self.assertEqual(len(self.posts), posts)
        # Only the R2 PUT and read-back: no fal status, result or media request.
        self.assertFalse(any("fal" in str(c.args[1]) for c in self.send.call_args_list))
        stored = next(v for k, v in self.objects.items() if k.endswith("preview/first.png"))
        self.assertEqual(stored, self.image)
        self.assertIn(self.cabx, stored)
        self.assertEqual(raw.read_bytes(), self.image)
        self.assertEqual(manual.Ledger().read("preview.receipt"),
                         dict(raw=manual.digest(self.image), stored=manual.digest(stored)))
        self.assertEqual(manual.Ledger().read("preview.intent"), manual.Ledger().read("preview.receipt"))
        count = self.send.call_count
        with patch("admin.existing") as read:
            for args in (["preview", "--local"], ["preview", "--local", "--reuse-key"],
                         ["preview"], ["preview", "--reuse-key"]):
                with self.assertRaises(ValueError, msg=args):
                    manual.main(args)
            read.assert_not_called()
        self.assertEqual(self.send.call_count, count)

    def test_local_preview_manual_keys(self):
        self.kept_with_provenance()
        with patch("admin.existing", side_effect=AssertionError):
            manual.main(["preview", "--local"])
        self.assertTrue(manual.Ledger.path("preview.receipt").exists())

    def test_local_preview_rejects_changed_original(self):
        raw = self.kept_with_provenance()
        original = raw.read_bytes()
        changed = original[:-13] + bytes([original[-13] ^ 1]) + original[-12:]
        raw.chmod(0o600)
        with open(raw, "r+b") as file:
            file.write(changed)
        manual.subprocess.Popen.reset_mock()
        with self.assertRaises(ValueError):
            manual.main(["preview", "--local"])
        manual.subprocess.Popen.assert_not_called()
        self.send.assert_not_called()
        self.assertFalse(manual.Ledger.path("preview.intent").exists())
        self.assertFalse(any(k.endswith("preview/first.png") for k in self.objects))
        # A different size is refused as well, still before any worker starts.
        raw.write_bytes(original + b"x")
        with self.assertRaises(ValueError):
            manual.main(["preview", "--local"])
        manual.subprocess.Popen.assert_not_called()

    def test_local_preview_worker_rejects_mismatch(self):
        self.kept_with_provenance()
        record = manual.Run.preview_local

        def tampered(run, image, expected):
            return record(run, image[:-1] + b"x", expected)

        with patch("manual.Run.preview_local", tampered), self.assertRaises(ValueError):
            manual.main(["preview", "--local"])
        self.send.assert_not_called()
        self.assertFalse(manual.Ledger.path("preview.intent").exists())

    def test_local_preview_run_checks_hash_first(self):
        storage, ledger = MagicMock(), MagicMock()
        ledger.read.side_effect = lambda name: (dict(hashes=["0"*64]*3, target=storage.scope)
                                               if name == "upload.receipt" else "id-1")
        run = manual.Run(storage, MagicMock(), ledger, None)
        expected = dict(sha256=manual.digest(self.image), size=len(self.image))
        # A valid PNG that differs from the kept record is still refused.
        for wrong in (dict(expected, sha256="0"*64), dict(expected, size=len(self.image) + 1)):
            with self.assertRaises(ValueError):
                run.preview_local(self.image, wrong)
        with self.assertRaises(ValueError):
            run.preview_local(b"", expected)
        ledger.record.assert_not_called()
        storage.store.assert_not_called()
        run.queue.assert_not_called()
        run.preview_local(self.image, expected)
        storage.store.assert_called_once_with("preview/first.png", self.image)

    def test_local_preview_requirements(self):
        self.prepare()
        manual.main(["archive", "--rescue"])
        manual.subprocess.Popen.reset_mock()
        # No kept original yet: refused before keys or worker.
        with patch("admin.existing", side_effect=AssertionError), \
                patch("getpass.getpass", side_effect=AssertionError), \
                self.assertRaises((ValueError, FileNotFoundError)):
            manual.main(["preview", "--local"])
        manual.subprocess.Popen.assert_not_called()
        for args in (["preview", "--local", "--local"], ["--local", "preview"],
                     ["archive", "--local"], ["generate", "--generation-approved", "--local"],
                     ["preview", "--local", "--rescue"], ["upload", "--local"],
                     ["preview", "--local", "--reuse-key", "--reuse-key"]):
            with self.subTest(args=args), self.assertRaises(ValueError):
                manual.main(args)
        manual.subprocess.Popen.assert_not_called()

    def test_local_preview_lost_put_blocks_retry(self):
        self.kept_with_provenance()
        self.send.side_effect = TimeoutError
        with self.assertRaises(TimeoutError):
            manual.main(["preview", "--local"])
        self.assertTrue(manual.Ledger.path("preview.intent").exists())
        self.send.reset_mock()
        for args in (["preview", "--local"], ["preview"]):
            with self.assertRaises(ValueError):
                manual.main(args)
        self.send.assert_not_called()

    def test_preview_rejects_unsealed_original(self):
        self.generated()

        def unsealed(ledger, data):
            with tempfile.TemporaryFile() as file:
                file.write(data)
                file.flush()
                packet = json.dumps(["raw", manual.digest(data), len(data)]).encode()
                socket.send_fds(ledger.peer, [packet], [file.fileno()])
            manual.receive(ledger.peer)

        with patch("manual.RemoteLedger.keep", unsealed), self.assertRaises((ValueError, OSError)):
            manual.main(["preview"])
        self.assertFalse(manual.Ledger.path("preview.raw").exists())
        self.assertFalse((self.previews / "first.raw").exists())

    def test_preview_intent_schema(self):
        self.generated()
        record = manual.RemoteLedger.record
        for bad in (dict(raw=manual.digest(self.image)), "x",
                    dict(raw=manual.digest(self.image), stored="not-a-hash"),
                    dict(raw=manual.digest(self.image), stored="0"*64, extra="1")):
            def forged(ledger, name, value, bad=bad):
                return record(ledger, name, bad if name == "preview.intent" else value)
            with self.subTest(bad=bad), patch("manual.RemoteLedger.record", forged), \
                    self.assertRaises((ValueError, TypeError)):
                manual.main(["preview"])
            self.assertFalse(manual.Ledger.path("preview.intent").exists())
            self.assertTrue(manual.Ledger.path("preview.raw").exists())
            # Test-only reset so each forged intent reaches the administrator check.
            manual.Ledger.path("preview.raw").unlink()
            (self.previews / "first.raw").unlink()
        self.assertFalse(any(k.endswith("preview/first.png") for k in self.objects))

    def test_generate_requires_private_preview_folder(self):
        self.rescue_fixture()
        manual.main(["archive", "--rescue"])
        self.approved = True
        self.previews.parent.chmod(0o755)
        manual.subprocess.Popen.reset_mock()
        with self.assertRaises(RuntimeError):
            manual.main(["generate", "--generation-approved"])
        manual.subprocess.Popen.assert_not_called()
        self.previews.parent.chmod(0o700)
        self.previews.mkdir(mode=0o700)
        admin.save(self.previews / "first.raw", b"old")
        with self.assertRaises(ValueError):
            manual.main(["generate", "--generation-approved"])
        manual.subprocess.Popen.assert_not_called()
        self.assertFalse(self.posts)

    def test_v2_archive(self):
        prior = self.failed_three()
        self.send.side_effect = self.fake
        manual.main(["train-v2"])
        ledger = manual.Ledger()
        record = ledger.read("train-v2.intent")
        for index, field in enumerate(("first_sha256", "second_sha256", "third_sha256")):
            self.assertEqual(record[field], manual.digest(prior[index]))
            self.assertEqual(ledger.path(manual.TRAIN_INTENTS[index]).read_bytes(), prior[index])
        self.assertEqual(record["attempts"], 1)
        self.assertEqual(ledger.read("train-v2.receipt"), "id-1")
        self.assertEqual(len(self.posts), 1)
        url, payload = self.posts[0]
        self.assertEqual(url, "https://queue.fal.run/fal-ai/flux-2-trainer-v2")
        self.assertEqual(payload["steps"], 1000)
        self.assertEqual(payload["output_lora_format"], "fal")
        manual.main(["archive"])
        self.assertTrue(ledger.read("archive.receipt")["weights"])
        with self.assertRaises(ValueError):
            manual.main(["train-v2", "--reuse-key"])

    def test_v2_guards(self):
        prior = self.failed_three()
        for denied in ("요청 0건", "별도 유료", "submit now"):
            with patch("builtins.input", side_effect=lambda msg: "" if denied in msg else self.answer(msg)):
                with self.assertRaises(ValueError):
                    manual.main(["train-v2"])
        self.price = "6.41"
        with self.assertRaises(ValueError):
            manual.main(["train-v2"])
        self.price = "6.40"
        with patch("manual.v2_slot", side_effect=[prior, prior[:-1]]), self.assertRaises(ValueError):
            manual.main(["train-v2"])
        with patch("manual.monotonic", side_effect=[0, 1, 121]), self.assertRaises(ValueError):
            manual.main(["train-v2"])
        self.assertTrue(manual.Ledger.path("train-v2.intent").exists())
        with self.assertRaises(ValueError):
            manual.main(["train-v2"])
        self.assertEqual(self.send.call_count, 5)

    def test_v2_timeout_consumes_slot(self):
        self.failed_three()
        with self.assertRaises(TimeoutError):
            manual.main(["train-v2"])
        with self.assertRaises(ValueError):
            manual.main(["train-v2"])
        self.assertEqual(self.send.call_count, 6)

    def test_second_exhausted(self):
        self.failed_twice()

    def test_final_attempt(self):
        third = ["train", "--third-attempt"]
        ledger = manual.Ledger()
        with patch("admin.confirm_target"):
            self.failed_twice()
            prior = [ledger.path(name).read_bytes() for name in manual.TRAIN_INTENTS[:2]]
            for denied in ("요청 0건", "원인 해결", "별도 유료", "submit now"):
                with patch("builtins.input", side_effect=lambda msg: "" if denied in msg else self.answer(msg)):
                    with self.assertRaises(ValueError):
                        manual.main(third)
            self.price = "6.41"
            with self.assertRaises(ValueError):
                manual.main(third)
            self.price = "6.40"
            with patch("manual.monotonic", side_effect=[0, 121]), self.assertRaises(ValueError):
                manual.main(third)
            self.assertEqual(self.send.call_count, 4)
            with self.assertRaises(TimeoutError):
                manual.main(third)
            final = ledger.read("train.third.intent")
            self.assertEqual(final["attempts"], 3)
            for i, field in enumerate(("first_sha256", "second_sha256")):
                self.assertEqual(final[field], manual.digest(prior[i]))
                self.assertEqual(ledger.path(manual.TRAIN_INTENTS[i]).read_bytes(), prior[i])
            for args in (["train"], ["train", "--second-attempt"], third, third + ["--reuse-key"],
                         third + ["--second-attempt"], ["train", "--fourth-attempt"]):
                with self.assertRaises(ValueError):
                    manual.main(args)
            self.assertEqual(self.send.call_count, 5)

    def test_third_last_checks(self):
        self.failed_twice()
        third = ["train", "--third-attempt"]
        prior = manual.train_slot(3)
        with patch("admin.confirm_target"):
            changed = [prior[0], prior[1] + b" "]
            with patch("manual.train_slot", side_effect=[prior, changed]), self.assertRaises(ValueError):
                manual.main(third)
            self.assertFalse(manual.Ledger.path("train.third.intent").exists())
            with patch("manual.monotonic", side_effect=[0, 120, 121]), self.assertRaises(ValueError):
                manual.main(third)
            self.assertTrue(manual.Ledger.path("train.third.intent").exists())
            with self.assertRaises(ValueError):
                manual.main(third)
            self.assertEqual(self.send.call_count, 4)

    def test_third_ledger_states(self):
        for mask in range(32):
            names = (*manual.TRAIN_INTENTS, "train.receipt", "train.accepted")
            present = {manual.Ledger.path(name) for i, name in enumerate(names) if mask & (1 << i)}
            with self.subTest(mask=mask), patch("os.path.lexists", side_effect=present.__contains__), \
                    patch("admin.read_record", return_value=b"x"):
                if mask == 3:
                    self.assertEqual(manual.train_slot(3), [b"x", b"x"])
                else:
                    with self.assertRaises(ValueError):
                        manual.train_slot(3)

    def test_third_chain(self):
        self.failed_twice()
        with patch("admin.confirm_target"):
            second = manual.Ledger.path("train.second.intent")
            good = second.read_bytes()
            second.write_bytes(json.dumps(dict(json.loads(good), first_sha256="0"*64)).encode())
            with self.assertRaises(ValueError):
                manual.main(["train", "--third-attempt"])
            second.write_bytes(good)
            self.send.side_effect = self.fake
            manual.main(["train", "--third-attempt"])
            self.assertEqual(manual.Ledger().read("train.receipt"), "id-1")
            self.assertEqual(len(self.posts), 1)

    def test_fal_rejection_tty(self):
        manual.main(["upload"])
        self.send.side_effect = exchange
        with patch("http.client.HTTPSConnection") as client:
            resp = client.return_value.getresponse.return_value
            resp.status = 403
            resp.headers = {"X-Fal-Error-Type": "SENSITIVE"}
            resp.read.return_value = b'{"detail":"Key SENSITIVE https://secret.invalid","account-123":"abc"}'
            with self.assertRaises(ValueError):
                manual.main(["train"])
            resp.read.assert_called_once_with(4096)
        with patch("builtins.print") as out:
            manual.failure()
            out.assert_not_called()
            with patch("os.geteuid", return_value=0):
                manual.failure()
                out.assert_called_once_with("FAIL 단계=train/1/POST 전송=전송됨 HTTP=403 원인=알 수 없는 사유(JSON)")

    def test_receipt_blocks_second(self):
        manual.main(["upload"])
        manual.main(["train"])
        with self.assertRaises(ValueError):
            manual.main(["train", "--second-attempt"])

    def test_accepted_without_receipt(self):
        manual.main(["upload"])
        self.send.side_effect = exchange
        with patch("http.client.HTTPSConnection") as client:
            resp = client.return_value.getresponse.return_value
            resp.status = 202
            resp.headers.get_all.return_value = []
            resp.read.return_value = b'{"secret":"SENSITIVE"}'
            with self.assertRaises(ValueError):
                manual.main(["train"])
        with patch("os.geteuid", return_value=0), patch("builtins.print") as out:
            manual.failure()
            out.assert_called_once_with("FAIL 단계=train/1/POST 전송=전송됨 HTTP=202 원인=접수 번호 없음 접수됐을 수 있음")
            with patch("sys.stdout.isatty", return_value=False):
                manual.failure()
            out.assert_called_once()
        self.assertTrue(manual.Ledger().read("train.accepted"))
        with self.assertRaises(ValueError):
            manual.main(["train", "--second-attempt"])


class Diagnostics(unittest.TestCase):
    def setUp(self):
        self.enterContext(patch("transfer.require_new_submission"))

    def test_fal_reasons(self):
        for body, reason in [
                (b'{"detail":"User is locked. Reason: Exhausted balance"}', "balance"),
                (b'{"type":"insufficient_scope"}', "scope"),
                (b'{"error":{"message":"No access to this endpoint: https://secret"}}', "endpoint"),
                (b'{"message":"Invalid API key SECRET"}', "auth"),
                (b'{"detail":[{"type":"validation_error","msg":"SECRET"}]}', "input"),
                (b'{"SECRET":"invalid api key"}', "unknown_json"),
                (b'<html>SECRET</html>', "unknown_text"),
                (b'{"unrelated":"invalid key' + b'x'*4096, "unknown_limit"),
                (b'x'*4096 + b'insufficient balance', "unknown_limit")]:
            with self.subTest(reason=reason):
                resp = MagicMock(status=403, headers={})
                resp.read.side_effect = lambda n: body[:n]
                self.assertEqual(transfer.fal_rejection(resp), reason)
                resp.read.assert_called_once_with(4096)
        resp = MagicMock(status=422, headers={})
        resp.read.return_value = b'{"detail":[{"msg":"invalid key in input"}]}'
        self.assertEqual(transfer.fal_rejection(resp), "input")
        resp = MagicMock(status=403, headers={"X-Fal-Error-Type": "account_locked"})
        resp.read.return_value = b""
        self.assertEqual(transfer.fal_rejection(resp), "balance")
        resp.read.side_effect = TimeoutError("SECRET")
        self.assertEqual(transfer.fal_rejection(resp), "unreadable")

    def test_wire(self):
        state = transfer.Progress()
        for reason in transfer.REASONS:
            state.set(reason, "전송됨", 400)
            self.assertEqual(state.packet(), ["failure", reason, "전송됨", 400])
        for args in [("secret", "불명", 0), ("http", "secret", 400),
                     *(("http", "불명", n) for n in (True, 400.0, "400", 99, 600))]:
            with self.assertRaises(ValueError):
                state.set(*args)

    def test_transport(self):
        for phase, code, reason, sent in [
            ("connect", 0, "connect", "전송 전"), ("request", 0, "timeout", "불명"),
            ("getresponse", 0, "transport", "전송됨"), ("", 422, "input", "전송됨"),
            ("", 202, "length", "전송됨"), ("", 204, "format", "전송됨"),
            ("", 201, "format", "전송됨")]:
            with self.subTest(phase=phase, code=code), patch("http.client.HTTPSConnection") as client:
                state = transfer.Progress()
                token = transfer.progress.set(state)
                self.addCleanup(transfer.progress.reset, token)
                conn = client.return_value
                if phase:
                    error = TimeoutError if phase == "request" else OSError
                    getattr(conn, phase).side_effect = error("SENSITIVE")
                resp = conn.getresponse.return_value
                resp.status = code
                resp.headers.get_all.return_value = ["9999999"] if code == 202 else []
                resp.read.return_value = b"SENSITIVE"
                with self.assertRaises((ValueError, OSError)):
                    transfer.Queue("SENSITIVE", lambda *_: True).call("SENSITIVE", {})
                self.assertEqual(state.packet(), ["failure", reason, sent, code])

    def test_status_get_codes(self):
        def response(code, status):
            reply = MagicMock(status=code)
            reply.headers.get_all.return_value = []
            reply.read.return_value = json.dumps(dict(status=status, request_id="id-1")).encode()
            return reply

        for code, status, expected in (
                (202, "IN_QUEUE", transfer.Pending), (202, "IN_PROGRESS", transfer.Pending),
                (202, "COMPLETED", ValueError), (200, "FAILED", ValueError),
                (200, "CANCELLED", ValueError), (200, "COMPLETED", None)):
            with self.subTest(code=code, status=status), patch("http.client.HTTPSConnection") as client:
                conn = client.return_value
                conn.getresponse.side_effect = [response(code, status), response(200, "output")]
                queue = transfer.Queue("dummy", lambda *_: True)
                if expected:
                    with self.assertRaises(expected) as caught:
                        queue.result(transfer.TRAIN_V2, "id-1")
                    self.assertIs(type(caught.exception), expected)
                else:
                    self.assertEqual(queue.result(transfer.TRAIN_V2, "id-1")["status"], "output")
                path = "/" + transfer.TRAIN_V2 + "/requests/id-1"
                self.assertEqual([c.args for c in conn.request.call_args_list],
                                 [("GET", path + "/status")] + ([] if expected else [("GET", path)]))

    def test_result_get_rejects_202(self):
        with patch("http.client.HTTPSConnection") as client:
            reply = client.return_value.getresponse.return_value
            reply.status = 202
            reply.headers.get_all.return_value = []
            reply.read.return_value = b'{"status":"IN_QUEUE","request_id":"status"}'
            for request_id in ("id-1", "status"):
                with self.subTest(request_id=request_id), self.assertRaises(ValueError):
                    transfer.Queue("dummy", lambda *_: True).call(transfer.TRAIN_V2 + "/requests/" + request_id)

    def test_queue_wire(self):
        # Real http.client framing and response parser, entirely over a socket pair.
        for code, body, length, reason in [
                (200, b'{"status":"IN_QUEUE","request_id":"id-1"}', None, None),
                (403, b"SENSITIVE", None, "unknown_text"), (200, b"{}", 10, "length"),
                (200, b"SENSITIVE", None, "format")]:
            with self.subTest(code=code, reason=reason):
                client, server = socket.socketpair()
                with client, server:
                    client.settimeout(2)
                    server.settimeout(2)
                    server.sendall(f"HTTP/1.1 {code} Test\r\nContent-Length: {length or len(body)}\r\n\r\n".encode() + body)
                    server.shutdown(socket.SHUT_WR)
                    state = transfer.Progress()
                    token = transfer.progress.set(state)
                    self.addCleanup(transfer.progress.reset, token)
                    queue = transfer.Queue("dummy", lambda *_: True)
                    with patch.object(http.client.HTTPSConnection, "connect", lambda conn: setattr(conn, "sock", client)):
                        if reason:
                            with self.assertRaises(ValueError):
                                queue.call(transfer.TRAIN, {"steps": 1000})
                            self.assertEqual(state.reason, reason)
                        else:
                            self.assertEqual(queue.call(transfer.TRAIN, {"steps": 1000})["request_id"], "id-1")
                    wire = server.makefile("rb")
                    with wire:
                        self.assertEqual(wire.readline(), b"POST /fal-ai/flux-2-trainer HTTP/1.1\r\n")
                        headers = http.client.parse_headers(wire)
                        self.assertEqual(headers["Host"], "queue.fal.run")
                        self.assertEqual(headers["Authorization"], "Key dummy")
                        self.assertEqual(headers["Content-Type"], "application/json")
                        self.assertEqual(headers["X-Fal-Request-Start-Timeout"], "600")
                        self.assertEqual(json.loads(wire.read(int(headers["Content-Length"]))), {"steps": 1000})
