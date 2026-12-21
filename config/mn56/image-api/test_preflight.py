import io
import unittest
from contextlib import redirect_stdout
from unittest.mock import Mock, call, patch

from botocore.exceptions import ClientError

import preflight
from test_service import ENV


def response(code):
    return {"ResponseMetadata": {"HTTPStatusCode": code}}


class PreflightTests(unittest.TestCase):
    def setUp(self):
        self.env = {**ENV, "IMAGE_LORA_R2_KEY": "private/model.safetensors"}
        self.conn = self.enterContext(
            patch("preflight.http.client.HTTPSConnection")
        ).return_value
        self.r2 = self.enterContext(patch("preflight.R2")).return_value.client
        preflight.R2.return_value.bucket = self.env["R2_BUCKET"]
        self.r2.head_bucket.return_value = response(200)
        self.r2.head_object.return_value = response(200)

    def test_only_reads(self):
        self.conn.getresponse.side_effect = [Mock(status=401), Mock(status=200)]
        self.assertEqual(
            preflight.check(self.env),
            {
                "fal_auth": "authenticated",
                "r2_bucket": "reachable",
                "lora_object": "present",
            },
        )
        path = (
            "/v1/models/requests/by-endpoint?endpoint_id=fal-ai%2Fflux-2%2Flora&limit=1"
        )
        self.assertEqual(
            self.conn.request.call_args_list,
            [
                call("GET", path, headers={}),
                call("GET", path, headers={"Authorization": "Key fake"}),
            ],
        )
        self.assertEqual(
            self.r2.method_calls,
            [
                call.head_bucket(Bucket="private"),
                call.head_object(Bucket="private", Key="private/model.safetensors"),
            ],
        )

    def test_independent_status(self):
        self.conn.getresponse.side_effect = [Mock(status=403), Mock(status=403)]
        self.r2.head_object.side_effect = ClientError(
            {**response(404), "Error": {"Code": "404"}}, "HeadObject"
        )
        self.assertEqual(
            preflight.check(self.env),
            {
                "fal_auth": "forbidden",
                "r2_bucket": "reachable",
                "lora_object": "not_found",
            },
        )
        self.conn.getresponse.side_effect = TimeoutError("private")
        self.r2.head_bucket.side_effect = TimeoutError("private")
        self.assertEqual(set(preflight.check(self.env).values()), {"unknown"})
        self.r2.head_object.side_effect = None
        self.assertEqual(preflight.check(self.env)["lora_object"], "present")

    def test_no_config(self):
        self.assertEqual(set(preflight.check({}).values()), {"not_configured"})
        self.assertEqual(preflight.main([]), 2)
        self.conn.request.assert_not_called()
        self.assertFalse(self.r2.method_calls)

    def test_no_leak(self):
        self.conn.getresponse.return_value.status = 200
        self.r2.head_object.side_effect = TimeoutError("private/key")
        with (
            patch.dict("os.environ", self.env, clear=True),
            patch("preflight.logging.disable"),
            redirect_stdout(io.StringIO()) as out,
        ):
            self.assertEqual(preflight.main(["--read-only"]), 1)
        self.assertEqual(self.conn.request.call_count, 1)
        self.assertNotIn("private", out.getvalue())
        self.assertNotIn("fake", out.getvalue())
        self.assertIn("unknown", out.getvalue())


class SingleProbeTests(unittest.TestCase):
    def test_one_get(self):
        import fal_once

        for code, verdict in [
            (200, "authenticated"),
            (401, "rejected"),
            (403, "forbidden"),
            (302, "unknown"),
            (500, "unknown"),
        ]:
            with (
                patch.object(fal_once, "read_key", return_value="dummy"),
                patch("http.client.HTTPSConnection") as factory,
            ):
                conn = factory.return_value
                conn.getresponse.return_value.status = code
                self.assertEqual(fal_once.probe(), (code, verdict))
                factory.assert_called_once_with("api.fal.ai", timeout=6)
                conn.request.assert_called_once_with(
                    "GET",
                    "/v1/models/requests/by-endpoint?endpoint_id=fal-ai%2Fflux-2%2Flora&limit=1",
                    headers={"Authorization": "Key dummy"},
                )
                conn.getresponse.return_value.read.assert_not_called()
                conn.close.assert_called_once()

    def test_unavailable(self):
        import fal_once

        with (
            patch.object(fal_once, "read_key", side_effect=PermissionError),
            patch("http.client.HTTPSConnection") as factory,
        ):
            self.assertEqual(fal_once.probe(), ("none", "configuration_unavailable"))
            factory.assert_not_called()
