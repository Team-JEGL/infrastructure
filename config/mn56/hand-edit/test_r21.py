import unittest
from unittest.mock import Mock, patch

import fal_edit
import hand_edit


class HandScopeTests(unittest.TestCase):
    def test_no_edit_before_credentials_or_network(self):
        transport = Mock()
        with patch.object(fal_edit, "edit_key") as key, patch.object(
                fal_edit.http.client, "HTTPSConnection") as connection:
            for invoke in (lambda: hand_edit.cmd_run(None),
                           lambda: hand_edit.run_locked(None, None, None, None),
                           lambda: fal_edit.Fal("fixture", transport).submit({"purpose": "profile-frame"}),
                           lambda: fal_edit.https("POST", "https://queue.fal.run/other", {}, None, 1)):
                with self.assertRaisesRegex(fal_edit.Stop, "R-21"):
                    invoke()
            key.assert_not_called()
            connection.assert_not_called()
            transport.assert_not_called()

    def test_get_existing_result(self):
        transport = Mock(side_effect=[(200, b'{"status":"COMPLETED"}'), (200, b'{"images":[]}')])
        result = fal_edit.Fal("fixture", transport).wait(dict(status_url="s", response_url="r"))
        self.assertEqual(result, ("completed", {"images": []}))
        self.assertEqual([call.args[0] for call in transport.call_args_list], ["GET", "GET"])
