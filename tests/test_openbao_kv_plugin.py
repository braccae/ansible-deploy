#!/usr/bin/env python3
"""Tests for plugins/vars/openbao_kv.py and scripts/migrate_vars_to_openbao.py.

Uses an in-process mock OpenBao KV v2 HTTP server with fake non-secret test data
to prove:
- Migration script writes nested YAML structures and passes exact parity verify.
- service_tokens path is never touched or allowed.
- Ansible resolves group_vars/all, group_vars/<group>, and host_vars/<host>
  with correct precedence via ansible-inventory.
- Missing token does not break ansible-inventory when strict=false.
- Secret values are never logged or printed by the migration script or plugin.
"""

from __future__ import annotations

import json
import os
import subprocess
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from urllib.parse import parse_qs, unquote, urlparse

REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
MIGRATE_SCRIPT = os.path.join(REPO_ROOT, "scripts", "migrate_vars_to_openbao.py")
TEST_TOKEN = "test-openbao-token-value"


class MockOpenBaoServer:
    def __init__(self) -> None:
        self.store: dict[str, dict] = {}
        self.requests: list[tuple[str, str]] = []
        outer = self

        class Handler(BaseHTTPRequestHandler):
            def log_message(self, format: str, *args) -> None:
                return

            def _check_auth(self) -> bool:
                if self.headers.get("X-Vault-Token") != TEST_TOKEN:
                    self.send_response(403)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(b'{"errors":["permission denied"]}')
                    return False
                return True

            def _send_json(self, code: int, payload: dict) -> None:
                body = json.dumps(payload).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:
                parsed = urlparse(self.path)
                outer.requests.append(("GET", self.path))
                if not self._check_auth():
                    return

                qs = parse_qs(parsed.query)
                if parsed.path.startswith("/v1/kv/metadata/") and qs.get("list") == ["true"]:
                    prefix = unquote(parsed.path[len("/v1/kv/metadata/") :]).strip("/") + "/"
                    names = sorted(
                        {
                            key[len(prefix) :].split("/", 1)[0]
                            for key in outer.store
                            if key.startswith(prefix)
                        }
                    )
                    if not names:
                        self._send_json(404, {"errors": []})
                        return
                    self._send_json(200, {"data": {"keys": names}})
                    return

                if parsed.path.startswith("/v1/kv/data/"):
                    key = unquote(parsed.path[len("/v1/kv/data/") :]).strip("/")
                    if key not in outer.store:
                        self._send_json(404, {"errors": []})
                        return
                    self._send_json(200, {"data": {"data": outer.store[key], "metadata": {"version": 1}}})
                    return

                self._send_json(404, {"errors": []})

            def do_POST(self) -> None:
                parsed = urlparse(self.path)
                outer.requests.append(("POST", self.path))
                if not self._check_auth():
                    return

                if parsed.path.startswith("/v1/kv/data/"):
                    key = unquote(parsed.path[len("/v1/kv/data/") :]).strip("/")
                    length = int(self.headers.get("Content-Length", "0"))
                    body = json.loads(self.rfile.read(length).decode("utf-8"))
                    outer.store[key] = body["data"]
                    self._send_json(200, {"data": {"version": 1}})
                    return

                self._send_json(404, {"errors": []})

        self.server = HTTPServer(("127.0.0.1", 0), Handler)
        self.port = self.server.server_address[1]
        self.url = f"http://127.0.0.1:{self.port}"
        self.thread = threading.Thread(target=self.server.serve_forever, daemon=True)

    def __enter__(self) -> "MockOpenBaoServer":
        self.thread.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.server.shutdown()
        self.server.server_close()


class TestOpenBaoKvIntegration(unittest.TestCase):
    def test_migrate_and_ansible_precedence(self) -> None:
        with MockOpenBaoServer() as bao, tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, "group_vars"))
            os.makedirs(os.path.join(tmp, "host_vars"))

            with open(os.path.join(tmp, "group_vars", "all.yml"), "w", encoding="utf-8") as fh:
                fh.write(
                    """---
shared_scalar: from_all
override_me: from_all
nested_cfg:
  enabled: true
  retries: 3
  items:
    - alpha
    - beta
"""
                )
            with open(os.path.join(tmp, "group_vars", "bootc.yml"), "w", encoding="utf-8") as fh:
                fh.write(
                    """---
group_only: from_bootc
override_me: from_bootc
"""
                )
            with open(os.path.join(tmp, "host_vars", "the-freezer.yaml"), "w", encoding="utf-8") as fh:
                fh.write(
                    """---
host_only: from_host
override_me: from_host
fake_secret_token: SUPER_UNIQUE_TEST_SENTINEL_123
"""
                )

            env = os.environ.copy()
            env.pop("ANSIBLE_VAULT_PASSWORD_FILE", None)
            env["ANSIBLE_VERBOSITY"] = "0"
            env["BAO_ADDR"] = bao.url
            env["BAO_TOKEN"] = TEST_TOKEN

            # 1. Dry-run must not write or leak values.
            dry = subprocess.run(
                ["python3", MIGRATE_SCRIPT, "--source", tmp, "--dry-run"],
                env=env,
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertEqual(bao.store, {})
            self.assertNotIn("SUPER_UNIQUE_TEST_SENTINEL_123", dry.stdout + dry.stderr)

            # 2. Live migrate + verify must pass and never print values.
            mig = subprocess.run(
                ["python3", MIGRATE_SCRIPT, "--source", tmp],
                env=env,
                text=True,
                capture_output=True,
                check=True,
            )
            self.assertNotIn("SUPER_UNIQUE_TEST_SENTINEL_123", mig.stdout + mig.stderr)
            self.assertEqual(
                sorted(bao.store.keys()),
                [
                    "ansible/group_vars/all",
                    "ansible/group_vars/bootc",
                    "ansible/host_vars/the-freezer",
                ],
            )

            # 3. Verify Ansible loads and merges vars with exact host > group > all precedence.
            inv = subprocess.run(
                ["ansible-inventory", "--host", "the-freezer"],
                cwd=REPO_ROOT,
                env=env,
                text=True,
                capture_output=True,
                check=True,
            )
            hostvars = json.loads(inv.stdout)
            self.assertEqual(hostvars["shared_scalar"], "from_all")
            self.assertEqual(hostvars["group_only"], "from_bootc")
            self.assertEqual(hostvars["host_only"], "from_host")
            self.assertEqual(hostvars["override_me"], "from_host")
            self.assertEqual(
                hostvars["nested_cfg"],
                {"enabled": True, "retries": 3, "items": ["alpha", "beta"]},
            )
            self.assertEqual(hostvars["fake_secret_token"], "SUPER_UNIQUE_TEST_SENTINEL_123")

            # 4. Ensure service_tokens was never accessed.
            for _, path in bao.requests:
                self.assertNotIn("service_tokens", path)

    def test_refuses_service_tokens_file(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            os.makedirs(os.path.join(tmp, "group_vars"))
            with open(
                os.path.join(tmp, "group_vars", "service_tokens.yml"), "w", encoding="utf-8"
            ) as fh:
                fh.write("foo: bar\n")

            proc = subprocess.run(
                ["python3", MIGRATE_SCRIPT, "--source", tmp, "--dry-run"],
                text=True,
                capture_output=True,
                check=False,
            )
            self.assertNotEqual(proc.returncode, 0)
            self.assertIn("service_tokens", proc.stderr)

    def test_missing_token_non_strict_succeeds(self) -> None:
        env = os.environ.copy()
        env.pop("ANSIBLE_VAULT_PASSWORD_FILE", None)
        env["ANSIBLE_VERBOSITY"] = "0"
        env.pop("BAO_TOKEN", None)
        env.pop("VAULT_TOKEN", None)
        env["HOME"] = tempfile.mkdtemp()
        env["ANSIBLE_OPENBAO_KV_STRICT"] = "false"

        inv = subprocess.run(
            ["ansible-inventory", "--host", "the-freezer"],
            cwd=REPO_ROOT,
            env=env,
            text=True,
            capture_output=True,
            check=True,
        )
        hostvars = json.loads(inv.stdout)
        self.assertIn("ansible_host", hostvars)


if __name__ == "__main__":
    unittest.main()
