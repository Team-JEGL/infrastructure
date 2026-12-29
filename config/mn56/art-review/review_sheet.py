"""One private page: what the AI said, before and after, and where a person should look first."""
import hashlib
import html
import json
import os
from pathlib import Path
import re
import stat

from fal_edit import Stop
import hands
import parts as parts_
import sheet

STATUS = {"clean": "AI가 문제를 찾지 못함", "fixed": "고침", "person": "먼저 봐 주세요", "looked": "검수 전"}
REASON = {"budget": "비용 상한에 닿음", "no_review": "AI 답을 쓸 수 없음", "too_many_parts": "손·얼굴이 많아 일부만 봄",
          "empty_picture": "빈 그림", "damaged_edit": "다시 그린 파일이 깨졌거나 크기가 다름", "part_broken": "아직 어긋난 부분이 있음", "part_unsure": "AI가 확신하지 못한 부분이 있음",
          "whole_broken": "손·얼굴 밖에 문제가 있음", "whole_unsure": "그림 전체를 확신하지 못함"}
STATE = {"ok": "괜찮음", "broken": "어긋남", "unsure": "모르겠음", "fixed": "고침", "not_reviewed": "검수 전"}
STOP = {"low_score": "손인지 확실하지 않아 다시 그리지 않음", "too_small_picture": "그림이 768px보다 작아 다시 그릴 수 없음",
        "too_large_part": "너무 커서 부분만 다시 그릴 수 없음"}
ISSUE = {"extra_finger": "손가락이 더 있음", "missing_finger": "손가락이 모자람", "fused_fingers": "손가락이 붙음",
         "bent_wrist": "손목이 꺾임", "wrong_thumb": "엄지 방향", "broken_grip": "잡은 모양이 이상함", "melted": "뭉개짐",
         "uneven_eyes": "눈이 짝짝이", "melted_features": "이목구비가 뭉개짐", "extra_feature": "이목구비가 겹침",
         "broken_mouth": "입이 이상함", "extra_limb": "팔다리가 더 있음", "missing_limb": "팔다리가 모자람",
         "detached_part": "떨어진 부분", "floating_object": "떠 있는 물건", "garbled_text": "깨진 글자",
         "broken_object": "물건이 이상함", "wrong_subject": "설명과 다른 그림", "other": "그 밖의 문제"}
KIND = {"hand": "손", "face": "얼굴"}
COUNT = dict(caught="맞게 찾음", missed="놓침", false_alarm="잘못 지적함", agreed_ok="맞게 넘어감", unsure="모르겠다고 함")
e = html.escape
NAME = re.compile(r"[a-z0-9][a-z0-9_-]{0,39}")
SHA256 = re.compile(r"[0-9a-f]{64}")
JSON_LIMIT = 1_048_576
IMAGE_LIMIT = 16 * 1024 * 1024


def is_sha256(value):
    return type(value) is str and bool(SHA256.fullmatch(value))


def read_regular(path, what, limit=None):
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except FileNotFoundError:
        raise Stop(f"{what} missing") from None
    except OSError:
        raise Stop(f"{what} is not a regular file") from None
    with os.fdopen(fd, "rb") as f:
        info = os.fstat(f.fileno())
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1:
            raise Stop(f"{what} is not a single regular file")
        data = f.read() if limit is None else f.read(limit + 1)
    if limit is not None and len(data) > limit:
        raise Stop(f"{what} too large")
    return data


def load_json_dict(path, what):
    try:
        data = json.loads(read_regular(path, what, limit=JSON_LIMIT).decode("utf-8"))
    except (UnicodeDecodeError, ValueError):
        raise Stop(f"{what} is invalid") from None
    if not isinstance(data, dict):
        raise Stop(f"{what} is invalid")
    return data


def words(judgement):
    if not judgement:
        return ""
    text = ", ".join(ISSUE[i] for i in judgement["issues"])
    return e(" · ".join(x for x in (STATE[judgement["verdict"]], text) if x))


def figure(image, caption, size=900):
    return (f'<figure><img src="{sheet.data_uri(image, "JPEG", size)}" alt="{e(caption)}">'
            f"<figcaption>{e(caption)}</figcaption></figure>")


def picture(result, folder, person_override=None):
    folder = Path(folder)
    if not os.path.lexists(folder) or folder.is_symlink() or not folder.is_dir():
        raise Stop(f"{folder.name}: picture directory is invalid")
    name = result.get("name")
    if type(name) is not str or not NAME.fullmatch(name) or name != folder.name:
        raise Stop(f"{folder.name}: result.json name does not match directory")

    def load(fname):
        path = folder / fname
        if not os.path.lexists(path):
            return None
        return parts_.decode(read_regular(path, f"{name}: {fname}", limit=IMAGE_LIMIT))

    orig_data = read_regular(folder / "original.png", f"{name}: original.png", limit=IMAGE_LIMIT)
    orig_digest = hashlib.sha256(orig_data).hexdigest()
    original = parts_.decode(orig_data)
    orig_verified = False
    source_path = folder / "source.json"
    if os.path.lexists(source_path):
        source = load_json_dict(source_path, f"{name}: source.json")
        if not is_sha256(source.get("image_sha256")) or orig_digest != source["image_sha256"]:
            raise Stop(f"{name}: original.png differs from source.json")
        orig_verified = True
    if "original_sha256" in result:
        if not is_sha256(result["original_sha256"]) or orig_digest != result["original_sha256"]:
            raise Stop(f"{name}: original.png differs from result.json")
        orig_verified = True
    final, final_digest = None, None
    final_path = folder / "final.png"
    if "final_sha256" in result:
        if not is_sha256(result["final_sha256"]):
            raise Stop(f"{name}: final.png differs from result.json")
        data = read_regular(final_path, f"{name}: final.png", limit=IMAGE_LIMIT)
        final_digest = hashlib.sha256(data).hexdigest()
        if final_digest != result["final_sha256"]:
            raise Stop(f"{name}: final.png differs from result.json")
        final = parts_.decode(data)
    elif result["status"] != "looked" and os.path.lexists(final_path):
        final_digest = hashlib.sha256(read_regular(final_path, f"{name}: final.png", limit=IMAGE_LIMIT)).hexdigest()
    if result["status"] != "looked" and not result["edited"] and final_digest is not None and orig_digest != final_digest:
        raise Stop(f"{name}: original.png differs from final.png")
    person_path = folder / "person.json"
    person = load_json_dict(person_path, f"{name}: person.json") if os.path.lexists(person_path) else {}
    if person_override is not None:
        person = person_override
    boxes = original.copy()
    if result["parts"]:
        boxes = hands.overlay_boxes(original, [dict(id=p["id"], box=p["box"], score=p["score"], target=p["stop"] is None)
                                               for p in result["parts"].values()])
    out = [f"<section><h2>{e(result['name'])} <small>{e(STATUS[result['status']])} · ${result['usd']:.4f}</small></h2>"]
    if result["reasons"]:
        out.append("<p>" + e(", ".join(REASON[r] for r in dict.fromkeys(result["reasons"]))) + "</p>")
    if result["whole"]:
        out.append(f"<p>그림 전체: {words(result['whole'])}</p>")
    if not result["marked"]:
        out.append("<p>이 파일에는 AI 그림 표시가 없습니다.</p>")
    if not any(p["kind"] == "hand" for p in result["parts"].values()):
        out.append("<p>손을 찾지 못했습니다. 손이 보이는 그림이면 직접 봐 주세요.</p>")
    valid_final = (result["status"] != "looked" and orig_verified
                   and is_sha256(result.get("final_sha256"))
                   and final_digest == result["final_sha256"]
                   and is_sha256(person.get("final_sha256"))
                   and person["final_sha256"] == final_digest
                   and person.get("final") in ("accept", "reject"))
    if "final" in person and not valid_final:
        out.append("<p>사람이 본 뒤 마지막 그림이 바뀌었습니다. 이전 판정은 쓰지 않으니 다시 봐 주세요.</p>")
    elif "final" in person:
        out.append(f"<p>사람 판정: {'사용' if person['final'] == 'accept' else '사용 안 함'}</p>")
    out.append('<div class="grid">' + figure(boxes, "원본과 찾은 부분"))
    if final and result["edited"]:
        out.append(figure(final, "마지막 그림"))
    out.append("</div><table><tr><th>부분</th><th>AI 첫 판정</th><th>지금</th><th>사람</th><th>확대</th></tr>")
    for pid, p in result["parts"].items():
        views = figure(parts_.view(original, p["box"]), "처음", 360)
        for edit in (x for x in result["edits"] if x["part"] == pid):
            step = edit.get("step")
            if type(step) is not int or step < 1:
                raise Stop(f"{name}: result.json edits invalid")
            candidate = load(f"candidate-{step}.png")
            if candidate:
                views += figure(parts_.view(candidate, p["box"]), f"다시 그림 {step} · "
                                + ("씀" if edit["kept"] else "안 씀"), 360)
        now = STATE[p["state"]] + (f" · {STOP[p['stop']]}" if p["stop"] else "")
        out.append(f"<tr><td>{KIND[p['kind']]}<br><code>{e(pid)}</code></td><td>{words(p['before'])}</td>"
                   f"<td>{e(now)}<br>{words(p['after'])}</td><td>{e(STATE.get(person.get(pid), '-'))}</td>"
                   f'<td class="views">{views}</td></tr>')
    return "".join(out) + "</table></section>"


def render(rows, table, person_overrides=None):
    overrides = person_overrides or {}
    order = {"person": 0, "looked": 1, "fixed": 2, "clean": 3}
    rows = sorted(rows, key=lambda r: (order[r[0]["status"]], r[0]["name"]))
    score = "".join(f"<li>{KIND[k]}: " + ", ".join(f"{COUNT[c]} {n}" for c, n in row.items()) + "</li>"
                    for k, row in sorted(table.items()))
    return f"""<!doctype html>
<html lang="ko"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<meta name="robots" content="noindex,nofollow">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
<title>그림 검수 시트</title><style>
body{{font-family:system-ui,sans-serif;margin:16px;background:#111;color:#eee}}section{{border-top:1px solid #444;margin-top:24px}}
small{{font-weight:400;color:#bbb}}.grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(min(300px,100%),480px));gap:12px}}
figure{{margin:0}}img{{width:100%;height:auto;border-radius:6px}}figcaption{{font-size:13px;color:#bbb}}
table{{width:100%;border-collapse:collapse;margin-top:12px}}td,th{{border-top:1px solid #333;padding:8px;text-align:left;vertical-align:top}}
.views{{display:flex;flex-wrap:wrap;gap:8px}}.views figure{{width:220px}}
</style></head><body><h1>그림 검수 시트</h1>
<p>비공개입니다. AI 판정은 틀릴 수 있습니다. "문제를 찾지 못함"도 마지막에는 사람이 봅니다.</p>
<ul>{score or "<li>사람 판정이 아직 없어 AI 정확도를 알 수 없습니다.</li>"}</ul>
{"".join(picture(r, folder, overrides.get(r["name"])) for r, folder in rows)}
</body></html>
"""


def render_error(reason):
    return f"""<!doctype html>
<html lang="ko"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width">
<meta name="robots" content="noindex,nofollow">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
<title>그림 검수 시트</title><style>
body{{font-family:system-ui,sans-serif;margin:16px;background:#111;color:#eee}}
</style></head><body><h1>그림 검수 시트</h1>
<p>검증에 실패해 검수 시트를 만들지 못했습니다. 이전 승인·판정 표시는 쓸 수 없으니 파일과 기록을 확인해 주세요.</p>
<p>사유: {e(reason)}</p>
</body></html>
"""
