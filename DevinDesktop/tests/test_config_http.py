from __future__ import annotations

import copy
import http.client
import json
import tempfile
import threading
import unittest
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from typing import Any
from unittest.mock import patch

from server.app import Application, Server
from server.config_transfer import ConfigTransfer
from server.types import APIError


class ConfigTransferTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.addCleanup(self.temp.cleanup)
    self.app = Application(Path(self.temp.name))
    self.manager = ConfigTransfer(self.app)
    self.owner = "admin-key"

  def preview(self, timeout: int = 180, owner: str | None = None) -> dict[str, Any]:
    bundle = self.manager.export()
    bundle["settings"]["timeout"] = timeout
    return self.manager.preview(bundle, self.owner if owner is None else owner)

  def apply(self, preview: dict[str, Any], owner: str | None = None) -> dict[str, Any]:
    return self.manager.apply({"preview_id": preview["preview_id"], "confirmed": True}, self.owner if owner is None else owner)

  def test_preview_has_no_effect_and_apply_persists_once(self) -> None:
    baseline = self.app.config()
    due = self.app.keepalive.next_due
    preview = self.preview()
    self.assertEqual(self.app.config(), baseline)
    self.assertEqual(self.app.keepalive.next_due, due)
    self.assertFalse((self.app.directory / "settings.json").exists())
    with patch.object(self.app, "update_settings", wraps=self.app.update_settings) as update:
      result = self.apply(preview)
      self.assertTrue(result["changed"])
      self.assertEqual(result["settings"]["timeout"], 180)
      self.assertEqual(update.call_count, 1)
      with self.assertRaises(APIError) as caught:
        self.apply(preview)
      self.assertEqual(caught.exception.code, "preview_expired")
      self.assertEqual(update.call_count, 1)
    self.assertEqual(Application(self.app.directory).config()["timeout"], 180)

  def test_unchanged_never_writes_or_resets_keepalive(self) -> None:
    preview = self.preview(timeout=120)
    with patch.object(self.app, "update_settings", side_effect=AssertionError("Unexpected write")), \
      patch.object(self.app.keepalive, "reset", side_effect=AssertionError("Unexpected reset")):
      self.assertFalse(self.apply(preview)["changed"])
    self.assertFalse((self.app.directory / "settings.json").exists())

  def test_wrong_owner_does_not_consume_ticket(self) -> None:
    preview = self.preview(owner="a" * 64)
    with self.assertRaises(APIError) as caught:
      self.apply(preview, owner="b" * 64)
    self.assertEqual(caught.exception.status, 409)
    self.assertTrue(self.apply(preview, owner="a" * 64)["changed"])

  def test_five_minute_expiry(self) -> None:
    with patch("server.config_transfer.time.monotonic", return_value=1000):
      preview = self.preview()
    with patch("server.config_transfer.time.monotonic", return_value=1300):
      with self.assertRaises(APIError) as caught:
        self.apply(preview)
    self.assertEqual(caught.exception.code, "preview_expired")
    self.assertEqual(len(self.manager._tickets), 0)
    self.assertEqual(self.app.config()["timeout"], 120)

  def test_capacity_is_32_and_oldest_evicted(self) -> None:
    previews = [self.preview() for _ in range(33)]
    self.assertEqual(len(self.manager._tickets), 32)
    with self.assertRaises(APIError):
      self.apply(previews[0])
    self.assertTrue(self.apply(previews[-1])["changed"])

  def test_baseline_change_rejected_and_consumed(self) -> None:
    preview = self.preview()
    self.app.update_settings({"keepalive_interval": 600})
    with self.assertRaises(APIError) as caught:
      self.apply(preview)
    self.assertEqual(caught.exception.code, "config_changed")
    self.assertEqual(self.app.config()["timeout"], 120)
    with self.assertRaises(APIError) as caught:
      self.apply(preview)
    self.assertEqual(caught.exception.code, "preview_expired")

  def test_returned_candidate_and_diff_cannot_alter_ticket(self) -> None:
    preview = self.preview()
    preview["candidate"]["timeout"] = 600
    preview["diff"]["timeout"]["after"] = 600
    self.assertEqual(self.apply(preview)["settings"]["timeout"], 180)

  def test_strict_apply_fields_and_owner(self) -> None:
    preview = self.preview()
    valid = {"preview_id": preview["preview_id"], "confirmed": True}
    for body in (None, [], {}, {"preview_id": preview["preview_id"]}, {**valid, "confirmed": 1},
      {**valid, "confirmed": "true"}, {**valid, "confirmed": False}, {**valid, "settings": {}},
      {**valid, "preview_id": None}, {**valid, "preview_id": "x" * 44}, {**valid, "preview_id": []}):
      with self.subTest(body=body), self.assertRaises(APIError):
        self.manager.apply(body, self.owner)
    for owner in (None, True, "", "x" * 129, "中文"):
      with self.subTest(owner=owner), self.assertRaises(APIError):
        self.manager.preview(self.manager.export(), owner)
    self.assertTrue(self.apply(preview)["changed"])

  def test_concurrent_apply_has_one_winner(self) -> None:
    preview = self.preview()
    barrier = threading.Barrier(2)
    def apply() -> int:
      barrier.wait(timeout=5)
      try:
        self.apply(preview)
        return 200
      except APIError as error:
        return error.status
    with patch.object(self.app, "update_settings", wraps=self.app.update_settings) as update:
      with ThreadPoolExecutor(max_workers=2) as workers:
        futures = [workers.submit(apply) for _ in range(2)]
        self.assertEqual(sorted(f.result(timeout=5) for f in futures), [200, 409])
      self.assertEqual(update.call_count, 1)

  def test_update_executes_under_configuration_lock(self) -> None:
    preview = self.preview()
    original = self.app.update_settings
    def update(body: Any, persist: bool = True) -> dict[str, Any]:
      self.assertTrue(self.app.config_lock._is_owned())
      return original(body, persist)
    with patch.object(self.app, "update_settings", side_effect=update):
      self.apply(preview)

  def test_write_failure_keeps_state_and_consumes_ticket(self) -> None:
    preview = self.preview()
    baseline = self.app.config()
    due = self.app.keepalive.next_due
    with patch("server.app.private_write", side_effect=OSError("Disk unavailable")):
      with self.assertRaises(OSError):
        self.apply(preview)
    self.assertEqual(self.app.config(), baseline)
    self.assertEqual(self.app.keepalive.next_due, due)
    with self.assertRaises(APIError):
      self.apply(preview)


class ConfigHTTPTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.addCleanup(self.temp.cleanup)
    self.app = Application(Path(self.temp.name))
    self.server = Server(("127.0.0.1", 0), self.app)
    self.worker = threading.Thread(target=self.server.serve_forever, kwargs={"poll_interval": 0.01}, daemon=True)
    self.worker.start()
    self.addCleanup(self.stop)

  def stop(self) -> None:
    self.server.shutdown()
    self.server.server_close()
    self.worker.join(timeout=5)

  def call(self, method: str, path: str, body: Any = None, raw: bytes | None = None,
    auth: bool = True, headers: dict[str, str] | None = None) -> tuple[int, dict[str, str], Any]:
    options = {"Authorization": "Bearer " + self.app.auth.key} if auth else {}
    if body is not None:
      raw = json.dumps(body).encode()
    if raw is not None:
      options["Content-Type"] = "application/json"
    options.update(headers or {})
    connection = http.client.HTTPConnection("127.0.0.1", self.server.server_port, timeout=5)
    try:
      connection.request(method, path, raw, options)
      response = connection.getresponse()
      return response.status, dict(response.getheaders()), json.loads(response.read())
    finally:
      connection.close()

  def bundle(self) -> dict[str, Any]:
    status, headers, bundle = self.call("GET", "/api/config/export")
    self.assertEqual(status, 200, "Config HTTP routes are not integrated")
    self.assertEqual(headers.get("Cache-Control"), "no-store")
    self.assertEqual(set(bundle["settings"]), {"default_model", "timeout", "idle_timeout", "keepalive", "keepalive_interval"})
    return bundle

  def test_export_preview_apply_roundtrip_and_replay(self) -> None:
    bundle = self.bundle()
    baseline = self.app.config()
    bundle["settings"]["timeout"] = 180
    status, _, preview = self.call("POST", "/api/config/preview", bundle)
    self.assertEqual(status, 200)
    self.assertEqual(self.app.config(), baseline)
    self.assertFalse((self.app.directory / "settings.json").exists())
    self.assertEqual(preview["diff"], {"timeout": {"before": 120, "after": 180}})
    body = {"preview_id": preview["preview_id"], "confirmed": True}
    status, _, applied = self.call("POST", "/api/config/apply", body)
    self.assertEqual(status, 200)
    self.assertTrue(applied["changed"])
    self.assertEqual(applied["settings"]["timeout"], 180)
    self.assertEqual(self.call("POST", "/api/config/apply", body)[0], 409)

  def test_auth_and_origin_boundaries(self) -> None:
    self.assertEqual(self.call("GET", "/api/config/export", auth=False)[0], 401)
    for path in ("/api/config/preview", "/api/config/apply"):
      self.assertEqual(self.call("POST", path, {}, auth=False, headers={"Origin": self.server.origin})[0], 401)
      self.assertEqual(self.call("POST", path, {}, headers={"Origin": "https://evil.invalid"})[0], 403)

  def test_raw_duplicate_nan_unknown_and_oversize_rejected(self) -> None:
    bundle = self.bundle()
    raw = json.dumps(bundle)
    for invalid in (raw.replace('"timeout": 120', '"timeout": 120, "timeout": 180'),
      raw.replace('"timeout": 120', '"timeout": NaN'), raw.replace('"schema_version": 1', '"schema_version": true')):
      self.assertEqual(self.call("POST", "/api/config/preview", raw=invalid.encode())[0], 400)
    for key in ("accounts", "token", "logs", "account_id"):
      bad = copy.deepcopy(bundle)
      bad[key] = "private-marker"
      status, _, error = self.call("POST", "/api/config/preview", bad)
      self.assertEqual(status, 400)
      self.assertNotIn("private-marker", json.dumps(error))
    self.assertEqual(self.call("POST", "/api/config/preview", raw=b" " * 16385)[0], 413)
    self.assertEqual(self.call("POST", "/api/config/apply", raw=b" " * 16385)[0], 413)

  def test_unconfirmed_and_modified_candidate_rejected(self) -> None:
    bundle = self.bundle()
    bundle["settings"]["timeout"] = 180
    status, _, preview = self.call("POST", "/api/config/preview", bundle)
    self.assertEqual(status, 200)
    body = {"preview_id": preview["preview_id"], "confirmed": True}
    for bad in ({**body, "confirmed": False}, {**body, "confirmed": 1}, {**body, "candidate": {"timeout": 600}}):
      self.assertEqual(self.call("POST", "/api/config/apply", bad)[0], 400)
    self.assertEqual(self.app.config()["timeout"], 120)
    self.assertEqual(self.call("POST", "/api/config/apply", body)[0], 200)

  def test_cookie_ticket_isolation_and_bearer_isolation(self) -> None:
    bundle = self.bundle()
    bundle["settings"]["timeout"] = 180
    cookies = []
    for _ in range(2):
      status, headers, _ = self.call("POST", "/api/login", {"key": self.app.auth.key}, auth=False, headers={"Origin": self.server.origin})
      self.assertEqual(status, 200)
      cookies.append(headers["Set-Cookie"].split(";", 1)[0])
    owner_headers = {"Cookie": cookies[0], "Origin": self.server.origin}
    status, _, preview = self.call("POST", "/api/config/preview", bundle, auth=False, headers=owner_headers)
    self.assertEqual(status, 200)
    body = {"preview_id": preview["preview_id"], "confirmed": True}
    self.assertEqual(self.call("POST", "/api/config/apply", body)[0], 409)
    self.assertEqual(self.call("POST", "/api/config/apply", body, auth=False, headers={"Cookie": cookies[1], "Origin": self.server.origin})[0], 409)
    self.assertEqual(self.call("POST", "/api/config/apply", body, auth=False, headers=owner_headers)[0], 200)

  def test_configuration_change_returns_409_and_no_change_does_not_write(self) -> None:
    bundle = self.bundle()
    status, _, preview = self.call("POST", "/api/config/preview", bundle)
    self.assertEqual(status, 200)
    with patch.object(self.app.keepalive, "reset", side_effect=AssertionError("Unexpected reset")):
      status, _, result = self.call("POST", "/api/config/apply", {"preview_id": preview["preview_id"], "confirmed": True})
      self.assertEqual(status, 200)
      self.assertFalse(result["changed"])
    status, _, preview = self.call("POST", "/api/config/preview", bundle)
    self.app.update_settings({"timeout": 190})
    status, _, error = self.call("POST", "/api/config/apply", {"preview_id": preview["preview_id"], "confirmed": True})
    self.assertEqual(status, 409)
    self.assertEqual(error["error"]["code"], "config_changed")
    self.assertEqual(self.app.config()["timeout"], 190)


if __name__ == "__main__":
  unittest.main()
