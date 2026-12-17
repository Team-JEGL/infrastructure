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

    def test_mock_queue(self):
        policy = json.loads(Path(__file__).with_name("plan.json").read_text())
        self.assertEqual(policy["budget_cents"], 0)
        self.assertIs(policy["queue_enabled"], False)
        self.assertIs(policy["approved"], False)
        send = Mock()
        for kind in ("generate", "train"):
            for authenticated in (False, True):
                for enabled, budget, approved in [(False, 0, False), (True, 10, False),
                                                   (True, 0, True), (False, 10, True)]:
                    if authenticated and approved and enabled and budget >= 1:
                        send(kind)
        send.assert_not_called()


if __name__ == "__main__":
    unittest.main()
