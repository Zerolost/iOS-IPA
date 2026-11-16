from __future__ import annotations

import copy
import json
import unittest
from typing import Any
from unittest.mock import patch

from server.app import strict_json
from server.config_bundle import export_bundle, preview_bundle
from server.protocols import parse
from server.types import APIError


class ConfigBundleTests(unittest.TestCase):
  def setUp(self) -> None:
    self.settings: dict[str, Any] = {"default_model": "swe-2-flash-medium", "timeout": 120,
      "idle_timeout": 20, "keepalive": False, "keepalive_interval": 300}
    self.current = {**self.settings, "mode": "direct", "storage": "memory",
      "direct_base_url": "https://example.invalid", "client_os": "linux", "streaming": "aggregate_sse"}

  def assert_invalid(self, body: Any, current: Any = None) -> APIError:
    with self.assertRaises(APIError) as caught:
      preview_bundle(body, self.current if current is None else current)
    self.assertEqual(caught.exception.status, 400)
    return caught.exception

  def test_export_exact_schema_and_allowlist(self) -> None:
    source = {**self.current, "accounts": [{"id": "private-account-id", "token": "private-token"}],
      "api_key": "private-key", "logs": ["private-log"], "nested": {"password": "private-password"}}
    before = copy.deepcopy(source)
    bundle = export_bundle(source)
    self.assertEqual(bundle, {"schema_version": 1, "product": "devin-desktop",
      "credentials_included": False, "settings": self.settings})
    serialized = json.dumps(bundle, allow_nan=False)
    self.assertNotIn("private-", serialized)
    self.assertEqual(source, before)

  def test_roundtrip_is_deterministic_with_no_changes(self) -> None:
    bundle = export_bundle(self.current)
    preview = preview_bundle(strict_json(json.dumps(bundle).encode()), self.current)
    self.assertEqual(preview, {"candidate": self.settings, "diff": {}})
    self.assertEqual(export_bundle(preview["candidate"]), bundle)

  def test_diff_only_changed_safe_fields(self) -> None:
    target = {"default_model": "org/swe-2.5_custom", "timeout": 5, "idle_timeout": 120,
      "keepalive": True, "keepalive_interval": 86400}
    preview = preview_bundle(export_bundle(target), self.current)
    self.assertEqual(preview["candidate"], target)
    self.assertEqual(preview["diff"], {key: {"before": self.settings[key], "after": target[key]} for key in target})
    self.assertEqual(list(preview["diff"]), list(self.settings))
    bundle = export_bundle(self.settings)
    bundle["settings"]["timeout"] = 300
    self.assertEqual(preview_bundle(bundle, self.current)["diff"], {"timeout": {"before": 120, "after": 300}})

  def test_no_mutation_or_shared_mutable_results(self) -> None:
    bundle = export_bundle(self.current)
    bundle["settings"]["timeout"] = 180
    saved_bundle = copy.deepcopy(bundle)
    saved_current = copy.deepcopy(self.current)
    preview = preview_bundle(bundle, self.current)
    self.assertEqual(bundle, saved_bundle)
    self.assertEqual(self.current, saved_current)
    preview["candidate"]["timeout"] = 220
    preview["diff"]["timeout"]["after"] = 500
    self.assertEqual(bundle, saved_bundle)
    self.assertEqual(self.current, saved_current)
    fresh = preview_bundle(bundle, self.current)
    self.assertEqual(fresh["candidate"]["timeout"], 180)
    self.assertEqual(fresh["diff"]["timeout"]["after"], 180)

  def test_no_io_or_application_updates(self) -> None:
    with patch("builtins.open", side_effect=AssertionError("Unexpected IO")), \
      patch("pathlib.Path.open", side_effect=AssertionError("Unexpected IO")), \
      patch("socket.socket", side_effect=AssertionError("Unexpected network")), \
      patch("server.app.Application.update_settings", side_effect=AssertionError("Unexpected apply")):
      self.assertEqual(preview_bundle(export_bundle(self.current), self.current)["diff"], {})

  def test_non_objects_rejected(self) -> None:
    for value in (None, [], "{}", b"{}", 1, 1.0, True):
      with self.subTest(value=value):
        self.assert_invalid(value)
        with self.assertRaises(APIError):
          export_bundle(value)
        with self.assertRaises(APIError):
          preview_bundle(export_bundle(self.current), value)

  def test_all_bundle_fields_are_required(self) -> None:
    for key in export_bundle(self.current):
      with self.subTest(key=key):
        bundle = export_bundle(self.current)
        del bundle[key]
        self.assert_invalid(bundle)

  def test_all_settings_fields_are_required(self) -> None:
    for key in self.settings:
      with self.subTest(key=key):
        bundle = export_bundle(self.current)
        del bundle["settings"][key]
        self.assert_invalid(bundle)
        incomplete = dict(self.settings)
        del incomplete[key]
        with self.assertRaises(APIError):
          export_bundle(incomplete)
        self.assert_invalid(export_bundle(self.current), incomplete)

  def test_unknown_fields_rejected_at_both_levels(self) -> None:
    for key in ("token", "accounts", "account_id", "logs", "schemaVersion", "mode", "confirmed", 9, None):
      with self.subTest(key=key):
        bundle = export_bundle(self.current)
        bundle[key] = "private-value"
        self.assertEqual(self.assert_invalid(bundle).code, "unsupported_field")
        bundle = export_bundle(self.current)
        bundle["settings"][key] = "private-value"
        self.assertEqual(self.assert_invalid(bundle).code, "unsupported_field")

  def test_metadata_exact_types_and_values(self) -> None:
    invalid = {
      "schema_version": (True, False, 1.0, 0, 2, "1", None, [], {}),
      "product": ("", "Devin-desktop", "other", 1, True, None, [], {}, "devin-desktop\n"),
      "credentials_included": (True, 0, 1, 0.0, "false", None, [], {}),
      "settings": (None, [], "{}", True, 0),
    }
    for key, values in invalid.items():
      for value in values:
        with self.subTest(key=key, value=value):
          bundle = export_bundle(self.current)
          bundle[key] = value
          self.assert_invalid(bundle)

  def test_integer_ranges_and_bool_rejection(self) -> None:
    for key, low, high in (("timeout", 5, 300), ("idle_timeout", 5, 120), ("keepalive_interval", 300, 86400)):
      for value in (low, high):
        with self.subTest(key=key, valid=value):
          settings = {**self.settings, key: value}
          self.assertEqual(preview_bundle(export_bundle(settings), self.current)["candidate"][key], value)
      for value in (low - 1, high + 1, 0, -1, True, False, float(low), "300", None, [], {}, float("nan"), float("inf"), -float("inf")):
        with self.subTest(key=key, invalid=value):
          bundle = export_bundle(self.current)
          bundle["settings"][key] = value
          self.assert_invalid(bundle)
          with self.assertRaises(APIError):
            export_bundle({**self.settings, key: value})
          self.assert_invalid(export_bundle(self.current), {**self.current, key: value})

  def test_keepalive_requires_boolean(self) -> None:
    for value in (True, False):
      settings = {**self.settings, "keepalive": value}
      self.assertIs(preview_bundle(export_bundle(settings), self.current)["candidate"]["keepalive"], value)
    for value in (0, 1, 0.0, "true", "false", None, [], {}):
      with self.subTest(value=value):
        bundle = export_bundle(self.current)
        bundle["settings"]["keepalive"] = value
        self.assert_invalid(bundle)
        with self.assertRaises(APIError):
          export_bundle({**self.settings, "keepalive": value})

  def test_model_format_matches_parser_for_ordinary_names(self) -> None:
    for model in ("a", "swe-2-flash-medium", "org/model-v2.1_7b", "o3", "model_20260101", "m" * 160):
      with self.subTest(model=model):
        parse("chat", {"model": model, "messages": [{"role": "user", "content": "validate"}]})
        settings = {**self.settings, "default_model": model}
        self.assertEqual(preview_bundle(export_bundle(settings), self.current)["candidate"]["default_model"], model)

  def test_model_type_length_and_character_validation(self) -> None:
    for model in (None, 42, True, [], {}, "", "a" * 161, "模型", " model", "model ", "model\n", "model\x00", "org:model", "model@host", "model?x=1", "\ud800"):
      with self.subTest(model=repr(model)):
        bundle = export_bundle(self.current)
        bundle["settings"]["default_model"] = model
        self.assert_invalid(bundle)
        with self.assertRaises(APIError):
          export_bundle({**self.settings, "default_model": model})

  def test_credentials_in_model_are_rejected_in_export_import_and_diff(self) -> None:
    for model in ("token", "my-secret-value", "password", "API_KEY_abcd", "apiKey123", "oauth-access-token",
      "Bearer_abcd", "authorization", "private.key.value", "credential-value", "session-id-value",
      "sk-test123", "SK_test123", "sk-proj-abc", "org/sk-test123", "rk_live_123", "pk_live_123",
      "ghp_fake123", "github_pat_fake", "glpat-fake", "xoxb-fake", "hf_fake123",
      "AIzaFake123", "AKIA1234567890123456", "ASIA1234567890123456",
      "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtb2NrIn0.signature", "org/eyJhbGciOiJIUzI1NiJ9.payload.signature",
      "0123456789abcdef" * 4, "Z9aB7cD5eF3gH1iJ" * 3, "AbCdEfGhIjKlMnOpQrStUvWxYzAbCdEfGhIj", "acc_123456789",
      "YWFhYWFhYWFhYWFh.YmJiYmJiYmJiYmJi.Y2NjY2NjY2NjY2Nj", "00000000000000000000000000000000",
      "123e4567-e89b-12d3-a456-426614174000"):
      with self.subTest(model=model):
        parse("chat", {"model": model, "messages": [{"role": "user", "content": "validate"}]})
        bundle = export_bundle(self.current)
        bundle["settings"]["default_model"] = model
        error = self.assert_invalid(bundle)
        self.assertNotIn(model, json.dumps(error.payload()))
        with self.assertRaises(APIError):
          export_bundle({**self.settings, "default_model": model})
        self.assert_invalid(export_bundle(self.current), {**self.current, "default_model": model})

  def test_error_never_reflects_unknown_keys_or_values(self) -> None:
    marker = "PRIVATE_MARKER_NEVER_ECHO"
    for nested in (False, True):
      bundle = export_bundle(self.current)
      target = bundle["settings"] if nested else bundle
      target[marker] = {"secret": marker}
      error = self.assert_invalid(bundle)
      self.assertNotIn(marker, str(error))
      self.assertNotIn(marker, json.dumps(error.payload()))
    for key in ("schema_version", "product", "credentials_included"):
      bundle = export_bundle(self.current)
      bundle[key] = marker
      self.assertNotIn(marker, json.dumps(self.assert_invalid(bundle).payload()))

  def test_failure_keeps_both_inputs_unchanged(self) -> None:
    bundle = export_bundle(self.current)
    bundle["settings"]["timeout"] = 601
    before = copy.deepcopy(bundle)
    current = copy.deepcopy(self.current)
    self.assert_invalid(bundle)
    self.assertEqual(bundle, before)
    self.assertEqual(self.current, current)

  def test_outer_strict_json_rejects_duplicates_and_nonfinite_numbers(self) -> None:
    raw = json.dumps(export_bundle(self.current))
    for data in (raw.replace('"schema_version": 1', '"schema_version": 1, "schema_version": 1'),
      raw.replace('"timeout": 120', '"timeout": 120, "timeout": 120'),
      raw.replace('"timeout": 120', '"timeout": NaN'),
      raw.replace('"timeout": 120', '"timeout": Infinity'),
      raw.replace('"timeout": 120', '"timeout": -Infinity')):
      with self.subTest(data=data):
        with self.assertRaises(APIError):
          strict_json(data.encode())


if __name__ == "__main__":
  unittest.main()
