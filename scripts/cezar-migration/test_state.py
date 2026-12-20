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
