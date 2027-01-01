"""One flat synthetic request shared with the Kotlin PortraitPort contract probe."""
import json
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch
from uuid import UUID, uuid4

import portrait_ledger as authority
from portrait import MockProvider, PortraitAdapterV1, PortraitV1
from test_portrait import FixtureAuthority, GOOD, NOW, OUTPUT, PARTS, REF, fixture, isolated, synthetic

FIXTURE = json.loads(Path(__file__).with_name("portrait-v1.json").read_text())
JOB = FIXTURE["request"]
PROFILE = synthetic(1024, pixel=85)
DEFECTS = dict(hands="HANDS", face="FACE", crop="CROPPED_EARS_OR_HAT",
               text="TEXT", frame="CIRCLE_OR_FRAME", style="STYLE")


def verdict(reason):
    return {"status": "default_notify", "reason": reason}


class Contract(unittest.TestCase):
    def setUp(self):
        self.setup_fixture()

    def setup_fixture(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.enterContext(isolated(root / "ledger.db"))
        self.enterContext(patch.object(authority, "time", return_value=NOW))
        self.db = FixtureAuthority()
        self.db.initialize(100, 100)
        self.provider = MockProvider(fixture(has_nsfw_concepts=[False]))
        self.port = PortraitV1({JOB["input_ref"]: PARTS}, REF, self.provider, simulate=True)
        self.reviews = {authority.parse(JOB): (True, GOOD, PROFILE)}
        self.adapter = PortraitAdapterV1(self.port, self.reviews)

    def grant(self, attempts=2, pictures=2, amount=20):
        self.db.register(JOB["approval_id"], [(JOB["persona_id"], JOB["appearance_version"],
                                               JOB["input_ref"], attempts)],
                         starts=NOW, expires=NOW+1, pictures=pictures, amount=amount, ceiling=10)

    def query(self, sql, params=()):
        db = self.db.connect()
        try:
            return db.execute(sql, params).fetchall()
        finally:
            db.close()

    def test_common_wire_fixture(self):
        self.grant()
        second = dict(JOB, attempt=2)
        self.reviews[authority.parse(JOB)] = (True, dict(GOOD, crop=False), None)
        self.reviews[authority.parse(second)] = (True, GOOD, PROFILE)
        self.assertEqual(json.loads(self.adapter.exchange(json.dumps(JOB))), FIXTURE["redraw"])
        mismatch = dict(second, input_ref=str(uuid4()))
        self.port.inputs[mismatch["input_ref"]] = PARTS
        self.assertEqual(json.loads(self.adapter.exchange(json.dumps(mismatch))), verdict("REJECTED"))
        self.assertEqual(self.provider.submissions, 1)
        # Fix only the mock store's output allocation. Neither request is rewritten.
        preview = FIXTURE["preview"]
        with patch.object(authority, "uuid4", side_effect=[UUID(preview["original_ref"]),
                                                          UUID(preview["profile_ref"])]):
            self.assertEqual(json.loads(self.adapter.exchange(json.dumps(second))), preview)
        self.assertEqual(self.query("SELECT p,v,a,g,ref FROM jobs ORDER BY a"),
                         [authority.parse(JOB), authority.parse(second)])
        self.assertEqual(self.provider.submissions, 2)

    def test_strict_json(self):
        self.grant()
        body = json.dumps(JOB)
        for malformed in (body + "{}", '{"attempt":1,' + body[1:], "[]", "null", " " * 4097,
                          json.dumps(dict(JOB, claim_id=str(uuid4())))):
            self.assertEqual(json.loads(self.adapter.exchange(malformed)), verdict("REJECTED"))
        self.assertEqual(self.provider.submissions, 0)

    def test_private_objects_and_unchanged_scope(self):
        self.grant()
        result = self.adapter.prepare(JOB)
        self.assertEqual(set(result), {"status", "original_ref", "profile_ref"})
        self.assertEqual(result["status"], "private_preview")
        original, profile = result["original_ref"], result["profile_ref"]
        self.assertNotEqual(original, profile)
        for value in (original, profile):
            self.assertEqual(str(UUID(value)), value)
            self.assertNotIn(value, JOB.values())
        self.assertEqual(self.query("SELECT p,v,a,g,ref FROM jobs"), [authority.parse(JOB)])
        self.assertEqual(self.query("SELECT png FROM originals WHERE ref=?", (original,)), [(OUTPUT,)])
        self.assertEqual(self.query("SELECT profile_png FROM previews WHERE original_ref=? AND profile_ref=?",
                                    (original, profile)), [(PROFILE,)])
        self.assertNotEqual(OUTPUT, PROFILE)
        self.assertEqual(self.adapter.prepare(JOB), verdict("REJECTED"))
        self.assertEqual(self.provider.submissions, 1)

    def test_off_and_exact_registration(self):
        off = PortraitAdapterV1(PortraitV1(self.port.inputs, REF, self.provider), self.reviews)
        self.assertEqual(off.prepare(JOB), verdict("REJECTED"))
        self.assertEqual(self.adapter.prepare(JOB), verdict("REJECTED"))
        self.grant()
        other = str(uuid4())
        self.port.inputs[other] = PARTS
        for changes in (dict(persona_id=other), dict(approval_id=other), dict(input_ref=other),
                        dict(appearance_version=2), dict(attempt=2), dict(amount=99),
                        dict(input_ref=JOB["input_ref"].replace("-", "")), dict(persona_id="p1"),
                        dict(attempt=True), dict(appearance_version=True), dict(inputRef=other)):
            self.assertEqual(self.adapter.prepare(dict(JOB, **changes)), verdict("REJECTED"))
        self.assertFalse(self.query("SELECT * FROM jobs"))
        self.assertEqual(self.provider.submissions, 0)

    def test_missing_signal_requires_independent_passes(self):
        self.grant()
        self.provider.reply = fixture()
        result = self.adapter.prepare(JOB)
        self.assertEqual(result["status"], "private_preview")
        self.assertEqual(self.query("SELECT png FROM originals WHERE ref=?", (result["original_ref"],)), [(OUTPUT,)])
        self.assertEqual(self.query("SELECT profile_png FROM previews WHERE profile_ref=?",
                                    (result["profile_ref"],)), [(PROFILE,)])
        self.assertEqual(self.provider.submissions, 1)

    def test_missing_signal_without_clear_verdicts(self):
        for review in (None, (None, GOOD, PROFILE), (1, GOOD, PROFILE), (False, GOOD, PROFILE),
                       (True, {}, PROFILE), (True, dict(GOOD, face=None), PROFILE),
                       (True, dict(GOOD, hands=1), PROFILE)):
            with self.subTest(review_type=type(review)):
                self.setup_fixture()
                self.grant()
                self.provider.reply = fixture()
                self.reviews.clear()
                if review is not None:
                    self.reviews[authority.parse(JOB)] = review
                self.assertEqual(self.adapter.prepare(JOB), verdict("SAFETY"))
                self.assertFalse(self.query("SELECT * FROM previews"))
                self.assertEqual(self.provider.submissions, 1)

    def test_missing_signal_quality_defect_is_not_a_preview(self):
        self.grant()
        self.provider.reply = fixture()
        self.redraw("crop")

    def test_ambiguous_legacy_quarantine_stays_closed(self):
        self.grant()
        self.provider.reply = fixture()
        self.assertEqual(self.port.generate(JOB), "quarantine")
        with self.db.connect() as db:
            db.execute("UPDATE jobs SET state='quarantine' WHERE state='missing_signal'")
        db.close()
        self.assertEqual(self.port.review(JOB, safe=True, quality=GOOD), "default_notify")
        self.assertFalse(self.query("SELECT * FROM previews"))

    def test_malformed_signal_cannot_be_released(self):
        for value in (None, False, [], [0], [None], ["false"], [False, False], {}):
            with self.subTest(value=value):
                self.setup_fixture()
                self.grant()
                self.provider.reply = fixture(has_nsfw_concepts=value)
                self.assertEqual(self.adapter.prepare(JOB), verdict("SAFETY"))
                self.assertEqual(self.query("SELECT state FROM jobs"), [("invalid_safety",)])
                self.assertEqual(self.port.review(JOB, safe=True, quality=GOOD), "default_notify")
                self.assertFalse(self.query("SELECT * FROM previews"))
                self.assertFalse(self.query("SELECT * FROM originals"))

    def test_explicit_unsafe_result(self):
        self.grant()
        self.provider.reply = fixture(has_nsfw_concepts=[True])
        self.assertEqual(self.adapter.prepare(JOB), verdict("SAFETY"))
        self.assertFalse(self.query("SELECT * FROM originals"))
        self.assertFalse(self.query("SELECT * FROM previews"))

    def test_provider_rejection(self):
        self.grant()
        self.provider.reply = {"status": "refused"}
        self.assertEqual(self.adapter.prepare(JOB), verdict("REJECTED"))
        self.assertEqual(self.query("SELECT cost FROM jobs"), [(10,)])

    def test_separate_safety(self):
        self.grant()
        self.reviews[authority.parse(JOB)] = (False, GOOD, PROFILE)
        self.assertEqual(self.adapter.prepare(JOB), verdict("SAFETY"))
        self.assertFalse(self.query("SELECT * FROM previews"))

    def test_unverified_review(self):
        self.grant()
        self.reviews.clear()
        self.assertEqual(self.adapter.prepare(JOB), verdict("SAFETY"))
        self.assertFalse(self.query("SELECT * FROM previews"))

    def test_missing_profile_is_not_success(self):
        self.grant()
        self.reviews[authority.parse(JOB)] = (True, GOOD, None)
        self.assertEqual(self.adapter.prepare(JOB), verdict("UNKNOWN"))
        self.assertFalse(self.query("SELECT * FROM previews"))

    def test_timeout(self):
        self.grant()
        with patch.object(self.provider, "_fixture", side_effect=TimeoutError("private")):
            self.assertEqual(self.adapter.prepare(JOB), verdict("TIMEOUT"))
        self.assertEqual(self.query("SELECT state,cost FROM jobs"), [("unknown", 10)])
        self.assertEqual(self.adapter.prepare(JOB), verdict("REJECTED"))
        self.assertEqual(self.provider.submissions, 1)

    def test_unknown(self):
        self.grant()
        self.provider.reply = fixture(images=[])
        self.assertEqual(self.adapter.prepare(JOB), verdict("UNKNOWN"))
        self.assertFalse(self.query("SELECT * FROM previews"))

    def redraw(self, name):
        self.reviews[authority.parse(JOB)] = (True, dict(GOOD, **{name: False}), None)
        result = self.adapter.prepare(JOB)
        self.assertEqual(result, {"status": "redraw", "defect": DEFECTS[name]})
        self.assertFalse(self.query("SELECT * FROM previews"))
        return dict(JOB, attempt=2)

    def test_count_limit(self):
        self.grant(pictures=1)
        self.assertEqual(self.adapter.prepare(self.redraw("crop")), FIXTURE["fallback"])
        self.assertEqual(self.provider.submissions, 1)

    def test_amount_limit(self):
        self.grant(amount=19)
        self.assertEqual(self.adapter.prepare(self.redraw("frame")), verdict("LIMIT"))
        self.assertEqual(self.provider.submissions, 1)

    def test_second_attempt_must_match_and_cannot_redraw(self):
        self.grant()
        second = self.redraw("face")
        other = str(uuid4())
        self.port.inputs[other] = PARTS
        self.assertEqual(self.adapter.prepare(dict(second, input_ref=other)), verdict("REJECTED"))
        self.reviews[authority.parse(second)] = (True, dict(GOOD, hands=False), None)
        self.assertEqual(self.adapter.prepare(second), verdict("REJECTED"))
        self.assertEqual(self.provider.submissions, 2)
        self.assertFalse(self.query("SELECT * FROM previews"))

    def test_all_defects(self):
        for name in DEFECTS:
            with self.subTest(name=name):
                self.setup_fixture()
                self.grant()
                second = self.redraw(name)
                self.reviews[authority.parse(second)] = (True, GOOD, PROFILE)
                self.assertEqual(self.adapter.prepare(second)["status"], "private_preview")
                self.assertEqual(self.provider.submissions, 2)
