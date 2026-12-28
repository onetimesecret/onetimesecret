#!/usr/bin/env python3
"""Real-Caddy log redaction and request-ID correlation over bounded loopback HTTP.

Run: bin/testsuite caddy
Requires the example's Caddy build (including transform-encoder).
No Ruby, datastore, external upstream or TLS issuance.
"""

import http.client
import io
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
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
EXAMPLE = ROOT / "etc/examples/Caddyfile-example"


def snippet(text, name):
    match = re.search(
        r"^\(" + re.escape(name) + r"\) \{\n.*?^\}",
        text,
        re.MULTILINE | re.DOTALL,
    )
    if not match:
        raise AssertionError(f"Missing snippet: {name}")
    return match[0]


def response_request_id(headers):
    """Construct a canonical UUID header without returning incoming text."""
    try:
        number = int(uuid.UUID(headers.get("X-Request-ID", "")))
    except (AttributeError, TypeError, ValueError):
        return "upstream-generated"
    return str(uuid.UUID(int=number))


class CaddyLogRedactionTest(unittest.TestCase):
    def test_upstream_request_id_header_rejects_folding_and_controls(self):
        valid = str(uuid.uuid4())
        cases = [
            (f"X-Request-ID: {valid}\r\n\r\n", valid),
            (f"X-Request-ID: {valid.upper()}\r\n\r\n", valid),
            ("\r\n", "upstream-generated"),
            ("X-Request-ID: \r\n\r\n", "upstream-generated"),
            ("X-Request-ID: Request-ABC\r\n\r\n", "upstream-generated"),
            ("X-Request-ID: first\r\n continued\r\n\r\n", "upstream-generated"),
            ("X-Request-ID: first\n continued\r\n\r\n", "upstream-generated"),
            ("X-Request-ID: invalid\x00id\r\n\r\n", "upstream-generated"),
            ("X-Request-ID: invalid\x7fid\r\n\r\n", "upstream-generated"),
            ("X-Request-ID: " + "a" * 201 + "\r\n\r\n", "upstream-generated"),
        ]
        for raw_headers, expected in cases:
            with self.subTest(raw_headers=repr(raw_headers)):
                headers = http.client.parse_headers(io.BytesIO(raw_headers.encode("ascii")))
                handler = object.__new__(BaseHTTPRequestHandler)
                handler.request_version = "HTTP/1.1"
                handler.send_header("X-Request-ID", response_request_id(headers))
                self.assertEqual(
                    b"".join(handler._headers_buffer),
                    f"X-Request-ID: {expected}\r\n".encode("ascii"),
                )

    def test_example_and_live_logs(self):
        caddy = shutil.which("caddy")
        self.assertIsNotNone(
            caddy, "Install Caddy with the example's transform-encoder plugin"
        )
        source = EXAMPLE.read_text()
        observed = []
        responses = []
        marker = "private-saml-log-marker"
        location = f"/auth/sso/saml/callback?saml_handle={marker}"

        class Upstream(BaseHTTPRequestHandler):
            def do_GET(self):
                observed.append((
                    self.path, self.headers.get("Referer"), "",
                    self.headers.get("X-Request-ID"),
                ))
                self.send_response(303)
                self.send_header("Location", location)
                self.send_header("X-Request-ID", response_request_id(self.headers))
                self.end_headers()

            def do_POST(self):
                body = self.rfile.read(
                    int(self.headers.get("Content-Length", 0))
                ).decode()
                observed.append((
                    self.path, self.headers.get("Referer"), body,
                    self.headers.get("X-Request-ID"),
                ))
                self.send_response(303)
                self.send_header("Location", location)
                self.send_header("X-Request-ID", response_request_id(self.headers))
                self.end_headers()

            def log_message(self, *args):
                pass

        upstream = ThreadingHTTPServer(("127.0.0.1", 0), Upstream)
        thread = threading.Thread(target=upstream.serve_forever, daemon=True)
        thread.start()
        try:
            with tempfile.TemporaryDirectory(prefix="caddy-log-test-") as temp:
                directory = Path(temp)
                static = directory / "public" / "dist"
                static.mkdir(parents=True)
                (static / "asset.js").write_text("/* static fixture */")
                env = {
                    "PATH": os.environ.get("PATH", ""),
                    "HOME": temp,
                    "XDG_DATA_HOME": temp,
                    "XDG_CONFIG_HOME": temp,
                    "DOMAIN": "localhost",
                    "UPSTREAM_HOST": "127.0.0.1",
                    "UPSTREAM_PORT": str(upstream.server_port),
                }
                # Validate the complete example, not merely a hand-copied filter.
                validation = subprocess.run(
                    [
                        caddy,
                        "adapt",
                        "--config",
                        str(EXAMPLE),
                        "--adapter",
                        "caddyfile",
                        "--validate",
                    ],
                    env=env,
                    capture_output=True,
                    text=True,
                    timeout=20,
                )
                self.assertEqual(
                    validation.returncode,
                    0,
                    validation.stderr + validation.stdout,
                )
                print(
                    subprocess.check_output(
                        [caddy, "version"], text=True, timeout=5
                    ).strip()
                )
                runtime_log = re.search(
                    r"^\tlog \{\n.*?^\t\}", source, re.MULTILINE | re.DOTALL
                )[0]
                # Exercise the same runtime encoder with verbose proxy capture.
                runtime_log = runtime_log.replace("level INFO", "level DEBUG")
                # Ephemeral loopback listener; release just before Caddy binds it.
                with socket.socket() as reserved:
                    reserved.bind(("127.0.0.1", 0))
                    port = reserved.getsockname()[1]
                config = directory / "Caddyfile"
                config.write_text(
                    snippet(source, "onetime-log-redaction")
                    + "\n{\n admin off\n auto_https off\n"
                    + runtime_log
                    + "\n}\n"
                    + snippet(source, "onetime-logging")
                    + "\n"
                    + snippet(source, "onetime-headers")
                    + "\n"
                    + snippet(source, "onetime-proxy")
                    + "\n"
                    + f"http://127.0.0.1:{port} {{\n import onetime-logging\n"
                    + f' root * "{directory / "public"}"\n'
                    + " import onetime-headers test\n import onetime-proxy\n}\n"
                )
                log_path = directory / "logs"
                with log_path.open("w") as logs:
                    process = subprocess.Popen(
                        [
                            caddy,
                            "run",
                            "--config",
                            str(config),
                            "--adapter",
                            "caddyfile",
                        ],
                        env=env,
                        stdout=logs,
                        stderr=logs,
                    )
                    try:
                        deadline = time.monotonic() + 10
                        while True:
                            self.assertIsNone(
                                process.poll(), log_path.read_text()
                            )
                            try:
                                with socket.create_connection(
                                    ("127.0.0.1", port), timeout=0.2
                                ):
                                    break
                            except OSError:
                                if time.monotonic() >= deadline:
                                    self.fail(
                                        "Caddy did not start within 10 seconds"
                                    )
                                time.sleep(0.05)

                        def request(path, method="GET", body=None):
                            connection = http.client.HTTPConnection(
                                "127.0.0.1", port, timeout=3
                            )
                            try:
                                connection.request(
                                    method,
                                    path,
                                    body=body,
                                    headers={
                                        "Referer": location,
                                        "Content-Type": "application/x-www-form-urlencoded",
                                        "X-Request-ID": "client-supplied-request-id",
                                    },
                                )
                                response = connection.getresponse()
                                response.read()
                                responses.append((
                                    response.getheader("X-Request-ID"),
                                    response.getheader("O-Request-ID"),
                                ))
                                return response.status, response.getheader(
                                    "Location"
                                )
                            finally:
                                connection.close()

                        paths = [
                            f"/auth/sso/saml/callback?saml_handle={marker}&SAMLResponse={marker}",
                            f"/auth/sso/renamed/callback?%73aml_handle={marker}&saml_handle={marker}",
                            f"/ordinary?bad=%ZZ&unknown={marker}",
                            f"/api/v3/secret?SAMLResponse={marker}",
                            "/favicon.ico",
                            # An identifier in the path, in each spelling that
                            # reaches the same page.
                            f"/secret/{marker}",
                            f"/api/v3/receipt/{marker}/burn",
                            f"/api/colonel/secrets/{marker}",
                            f"/SECRET/{marker}",
                            f"/%73ecret/{marker}",
                            f"/api/v3/r%65ceipt/{marker}",
                            f"/secret%2F{marker}",
                            f"/secret%5C{marker}?a={marker}",
                        ]
                        for path in paths:
                            self.assertEqual(request(path), (303, location))
                        body = f"SAMLResponse={marker}"
                        self.assertEqual(
                            request(paths[0], "POST", body), (303, location)
                        )
                        self.assertEqual(
                            [item[0] for item in observed], paths + [paths[0]]
                        )
                        self.assertTrue(
                            all(item[1] == location for item in observed)
                        )
                        self.assertEqual(observed[-1][2], body)
                        for request_id, edge_id in responses:
                            self.assertEqual(request_id, edge_id)
                            self.assertEqual(str(uuid.UUID(request_id)), request_id)
                            self.assertNotEqual(request_id, "client-supplied-request-id")
                        self.assertEqual(
                            [item[3] for item in observed],
                            [item[0] for item in responses],
                        )
                        self.assertEqual(request("/dist/asset.js"), (200, None))
                        self.assertEqual(responses[-1][0], responses[-1][1])
                        self.assertEqual(
                            str(uuid.UUID(responses[-1][0])), responses[-1][0]
                        )
                        # The static request bypassed the application upstream.
                        self.assertEqual(len(observed), len(paths) + 1)
                        # An unavailable upstream exercises the runtime error logger,
                        # not just successful access-log serialization.
                        upstream.shutdown()
                        upstream.server_close()
                        self.assertEqual(request(paths[0])[0], 502)
                        self.assertEqual(responses[-1][0], responses[-1][1])
                        self.assertEqual(
                            str(uuid.UUID(responses[-1][0])), responses[-1][0]
                        )
                    finally:
                        process.terminate()
                        try:
                            process.wait(timeout=5)
                        except subprocess.TimeoutExpired:
                            process.kill()
                            process.wait(timeout=5)
                output = log_path.read_text()
                self.assertNotIn(marker, output)
                records = [
                    json.loads(line)
                    for line in output.splitlines()
                    if line.startswith("{")
                ]
                access = [
                    record
                    for record in records
                    if record.get("logger", "").startswith("http.log.access")
                ]
                errors = [
                    record
                    for record in records
                    if record.get("logger", "").startswith("http.log.error")
                ]
                self.assertGreaterEqual(len(access), 6, output)
                logged_ids = {record["request_id"] for record in access}
                self.assertEqual(logged_ids, {item[0] for item in responses})
                self.assertEqual(len(logged_ids), len(responses))
                self.assertTrue(errors, output)
                for record in access + errors:
                    self.assertNotIn("?", record["request"]["uri"])
                    self.assertNotIn("Referer", record["request"]["headers"])
                    self.assertNotIn("Location", record.get("resp_headers", {}))
                self.assertEqual(
                    [record["request"]["uri"] for record in access][: len(paths)],
                    [
                        "/auth/sso/saml/callback",
                        "/auth/sso/renamed/callback",
                        "/ordinary",
                        "/api/v3/secret",
                        "/favicon.ico",
                        "/secret",
                        "/api/v3/receipt",
                        "/api/colonel/secrets",
                        "/SECRET",
                        "/",
                        "/api/v3/r",
                        "/secret",
                        "/secret",
                    ],
                )
                roundtrips = [
                    record
                    for record in records
                    if record.get("msg") == "upstream roundtrip"
                ]
                self.assertTrue(roundtrips, output)
                for record in roundtrips:
                    self.assertNotIn("Location", record.get("headers", {}))
                timeline = [
                    line
                    for line in output.splitlines()
                    if not line.startswith("{")
                ]
                self.assertTrue(
                    any("GET /api/v3/secret 303" in line for line in timeline),
                    output,
                )
                self.assertTrue(
                    all("?" not in line for line in timeline), output
                )
        finally:
            upstream.shutdown()
            upstream.server_close()
            thread.join(timeout=5)


if __name__ == "__main__":
    unittest.main()
