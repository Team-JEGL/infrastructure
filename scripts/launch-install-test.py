"""HTTPS stand-in for github.com and its asset host. Used by launch-install-test.sh only.

Serves WORK/www/SERVICE/vVERSION/FILE. WORK/mode holds "MODE FILE-SUFFIX" and breaks matching files.
"""
import http.server
import pathlib
import ssl
import sys
import time

work = pathlib.Path(sys.argv[1])
ASSETS = "release-assets.githubusercontent.com"
PREFIX, INFIX = "/Team-JEGL/", "/releases/download/"


class Handler(http.server.BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def reply(self, code, headers=(), body=b""):
        self.send_response(code)
        for name, value in (dict(headers) if "Transfer-Encoding" in dict(headers) else {"Content-Length": len(body), **dict(headers)}).items():
            self.send_header(name, str(value))
        self.end_headers()
        self.wfile.write(body)

    def do_GET(self):
        host, path = self.headers["Host"], self.path.split("?")[0]
        secret = any(name in self.headers for name in ("Authorization", "Cookie"))
        with open(work / "requests", "a") as log:
            log.write(f"{host} {path}{' CREDENTIALS' if secret else ''}\n")
        mode, _, suffix = (work / "mode").read_text().strip().partition(" ")
        if not suffix or not path.endswith(suffix):
            mode = "ok"
        if host == "github.com" and path.startswith(PREFIX) and INFIX in path:
            name = path[len(PREFIX):].replace(INFIX, "/")
            if not (work / "www" / name).is_file():
                return self.reply(404, body=b"Not Found")
            target = {
                "other-host": "https://evil.example.test",
                "lookalike": f"https://{ASSETS}.example.test",
                "userinfo": f"https://{ASSETS}@evil.example.test",
                "plain-http": f"http://{ASSETS}",
            }.get(mode, f"https://{ASSETS}")
            return self.reply(302, {"Location": f"{target}/{name}?sig=temporary"})
        file = work / "www" / path.lstrip("/")
        if host != ASSETS or not file.is_file():
            return self.reply(404)
        body = file.read_bytes()
        if mode == "second-redirect":
            return self.reply(302, {"Location": "https://evil.example.test/"})
        if mode == "error":
            return self.reply(503)
        if mode == "truncated":
            self.reply(200, {"Content-Length": len(body)}, body[: len(body) // 2])
            self.wfile.flush()
            self.connection.unwrap()  # A clean TLS end, so that only the length shows the loss.
            return None
        if mode == "huge":
            return self.reply(200, {"Content-Length": 1 << 40})
        if mode == "endless":  # No length announced, so the limit has to stop the transfer.
            return self.reply(200, {"Transfer-Encoding": "chunked"}, b"4000\r\n" + b" " * 0x4000 + b"\r\n0\r\n\r\n")
        if mode == "slow":
            self.reply(200, {"Content-Length": len(body)}, body[:10])
            self.wfile.flush()
            time.sleep(10)
            return None
        return self.reply(200, body=body)


class Server(http.server.ThreadingHTTPServer):
    daemon_threads = True

    def handle_error(self, *_):  # Clients that hang up are part of the test.
        pass


server = Server(("127.0.0.1", 0), Handler)
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(work / "tls.crt", work / "tls.key")
server.socket = context.wrap_socket(server.socket, server_side=True)
(work / "port.new").write_text(str(server.server_port))
(work / "port.new").rename(work / "port")
server.serve_forever()
