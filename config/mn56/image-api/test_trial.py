import hashlib
import sqlite3
import tempfile
import unittest
from contextlib import closing
from pathlib import Path
from unittest.mock import MagicMock, Mock

import trial
from test_service import PNG, ticket

CHECKS = {
    "fal_auth": "authenticated",
    "r2_bucket": "reachable",
    "lora_object": "not_configured",
    "private_bucket": True,
    "r2_free_capacity": True,
    "history_complete": True,
}


class TrialTests(unittest.TestCase):
    def setUp(self):
        self.root = self.enterContext(tempfile.TemporaryDirectory())
        self.fal = trial.BaseTrial({"FAL_KEY": "fake", "IMAGE_MODEL": "fal-ai/flux-2"})
        self.fal.read = Mock(return_value=ticket("prior", "fal-ai/flux-2"))
        self.fal.result = Mock(return_value=PNG)
        self.storage = Mock(bucket="private")
        self.storage.client.meta.endpoint_url = "https://storage.invalid"
        self.storage.sign.side_effect = lambda path: (
            f"https://storage.invalid/private/{path}?X-Amz-Expires=300&X-Amz-Signature=dummy"
        )
        self.fal.http = Mock()
        self.public = MagicMock(status=403)
        self.signed = MagicMock(
            status=200, headers={"x-amz-meta-sha256": hashlib.sha256(PNG).hexdigest()}
        )
        self.signed.read.return_value = PNG
        self.fal.http.request.side_effect = [self.public, self.signed]
        for obj in (self.public, self.signed):
            obj.__enter__.return_value = obj

    def attempt(self, ids, cents=0, checks=CHECKS):
        return trial.run(
            self.root,
            self.fal,
            self.storage,
            manager_checks=checks,
            prior_ids=ids,
            prior_cents=cents,
        )

    def test_gates(self):
        for args in [
            ([], 0, None),
            ([], 0, {**CHECKS, "r2_free_capacity": False}),
            ([], 101),
            ([], 0, {**CHECKS, "history_complete": False}),
        ]:
            self.assertEqual(self.attempt(*args), "blocked")
        self.assertEqual(self.attempt(["old"]), "reconcile")
        self.assertEqual(self.attempt([], 1), "reconcile")
        self.fal.model = ""
        self.assertEqual(self.attempt([]), "blocked")
        self.fal.read.assert_not_called()

    def test_storage_only(self):
        self.storage.store.side_effect = [TimeoutError, None]
        self.assertEqual(self.attempt([]), "storage_pending")
        self.assertEqual(self.attempt(["different"]), "reconcile")
        self.assertEqual(self.attempt(["prior"], 2), "base_only_verified")
        self.fal.read.assert_called_once_with(
            "https://queue.fal.run/fal-ai/flux-2",
            {
                "prompt": trial.PROMPT,
                "num_images": 1,
                "image_size": {"width": 512, "height": 512},
                "output_format": "png",
            },
        )
        self.fal.result.assert_called_once()
        self.assertEqual(
            self.storage.store.call_args_list[0], self.storage.store.call_args_list[1]
        )
        self.assertEqual(self.fal.http.request.call_count, 2)
        self.assertNotIn("?", self.fal.http.request.call_args_list[0].args[1])

    def test_uncertain(self):
        self.fal.read.side_effect = TimeoutError
        self.assertEqual(self.attempt([]), "submission_unknown")
        self.assertEqual(self.attempt([]), "submission_unknown")
        self.fal.read.assert_called_once()

    def test_public_object(self):
        self.public.status = 200
        self.assertEqual(self.attempt([]), "verification_failed")

    def test_corrupt(self):
        self.signed.read.return_value = PNG + b"x"
        self.assertEqual(self.attempt([]), "verification_failed")

    def test_ledger(self):
        self.assertEqual(
            self.attempt([], checks={**CHECKS, "lora_object": "not_found"}),
            "base_only_verified",
        )
        self.assertEqual(self.attempt([]), "reconcile")
        with closing(sqlite3.connect(Path(self.root) / "jobs.db")) as db:
            self.assertEqual(
                db.execute("SELECT cost,fal_id,state FROM jobs").fetchall(),
                [(100, "prior", "stored")],
            )
        self.fal.read.assert_called_once()

    def test_unsigned_status(self):
        path = "illustrations/example.png"
        result = {"path": path, "url": self.storage.sign(path)}
        for status in (401, 403, 400, 302, 404, 500):
            self.public.status = status
            self.public.read.return_value = b"<Error><Code>InvalidArgument</Code><ArgumentName>Authorization</ArgumentName></Error>"
            self.fal.http.request.side_effect = [self.public, self.signed]
            self.assertEqual(
                trial.verify(result, self.storage, self.fal.http),
                status in (401, 403, 400),
            )
        self.public.status = 400
        self.public.read.return_value = b"<Error><Code>InvalidArgument</Code><ArgumentName>Other</ArgumentName></Error>"
        self.fal.http.request.side_effect = [self.public]
        self.assertFalse(trial.verify(result, self.storage, self.fal.http))

    def test_unsigned_message(self):
        path = "illustrations/example.png"
        result = {"path": path, "url": self.storage.sign(path)}
        self.public.status = 400
        valid = b"<Error><Code>InvalidArgument</Code><Message>Authorization</Message></Error>"
        for body, accepted in (
            (valid.ljust(4096), True),
            (valid.ljust(4097), False),
            (valid.decode().encode("utf-16le"), False),
            (b"\xff" + valid, False),
            (
                b'<!DOCTYPE Error [<!ENTITY x "Authorization">]>'
                + valid.replace(b"Authorization", b"&x;"),
                False,
            ),
            (
                valid.replace(
                    b"</Error>", b"<ArgumentName>Other</ArgumentName></Error>"
                ),
                False,
            ),
            (valid.replace(b"</Error>", b"<Code>Other</Code></Error>"), False),
            (valid.replace(b"</Message>", b"<Extra/></Message>"), False),
            (
                b"<Error><Code>InvalidArgument</Code><Message>Authorization</Message></Error>",
                True,
            ),
            (
                b"<Error><Code>InvalidArgument</Code><Message>Authorization failed</Message></Error>",
                False,
            ),
            (
                b"<Error><Code>Other</Code><Message>Authorization</Message></Error>",
                False,
            ),
            (b"<Error>", False),
            (b"x" * 4097, False),
        ):
            self.public.read.return_value = body
            self.fal.http.request.side_effect = [self.public, self.signed]
            self.assertEqual(
                trial.verify(result, self.storage, self.fal.http), accepted
            )
