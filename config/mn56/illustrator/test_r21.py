"""No legacy fixture permissions in these tests."""
import unittest
from unittest.mock import Mock, patch

import manual
import samples
import training
import transfer


class StandaloneTests(unittest.TestCase):
    def test_cli_before_operator_and_secrets(self):
        with patch.object(manual, "host_check") as host:
            for args in (["train"], ["train-v2"], ["train", "--second-attempt"],
                         ["generate", "--generation-approved"],
                         ["sample-set", "--set", "v0001-people-1"],
                         ["sample-set", "--set", "blend-a"]):
                with self.subTest(args=args), self.assertRaisesRegex(ValueError, "R-21"):
                    manual.main(args)
            host.assert_not_called()

    def test_worker_and_raw_post_before_transport(self):
        with patch.object(transfer.http.client, "HTTPSConnection") as connection:
            for flag in (True, False):
                with self.assertRaisesRegex(ValueError, "R-21"):
                    training.Run.submit(None, flag)
            with self.assertRaisesRegex(ValueError, "R-21"):
                samples.Worker.submit(None, None, None, None)
            permit = Mock(return_value=True)
            queue = transfer.Queue("fixture", permit)
            for endpoint in (transfer.TRAIN, transfer.TRAIN_V2, transfer.GENERATE, "other"):
                with self.assertRaisesRegex(ValueError, "R-21"):
                    queue.call(endpoint, {"purpose": "badge"})
            permit.assert_not_called()
            with self.assertRaisesRegex(ValueError, "R-21"):
                transfer.exchange("POST", "https://queue.fal.run/x", {}, b"{}", 10)
            connection.assert_not_called()

    def test_collect_and_get_still_available(self):
        with patch.object(manual, "host_check", side_effect=RuntimeError("preflight")):
            with self.assertRaisesRegex(RuntimeError, "preflight"):
                manual.main(["sample-set", "--set", "v0001-people-1", "--collect"])
        with patch.object(transfer, "exchange", return_value=b'{"status":"COMPLETED"}') as transport:
            queue = transfer.Queue("fixture", lambda *_: True)
            self.assertEqual(queue.call("fal-ai/flux-2/requests/id/status")["status"], "COMPLETED")
            self.assertEqual(transport.call_args.args[0], "GET")
