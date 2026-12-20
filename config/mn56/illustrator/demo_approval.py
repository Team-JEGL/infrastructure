"""Unprivileged, ephemeral browser demo. Only synthetic fal responses."""
import contextlib
from http.server import BaseHTTPRequestHandler, HTTPServer
import io
import json
import os
from pathlib import Path
import tempfile
from unittest.mock import patch

import approval
import verify


class Demo(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def reply(self, body):
        self.send_response(200)
        self.send_header("Content-Type", "text/html; charset=utf-8")
        self.send_header("X-Frame-Options", "DENY")
        self.send_header("Cache-Control", "no-store")
        self.end_headers()
        self.wfile.write(body.encode())

    def do_GET(self):
        if self.path != "/" or self.headers.get("Host") != "localhost:8765":
            self.send_error(404)
            return
        page = Path(__file__).with_name("approve.html").read_text()
        # Demo only. The production page has no network or form submission.
        page = page.replace("form-action 'none'", "form-action 'self'").replace(
            "<h1>", "<h1>모의 실험 · ").replace(
            '<textarea id="answer"', '<form method="post"><textarea name="response" id="answer"').replace(
            '</textarea></label>\n<pre id="digest">',
            '</textarea><button>모의 검증기로 전달</button></form></label>\n<pre id="digest">')
        self.reply(page.replace("</script>", f"""
input.value = {json.dumps(self.server.request_state.options())}
input.oninput()
</script>"""))

    def do_POST(self):
        from urllib.parse import parse_qs
        try:
            approval.admin.require(self.headers.get("Origin") == approval.ORIGIN and self.path == "/")
            size = int(self.headers["Content-Length"])
            approval.admin.require(0 < size < 32768)
            raw = parse_qs(self.rfile.read(size).decode())["response"][0].encode()
            request = self.server.request_state
            if request.pin is None:
                with contextlib.redirect_stdout(io.StringIO()) as out:
                    request.accept(raw)
                # Isolated demo trust only, never write an administrator pin.
                approval.admin.save(approval.STORE / "owner.json", out.getvalue().splitlines()[1].encode())
                self.server.request_state = approval.Request()
                self.reply('<a href="/">모의 등록 완료 · 1회 승인으로 이동</a>')
                return
            request.accept(raw)
            with patch.dict(os.environ, FAL_KEY="fake-only", clear=True), \
                    patch.object(verify, "get_status", side_effect=[401, 200]):
                approval.admin.require(verify.fal())
            self.reply("모의 fal PASS · 소진 완료")
        except Exception:
            self.reply("FAIL")
        self.server.finished = True


if __name__ == "__main__":
    import signal
    signal.alarm(600)
    if os.geteuid() == 0:
        raise SystemExit("Unprivileged demo only")
    with tempfile.TemporaryDirectory() as tmp, HTTPServer(("127.0.0.1", 8765), Demo) as server:
        approval.STORE = Path(tmp)
        approval.admin.ROOT = (os.getuid(), os.getgid())
        server.request_state = approval.Request(True)
        server.finished = False
        print(approval.ORIGIN, flush=True)
        while not server.finished:
            server.handle_request()
