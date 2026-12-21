import unittest
from decimal import Decimal
from unittest.mock import patch

import trainer_totals as t


class TotalsTests(unittest.TestCase):
    def test_all(self):
        for billing in (False, True):
            name = "billing_events" if billing else "items"
            pages = [
                {
                    name: [
                        {
                            "endpoint_id": t.ENDPOINT,
                            "request_id": str(i),
                            "cost_total": "0.01",
                        }
                    ],
                    "next_cursor": None if i else "more",
                    "has_more": not i,
                }
                for i in range(2)
            ]
            with patch.object(t, "page", side_effect=pages) as fetch:
                self.assertEqual(
                    t.total("fake", "end", billing), Decimal("0.02") if billing else 2
                )
                query = fetch.call_args.args[-1]
                self.assertNotIn("expand", query)
                self.assertNotIn("status", query)
                self.assertEqual(query["cursor"], "more")

    def test_partial(self):
        with (
            patch.object(
                t,
                "page",
                return_value={"items": [], "has_more": True, "next_cursor": "same"},
            ),
            self.assertRaises(ValueError),
        ):
            t.total("fake", "end", False)
