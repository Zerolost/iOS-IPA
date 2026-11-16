from __future__ import annotations
import http.client
import json
import os
import socket
import ssl
import threading
import time
from typing import Any
from urllib.parse import urlsplit

from .types import APIError

DEFAULT_BASE = "https://copilot.tencent.com"
CHAT_PATH = "/v2/chat/completions"


class WorkBuddyProxy:
  def __init__(self, base: str | None = None, token: str | None = None, device_token: str | None = None,
    models: list[str] | None = None, timeout: float = 120, idle_timeout: float = 20,
    refresh_token: str | None = None, uid: str | None = None, domain: str | None = None,
    enterprise_id: str | None = None, tokens: list[str] | None = None) -> None:
    self.base = (base or os.environ.get("WORKBUDDY_BASE", DEFAULT_BASE)).rstrip("/")
    self.token = token if token is not None else os.environ.get("WORKBUDDY_TOKEN", "")
    self.device_token = device_token if device_token is not None else os.environ.get("WORKBUDDY_DEVICE_TOKEN", "")
    self.refresh_token = refresh_token if refresh_token is not None else os.environ.get("WORKBUDDY_REFRESH_TOKEN", "")
    self.uid = uid if uid is not None else os.environ.get("WORKBUDDY_UID", "")
    self.domain = domain if domain is not None else os.environ.get("WORKBUDDY_DOMAIN", "")
    self.enterprise_id = enterprise_id if enterprise_id is not None else os.environ.get("WORKBUDDY_ENTERPRISE_ID", "")
    self.origin = os.environ.get("WORKBUDDY_ORIGIN", "https://www.codebuddy.cn").rstrip("/")
    self.client_version = os.environ.get("WORKBUDDY_CLIENT_VERSION", "5.5.4")
    self.user_agent = os.environ.get("WORKBUDDY_UA", f"WorkBuddy/{self.client_version} WorkBuddy/{self.client_version} CLI/2.137.1")
    self.refresh_lock = threading.Lock()
    raw_models = models if models is not None else [part.strip() for part in os.environ.get("WORKBUDDY_MODELS", "").split(",") if part.strip()]
    self.models = raw_models or ["default"]
    self.timeout = max(5.0, timeout)
    self.idle_timeout = max(5.0, idle_timeout)
    raw_tokens = tokens if tokens is not None else [part.strip() for part in os.environ.get("WORKBUDDY_TOKENS", "").split(",") if part.strip()]
    self.token_pool = []
    for candidate in [self.token, *raw_tokens]:
      cleaned = self._clean(candidate)
      if cleaned and cleaned not in self.token_pool:
        self.token_pool.append(cleaned)
    self.pool_index = 0
    if self.token_pool:
      self.token = self.token_pool[0]
    self._validate()

  def _validate(self) -> None:
    parsed = urlsplit(self.base)
    if parsed.scheme not in {"http", "https"} or not parsed.hostname or parsed.path not in {"", "/"}:
      raise RuntimeError("WORKBUDDY_BASE must be a bare HTTP(S) origin")

  def configured(self) -> bool:
    return bool(self.token)

  @staticmethod
  def _clean(value: Any, limit: int = 8192) -> str:
    if value is None:
      return ""
    if not isinstance(value, str) or len(value) > limit or any(ord(char) < 32 for char in value):
      raise APIError("Invalid WorkBuddy credential field", 400, "workbuddy_config_invalid")
    return value

  def configure(self, token: Any, refresh_token: Any = "", uid: Any = "", domain: Any = "", enterprise_id: Any = "", models: Any = None, tokens: Any = None) -> dict[str, Any]:
    cleaned = self._clean(token)
    if not cleaned:
      raise APIError("WorkBuddy token is required", 400, "workbuddy_config_invalid")
    pool: list[str] = [cleaned]
    if tokens is not None:
      if not isinstance(tokens, list) or len(tokens) > 32:
        raise APIError("tokens must be an array of at most 32 identifiers", 400, "workbuddy_config_invalid")
      for item in tokens:
        value = self._clean(item)
        if value and value not in pool:
          pool.append(value)
    if models is not None:
      if not isinstance(models, list) or len(models) > 64:
        raise APIError("models must be an array of at most 64 identifiers", 400, "workbuddy_config_invalid")
      clean_models: list[str] = []
      for model in models:
        value = self._clean(model, 160)
        if not value:
          raise APIError("Invalid WorkBuddy model identifier", 400, "workbuddy_config_invalid")
        clean_models.append(value)
      self.models = clean_models or ["default"]
    self.token = cleaned
    self.token_pool = pool
    self.pool_index = 0
    self.refresh_token = self._clean(refresh_token)
    self.uid = self._clean(uid)
    self.domain = self._clean(domain)
    self.enterprise_id = self._clean(enterprise_id)
    return self.status()

  def clear(self) -> dict[str, Any]:
    self.token = ""
    self.token_pool = []
    self.pool_index = 0
    self.refresh_token = ""
    self.uid = ""
    self.domain = ""
    self.enterprise_id = ""
    return self.status()

  def status(self) -> dict[str, Any]:
    return {"configured": self.configured(), "base": self.base, "models": list(self.models), "refresh": bool(self.refresh_token), "tokens": len(self.token_pool)}

  def _headers(self, token: str, stream: bool) -> dict[str, str]:
    headers: dict[str, str] = {
      "Authorization": "Bearer " + token,
      "Content-Type": "application/json",
      "Accept": "application/json, text/event-stream" if stream else "application/json",
      "User-Agent": self.user_agent,
      "Origin": self.origin,
      "Referer": self.origin + "/",
      "X-CodeBuddy-Request": "1",
      "Accept-Language": "zh-CN",
      "X-Product": "WorkBuddy",
      "X-IDE-Name": "WorkBuddy",
      "X-IDE-Type": "WorkBuddy",
      "X-IDE-Version": self.client_version,
      "X-Agent-Purpose": "conversation",
    }
    if self.device_token:
      headers["X-Device-Token"] = self.device_token
    if self.uid:
      headers["X-User-Id"] = self.uid
    if self.enterprise_id:
      headers["X-Enterprise-Id"] = self.enterprise_id
    elif self.domain:
      headers["X-Domain"] = self.domain
    return headers

  def refresh(self) -> str:
    if not self.refresh_token:
      raise APIError("WorkBuddy refresh token is not configured", 401, "workbuddy_unauthenticated", "upstream_error")
    with self.refresh_lock:
      headers: dict[str, str] = {
        "Content-Type": "application/json",
        "Accept": "application/json",
        "User-Agent": self.user_agent,
        "Origin": self.origin,
        "Referer": self.origin + "/",
        "X-CodeBuddy-Request": "1",
        "Accept-Language": "zh-CN",
        "X-Refresh-Token": self.refresh_token,
        "X-Auth-Refresh-Source": "plugin",
      }
      if self.enterprise_id:
        headers["X-Enterprise-Id"] = self.enterprise_id
      connection = self._connect()
      try:
        connection.request("POST", "/v2/plugin/auth/token/refresh", b"", headers)
        response = connection.getresponse()
        raw = response.read(1024 * 1024 + 1)
        if response.status != 200 or len(raw) > 1024 * 1024:
          raise APIError("WorkBuddy token refresh rejected", 401, "workbuddy_unauthenticated", "upstream_error")
        try:
          data = json.loads(raw)
        except (ValueError, UnicodeError):
          raise APIError("WorkBuddy token refresh response invalid", 502, "workbuddy_refresh_invalid", "upstream_error") from None
        access = data.get("accessToken") if isinstance(data, dict) else None
        refresh_token = data.get("refreshToken") if isinstance(data, dict) else None
        if not isinstance(access, str) or not access:
          raise APIError("WorkBuddy token refresh returned no token", 401, "workbuddy_unauthenticated", "upstream_error")
        self.token = access
        if isinstance(refresh_token, str) and refresh_token:
          self.refresh_token = refresh_token
        return access
      except (TimeoutError, socket.timeout):
        raise APIError("WorkBuddy token refresh timed out", 504, "workbuddy_timeout", "upstream_error") from None
      finally:
        connection.close()

  def _connect(self) -> http.client.HTTPConnection:
    parsed = urlsplit(self.base)
    host = parsed.hostname or ""
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    if parsed.scheme == "https":
      return http.client.HTTPSConnection(host, port, timeout=self.idle_timeout, context=ssl.create_default_context())
    return http.client.HTTPConnection(host, port, timeout=self.idle_timeout)

  def _token(self, override: str = "") -> str:
    token = override or self.token
    if not token:
      raise APIError("WorkBuddy token is not configured", 503, "workbuddy_token_missing", "service_unavailable")
    if len(token) > 8192 or any(ord(char) < 33 for char in token):
      raise APIError("Invalid WorkBuddy token", 400, "workbuddy_token_invalid")
    return token

  def _request(self, body: dict[str, Any], token: str, stream: bool, retried: bool = False, attempt: int = 0) -> tuple[http.client.HTTPResponse, http.client.HTTPConnection]:
    payload = json.dumps(body, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(payload) > 2 * 1024 * 1024:
      raise APIError("WorkBuddy request body too large", 413, "body_too_large")
    connection = self._connect()
    connection.request("POST", CHAT_PATH, payload, self._headers(token, stream))
    response = connection.getresponse()
    if response.status != 200:
      status = response.status
      retry = response.getheader("Retry-After", "")
      try:
        response.read(65536)
      finally:
        connection.close()
      if status == 401:
        if not retried and token == self.token and self.refresh_token and len(self.token_pool) <= 1:
          new_token = self.refresh()
          if self.token_pool:
            self.token_pool[0] = new_token
          else:
            self.token_pool = [new_token]
          return self._request(body, new_token, stream, True, attempt)
        if token == self.token and len(self.token_pool) > 1 and attempt < len(self.token_pool) - 1:
          self.pool_index = (self.pool_index + 1) % len(self.token_pool)
          self.token = self.token_pool[self.pool_index]
          return self._request(body, self.token, stream, True, attempt + 1)
        raise APIError("WorkBuddy token rejected", 401, "workbuddy_unauthenticated", "upstream_error")
      if status == 429:
        error = APIError("WorkBuddy rate limited", 429, "workbuddy_rate_limited", "upstream_error")
        error.retry_after = float(retry) if retry.isdecimal() else 60.0
        raise error
      raise APIError("WorkBuddy upstream error", 502, "workbuddy_upstream_error", "upstream_error")
    return response, connection

  def complete(self, body: dict[str, Any], token: str = "") -> bytes:
    resolved = self._token(token)
    response, connection = self._request(body, resolved, False)
    try:
      buffer = bytearray()
      deadline = time.monotonic() + self.timeout
      while len(buffer) <= 8 * 1024 * 1024:
        chunk = response.read1(65536)
        if not chunk:
          break
        buffer.extend(chunk)
        if time.monotonic() > deadline:
          raise APIError("WorkBuddy request timed out", 504, "workbuddy_timeout", "upstream_error")
      if len(buffer) > 8 * 1024 * 1024:
        raise APIError("WorkBuddy response too large", 502, "workbuddy_response_too_large", "upstream_error")
      return bytes(buffer)
    except (TimeoutError, socket.timeout):
      raise APIError("WorkBuddy request timed out", 504, "workbuddy_timeout", "upstream_error") from None
    finally:
      connection.close()

  def stream(self, body: dict[str, Any], token: str = "") -> tuple[http.client.HTTPResponse, http.client.HTTPConnection]:
    resolved = self._token(token)
    response, connection = self._request(body, resolved, True)
    content_type = response.getheader("Content-Type", "")
    if not content_type.startswith("text/event-stream"):
      connection.close()
      raise APIError("WorkBuddy did not return an event stream", 502, "workbuddy_not_streaming", "upstream_error")
    return response, connection
