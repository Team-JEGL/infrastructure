import runpy
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from service import build_app


class StartupTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.env = {
            "STATE_DIRECTORY": str(self.root),
            "IMAGE_CALLERS": '{"test":"' + "x" * 32 + '"}',
            "FAL_KEY": "fake",
            "R2_ACCOUNT_ID": "a" * 32,
            "R2_BUCKET": "fake",
            "R2_ACCESS_KEY_ID": "fake",
            "R2_SECRET_ACCESS_KEY": "fake",
            "IMAGE_BLOCKLIST": str(
                Path(__file__).with_name("blocklist.example.json").resolve()
            ),
        }

    def test_reference_monitor_startup(self):
        with (
            patch.dict("os.environ", self.env, clear=True),
            patch("logging.disable"),
            patch("waitress.serve") as serve,
            patch("threading.Thread") as thread,
        ):
            runpy.run_module("service", run_name="__main__")
        app = serve.call_args.args[0]
        thread.assert_called_once_with(target=app.monitor_references, daemon=True)
        thread.return_value.start.assert_called_once_with()
        with (
            patch.object(app, "warn_uncollected") as check,
            patch("time.sleep", side_effect=[None, StopIteration]) as sleep,
            self.assertRaises(StopIteration),
        ):
            thread.call_args.kwargs["target"]()
        self.assertEqual(check.call_count, 2)
        self.assertEqual([c.args for c in sleep.call_args_list], [(300,), (300,)])

    def test_restart_without_check_files(self):
        unit = Path(__file__).with_name("mn56-image.service").read_text()
        files = [
            line.split("=", 1)[1]
            for line in unit.splitlines()
            if line.startswith("EnvironmentFile=")
        ]
        self.assertEqual(files, ["/etc/mn56-image/service.env"])
        config = self.root / files[0].lstrip("/")
        config.parent.mkdir(parents=True)
        config.write_text(
            "".join(f"{k}={v}\n" for k, v in self.env.items() if k != "STATE_DIRECTORY")
        )

        def restart():
            env = dict(line.split("=", 1) for line in config.read_text().splitlines())
            env["STATE_DIRECTORY"] = str(self.root)  # supplied by systemd
            self.assertEqual(build_app(env).budget, 0)

        with tempfile.TemporaryDirectory(dir=self.root) as checks:
            for name in ("fal.env", "r2.env"):
                (Path(checks) / name).write_text("TEST=fake")
            restart()
        restart()
        config.unlink()
        with self.assertRaises(FileNotFoundError):
            restart()

    def test_missing_or_blank_stops_before_clients_and_database(self):
        with patch("service.Fal") as fal, patch("service.R2") as storage:
            for key in self.env:
                env = self.env.copy()
                del env[key]
                for invalid in (env, {**env, key: "  "}):
                    with (
                        self.subTest(key=key),
                        self.assertRaisesRegex(
                            SystemExit, "^Invalid service configuration$"
                        ),
                    ):
                        build_app(invalid)
            fal.assert_not_called()
            storage.assert_not_called()
        self.assertEqual(list(self.root.iterdir()), [])
