import json
import os
import subprocess
import sys
import threading
import unittest
import unittest.mock
import urllib.error
import urllib.request

import hello_world

SCRIPT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "hello_world.py")


class HelloWorldTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.server = hello_world.make_server(0)
        cls.base = f"http://127.0.0.1:{cls.server.server_port}"
        threading.Thread(target=cls.server.serve_forever, daemon=True).start()

    @classmethod
    def tearDownClass(cls):
        cls.server.shutdown()
        cls.server.server_close()

    def get(self, path):
        with urllib.request.urlopen(self.base + path, timeout=5) as r:
            return r.status, r.headers.get("Content-Type"), r.read().decode()

    def test_root(self):
        with urllib.request.urlopen(self.base + "/", timeout=5) as r:
            body = r.read().decode()
            self.assertEqual(r.status, 200)
            self.assertTrue(r.headers.get("Content-Type").startswith("text/html"))
            self.assertEqual(
                r.headers.get("Content-Security-Policy"), "default-src 'none'; style-src 'unsafe-inline'"
            )
            self.assertEqual(r.headers.get("X-Content-Type-Options"), "nosniff")
        self.assertIn("Hello, World!", body)
        self.assertIn(hello_world.VERSION, body)
        self.assertIn(hello_world.HOSTNAME, body)

    def test_page_escapes_dynamic_values(self):
        with unittest.mock.patch.multiple(hello_world, VERSION="<b>1</b>", HOSTNAME='"><script>'):
            body = hello_world.page()
        self.assertNotIn("<b>", body)
        self.assertNotIn("<script>", body)

    def test_version(self):
        status, ctype, body = self.get("/version")
        self.assertEqual(status, 200)
        self.assertEqual(ctype, "application/json")
        self.assertEqual(json.loads(body), {"version": hello_world.VERSION})

    def test_healthz(self):
        self.assertEqual(self.get("/healthz")[::2], (200, "ok\n"))

    def test_metrics(self):
        self.get("/")
        _, _, body = self.get("/metrics")
        self.assertIn(f'app_info{{version="{hello_world.VERSION}"}} 1', body)
        self.assertIn("# TYPE hello_requests_total counter", body)
        count = next(l for l in body.splitlines() if l.startswith('hello_requests_total{path="/"}'))
        self.assertGreaterEqual(int(count.split()[-1]), 1)

    def test_unknown_path_is_404_and_not_counted(self):
        with self.assertRaises(urllib.error.HTTPError) as ctx:
            self.get("/nope")
        self.assertEqual(ctx.exception.code, 404)
        self.assertNotIn("/nope", self.get("/metrics")[2])

    def test_version_flag_honours_app_version(self):
        def run(env):
            return subprocess.run(
                [sys.executable, SCRIPT, "--version"], env=env, capture_output=True, text=True, check=True
            ).stdout.strip()

        env = {k: v for k, v in os.environ.items() if k != "APP_VERSION"}
        self.assertEqual(run(env), "0.0.0-dev")
        self.assertEqual(run({**env, "APP_VERSION": "9.8.7"}), "9.8.7")


if __name__ == "__main__":
    unittest.main()
