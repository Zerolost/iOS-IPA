from __future__ import annotations

import re
from typing import Any, Literal, TypedDict, cast

from .types import APIError


class SafeSettings(TypedDict):
  default_model: str
  timeout: int
  idle_timeout: int
  keepalive: bool
  keepalive_interval: int


class ConfigBundle(TypedDict):
  schema_version: Literal[1]
  product: Literal["devin-desktop"]
  credentials_included: Literal[False]
  settings: SafeSettings


class SettingChange(TypedDict):
  before: str | int | bool
  after: str | int | bool


class BundlePreview(TypedDict):
  candidate: SafeSettings
  diff: dict[str, SettingChange]


SettingKey = Literal["default_model", "timeout", "idle_timeout", "keepalive", "keepalive_interval"]
_SETTING_KEYS: tuple[SettingKey, ...] = ("default_model", "timeout", "idle_timeout", "keepalive", "keepalive_interval")
_BUNDLE_KEYS = frozenset({"schema_version", "product", "credentials_included", "settings"})
_MODEL = re.compile(r"[A-Za-z0-9_./-]{1,160}")
_SECRET_MARKER = re.compile(
  r"token|secret|password|passwd|credential|authorization|bearer|"
  r"api[._/-]?key|private[._/-]?key|access[._/-]?key|session[._/-]?(?:key|id)",
  re.IGNORECASE,
)
_SECRET_PREFIX = re.compile(
  r"(?:^|[._/-])(?:sk[-_]|rk[-_]|pk[-_]|sess[-_]|gh[pousr]_|github_pat_|"
  r"glpat-|xox[baprs]-|hf_|AIza|AKIA|ASIA|eyJ|acc(?:ount)?[-_])",
  re.IGNORECASE,
)
_UUID = re.compile(r"(?:^|[._/-])[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}(?:$|[._/-])", re.IGNORECASE)
_JWT = re.compile(r"(?:^|/)[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}\.[A-Za-z0-9_-]{16,}(?:$|/)")
_OPAQUE_PART = re.compile(r"[A-Za-z0-9]{32,}")


def _model(value: Any) -> str:
  if type(value) is not str or _MODEL.fullmatch(value) is None:
    raise APIError("default_model must be a model identifier of 1..160 ASCII characters")
  if _SECRET_MARKER.search(value) or _SECRET_PREFIX.search(value) or _UUID.search(value) or _JWT.search(value):
    raise APIError("default_model is not safe for configuration transfer")
  for part in _OPAQUE_PART.findall(value):
    mixed_digits = any(c.isalpha() for c in part) and any(c.isdigit() for c in part)
    mixed_case = any(c.islower() for c in part) and any(c.isupper() for c in part)
    if re.fullmatch(r"[0-9a-fA-F]+", part) or mixed_digits or mixed_case:
      raise APIError("default_model is not safe for configuration transfer")
  return value


def _object(value: Any, keys: frozenset[str], where: str, exact: bool = True) -> dict[str, Any]:
  if type(value) is not dict:
    raise APIError(f"{where} must be an object")
  if exact and any(type(key) is not str or key not in keys for key in value):
    raise APIError(f"Unsupported {where} fields", code="unsupported_field")
  if not keys.issubset(value):
    raise APIError(f"{where} is missing required fields")
  return cast(dict[str, Any], value)


def _settings(value: Any, exact: bool) -> SafeSettings:
  source = _object(value, frozenset(_SETTING_KEYS), "settings", exact)
  model = _model(source["default_model"])
  timeout = source["timeout"]
  interval = source["keepalive_interval"]
  keepalive = source["keepalive"]
  if type(timeout) is not int or not 5 <= timeout <= 300:
    raise APIError("timeout must be an integer in 5..300")
  idle_timeout = source["idle_timeout"]
  if type(idle_timeout) is not int or not 5 <= idle_timeout <= 120:
    raise APIError("idle_timeout must be an integer in 5..120")
  if type(keepalive) is not bool:
    raise APIError("keepalive must be a boolean")
  if type(interval) is not int or not 300 <= interval <= 86400:
    raise APIError("keepalive_interval must be an integer in 300..86400 seconds")
  return {"default_model": model, "timeout": timeout, "idle_timeout": idle_timeout, "keepalive": keepalive, "keepalive_interval": interval}


def export_bundle(settings: dict[str, Any]) -> ConfigBundle:
  return {"schema_version": 1, "product": "devin-desktop", "credentials_included": False,
    "settings": _settings(settings, exact=False)}


def preview_bundle(body: Any, current: dict[str, Any]) -> BundlePreview:
  bundle = _object(body, _BUNDLE_KEYS, "bundle")
  if type(bundle["schema_version"]) is not int or bundle["schema_version"] != 1:
    raise APIError("schema_version must be the integer 1", code="unsupported_schema")
  if type(bundle["product"]) is not str or bundle["product"] != "devin-desktop":
    raise APIError("product must be devin-desktop")
  if bundle["credentials_included"] is not False:
    raise APIError("credentials_included must be false")
  candidate = _settings(bundle["settings"], exact=True)
  before = _settings(current, exact=False)
  diff: dict[str, SettingChange] = {}
  for key in _SETTING_KEYS:
    if before[key] != candidate[key]:
      diff[key] = {"before": before[key], "after": candidate[key]}
  return {"candidate": candidate, "diff": diff}
