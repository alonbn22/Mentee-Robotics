#!/usr/bin/env python3
"""Hello-world microservice that reports its own version. Standard library only."""
# ponytail: stdlib http.server is enough for hello-world; move to gunicorn/uvicorn when this becomes a real service
import json
import os
import signal
import sys
import threading
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

VERSION = os.environ.get("APP_VERSION", "0.0.0-dev")
QUIET_PATHS = ("/healthz", "/metrics")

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
            self._send(200, f"Hello, World! (version {VERSION})\n")
        elif path == "/version":
            self._send(200, json.dumps({"version": VERSION}) + "\n", "application/json")
        elif path == "/healthz":
            self._send(200, "ok\n")
        else:
            self._send(200, metrics(), "text/plain; version=0.0.4")

    def _send(self, status, body, content_type="text/plain; charset=utf-8"):
        data = body.encode()
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(data)))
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
