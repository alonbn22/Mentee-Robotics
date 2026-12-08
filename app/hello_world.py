#!/usr/bin/env python3
"""Hello-world microservice that reports its own version. Standard library only."""
# ponytail: stdlib http.server is enough for hello-world; move to gunicorn/uvicorn when this becomes a real service
import html
import json
import os
import signal
import socket
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = os.environ.get("APP_VERSION", "0.0.0-dev")
HOSTNAME = socket.gethostname()  # the pod name in Kubernetes
QUIET_PATHS = ("/healthz", "/metrics")

# Colours are Radix "slate" + "blue" steps (surface / line / ink / accent), light and dark.
_CSS = """
:root{color-scheme:light dark;--surface:#fcfcfd;--line:#d9d9e0;--ink:#1c2024;--muted:#60646c;--accent:#0d74ce}
@media (prefers-color-scheme:dark){:root{--surface:#111113;--line:#363a3f;--ink:#edeef0;--muted:#b0b4ba;--accent:#70b8ff}}
*{box-sizing:border-box}
body{margin:0;min-height:100vh;display:grid;place-items:center;padding:1.5rem;background:var(--surface);color:var(--ink);
font:1rem/1.5 system-ui,-apple-system,"Segoe UI",Roboto,sans-serif}
main{width:100%;max-width:26rem}
h1{margin:0;font-size:1rem;font-weight:400;color:var(--muted)}
.version{margin:.25rem 0 2rem;font-size:clamp(3rem,18vw,4.5rem);font-weight:700;line-height:1.1;letter-spacing:-.03em;
font-variant-numeric:tabular-nums;overflow-wrap:anywhere}
dl{margin:0 0 1.5rem;padding:1rem 0;border-block:1px solid var(--line)}
dt{color:var(--muted)}
dd{margin:0;font-family:ui-monospace,SFMono-Regular,Menlo,Consolas,monospace;overflow-wrap:anywhere}
nav{display:flex;flex-wrap:wrap;gap:.5rem 1.5rem}
a{color:var(--accent);text-underline-offset:.2em}
a:focus-visible{outline:2px solid var(--accent);outline-offset:3px;border-radius:2px}
"""

HTML_HEADERS = {
    # The page is fully self-contained: no scripts, nothing loaded from anywhere.
    "Content-Security-Policy": "default-src 'none'; style-src 'unsafe-inline'",
    "X-Content-Type-Options": "nosniff",
}


def page() -> str:
    version, host = html.escape(VERSION), html.escape(HOSTNAME)
    return f"""<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>hello-world {version}</title>
<style>{_CSS}</style>
</head>
<body>
<main>
<h1>Hello, World!</h1>
<p class="version" aria-label="Version {version}">v{version}</p>
<dl><dt>Served by</dt><dd>{host}</dd></dl>
<nav aria-label="Endpoints"><a href="/version">/version</a><a href="/healthz">/healthz</a><a href="/metrics">/metrics</a></nav>
</main>
</body>
</html>
"""

# Only known paths are counted, so a scanner cannot create unbounded label values.
_requests = {"/": 0, "/version": 0, "/healthz": 0, "/metrics": 0}
_lock = threading.Lock()


def metrics() -> str:
    with _lock:
        counts = dict(_requests)
    lines = [
        "# HELP app_info Build information.",
        "# TYPE app_info gauge",
        # json.dumps gives a quoted, escaped string, which is what a label value needs.
        f"app_info{{version={json.dumps(VERSION)}}} 1",
        "# HELP hello_requests_total Requests served, by path.",
        "# TYPE hello_requests_total counter",
    ]
    lines += [f'hello_requests_total{{path="{p}"}} {n}' for p, n in counts.items()]
    return "\n".join(lines) + "\n"


class Handler(BaseHTTPRequestHandler):
    timeout = 10  # drop clients that stall mid-request instead of holding a thread
    server_version = "hello-world"
    sys_version = ""  # do not advertise the Python version

    def do_GET(self):
        path = self.path.split("?", 1)[0]
        if path not in _requests:
            return self._send(404, "not found\n")
        with _lock:
            _requests[path] += 1
        if path == "/":
            self._send(200, page(), "text/html; charset=utf-8", HTML_HEADERS)
        elif path == "/version":
            self._send(200, json.dumps({"version": VERSION}) + "\n", "application/json")
        elif path == "/healthz":
            self._send(200, "ok\n")
        else:
            self._send(200, metrics(), "text/plain; version=0.0.4")

    def _send(self, status, body, content_type="text/plain; charset=utf-8", headers=None):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
        for name, value in (headers or {}).items():
            self.send_header(name, value)
        self.end_headers()
        self.wfile.write(data)

    def log_message(self, fmt, *args):
        # A malformed or timed-out request has no path yet; still log it.
        if getattr(self, "path", "").split("?", 1)[0] not in QUIET_PATHS:
            print(f"{self.address_string()} {fmt % args}", flush=True)


def make_server(port: int) -> ThreadingHTTPServer:
    server = ThreadingHTTPServer(("0.0.0.0", port), Handler)
    server.daemon_threads = False  # server_close() waits for in-flight requests
    return server


def main() -> int:
    if "--version" in sys.argv[1:]:
        print(VERSION)
        return 0
    server = make_server(int(os.environ.get("PORT", "8080")))

    def stop(signum, _frame):
        print(f"signal {signum}: shutting down", flush=True)
        # shutdown() blocks until serve_forever() returns, so it cannot run on this thread.
        threading.Thread(target=server.shutdown, daemon=True).start()

    signal.signal(signal.SIGTERM, stop)
    signal.signal(signal.SIGINT, stop)
    print(f"hello-world {VERSION} listening on :{server.server_port}", flush=True)
    server.serve_forever()
    server.server_close()
    return 0


if __name__ == "__main__":
    sys.exit(main())
