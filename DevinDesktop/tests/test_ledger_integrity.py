from __future__ import annotations

import copy
import json
import tempfile
import unittest
from pathlib import Path

from server.state import Ledger, private_write
from server.types import APIError, Result


class LedgerIntegrityTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.root = Path(self.temp.name)
    self.path = self.root / "usage.json"
    result = Result()
    result.usage.update(input_tokens=11, output_tokens=7, cache_read_tokens=13, cache_write_tokens=5)
    ledger = Ledger(self.path)
    ledger.record("acc_test", "swe-2-flash-medium", "chat", 0.25, result, None)
    self.valid = json.loads(self.path.read_text())
    day = next(iter(self.valid["daily"]))
    self.valid["daily"]["2000-01-01"] = self.valid["daily"].pop(day)

  def tearDown(self) -> None:
    self.temp.cleanup()

  def reject(self, value: object = None, raw: bytes | None = None) -> None:
    encoded = raw if raw is not None else json.dumps(value).encode()
    private_write(self.path, encoded)
    before = self.path.stat()
    with self.assertRaisesRegex(RuntimeError, "^Local usage ledger is invalid or unreadable$"):
      Ledger(self.path)
    after = self.path.stat()
    self.assertEqual(self.path.read_bytes(), encoded)
    self.assertEqual((after.st_mtime_ns, after.st_ino, after.st_mode), (before.st_mtime_ns, before.st_ino, before.st_mode))
    self.assertEqual(list(self.root.iterdir()), [self.path])

  def test_recent_exact_schema_and_nested_schema_fail_closed_without_rewrite(self) -> None:
    for key in self.valid["recent"][0]:
      with self.subTest(missing=key):
        value = copy.deepcopy(self.valid)
        del value["recent"][0][key]
        self.reject(value)
    for level in ("row", "usage"):
      for key in ("prompt", "answer", "credential", "email", "arbitrary"):
        with self.subTest(level=level, extra=key):
          value = copy.deepcopy(self.valid)
          row = value["recent"][0]
          (row if level == "row" else row["usage"])[key] = "Never echo this value"
          self.reject(value)
    for replacement in (None, [], "freeform", 1, True):
      with self.subTest(row_type=replacement):
        value = copy.deepcopy(self.valid)
        value["recent"][0] = replacement
        self.reject(value)
      with self.subTest(usage_type=replacement):
        value = copy.deepcopy(self.valid)
        value["recent"][0]["usage"] = replacement
        self.reject(value)

  def test_recent_numeric_fields_reject_negative_bool_float_tokens_and_nonfinite(self) -> None:
    for key in self.valid["recent"][0]["usage"]:
      for bad in (-1, True, "1", 1.5, [], {}, float("nan"), float("inf"), -float("inf")):
        with self.subTest(field=key, value=repr(bad)):
          value = copy.deepcopy(self.valid)
          value["recent"][0]["usage"][key] = bad
          self.reject(value)
    for key in ("at", "duration_ms"):
      for bad in (-1, True, "1", None, [], {}, float("nan"), float("inf"), -float("inf")):
        with self.subTest(field=key, value=repr(bad)):
          value = copy.deepcopy(self.valid)
          value["recent"][0][key] = bad
          self.reject(value)
    raw = json.dumps(self.valid).encode().replace(b'"duration_ms": 250.0', b'"duration_ms": 1e999')
    self.reject(raw=raw)

  def test_recent_safe_identifiers_protocol_and_status_consistency(self) -> None:
    invalid = {
      "id": [None, True, 123, "req_bad", "req_" + "a" * 31, "req_" + "A" * 32, "req_" + "g" * 32, "req_" + "a" * 32 + "\n"],
      "account_id": [None, 12, {}, "", "bad\nvalue", "账户", "a" * 129, "acc@example.com"],
      "model": [None, 12, {}, "", "bad\nvalue", "模型", "m" * 161, "Bearer secret"],
      "protocol": [None, 12, {}, "anthropic", "wrong"],
      "status": [None, 12, {}, "success", "wrong"],
      "error_code": [1, {}, "unexpected_error"],
    }
    for key, candidates in invalid.items():
      for bad in candidates:
        with self.subTest(field=key, value=repr(bad)):
          value = copy.deepcopy(self.valid)
          value["recent"][0][key] = bad
          self.reject(value)
    for bad in (None, True, 123, {}, "", "unsafe text", "e" * 129, "oops\nsecret"):
      with self.subTest(error_code=repr(bad)):
        value = copy.deepcopy(self.valid)
        value["recent"][0].update(status="error", error_code=bad)
        self.reject(value)
    for group in ("models", "accounts"):
      with self.subTest(group=group):
        value = copy.deepcopy(self.valid)
        value[group]["unsafe\nkey"] = value[group].pop(next(iter(value[group])))
        self.reject(value)

  def test_recent_aggregate_mismatch_and_resource_bounds(self) -> None:
    for key in ("prompt_tokens", "total_tokens"):
      for bad in (None, 0, 123):
        with self.subTest(field=key, value=bad):
          value = copy.deepcopy(self.valid)
          value["recent"][0]["usage"][key] = bad
          self.reject(value)
    for key in self.valid["recent"][0]["usage"]:
      with self.subTest(missing_usage=key):
        value = copy.deepcopy(self.valid)
        del value["recent"][0]["usage"][key]
        self.reject(value)
    value = copy.deepcopy(self.valid)
    value["recent"] *= 101
    self.reject(value)
    value = copy.deepcopy(self.valid)
    value["version"] = 2.0
    self.reject(value)
    self.reject(raw=b" " * (16 * 1024 * 1024 + 1))

  def test_duplicate_json_keys_are_rejected_even_if_last_value_is_valid(self) -> None:
    raw = json.dumps(self.valid).encode()
    for old, new in ((b'"at":', b'"at": 0, "at":'),
      (b'"input_tokens":', b'"input_tokens": -1, "input_tokens":'),
      (b'"version":', b'"version": 1, "version":')):
      with self.subTest(key=old):
        self.reject(raw=raw.replace(old, new, 1))

  def test_legacy_recent_validates_before_migration_and_preserves_null_zero(self) -> None:
    for totals in (self.valid["totals"], *self.valid["models"].values(), *self.valid["accounts"].values()):
      for key in Ledger.NEW_FIELDS:
        del totals[key]
    del self.valid["version"]
    del self.valid["daily"]
    usage = self.valid["recent"][0]["usage"]
    del usage["prompt_tokens"]
    del usage["total_tokens"]
    usage.update(input_tokens=0, output_tokens=0, cache_read_tokens=0, cache_write_tokens=0)
    private_write(self.path, json.dumps(self.valid).encode())
    value = Ledger(self.path).public()
    self.assertEqual(value["recent"][0]["usage"]["total_tokens"], 0)
    self.assertIsNone(value["totals"]["total_tokens"])
    self.assertEqual(value["daily"], [])
    usage["cache_write_tokens"] = None
    private_write(self.path, json.dumps(self.valid).encode())
    self.assertIsNone(Ledger(self.path).public()["recent"][0]["usage"]["total_tokens"])
    usage["cache_write_tokens"] = -1
    self.reject(self.valid)

  def test_request_correlation_id_survives_restart_and_invalid_ids_are_replaced(self) -> None:
    ledger = Ledger(self.path)
    supplied = "req_" + "0123456789abcdef" * 2
    ledger.record("acc_test", "model", "responses", 0, None, APIError("Failure", 503, "upstream_error"), request_id=supplied)
    self.assertEqual(ledger.public()["recent"][0]["id"], supplied)
    restored = Ledger(self.path)
    self.assertEqual(restored.public()["recent"][0]["id"], supplied)
    for bad in (None, "", "req_bad", "req_" + "g" * 32, "req_" + "a" * 32 + "\n", "secret", 123, True, {}):
      with self.subTest(value=repr(bad)):
        restored.record("acc_test", "model", "messages", 0, None, None, request_id=bad)
        current = Ledger(self.path).public()["recent"][0]["id"]
        self.assertRegex(current, r"^req_[0-9a-f]{32}$")
        self.assertNotEqual(current, bad)


if __name__ == "__main__":
  unittest.main()
