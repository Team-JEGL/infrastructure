"""One private, self-contained HTML comparison sheet (images embedded, no external requests)."""
import base64
import html
import io
import json


def data_uri(image, fmt="PNG", max_side=None):
    if max_side and max(image.size) > max_side:
        image = image.copy()
        image.thumbnail((max_side, max_side))
    buf = io.BytesIO()
    if fmt == "JPEG":
        image.convert("RGB").save(buf, "JPEG", quality=92)
    else:
        image.save(buf, "PNG")
    return f"data:image/{fmt.lower()};base64," + base64.b64encode(buf.getvalue()).decode()


def render(title, panels, facts):
    """panels: [(caption, PIL image or None, fmt)]; facts: JSON-able dict shown verbatim."""
    cells = []
    for caption, image, fmt in panels:
        body = (f'<img src="{data_uri(image, fmt)}" alt="{html.escape(caption)}">' if image is not None
                else '<div class="empty">아직 없음</div>')
        cells.append(f"<figure>{body}<figcaption>{html.escape(caption)}</figcaption></figure>")
    return f"""<!doctype html>
<html lang="ko"><head><meta charset="utf-8">
<meta name="robots" content="noindex,nofollow">
<meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline'">
<title>{html.escape(title)}</title>
<style>
body{{font-family:system-ui,sans-serif;margin:16px;background:#111;color:#eee}}
.grid{{display:grid;grid-template-columns:repeat(auto-fill,minmax(420px,1fr));gap:12px}}
figure{{margin:0;background:#1c1c1c;padding:8px;border-radius:6px}}
img{{width:100%;height:auto;image-rendering:auto}}
figcaption{{margin-top:6px;font-size:14px}}
.empty{{height:200px;display:flex;align-items:center;justify-content:center;color:#888}}
pre{{background:#1c1c1c;padding:12px;overflow:auto;font-size:12px}}
</style></head><body>
<h1>{html.escape(title)}</h1>
<p>비공개 비교 시트입니다. 외부로 공유하지 마세요.</p>
<div class="grid">{''.join(cells)}</div>
<h2>기록</h2><pre>{html.escape(json.dumps(facts, ensure_ascii=False, indent=2, sort_keys=True))}</pre>
</body></html>
"""
