import json
import shutil
import tempfile
import unittest
from pathlib import Path

from state import convert, inventory, verify


class Migration(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.old = Path(tmp.name) / "old"
        self.new = Path(tmp.name) / "new"
        repo = self.old / "AI/projects/demo"
        folder = repo / ".ai/cezar"
        folder.mkdir(parents=True)
        (folder / "runs.json").write_text(json.dumps([
            {"id": "a", "status": "waiting", "root": str(repo)}]))
        chat = self.old / ".cezar/managers/m/chat.ndjson"
        chat.parent.mkdir(parents=True)
        chat.write_text(str(repo) + "\n")
        (self.old / ".cezar/config.json").write_text(json.dumps(
            {"projects": [{"root": str(repo)}]}))
        wt = folder / "worktrees/w"
        wt.mkdir(parents=True)
        admin = repo / ".git/worktrees/w"
        admin.mkdir(parents=True)
        (admin / "gitdir").write_text(str(wt / ".git"))
        (wt / ".git").write_text("gitdir: " + str(admin))
        (repo / "link").symlink_to(chat)
        shutil.copytree(self.old, self.new, symlinks=True)

    def test_conversion(self):
        before = inventory(self.old)
        for _ in range(2):
            convert(self.new, str(self.old))
            self.assertEqual(before, inventory(self.new))
        repo = self.new / "AI/projects/demo"
        for name in [".git/worktrees/w/gitdir", ".ai/cezar/worktrees/w/.git"]:
            self.assertIn(str(self.new), (repo / name).read_text())
            self.assertIn(str(self.old), (self.old / repo.relative_to(self.new) / name).read_text())
        self.assertTrue((repo / "link").resolve().is_relative_to(self.new))
        self.assertIn(str(self.old), (repo / "link").read_text())

    def test_loss_and_busy(self):
        before = inventory(self.old)
        runs = self.old / "AI/projects/demo/.ai/cezar/runs.json"
        runs.write_text('[{"id":"a","status":"running"}]')
        with self.assertRaises(ValueError):
            inventory(self.old, True)
        with self.assertRaises(ValueError):
            verify(before, inventory(self.old), True)
        verify(before, inventory(self.old), False)
        runs.write_text("[]")
        with self.assertRaises(ValueError):
            verify(before, inventory(self.old), False)
        with self.assertRaises(ValueError):
            verify(before, {**before, "chats": {}}, True)

    def test_projects_and_executable(self):
        manager = self.new / ".cezar/managers/bin/cez-manager"
        manager.parent.mkdir()
        manager.write_text(f"exec '{self.old}/node'\n")
        manager.chmod(0o755)
        sessions = self.new / ".claude/projects/-home-old--cezar-managers-m"
        sessions.mkdir(parents=True)
        (sessions / "chat.jsonl").write_text(str(self.old))
        convert(self.new, str(self.old))
        self.assertFalse(sessions.exists())
        moved = sessions.with_name("-home-new--cezar-managers-m")
        self.assertEqual((moved / "chat.jsonl").read_text(), str(self.old))
        self.assertEqual(manager.read_text(), f"exec '{self.new}/node'\n")
        self.assertEqual(manager.stat().st_mode & 0o777, 0o755)

    def test_collision(self):
        for user in ("old", "new"):
            (self.new / f".claude/projects/-home-{user}-AI").mkdir(parents=True)
        with self.assertRaisesRegex(ValueError, "collision"):
            convert(self.new, str(self.old))

    def test_extra_targets_and_boundaries(self):
        paths = [".claude.json", ".claude/plugins/known_marketplaces.json",
                 ".gemini/antigravity-cli/settings.json", ".cezar/usage-windows.json",
                 "AI/projects/demo/.ai/cezar/lifecycle/x/y.json",
                 "AI/projects/demo/.ai/cezar/dispatch/a.json",
                 "AI/projects/demo/.ai/cezar/webhooks/z.json"]
        for name in paths:
            path = self.new / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(json.dumps([str(self.old), str(self.old) + "2/foo"]))
        convert(self.new, str(self.old))
        for name in paths:
            self.assertEqual(json.loads((self.new / name).read_text()),
                             [str(self.new), str(self.old) + "2/foo"])

    def test_unknown_residual_no_content_leak(self):
        import contextlib
        import io
        output = io.StringIO()
        names = ["unknown", ".claude/projects/x/tool-results/a", "subagents/a.record",
                 "memory/a.md", ".cezar/managers/m/workdir/files/config.json",
                 ".cezar/config.json.bak", ".cezar/bridge-pointer.json",
                 ".gemini/antigravity-cli/log/a", ".gemini/antigravity-cli/brain/a",
                 ".config/systemd/user/cezar.service.d/x.conf.bak",
                 "AI/projects/demo/.ai/cezar/worktrees/other/.git/config",
                 "AI/projects/demo/.ai/cezar/runs/a.json", "chat.jsonl"]
        for name in names:
            path = self.new / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_text(f"private={self.old}/foo")
        runs = self.new / "AI/projects/demo/.ai/cezar/runs.json"
        rows = json.loads(runs.read_bytes())
        rows[0]["worktreePath"] = str(self.old / "AI/projects/demo/.ai/cezar/worktrees/w")
        runs.write_text(json.dumps(rows))
        (self.new / "binary").write_bytes(b"\0" + bytes(self.old))
        with contextlib.redirect_stderr(output):
            convert(self.new, str(self.old))
        self.assertNotIn(bytes(self.old), runs.read_bytes())
        self.assertEqual(json.loads(runs.read_bytes())[0]["worktreePath"],
                         str(self.new / "AI/projects/demo/.ai/cezar/worktrees/w"))
        for name in names:
            self.assertIn(name, output.getvalue())
            self.assertEqual((self.new / name).read_text(), f"private={self.old}/foo")
        self.assertNotIn("private", output.getvalue())
        self.assertNotIn("binary", output.getvalue())

    def test_agy_launcher(self):
        launcher = self.new / ".gemini/antigravity-cli/bin/agentapi"
        launcher.parent.mkdir(parents=True)
        launcher.write_text(f'exec "{self.old}/.local/bin/agy"')
        launcher.chmod(0o751)
        convert(self.new, str(self.old))
        self.assertEqual(launcher.read_text(), f'exec "{self.new}/.local/bin/agy"')
        self.assertEqual(launcher.stat().st_mode & 0o777, 0o751)

    def test_unknown_executable_residual_blocks(self):
        script = self.new / "custom"
        original = f"#!/bin/sh\nexec {self.old}/tool"
        script.write_text(original)
        script.chmod(0o650)
        with self.assertRaisesRegex(ValueError, "unapproved"):
            convert(self.new, str(self.old))
        self.assertEqual(script.read_text(), original)
        script.write_bytes(b"\0" + bytes(self.old))
        convert(self.new, str(self.old))

    def test_binary_runtime_residual_blocks(self):
        (self.new / ".claude.json").write_bytes(b"\0" + bytes(self.old))
        with self.assertRaisesRegex(ValueError, "unapproved"):
            convert(self.new, str(self.old))

    def test_agent_cleanup(self):
        unit = self.new / ".config/systemd/user/cezar.service"
        unit.parent.mkdir(parents=True)
        unit.write_text("[Unit]\nRequires=ssh-agent.service\nAfter=network.target ssh-agent.service\n"
                        "[Service]\nEnvironment=SSH_AUTH_SOCK=%t/ssh-agent.socket\n")
        drop = unit.with_name("cezar.service.d") / "99-cutover.conf"
        drop.parent.mkdir()
        drop.write_text("[Service]\nUnsetEnvironment=SSH_AUTH_SOCK\n")
        convert(self.new, str(self.old))
        self.assertEqual(unit.read_text(), "[Unit]\nAfter=network.target\n[Service]\n")
        self.assertEqual(drop.read_text(), "[Service]\n")

    def test_lifecycle_after_start(self):
        convert(self.new, str(self.old))
        before = inventory(self.new)
        runs = self.new / "AI/projects/demo/.ai/cezar/runs.json"
        for status in ("done", "running", "failed", "cancelled"):
            runs.write_text(json.dumps([{"id": "a", "status": status}]))
            after = {**inventory(self.new), "worktrees": []}
            if status in ("done", "running"):
                verify(before, after, False)
            else:
                with self.assertRaises(ValueError):
                    verify(before, after, False)
            with self.assertRaises(ValueError):
                verify(before, after, True)


class OfflineShell(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.common = Path(__file__).with_name("common.sh").read_text()

    def run_fixture(self, body):
        import subprocess
        # Only function definitions. No host preflight, service or sudo execution.
        functions = self.common[self.common.index("scan_rules()"):]
        functions = functions.replace("/etc/sudoers.d", '"$state"/rules')
        return subprocess.run(["bash", "-eu", "-c", 'state=$1\nlog() { :; }\n'
                               'check_policy() { return 0; }\n' + functions + "\n" + body,
                               "fixture", str(self.root)], capture_output=True, timeout=10)

    def test_restore_and_reset(self):
        import subprocess
        script = Path(__file__).with_name("rollback-to-ggyaal.sh").read_text()
        reset = script[script.index("if $reset"):script.index("log 'Stop target")]
        restore = script[script.index("if [[ -f $state/policy-owned"):script.index("if $lock_user")]
        state = self.root / "state"
        state.mkdir()
        rules = self.root / "rules"
        rules.mkdir()
        rule = rules / "99-cezar"
        rule.write_text("changed")
        for name in ("adopted", "policy-owned"):
            (state / name).touch()
        original = state / "original-policy"
        original.write_text("cezar fixture")
        original.chmod(0o640)
        setup = ('state=$1; rule=$2; reset=true; shift 2; log() { :; }; fail() { exit 1; }; '
                 'check_policy() { :; }; scan_rules() { [[ $1 == inspect ]]; }\n')

        def run(body):
            return subprocess.run(["bash", "-Eeu", "-c", setup + body, "fixture",
                                   str(state), str(rule), "--reset"], timeout=10)

        self.assertNotEqual(run(reset).returncode, 0)
        self.assertEqual(run(restore.replace("/etc/sudoers.d/", str(rules) + "/")).returncode, 0)
        self.assertEqual(rule.read_bytes(), original.read_bytes())
        self.assertEqual(rule.stat().st_mode & 0o777, 0o640)
        (state / "rolled-back").touch()
        self.assertEqual(run(reset).returncode, 0)
        self.assertFalse(state.exists())
        self.assertEqual(next(self.root.glob("state.archive.*/state/original-policy")).read_text(),
                         "cezar fixture")

    def test_error_diagnostics(self):
        import subprocess
        functions = (self.common[self.common.index("log()"):self.common.index("if [[ $EUID")]
                     + self.common[self.common.index("start_log()"):self.common.index("# Never print")])
        for body, expected in [("fail example", "example"), ("broken() { false; }; broken", "Failed at line")]:
            result = subprocess.run(["bash", "-Eeu", "-c", functions + "state=$1; start_log; " + body,
                                     "fixture", str(self.root)], capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(expected, result.stderr)
        self.assertTrue(any("example" in p.read_text() for p in (self.root / "logs").iterdir()))

    def test_rule_files(self):
        folder = self.root / "rules"
        folder.mkdir()
        grant = "cezar ALL=(ALL:ALL) NOPASSWD: ALL\n"
        other = "other ALL=(ALL) ALL\n"
        (folder / "99-cezar").write_text(grant)
        (folder / "extra").write_text(other + grant)
        (folder / "unrelated").write_text(other)
        self.assertEqual(self.run_fixture("scan_rules preview").returncode, 0)
        self.assertEqual((folder / "extra").read_text(), other + grant)
        self.assertEqual(self.run_fixture("scan_rules revoke").returncode, 0)
        self.assertFalse((folder / "99-cezar").exists())
        self.assertEqual((folder / "extra").read_text(), other)
        self.assertEqual((folder / "unrelated").read_text(), other)
        (folder / "alias").write_text("User_Alias TEAM = cezar, other\n")
        self.assertNotEqual(self.run_fixture("scan_rules revoke").returncode, 0)

    def test_git_identity_and_transport(self):
        result = self.run_fixture("""
        dest=$state
        export HOME=$dest GIT_CONFIG_NOSYSTEM=1
        unset GIT_CONFIG_GLOBAL
        as_user() { shift; "$@"; }
        manager_cmd() { "$@"; }
        gh() { [[ $* == 'auth setup-git --hostname github.com' ]]; }
        for name in 42jeelee ggyaal; do
            repo="$dest/AI/projects/$name"
            git init -q "$repo"
            git -C "$repo" config user.name "$name"
            git -C "$repo" remote add origin git@github.com:demo/test.git
        done
        configure_git
        configure_git
        for name in 42jeelee ggyaal; do
            repo="$dest/AI/projects/$name"
            [[ $(git -C "$repo" remote get-url origin) == https://github.com/demo/test.git ]]
            [[ $(git -C "$repo" config remote.origin.url) == git@github.com:demo/test.git ]]
            [[ $(git -C "$repo" config credential.https://github.com.helper) == *"--user $name)"* ]]
        done
        """)
        self.assertEqual(result.returncode, 0, result.stderr)

    def test_manager_environment(self):
        result = self.run_fixture("""
        dest=$state
        as_user() {
            [[ $1 == cezar && $2 == systemd-run && $3 == --user ]]
            [[ $* == *"--property=EnvironmentFile=$dest/.config/cezar-auth.env"* ]]
            [[ $* == *"--working-directory=$PWD /usr/bin/env agy login --status" ]]
        }
        manager_cmd agy login --status
        """)
        self.assertEqual(result.returncode, 0, result.stderr)
        script = Path(__file__).with_name("migrate-to-cezar.sh").read_text()
        steps = ['"$dest/$units/$unit.pending"\n# A regular', 'AGY_CLI_FORCE_FILE_TOKEN_STORAGE=true',
                 'touch "$state/linger"', 'loginctl enable-linger', 'systemctl start "user@',
                 '/run/user/$uid/bus', 'manager_cmd true', 'touch "$state/awaiting-login"']
        positions = [script.index(step) for step in steps]
        self.assertEqual(positions, sorted(positions))

    def test_auth_gate_stops_on_each_failure(self):
        for failed in ("claude", "codex", "agy", "test", "node", "ls-remote", "none"):
            with self.subTest(failed=failed):
                result = self.run_fixture("failed=" + failed + """
                dest=$state
                mkdir -p "$dest/AI/projects/infrastructure/.git"
                fail() { echo "$*" >&2; exit 7; }
                manager_cmd() {
                    if [[ $1 == "$failed" ]]; then return 7; fi
                    case "$*" in
                        *'config user.name') echo 42jeelee ;;
                        *'remote get-url origin') echo https://github.com/demo/test.git ;;
                        *' node '*) if [[ $failed == node ]]; then return 7; fi ;;
                        *' ls-remote '*)
                            [[ $* == *GIT_TERMINAL_PROMPT=0* ]] || return 8
                            if [[ $failed == ls-remote ]]; then return 7; fi ;;
                    esac
                }
                check_auth
                echo ready
                """)
                if failed != "none":
                    label = {"test": "agy (missing token file)", "node": "gh API", "ls-remote": "gh HTTPS"}.get(failed, failed)
                    self.assertIn(("Authentication failed: " + label).encode(), result.stderr)
                self.assertEqual(result.returncode, 0 if failed == "none" else 7)
                self.assertEqual(result.stdout, b"ready\n" if failed == "none" else b"")
