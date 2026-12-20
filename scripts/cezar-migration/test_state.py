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
        for name in [".git/worktrees/w/gitdir", ".ai/cezar/worktrees/w/.git",
                     ".ai/cezar/runs.json"]:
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
        (self.new / "unknown").write_text(f"private={self.old}/foo")
        (self.new / "binary").write_bytes(b"\0" + bytes(self.old))
        with contextlib.redirect_stderr(output), self.assertRaisesRegex(ValueError, "unapproved"):
            convert(self.new, str(self.old))
        self.assertIn("unknown", output.getvalue())
        self.assertNotIn("private", output.getvalue())
        self.assertNotIn("binary", output.getvalue())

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

    def test_auth_gate_stops_on_each_failure(self):
        for failed in ("claude", "codex", "agy", "node", "ls-remote", "none"):
            with self.subTest(failed=failed):
                result = self.run_fixture("failed=" + failed + """
                dest=$state
                mkdir -p "$dest/AI/projects/infrastructure/.git"
                as_user() {
                    shift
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
                self.assertEqual(result.returncode, 0 if failed == "none" else 7)
                self.assertEqual(result.stdout, b"ready\n" if failed == "none" else b"")
