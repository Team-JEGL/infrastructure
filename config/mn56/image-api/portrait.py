"""Private v1 simulation. No network, environment, credential or publication adapter."""
import base64
import json
import re
from uuid import UUID

from artwork import unique_object
from portrait_ledger import Ledger, LimitExceeded, MODELS, parse, require
from references import validate_png

QUEUE = "https://queue.fal.run/"
HEADERS = {
    "X-Fal-No-Retry": "1",
    "X-Fal-Store-IO": "0",
    "X-Fal-Object-Lifecycle-Preference": '{"expiration_duration_seconds":3600}',
}
CHECKS = {
    "hands": "손을 자연스럽게 그려 주세요.", "face": "얼굴을 자연스럽게 그려 주세요.",
    "crop": "귀와 모자가 잘리지 않게 해 주세요.", "text": "글자를 빼 주세요.",
    "frame": "원과 테두리를 빼 주세요.", "style": "참고 그림의 그림체를 지켜 주세요.",
}
DEFECTS = {
    "hands": "HANDS", "face": "FACE", "crop": "CROPPED_EARS_OR_HAT",
    "text": "TEXT", "frame": "CIRCLE_OR_FRAME", "style": "STYLE",
}


def failure(reason):
    return {"status": "default_notify", "reason": reason}


INTRO = ("첨부한 그림은 그림체 참고용이에요. 가는 선, 맑고 반투명한 애니메이션 채색, 머리카락 가장자리의 빛, "
         "섬세하게 반짝이는 장식, 은은하게 빛나는 배경까지 그림체를 그대로 따라 주세요. 참고 그림 속 인물, 옷, 자세, "
         "구도, 소품은 가져오지 말고 아래 인물을 새로 그려 주세요. 한 사람만 그려 주세요.")
END = ("정사각형 한 장이에요. 배경은 네 모서리까지 채우고 원, 테두리, 액자, 글자, 워터마크는 넣지 마세요. "
       "머리와 어깨가 보이게 하고, 귀나 모자를 뺀 머리 크기는 그림 높이의 3분의 1 정도로 해 주세요. "
       "머리 위를 넉넉히 비워 귀와 모자가 잘리지 않게 하고, 배경은 인물보다 흐리게 해서 윤곽이 또렷하게 보이게 해 주세요.")


def png(data, size):
    require(type(data) is bytes and 0 < len(data) <= 8 * 1024**2)
    validate_png(data, size=size)


def validate_input(parts, reference):
    require(type(parts) is tuple and len(parts) == 4)
    for part in parts:
        require(type(part) is str and part.strip() and part.isprintable()
                and len(part.encode()) <= 1000)
    png(reference, (2048, 1024))


def prepare(parts, reference, reason):
    prompt = INTRO + "\n\n" + " ".join(parts) + "\n\n" + END
    if reason is not None:
        prompt += " " + CHECKS[reason]
    return {
        "prompt": prompt,
        "image_urls": ["data:image/png;base64," + base64.b64encode(reference).decode()],
        "image_size": {"width": 1024, "height": 1024}, "quality": "high",
        "reasoning_effort": "medium", "num_images": 1, "background": "opaque",
        "output_format": "png", "enable_safety_checker": True,
    }


class MockProvider:
    """A fixture reply includes the queue ticket and inline synthetic PNG, never a download."""
    def __init__(self, reply):
        self.reply = reply
        self.submissions = 0

    def _submit(self, model, parts, reference, reason):
        require(model in MODELS)
        # Symbolic credential slot only. No Authorization value exists in this mock.
        envelope = (QUEUE + model, "FAL_PORTRAIT_KEY", dict(HEADERS), prepare(parts, reference, reason))
        self.submissions += 1
        return self._fixture(envelope)

    def _fixture(self, envelope):
        return self.reply


def inspect_reply(reply, model):
    require(type(reply) is dict)
    if reply == {"status": "refused"}:
        return "refused"
    fields = {"status", "request_id", "status_url", "response_url", "images"}
    require(reply.keys() in (fields, fields | {"has_nsfw_concepts"}))
    rid = reply["request_id"]
    require(type(rid) is str and re.fullmatch("[a-zA-Z0-9_-]{1,96}", rid))
    path = QUEUE + model + "/requests/" + rid
    require(reply["status"] == "completed" and reply["status_url"] == path + "/status"
            and reply["response_url"] == path)
    outputs = reply["images"]
    require(type(outputs) is list and len(outputs) == 1)
    png(outputs[0], (1024, 1024))
    if "has_nsfw_concepts" not in reply:
        return "quarantine"
    safety = reply["has_nsfw_concepts"]
    if type(safety) is list and len(safety) == 1:
        if safety[0] is True:
            return "refused"
        if safety[0] is False:
            return "review"
    return "invalid_safety"


class PortraitV1:
    def __init__(self, inputs, reference, provider, *, simulate=False):
        self.inputs = inputs
        self.reference = reference
        self.provider = provider
        self.simulate = simulate

    def _generate(self, key):
        if self.simulate is not True or type(self.provider) is not MockProvider:
            return None, "REJECTED"
        try:
            parts, reference = self.inputs[key[-1]], self.reference
            validate_input(parts, reference)
            model, reason = Ledger().reserve(key)
        except LimitExceeded:
            return None, "LIMIT"
        except (ValueError, KeyError, TypeError):
            return None, "REJECTED"
        except Exception:
            return None, "UNKNOWN"
        try:
            reply = self.provider._submit(model, parts, reference, reason)
            state = inspect_reply(reply, model)
            original = reply["images"][0] if state in ("review", "quarantine") else None
            Ledger().finish(key, state, original)
            if state in ("refused", "invalid_safety"):
                return None, "SAFETY" if "has_nsfw_concepts" in reply else "REJECTED"
            return state, None
        except TimeoutError:
            return None, "TIMEOUT"
        except Exception:
            # Never retry or release an uncertain submission.
            return None, "UNKNOWN"

    def generate(self, job):
        """Legacy two-step port, including the internal review/quarantine states."""
        if self.simulate is not True or type(self.provider) is not MockProvider:
            return "off"
        try:
            state, _ = self._generate(parse(job))
            return state or "default_notify"
        except Exception:
            return "default_notify"

    @staticmethod
    def _defect(safe, quality):
        require(type(safe) is bool and type(quality) is dict and quality.keys() == CHECKS.keys()
                and all(type(flag) is bool for flag in quality.values()))
        return next((name for name in CHECKS if not quality[name]), None)

    def review(self, job, *, safe, quality):
        """Legacy separate trusted review. No art-review edit or publish."""
        try:
            require(self.simulate is True)
            reason = self._defect(safe, quality)
            state, _ = Ledger().review(parse(job), safe, reason)
            return state
        except Exception:
            return "default_notify"


class PortraitAdapterV1:
    """Flat private port. Trusted mock verdicts and finished profiles never come from the job."""
    def __init__(self, port, reviews):
        self.port = port
        self.reviews = reviews

    def exchange(self, request):
        """String-to-string counterpart of Kotlin PortraitContractV1, in memory only."""
        try:
            require(type(request) is str and len(request) <= 4096)
            job = json.loads(request, object_pairs_hook=unique_object)
        except (ValueError, RecursionError):
            return json.dumps(failure("REJECTED"))
        return json.dumps(self.prepare(job))

    def prepare(self, job):
        try:
            require(type(self.port) is PortraitV1 and self.port.simulate is True
                    and type(self.port.provider) is MockProvider)
            key = parse(job)
            for value in (key[0], key[3], key[4]):
                require(str(UUID(value)) == value)
        except (ValueError, TypeError):
            return failure("REJECTED")
        state, error = self.port._generate(key)
        if error:
            return failure(error)
        if state not in ("review", "quarantine"):
            return failure("SAFETY")
        try:
            safe, quality, profile = self.reviews[key]
            defect = self.port._defect(safe, quality)
        except (KeyError, TypeError, ValueError):
            return failure("SAFETY")
        except TimeoutError:
            return failure("TIMEOUT")
        except Exception:
            return failure("UNKNOWN")
        try:
            if safe and defect is None:
                # A separate offline postprocessor fixture supplies the finished profile PNG.
                png(profile, (1024, 1024))
            state, refs = Ledger().review(key, safe, defect, profile)
            if state == "private_preview":
                return {"status": state, "original_ref": refs[0], "profile_ref": refs[1]}
            if state == "redraw":
                return {"status": state, "defect": DEFECTS[defect]}
            return failure("REJECTED" if safe else "SAFETY")
        except Exception:
            return failure("UNKNOWN")
