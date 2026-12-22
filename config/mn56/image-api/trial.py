"""One initial base-model trial. No automatic entry point or production imports of this module."""

import hashlib
import secrets
import xml.etree.ElementTree as ET
from contextlib import closing
from urllib.parse import parse_qs, urlsplit

import images
from providers import QUEUE, TTL, Fal, queue_ticket
from service import Service

CALLER = "initial-validation"
KEY = "mn56-initial-v1"
PROMPT = "A small blue sailboat on a still lake, watercolor illustration"
CAP_CENTS = 100


class BaseTrial(Fal):
    def ready(self):
        return self.model == "fal-ai/flux-2" and bool(self.key) and not self.weights

    def submit(self, plan):
        if not self.ready() or plan.prompt != PROMPT:
            raise ValueError
        return queue_ticket(self.read(
            QUEUE + self.model,
            {
                "prompt": plan.prompt,
                "num_images": 1,
                "image_size": {"width": 512, "height": 512},
                "output_format": "png",
            },
        ))


class TrialPolicy:
    """Fixed base-model prompt only. Keeps the original sha256(prompt) ledger digest."""

    day = staticmethod(images.Policy.day)

    @staticmethod
    def digest(prompt):
        return hashlib.sha256(prompt.encode()).hexdigest()

    @staticmethod
    def blocked(prompt):
        return prompt != PROMPT

    @staticmethod
    def ready():
        return True

    @staticmethod
    def limits():
        return None, None  # CAP_CENTS is the only bound for this campaign.

    @staticmethod
    def plan(prompt):
        return images.Plan(PROMPT, {"width": 512, "height": 512}, None, {})

    @staticmethod
    def finish(png, meta):
        return png

    @staticmethod
    def object_metadata(meta):
        return {}


class NoDTD(ET.TreeBuilder):
    def doctype(self, name, pubid, system):
        raise ValueError


def verify(result, storage, http):
    url = urlsplit(result["url"])
    params = parse_qs(url.query)
    if (
        url.scheme != "https"
        or url.netloc != urlsplit(storage.client.meta.endpoint_url).netloc
        or url.path != f"/{storage.bucket}/{result['path']}"
        or params.get("X-Amz-Expires") != [str(TTL)]
        or not params.get("X-Amz-Signature")
    ):
        return False
    opts = {
        "timeout": 10,
        "retries": False,
        "redirect": False,
        "preload_content": False,
    }
    with http.request("GET", url._replace(query="").geturl(), **opts) as public:
        if public.status == 400:
            body = public.read(4097)
            if len(body) > 4096 or b"\x00" in body or b"<!" in body:
                return False
            try:
                # Parse bounded UTF-8 text only. Reject DTDs before entity expansion.
                parser = ET.XMLParser(target=NoDTD())
                parser.feed(body.decode("utf-8"))
                error = parser.close()
            except (ET.ParseError, ValueError):
                return False
            if (
                error.tag != "Error"
                or any(
                    len(error.findall(tag)) > 1
                    for tag in ("Code", "ArgumentName", "Message")
                )
                or any(len(child) for child in error)
                or error.findtext("Code") != "InvalidArgument"
                or error.findtext("ArgumentName", error.findtext("Message"))
                != "Authorization"
            ):
                return False
        elif public.status not in (401, 403):
            return False
    with http.request("GET", result["url"], **opts) as signed:
        if signed.status != 200:
            return False
        data = signed.read(16 * 1024**2 + 1)
        return (
            data.startswith(b"\x89PNG\r\n\x1a\n")
            and len(data) <= 16 * 1024**2
            and hashlib.sha256(data).hexdigest()
            == signed.headers.get("x-amz-meta-sha256")
        )


def run(root, fal, storage, *, manager_checks=None, prior_ids=None, prior_cents=None):
    """Use one durable directory and reconciled evidence for this entire campaign."""
    if (
        not isinstance(manager_checks, dict)
        or manager_checks.get("lora_object") not in ("not_configured", "not_found")
        or manager_checks
        != {
            "fal_auth": "authenticated",
            "r2_bucket": "reachable",
            "lora_object": manager_checks["lora_object"],
            "private_bucket": True,
            "r2_free_capacity": True,
            "history_complete": True,
        }
        or not isinstance(prior_ids, list)
        or type(prior_cents) is not int
        or not 0 <= prior_cents <= CAP_CENTS
        or type(fal) is not BaseTrial
        or not fal.ready()
    ):
        return "blocked"
    app = Service(
        root,
        fal,
        storage,
        {CALLER: secrets.token_hex(32)},
        CAP_CENTS,
        CAP_CENTS,
        TrialPolicy(),
    )
    with closing(app.connect()) as db:
        row = db.execute(
            "SELECT fal_id FROM jobs WHERE caller=? AND idem=?", (CALLER, KEY)
        ).fetchone()
    if row is None:
        if prior_ids or prior_cents:
            return "reconcile"
    elif row["fal_id"] is None:
        return "submission_unknown"
    elif prior_ids != [row["fal_id"]]:
        return "reconcile"
    code, result = app.generate(CALLER, KEY, PROMPT)
    if code != 200:
        return result.get("state", "blocked")
    try:
        verified = verify(result, storage, fal.http)
    except Exception:  # noqa: BLE001 - signed URLs must never appear in errors
        return "verification_failed"
    return "base_only_verified" if verified else "verification_failed"
