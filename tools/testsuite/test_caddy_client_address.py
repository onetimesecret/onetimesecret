#!/usr/bin/env python3
"""What the example Caddyfile tells the application about the client.

Run: bin/testsuite caddy
Any Caddy build will do, but the rate limit test is skipped without the
caddy-ratelimit plugin. Loopback only: no Ruby, datastore or TLS.

The `servers` options and the (onetime-proxy) snippet are read from the
example, so the test runs the rules that ship. CADDY_TRUSTED_PROXIES decides
whether the test client counts as a proxy in front of Caddy.
"""

import json
import os
import re
import shutil
import socket
import subprocess
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXAMPLE = ROOT / "etc/examples/Caddyfile-example"
ELSEWHERE = "192.0.2.0/24"
COUNTRY_HEADERS = [
    "CF-IPCountry",
    "CloudFront-Viewer-Country",
    "Country-Code",
    "Fastly-Client-IP-Country",
    "Fastly-Geo-Country",
    "O-Geo-Country",
    "X-Akamai-Edgescape",
    "X-Azure-ClientIP-Country",
    "X-Country-Code",
    "X-Geo-Country",
    "X-Vercel-IP-Country",
]


def block(text, opening):
    """The block that starts with this line and ends at its indentation."""
    indent = re.match(r"\t*", opening)[0]
    match = re.search(
        "^" + re.escape(opening) + r"\n.*?^" + indent + r"\}$",
        text,
        re.MULTILINE | re.DOTALL,
    )
    if not match:
        raise AssertionError(f"Missing block: {opening.strip()}")
    return match[0]


class CaddyClientAddressTest(unittest.TestCase):
    def setUp(self):
        self.caddy = shutil.which("caddy")
        self.assertIsNotNone(self.caddy, "Install Caddy")

    def config(self, port, root=False):
        source = EXAMPLE.read_text()
        snippets = ["onetime-root"] * root + ["onetime-proxy"]
        return (
            "{\n\tadmin off\n\tauto_https off\n"
            + block(source, "\tservers {")
            + "\n}\n"
            + "\n".join(block(source, f"({name}) {{") for name in snippets)
            + f"\nhttp://:{port} {{\n\tbind 127.0.0.1\n"
            + "".join(f"\timport {name}\n" for name in snippets)
            + "}\n"
        )

    def environment(self, home, upstream_port, trusted):
        env = {
            "PATH": os.environ.get("PATH", ""),
            "HOME": home,
            "XDG_DATA_HOME": home,
            "XDG_CONFIG_HOME": home,
            "UPSTREAM_HOST": "127.0.0.1",
            "UPSTREAM_PORT": str(upstream_port),
        }
        if trusted is not None:
            env["CADDY_TRUSTED_PROXIES"] = trusted
        return env

    @contextmanager
    def edge(self, trusted, root=False):
        """Yields a function that sends raw headers and returns those the app got."""
        received = []

        class Upstream(BaseHTTPRequestHandler):
            def do_GET(self):
                received.append(list(self.headers.items()))
                self.send_response(204)
                self.end_headers()

            def log_message(self, *args):
                pass

        upstream = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        with socket.socket() as reserved:
            reserved.bind(("127.0.0.1", 0))
            port = reserved.getsockname()[1]
        with tempfile.TemporaryDirectory(prefix="caddy-client-") as temp:
            config = Path(temp) / "Caddyfile"
            config.write_text(self.config(port, root))
            log_path = Path(temp) / "log"
            with log_path.open("w") as log:
                process = subprocess.Popen(
                    [self.caddy, "run", "--config", str(config), "--adapter", "caddyfile"],
                    env=self.environment(temp, upstream.server_port, trusted),
                    stdout=log,
                    stderr=log,
                )
            try:
                deadline = time.monotonic() + 10
                while True:
                    self.assertIsNone(process.poll(), log_path.read_text())
                    try:
                        socket.create_connection(("127.0.0.1", port), 0.2).close()
                        break
                    except OSError:
                        if time.monotonic() >= deadline:
                            self.fail("Caddy did not start within 10 seconds")
                        time.sleep(0.05)

                def status(path, *lines):
                    received.clear()
                    head = [f"GET {path} HTTP/1.1", "Host: example.com", "Connection: close"]
                    with socket.create_connection(("127.0.0.1", port), 3) as conn:
                        conn.sendall("\r\n".join([*head, *lines, "", ""]).encode())
                        reply = conn.makefile("rb").readline()
                    return int(reply.split()[1])

                def send(*lines):
                    self.assertEqual(status("/", *lines), 204)
                    self.assertEqual(len(received), 1)
                    return received[0]

                send.status = status
                yield send
            finally:
                process.terminate()
                try:
                    process.wait(timeout=5)
                except subprocess.TimeoutExpired:
                    process.kill()
                    process.wait(timeout=5)
                upstream.shutdown()
                upstream.server_close()

    def values(self, headers, name):
        return [value for key, value in headers if key.lower() == name.lower()]

    def test_only_loopback_is_a_trusted_proxy_by_default(self):
        with tempfile.TemporaryDirectory(prefix="caddy-client-") as temp:
            config = Path(temp) / "Caddyfile"
            config.write_text(self.config(8080))
            adapted = subprocess.run(
                [self.caddy, "adapt", "--config", str(config), "--adapter", "caddyfile"],
                env=self.environment(temp, 1, None),
                capture_output=True,
                text=True,
                timeout=20,
            )
        self.assertEqual(adapted.returncode, 0, adapted.stderr)
        server = json.loads(adapted.stdout)["apps"]["http"]["servers"]["srv0"]
        loopback = ["127.0.0.1/32", "::1/128"]
        self.assertEqual(server["trusted_proxies"], {"ranges": loopback, "source": "static"})
        self.assertEqual(server["trusted_proxies_strict"], 1)
        # Caddy 2.11.4 drops these names by itself; older builds need the rule.
        self.assertIn('"delete": ["*_*"]', json.dumps(server))
        self.assertIn(f'"remote_ip": {{"ranges": {json.dumps(loopback)}}}', json.dumps(server))

    def test_a_client_does_not_choose_its_address(self):
        with self.edge(ELSEWHERE) as send:
            headers = send(
                "X-Forwarded-For: 203.0.113.9",
                "X-Real-IP: 203.0.113.9",
                "X_Forwarded_For: 203.0.113.9",
            )
        self.assertEqual(self.values(headers, "X-Forwarded-For"), ["127.0.0.1"])
        self.assertEqual(self.values(headers, "X-Real-IP"), ["127.0.0.1"])
        self.assertNotIn("203.0.113.9", str(headers))

    def test_a_listed_proxy_names_the_client(self):
        with self.edge("127.0.0.1/32 10.0.0.0/8") as send:
            # The client wrote the first entry; the two proxies appended theirs.
            headers = send("X-Forwarded-For: 203.0.113.9, 198.51.100.7, 10.0.0.5")
        self.assertEqual(self.values(headers, "X-Forwarded-For"), ["198.51.100.7"])
        self.assertEqual(self.values(headers, "X-Real-IP"), ["198.51.100.7"])

    def test_country_headers_come_from_a_listed_proxy_only(self):
        lines = [f"{name}: NL" for name in COUNTRY_HEADERS]
        with self.edge(ELSEWHERE) as send:
            headers = send(*lines)
            for name in COUNTRY_HEADERS:
                self.assertFalse(any(self.values(headers, name)), name)
        with self.edge("127.0.0.1/32") as send:
            headers = send(*lines)
            for name in COUNTRY_HEADERS:
                self.assertEqual(self.values(headers, name), ["NL"], name)

    def test_names_with_an_underscore_do_not_reach_the_application(self):
        lines = ["X_Forwarded_Port: 8443", "X-Forwarded_Port: 8443", "CF_IPCountry: NL"]
        for trusted in (ELSEWHERE, "127.0.0.1/32"):
            with self.subTest(trusted=trusted), self.edge(trusted) as send:
                headers = send(*lines, "X-Forwarded-Port: 8443", "O-Kept: yes")
                self.assertEqual([key for key, _ in headers if "_" in key], [])
                self.assertEqual(self.values(headers, "X-Forwarded-Port"), [])
                self.assertEqual(self.values(headers, "O-Kept"), ["yes"])

    def test_health_is_closed_to_private_clients_of_the_proxy(self):
        paths = [
            "/health",
            "/health/",
            "/health/advanced",
            "/HEALTH",
            "/auth/health",
            "/%68ealth",
            "/health%2Fadvanced",
            "//health",
            "/x/../health/advanced",
            "/x/%2e%2e/health",
            "/x%5C..%5Chealth",
            "/%2568ealth",
            "/he%00alth",
        ]
        with self.edge("127.0.0.1/32") as send:
            for client in ("192.168.1.50", "172.18.0.1", "169.254.1.1", "fd00::1", "::ffff:192.168.1.50"):
                for path in paths:
                    with self.subTest(client=client, path=path):
                        self.assertEqual(send.status(path, f"X-Forwarded-For: {client}"), 403)
                for path in ("/", "/secret/abc", "/dist/assets/health-1a.js", "/healthy"):
                    self.assertEqual(send.status(path, f"X-Forwarded-For: {client}"), 204, path)
            # The application decides about the others.
            self.assertEqual(send.status("/health", "X-Forwarded-For: 203.0.113.9"), 204)

    def test_rate_limits_count_per_client(self):
        modules = subprocess.check_output([self.caddy, "list-modules"], text=True, timeout=10)
        if "http.handlers.rate_limit" not in modules:
            self.skipTest("needs the caddy-ratelimit plugin")
        with self.edge("127.0.0.1/32", root=True) as send:

            def sign_in(client):
                return send.status("/auth/login", f"X-Forwarded-For: {client}")

            self.assertEqual([sign_in("203.0.113.9") for _ in range(6)], [204] * 5 + [429])
            self.assertEqual(sign_in("198.51.100.7"), 204)


if __name__ == "__main__":
    unittest.main()
