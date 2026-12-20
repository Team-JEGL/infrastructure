"""All paths, identities, privileged operations and system commands are simulated."""
import contextlib
import hashlib
import io
import os
from pathlib import Path
from types import SimpleNamespace
import tempfile
import unittest
from unittest.mock import patch

import admin


class AdminTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.base = root / "ggill-check"
        self.system = root / "system"
        self.system.mkdir()
        self.run = root / "run"
        self.enterContext(patch.multiple(admin, BASE=self.base, SYSTEM=self.system, RUN=self.run))
        self.user = SimpleNamespace(pw_uid=987, pw_gid=986, pw_name="ggill",
                                    pw_shell="/usr/sbin/nologin")
        self.accounts = [self.user]
        self.enterContext(patch("pwd.getpwnam", return_value=self.user))
        self.enterContext(patch("pwd.getpwuid", return_value=self.user))
        self.enterContext(patch("pwd.getpwall", return_value=self.accounts))
        self.enterContext(patch("grp.getgrnam", return_value=SimpleNamespace(gr_gid=986)))
        self.enterContext(patch("os.getgrouplist", return_value=[986]))
        self.enterContext(patch("os.chown"))
        self.enterContext(patch.object(Path, "chmod"))
        self.enterContext(patch.object(admin, "run", side_effect=self.fake_command))
        self.enterContext(patch.object(admin, "ROOT", (os.getuid(), os.getgid())))
        self.addCleanup(os.umask, os.umask(0o022))  # Match the install entry point.
        self.fault = None

    def fake_command(self, *args):
        if args[:2] == ("systemctl", "show"):
            unit = args[-1]
            return {"LoadState": "loaded" if (self.system / unit).exists() else "not-found",
                    "ActiveState": "inactive", "FragmentPath": str(self.base / unit),
                    "UnitFileState": "linked", "DropInPaths": ""}[args[3]]
        if self.fault and self.fault in args:
            raise RuntimeError
        return ""

    def test_system_fragment_and_retry(self):
        original = admin.prop

        def show(unit, key):
            return str(self.system / unit) if key == "FragmentPath" else original(unit, key)

        with patch.object(admin, "prop", side_effect=show):
            self.fault = "daemon-reload"
            with self.assertRaises(RuntimeError):
                admin.install()
            stage = self.base.readlink()
            with patch.object(admin, "prop", return_value="active"), self.assertRaises(RuntimeError):
                admin.rollback()
            self.assertEqual(len(list(self.system.iterdir())), 3)
            with self.assertRaises(RuntimeError):
                admin.rollback()
            self.assertTrue(self.base.is_symlink())
            self.fault = None
            admin.rollback()
            self.assertTrue((stage / "state/ledger").is_dir())
            self.assertTrue((stage / ".installing").exists())
            admin.install()
            self.assertNotEqual(stage, self.base.readlink())
            self.assertFalse((self.base / ".installing").exists())

    def test_fragment_bound_to_direct_stage_link(self):
        admin.install()
        unit = admin.UNITS["fal"]
        dest = self.system / unit
        target = dest.readlink()
        alias = self.system / "alias"
        alias.symlink_to(target)
        original = admin.prop
        values = {"FragmentPath": str(target)}

        def show(name, key):
            return values[key] if key in values else original(name, key)

        with patch.object(admin, "prop", side_effect=show):
            admin.validate(unit)
            os.chmod(target, 0o666)
            with self.assertRaises(RuntimeError):
                admin.validate(unit)
            os.chmod(target, 0o644)
            for key, bad in (("FragmentPath", str(alias)), ("DropInPaths", "override"),
                             ("UnitFileState", "enabled"), ("LoadState", "error")):
                with patch.dict(values, {key: bad}), self.assertRaises(RuntimeError):
                    admin.validate(unit)
            values["FragmentPath"] = str(dest)
            dest.unlink()
            dest.symlink_to(alias)
            with self.assertRaises(RuntimeError):
                admin.validate(unit)
            dest.unlink()
            dest.write_bytes(target.read_bytes())
            with self.assertRaises(RuntimeError):
                admin.validate(unit)
            dest.unlink()
            dest.symlink_to(target)
            target.unlink()
            target.symlink_to(target.parent / admin.UNITS["r2"])
            with self.assertRaises(RuntimeError):
                admin.validate(unit)

    def test_identity_before_changes(self):
        self.assertEqual(admin.identity(), (987, 986))
        for field, value in (("pw_uid", 0), ("pw_gid", 0), ("pw_shell", "/bin/sh")):
            with patch.object(self.user, field, value), self.assertRaises(RuntimeError):
                admin.install()
        with patch("os.getgrouplist", return_value=[986, 0]), self.assertRaises(RuntimeError):
            admin.install()
        self.accounts.append(SimpleNamespace(pw_uid=987, pw_name="alias"))
        with self.assertRaises(RuntimeError):
            admin.install()
        self.assertFalse(self.base.exists())

    def test_failures_and_retry(self):
        for fault in ("venv", "install", "check", "verify", "daemon-reload"):
            self.fault = fault
            with self.assertRaises(RuntimeError):
                admin.install()
            stage = self.base.resolve()
            with self.assertRaises(RuntimeError):
                admin.install()
            self.fault = None
            admin.rollback()
            self.assertTrue(stage.is_dir())
            self.assertFalse(os.path.lexists(self.base))
            self.assertFalse(list(self.system.iterdir()))
        admin.install()
        with self.assertRaises(RuntimeError):
            admin.rollback()

    def test_copy_state_and_validation_failures(self):
        for target in ("shutil.copyfile", "admin.validate"):
            with patch(target, side_effect=OSError), self.assertRaises(OSError):
                admin.install()
            admin.rollback()
            self.assertFalse(os.path.lexists(self.base))
            self.assertFalse(list(self.system.iterdir()))

    def test_partial_links_and_existing_assets(self):
        original = admin.link
        for name in admin.UNITS.values():
            def fail(source, dest):
                if dest.name == name:
                    raise OSError
                original(source, dest)
            with patch.object(admin, "link", side_effect=fail), self.assertRaises(OSError):
                admin.install()
            admin.rollback()
        foreign = self.system / name
        foreign.write_text("existing")
        with self.assertRaises(RuntimeError):
            admin.install()
        self.assertEqual(foreign.read_text(), "existing")
        self.base.mkdir()
        with self.assertRaises(OSError):
            admin.rollback()
        self.assertTrue(self.base.is_dir())

    def test_rollback_refuses_replaced_link(self):
        self.fault = "daemon-reload"
        with self.assertRaises(RuntimeError):
            admin.install()
        dest = self.system / admin.UNITS["recover"]
        dest.unlink()
        dest.write_text("foreign")
        with self.assertRaises(RuntimeError):
            admin.rollback()
        self.assertEqual(dest.read_text(), "foreign")
        self.assertEqual(len(list(self.system.iterdir())), 3)

    def test_existing_fields(self):
        folder = self.run
        folder.mkdir(mode=0o700)
        path = folder / "env"
        path.touch(mode=0o600)
        self.enterContext(patch.object(admin, "CONFIG", folder))
        data = b"# ignored\nOTHER=unused\nFAL_KEY=test:only\n"
        path.write_bytes(data + b"".join(k.encode()+b"=test\n" for k in admin.FIELDS["r2"]))
        self.assertEqual(admin.existing("fal"), {"FAL_KEY": "test:only"})
        self.assertEqual(set(admin.existing("r2")), set(admin.FIELDS["r2"]))
        for bad in (b"", b"FAL_KEY=", b"FAL_KEY=$(id)", b"FAL_KEY=x\x00", b"FAL_KEY=x\r",
                    data+b"FAL_KEY=y", data+b"export FAL_KEY=y", data+b"X="+b"x"*4096,
                    data+b"X=abc\\", data+b"X='unterminated"):
            path.write_bytes(bad)
            with self.assertRaises(RuntimeError):
                admin.existing("fal")
        path.write_bytes(data)
        os.chmod(path, 0o644)
        with self.assertRaises(RuntimeError):
            admin.existing("fal")
        os.chmod(path, 0o600)
        os.link(path, folder / "alias")
        with self.assertRaises(RuntimeError):
            admin.existing("fal")
        path.unlink()
        path.symlink_to("alias")
        with self.assertRaises(OSError):
            admin.existing("fal")

    def test_reuse_requires_confirmation(self):
        admin.install()
        self.enterContext(patch("admin.confirm_target"))
        with (patch("sys.stdin.isatty", return_value=True) as tty,
              patch("admin.existing", return_value={"FAL_KEY": "synthetic"}) as read,
              patch("getpass.getpass", side_effect=AssertionError),
              patch("secrets.token_hex", return_value="code"),
              patch("builtins.input", return_value="wrong") as answer,
              patch("admin.state_directory"), patch("admin.authorize") as authorize):
            for kind in ("fal", "r2"):
                args = ["admin.py", kind, "--reuse-key"]
                with patch("sys.argv", args):
                    with self.assertRaises(RuntimeError):
                        admin.check(kind)
                    if kind == "r2":
                        args.append("--free-confirmed")
                    tty.return_value = False
                    with self.assertRaises(RuntimeError):
                        admin.check(kind)
                    tty.return_value = True
                    with self.assertRaises(RuntimeError):
                        admin.check(kind)
                    read.assert_not_called()
            authorize.assert_not_called()
            answer.return_value = "code"
            with patch("sys.argv", ["admin.py", "fal", "--reuse-key"]):
                admin.check("fal")
            read.assert_called_once_with("fal")
            self.assertFalse(self.run.exists())
            read.return_value = dict.fromkeys(admin.FIELDS["r2"], "synthetic")
            read.return_value["R2_ACCOUNT_ID"] = "a"*32

            def inspect(*args):
                target = self.run / "r2.env"
                self.assertEqual(target.stat().st_mode & 0o777, 0o600)
                self.assertEqual({line.partition("=")[0] for line in target.read_text().splitlines()},
                                 {*admin.FIELDS["r2"], "GGILL_SESSION"})
                self.assertNotIn("synthetic", args)
                raise RuntimeError

            os.umask(0o077)
            authorize.side_effect = inspect
            with (patch("sys.argv", ["admin.py", "r2", "--reuse-key", "--free-confirmed"]),
                  self.assertRaises(RuntimeError)):
                admin.check("r2")
            authorize.assert_called_once()
            read.assert_called_with("r2")
            self.assertFalse(self.run.exists())

    def test_target_requires_tty(self):
        with patch("admin.open", side_effect=OSError), self.assertRaises(OSError):
            admin.confirm_target("recover", "a"*64)
        with patch("admin.open", return_value=io.StringIO()), self.assertRaises(RuntimeError):
            admin.confirm_target("r2", "a"*64)

    def test_r2_snapshot_and_target_approval(self):
        admin.install()
        folder = self.run.parent / "config"
        folder.mkdir(mode=0o700)
        os.umask(0o077)
        path = folder / "env"
        self.enterContext(patch.object(admin, "CONFIG", folder))
        self.enterContext(patch("sys.stdin.isatty", return_value=True))
        self.enterContext(patch("admin.state_directory"))
        self.enterContext(patch("secrets.token_hex", side_effect=lambda n: "c"*(2*n)))
        self.enterContext(patch("builtins.input", return_value="c"*8))
        read = self.enterContext(patch("admin.existing", wraps=admin.existing))
        start = self.enterContext(patch("admin.authorize"))
        for command, account, bucket, approve in (
                ("r2", "a"*32, "private-one", True),
                ("r2", "b"*32, "private-one", False),
                ("recover", "a"*32, "private-two", False)):
            scope = hashlib.sha256(f"{account}/{bucket}".encode()).hexdigest()
            original = (f"R2_ACCOUNT_ID={account}\nR2_BUCKET={bucket}\n"
                        "R2_ACCESS_KEY_ID=test-access\nR2_SECRET_ACCESS_KEY=test-secret\n")
            path.write_text(original)
            output = io.StringIO()
            terminal = io.StringIO()
            terminal.isatty = lambda: True

            def respond(*args):
                self.assertIn(scope, terminal.getvalue())
                self.assertIn(command, terminal.getvalue())
                self.assertFalse(self.run.exists())
                replacement = folder / "new"
                replacement.write_text(original.replace(account, "f"*32).replace("test-secret", "changed"))
                replacement.replace(path)
                return ("c"*16 if approve else "d"*16 if command == "recover" else "c"*8) + "\n"

            terminal.readline = respond
            terminal.close = lambda: None

            def inspect(*args):
                self.assertEqual(args[-1], scope)
                self.assertEqual((self.run / "r2.env").read_text().splitlines()[:-1],
                                 original.splitlines())

            start.side_effect = inspect
            with (patch("sys.argv", ["admin.py", command, "--reuse-key", "--free-confirmed"]),
                  patch("admin.open", return_value=terminal) as opened,
                  contextlib.redirect_stdout(output), contextlib.redirect_stderr(output)):
                if approve:
                    admin.check(command)
                else:
                    with self.assertRaises(RuntimeError):
                        admin.check(command)
            self.assertEqual(opened.call_args.args[0], "/dev/tty")
            self.assertEqual(start.call_count, int(approve))
            read.assert_called_once_with("r2")
            self.assertFalse(self.run.exists())
            self.assertEqual(output.getvalue(), "")
            for private in (account, bucket, "test-access", "test-secret", "changed"):
                self.assertNotIn(private, terminal.getvalue() + str(start.call_args))
            start.reset_mock()
            read.reset_mock()

    def test_allowlist_and_cleanup(self):
        self.enterContext(patch("admin.confirm_target"))
        admin.install()
        expected = {"fal": {"FAL_KEY"}, "r2": {"R2_ACCOUNT_ID", "R2_ACCESS_KEY_ID",
                                               "R2_SECRET_ACCESS_KEY", "R2_BUCKET", "GGILL_SESSION"}}
        original = self.fake_command
        for command, unit in admin.UNITS.items():
            kind = "fal" if command == "fal" else "r2"
            text = (self.system / unit).read_text()
            self.assertEqual([s for s in text.splitlines() if s.startswith("EnvironmentFile=")],
                             [f"EnvironmentFile=/run/ggill-check/{kind}.env"])
            observed = []

            def start(*args):
                if args[:2] == ("systemctl", "start"):
                    self.assertEqual(args[-1], unit)
                    fields = (self.run / (kind + ".env")).read_text().splitlines()
                    observed.append({field.split("=")[0] for field in fields})
                    raise RuntimeError
                return original(*args)

            with (patch.object(admin, "run", side_effect=start),
                  patch.object(admin, "identity", return_value=(os.getuid(), os.getgid())),
                  patch("admin.state_directory"),
                  patch("sys.stdin.isatty", return_value=True),
                  patch("secrets.token_hex", return_value="nonce"),
                  patch("builtins.input", return_value="nonce") as confirm,
                  patch("admin.authorize", side_effect=lambda *args: start("systemctl", "start", unit)),
                  patch("getpass.getpass", side_effect=lambda key: "a"*32 if key.startswith("R2_ACCOUNT_ID") else "synthetic"),
                  patch("sys.argv", ["admin.py", command] + (["--free-confirmed"] if kind == "r2" else []))):
                if kind == "r2":
                    with patch("sys.argv", ["admin.py", command]), self.assertRaises(RuntimeError):
                        admin.check(command)
                    confirm.return_value = "previous"
                    with self.assertRaises(RuntimeError):
                        admin.check(command)
                    confirm.return_value = "nonce"
                with self.assertRaises(RuntimeError):
                    admin.check(command)
                self.assertEqual(observed, [expected[kind]])
                self.assertFalse(self.run.exists())
            for bad in ("", "a\nOTHER=b", "a\r", "a\\", "a b"):
                with self.assertRaises(RuntimeError):
                    admin.environment(kind, lambda _: bad)


if __name__ == "__main__":
    unittest.main()
