import io
import runpy
import sys
from urllib.parse import parse_qs
import json
import os
from pathlib import Path
import unittest
from unittest.mock import Mock, patch

import verify


class Checks(unittest.TestCase):
    @patch.dict(os.environ, {"FAL_KEY": "synthetic"}, clear=True)
    def test_fal(self):
        for statuses, expected in [([200], False), ([401, 200], True), ([403, 403], False)]:
            with patch.object(verify, "get_status", side_effect=statuses):
                self.assertEqual(verify.fal(), expected)

    @patch.dict(os.environ, dict(R2_ACCOUNT_ID="a"*32, R2_BUCKET="synthetic",
                                 R2_ACCESS_KEY_ID="fake", R2_SECRET_ACCESS_KEY="fake"), clear=True)
    def test_storage(self):
        for put, anon, changed, expected in [(412, 403, False, False), (200, 403, False, True),
                                             (200, 200, False, False), (200, 403, True, False)]:
            calls = []
            payload = b"z"*32

            def send(method, path, body, headers):
                calls.append(method)
                if method == "PUT":
                    self.assertEqual(headers["If-None-Match"], "*")
                    self.assertEqual(body, payload)
                if len(calls) == 3:
                    self.assertIn("X-Amz-Expires=30", path)
                if len(calls) == 4:
                    self.assertFalse(headers)
                    self.assertNotIn("?", path)

            with patch.object(verify.http.client, "HTTPSConnection") as client, \
                    patch.object(verify.secrets, "token_bytes", return_value=payload):
                conn = client.return_value
                conn.request.side_effect = send
                conn.getresponse.side_effect = [
                    Mock(status=s, read=Mock(return_value=b"x" if changed and i == 4 else payload))
                    for i, s in enumerate([put, 200, 200, anon, 200, 204])]
                if changed:
                    with self.assertRaises(RuntimeError):
                        verify.r2()
                else:
                    self.assertEqual(verify.r2(), expected)
                self.assertEqual(calls.count("DELETE"), int(put == 200 and not changed))

    def test_policy_defaults(self):
        policy = json.loads(Path(__file__).with_name("plan.json").read_text())
        self.assertEqual(policy["budget_cents"], 0)
        self.assertIs(policy["queue_enabled"], False)
        self.assertIs(policy["approved"], False)
        self.assertIsNone(policy["training_endpoint"])

    def run_check(self, command, env, statuses, success=True):
        with (patch.dict(os.environ, env, clear=True),
              patch.object(sys, "argv", ["verify.py", command]),
              patch("sys.stdout", new_callable=io.StringIO) as output,
              patch("logging.disable"),
              patch("socket.socket.connect", side_effect=AssertionError) as connect,
              patch("socket.getaddrinfo", side_effect=AssertionError) as dns,
              patch("http.client.HTTPSConnection") as client,
              patch("secrets.token_hex", return_value="b" * 48),
              patch("secrets.token_bytes", return_value=b"z" * 32)):
            conn = client.return_value
            conn.getresponse.side_effect = [
                Mock(status=status, read=Mock(return_value=b"z" * 32)) for status in statuses
            ]
            with self.assertRaises(SystemExit) as result:
                runpy.run_path(verify.__file__, run_name="__main__")
            self.assertEqual(result.exception.code, 0 if success else 1)
            self.assertTrue(output.getvalue() == ("PASS\n" if success else "FAIL\n"))
            self.assertEqual(connect.call_count + dns.call_count, 0)
            self.assertEqual(client.call_count, len(statuses))
            self.assertTrue(all(c.kwargs == {"timeout": 5} for c in client.call_args_list))
            self.assertEqual(conn.request.call_count, len(statuses))
            return list(zip(client.call_args_list, conn.request.call_args_list))

    def test_fal_entrypoint(self):
        path = "/v1/models/requests/by-endpoint?endpoint_id=fal-ai%2Fflux%2Fdev&limit=1"
        for statuses in ([401, 200], [200], [403, 403]):
            calls = self.run_check("fal", {"FAL_KEY": "synthetic"}, statuses,
                                   success=statuses == [401, 200])
            for index, (client, request) in enumerate(calls):
                self.assertTrue(client.args == ("api.fal.ai",))
                self.assertTrue(request.args == ("GET", path))
                headers = {"Authorization": "Key synthetic"} if index else {}
                self.assertTrue(request.kwargs == {"headers": headers})

    def test_r2_entrypoint(self):
        env = dict(R2_ACCOUNT_ID="a" * 32, R2_BUCKET="synthetic",
                   R2_ACCESS_KEY_ID="fake", R2_SECRET_ACCESS_KEY="fake")
        calls = self.run_check("r2", env, [200, 200, 200, 403, 200, 204])
        host = "a" * 32 + ".r2.cloudflarestorage.com"
        path = "/synthetic/ggyaal-illustrator/probes/" + "b" * 48
        methods = ["PUT", "GET", "GET", "GET", "GET", "DELETE"]
        for index, (client, request) in enumerate(calls):
            self.assertTrue(client.args == (host,))
            method, target = request.args
            self.assertEqual(method, methods[index])
            base, separator, query = target.partition("?")
            self.assertTrue(base == path)
            headers = request.kwargs["headers"]
            self.assertTrue(request.kwargs["body"] == (b"z" * 32 if index == 0 else None))
            self.assertEqual(bool(separator), index == 2)
            if index == 2:
                params = parse_qs(query, keep_blank_values=True)
                self.assertTrue(set(params) == {
                    "X-Amz-Algorithm", "X-Amz-Credential", "X-Amz-Date",
                    "X-Amz-Expires", "X-Amz-SignedHeaders", "X-Amz-Signature",
                })
                self.assertTrue(params["X-Amz-Expires"] == ["30"])
                self.assertFalse("Authorization" in headers)
            elif index == 3:
                self.assertFalse(bool(headers))
            else:
                self.assertTrue("Authorization" in headers)
                if index == 0:
                    self.assertTrue(headers.get("If-None-Match") == "*")

    def test_unsupported_commands_make_no_requests(self):
        for command in ("train", "generate"):
            self.run_check(command, {"FAL_KEY": "synthetic"}, [], success=False)


if __name__ == "__main__":
    unittest.main()
