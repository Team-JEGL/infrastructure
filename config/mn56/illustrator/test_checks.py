import contextlib
import tempfile
import hashlib
import struct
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


ENV = dict(R2_ACCOUNT_ID="a"*32, R2_BUCKET="synthetic", R2_ACCESS_KEY_ID="fake",
           R2_SECRET_ACCESS_KEY="fake", GGILL_SESSION="c"*64)


class Checks(unittest.TestCase):
    def setUp(self):
        self.enterContext(contextlib.chdir(self.enterContext(tempfile.TemporaryDirectory())))


    @patch.dict(os.environ, {"FAL_KEY": "synthetic"}, clear=True)
    def test_fal(self):
        for statuses, expected in [([200], False), ([401, 200], True), ([403, 403], False)]:
            with patch.object(verify, "get_status", side_effect=statuses):
                self.assertEqual(verify.fal(), expected)

    def test_policy_defaults(self):
        policy = json.loads(Path(__file__).with_name("plan.json").read_text())
        self.assertEqual(policy["budget_cents"], 0)
        self.assertIs(policy["queue_enabled"], False)
        self.assertIs(policy["approved"], False)
        self.assertIsNone(policy["training_endpoint"])

    def run_check(self, command, env, statuses, success=True, *, authorized=False, data=b"z"*32, anonymous=b""):
        with (patch.dict(os.environ, env, clear=True),
              patch.object(sys, "argv", ["verify.py", command]),
              patch("sys.stdout", new_callable=io.StringIO) as output,
              patch("sys.stderr", new_callable=io.StringIO) as errors,
              patch("logging.disable"),
              patch("socket.socket") as sock,
              patch("socket.getaddrinfo", side_effect=AssertionError) as dns,
              patch("http.client.HTTPSConnection") as client):
            gate = sock.return_value.__enter__.return_value
            gate.getsockopt.return_value = struct.pack("3i", 321, 0, 0)
            if not authorized:
                gate.connect.side_effect = ConnectionRefusedError
            ticket = dict(id="b"*48, payload=(b"z"*32).hex(), sha256=hashlib.sha256(b"z"*32).hexdigest())
            steps = ["GET signed"] if command == "recover" else [
                "PUT signed", "GET signed", "GET query", "GET anonymous"]
            gate.recv.side_effect = [json.dumps(ticket).encode(), *[("allow "+x).encode() for x in steps]]
            conn = client.return_value
            conn.getresponse.side_effect = [
                status if isinstance(status, BaseException) else
                Mock(status=status, read=Mock(return_value=anonymous if status == 400 else data)) for status in statuses
            ]
            with self.assertRaises(SystemExit) as result:
                runpy.run_path(verify.__file__, run_name="__main__")
            self.assertFalse(bool(errors.getvalue()))
            self.assertEqual(result.exception.code, 0 if success else 1)
            self.assertTrue(output.getvalue() == ("PASS\n" if success else "FAIL\n"))
            self.assertEqual(dns.call_count, 0)
            self.assertEqual(client.call_count, len(statuses))
            self.assertTrue(all(c.kwargs == {"timeout": 5} for c in client.call_args_list))
            self.assertEqual(conn.request.call_count, len(statuses))
            self.assertFalse(any(c.args[0] == "DELETE" for c in conn.request.call_args_list))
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
        calls = self.run_check("r2", ENV, [200, 200, 200, 403], authorized=True)
        host = "a" * 32 + ".r2.cloudflarestorage.com"
        path = "/synthetic/ggyaal-illustrator/probes/" + "b" * 48
        methods = ["PUT", "GET", "GET", "GET"]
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

    def test_missing_auth(self):
        self.run_check("fal", {}, [], False)
        self.run_check("fal", {"FAL_KEY": ""}, [], False)
        env = ENV
        for key in env:
            self.run_check("r2", {**env, key: ""}, [], False)
            self.run_check("r2", {k: v for k, v in env.items() if k != key}, [], False)
        self.assertFalse(Path("pending.json").exists())

    def test_no_live_administrator(self):
        for command in ("r2", "recover"):
            direct = {k: v for k, v in ENV.items() if k != "GGILL_SESSION"}
            self.run_check(command, direct, [], False)
            self.run_check(command, ENV, [], False)
            self.run_check(command, {**ENV, "INVOCATION_ID": "old"}, [], False)

    def test_read_only_recovery(self):
        lost = TimeoutError("synthetic-secret https://invalid/?X-Amz-Signature=hidden")
        for responses in ([lost], [KeyboardInterrupt()], [412], [200, 200, lost],
                          [200, 200, 200, 200]):
            self.run_check("r2", ENV, responses, False, authorized=True)
        for status, data, ok in [(200, b"z"*32, True), (200, b"x"*32, False),
                                 (404, b"", False), (lost, b"", False)]:
            calls = self.run_check("recover", ENV, [status], ok, authorized=True, data=data)
            self.assertEqual(calls[0][1].args[0], "GET")

    def test_unsupported_commands_make_no_requests(self):
        for command in ("train", "generate"):
            self.run_check(command, {"FAL_KEY": "synthetic"}, [], success=False)


    def test_anonymous_xml(self):
        prefix = b"<Error><Code>InvalidArgument</Code>"
        arg = b"<ArgumentName>Authorization</ArgumentName>"
        msg = b"<Message>Authorization</Message>"
        good = prefix + arg + b"</Error>"
        self.run_check("r2", ENV, [200, 200, 200, 400], authorized=True, anonymous=good)
        for body in (good, prefix + msg + b"</Error>"):
            self.assertTrue(verify.anonymous_denied(Mock(status=400, read=Mock(return_value=body))))
        for body in (good.replace(b"InvalidArgument", b"Other"), good.replace(b"Authorization", b" Authorization"),
                     prefix + b"<ArgumentName/>" + msg + b"</Error>", prefix + arg*2 + b"</Error>",
                     b"<!DOCTYPE Error>" + good, good + b" "*4096, good.decode().encode("utf-16"),
                     good[:-1], good.replace(b"Error", b"Other"), good.replace(arg, b"<X>"+arg+b"</X>")):
            response = Mock(status=400, read=Mock(return_value=body))
            self.assertFalse(verify.anonymous_denied(response))
            response.read.assert_called_once_with(4097)
        for status in (200, 404, 500):
            self.assertFalse(verify.anonymous_denied(Mock(status=status)))


if __name__ == "__main__":
    unittest.main()
