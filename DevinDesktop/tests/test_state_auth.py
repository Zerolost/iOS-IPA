from __future__ import annotations

import base64
import hashlib
import json
import os
import tempfile
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, urlsplit

from server.app import Application
from server.auth import Auth
from server.direct import DirectClient, blob, integer
from server.protocols import parse
from server.state import AccountPool, Ledger, Vault
from server.types import APIError, Result

TOKEN = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtb2NrIn0.signature"


class StateTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.root = Path(self.temp.name)

  def tearDown(self) -> None:
    self.temp.cleanup()

  def test_fernet_storage_no_plaintext_and_restart(self) -> None:
    try:
      import cryptography
    except ImportError:
      self.skipTest("Optional cryptography dependency not installed")
    app = Application(self.root, storage="fernet")
    account = app.pool.add(TOKEN, "Mock")
    self.assertTrue(account["persistent"])
    stored = (self.root / "accounts.enc").read_bytes()
    self.assertNotIn(TOKEN.encode(), stored)
    restored = Application(self.root, storage="fernet")
    self.assertEqual(restored.pool.public()[0]["id"], account["id"])
    selected = restored.pool.acquire()
    self.assertTrue(selected.token.endswith(TOKEN))
    if os.name != "nt":
      for name in ("accounts.enc", "vault.key", "local.key"):
        self.assertEqual((self.root / name).stat().st_mode & 0o777, 0o600)

  def test_usage_persists_without_prompts_tokens(self) -> None:
    app = Application(self.root)
    result = Result("Never persist this answer")
    result.usage.update(input_tokens=13, output_tokens=4)
    app.ledger.record("acc_test", "model", "chat", 0.2, result, None)
    restored = Ledger(self.root / "usage.json")
    self.assertEqual(restored.public()["totals"]["input_tokens"], 13)
    self.assertEqual(restored.public()["persistence"], "disk")
    self.assertNotIn(b"Never persist", (self.root / "usage.json").read_bytes())
    self.assertIsNone(restored.public()["totals"]["cache_read_tokens"])

  def test_corrupt_vault_and_ledger_fail_closed(self) -> None:
    app = Application(self.root)
    (self.root / "usage.json").write_bytes(b"invalid")
    with self.assertRaises(RuntimeError):
      Ledger(self.root / "usage.json")

  def test_usage_write_error_does_not_disguise_success(self) -> None:
    ledger = Ledger(self.root / "usage.json")
    ledger.path = self.root / "missing-directory" / "usage.json"
    ledger.record("acc", "model", "chat", 0.1, Result("ok"), None)
    self.assertEqual(ledger.public()["persistence"], "error")
    self.assertEqual(ledger.public()["totals"]["succeeded"], 1)

  def test_keepalive_disabled_minimum_interval_one_account_and_block(self) -> None:
    app = Application(self.root)
    app.pool.accounts.clear()
    app.pool.add(TOKEN)
    app.pool.add(TOKEN + "b")
    observations: list[str] = []
    class Probe:
      def __init__(self, *args: Any) -> None:
        self.idle_timeout: int | None = None
      def probe(self, token: str) -> None:
        observations.append(token)
        if token.endswith(TOKEN):
          raise APIError("Permission denied", 403, "permission_denied")
      def complete(self, *args: Any) -> Result:
        raise AssertionError("Keepalive must never infer")
    app.client_factory = Probe
    app.keepalive.start = lambda: None
    app.keepalive.tick(app.keepalive.next_due + 500)
    self.assertEqual(observations, [])
    with self.assertRaises(APIError):
      app.update_settings({"keepalive_interval": 299})
    app.update_settings({"keepalive": True, "keepalive_interval": 300})
    start = time.monotonic()
    app.keepalive.next_due = start
    app.keepalive.tick(start - 1)
    self.assertEqual(observations, [])
    app.keepalive.tick(start + 1)
    self.assertEqual(len(observations), 1)
    self.assertTrue(app.pool.public()[0]["keepalive_blocked"])
    app.keepalive.tick(start + 299)
    self.assertEqual(len(observations), 1)
    app.keepalive.tick(start + 300)
    self.assertEqual(len(observations), 1)
    app.keepalive.tick(start + 600)
    self.assertEqual(len(observations), 2)
    self.assertTrue(observations[-1].endswith(TOKEN + "b"))
    self.assertEqual(app.ledger.public()["totals"]["requests"], 0)
    self.assertTrue(Application(self.root).config()["keepalive"])

  def test_keepalive_blocks_401_and_429(self) -> None:
    app = Application(self.root)
    app.pool.add(TOKEN)
    for status in (401, 429):
      app = Application(self.root / str(status))
      app.pool.add(TOKEN)
      lease = app.pool.acquire()
      app.pool.release(lease, APIError("Blocked", status, "blocked"))
      lease.account.cooldown_until = 0
      self.assertIsNone(app.pool.acquire_probe(0)[0])
      if status == 401:
        with self.assertRaises(APIError):
          app.pool.acquire()
        self.assertEqual(app.pool.public()[0]["status"], "needs_login")
      else:
        manual = app.pool.acquire()
        app.pool.release(manual, None)
        selected, _ = app.pool.acquire_probe(0)
        self.assertIsNotNone(selected)
        app.pool.release(selected, None)

  def test_official_exchange_and_read_only_probe_http_mock(self) -> None:
    observations: list[dict[str, Any]] = []
    class Mock(BaseHTTPRequestHandler):
      def do_POST(self) -> None:
        data = self.rfile.read(int(self.headers["Content-Length"]))
        observations.append({"path": self.path, "body": data})
        if self.path == "/api/auth/cli/token":
          response = json.dumps({"token": TOKEN}).encode()
          kind = "application/json"
        elif self.path == "/exa.seat_management_pb.SeatManagementService/GetUserStatus":
          response = blob(1, blob(13, integer(14, 75)))
          kind = "application/proto"
        else:
          self.send_response(404)
          self.end_headers()
          return
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)
      def log_message(self, format: str, *args: Any) -> None:
        return
    server = ThreadingHTTPServer(("127.0.0.1", 0), Mock)
    worker = threading.Thread(target=server.serve_forever, daemon=True)
    worker.start()
    try:
      app = Application(self.root)
      upstream = f"http://127.0.0.1:{server.server_port}"
      auth = Auth(app.auth.key, app.pool, upstream)
      started = auth.start("http://127.0.0.1:8765", "OAuth mock")
      query = parse_qs(urlsplit(started["authorize_url"]).query)
      completed = auth.complete(started["login_id"], "manual_code")
      self.assertEqual(completed["account"]["label"], "OAuth mock")
      exchanged = json.loads(observations[0]["body"])
      self.assertEqual(exchanged["code"], "manual_code")
      actual = base64.urlsafe_b64encode(hashlib.sha256(exchanged["code_verifier"].encode()).digest()).decode().rstrip("=")
      self.assertEqual(query["code_challenge"], [actual])
      with self.assertRaises(APIError):
        auth.complete(started["login_id"], "manual_code")
      DirectClient(upstream).probe(TOKEN)
      self.assertEqual([row["path"] for row in observations], ["/api/auth/cli/token", "/exa.seat_management_pb.SeatManagementService/GetUserStatus"])
    finally:
      server.shutdown()
      server.server_close()
      worker.join()


if __name__ == "__main__":
  unittest.main()
