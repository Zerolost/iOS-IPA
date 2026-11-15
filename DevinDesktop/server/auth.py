from __future__ import annotations

import base64
import hashlib
import http.client
import json
import secrets
import threading
import time
from dataclasses import dataclass, field
from typing import Any
from urllib.parse import urlencode

from .direct import connection, session_token, status_error, upstream
from .state import AccountPool
from .types import APIError


@dataclass
class Login:
  id: str
  state: str = field(repr=False)
  verifier: str = field(repr=False)
  label: str = ""
  code: str = field(default="", repr=False)
  expires_at: float = 0


class Auth:
  def __init__(self, key: str, pool: AccountPool, api_base: str = "https://app.devin.ai") -> None:
    self.key = key
    self.pool = pool
    self.api_base = api_base
    self.lock = threading.RLock()
    self.sessions: dict[str, float] = {}
    self.logins: dict[str, Login] = {}
    self.failures: list[float] = []

  def prune(self) -> None:
    now = time.time()
    self.sessions = {key: expiry for key, expiry in self.sessions.items() if expiry > now}
    self.logins = {key: value for key, value in self.logins.items() if value.expires_at > now}
    self.failures = [at for at in self.failures if at > now - 60]

  def key_valid(self, value: str) -> bool:
    return secrets.compare_digest(value.encode("utf-8"), self.key.encode("utf-8"))

  def logged_in(self, value: str) -> bool:
    with self.lock:
      self.prune()
      return value in self.sessions

  def login(self, key: Any) -> str:
    with self.lock:
      self.prune()
      if len(self.failures) >= 10:
        raise APIError("Too many local login attempts; wait one minute", 429, "login_rate_limited")
      if not isinstance(key, str) or not self.key_valid(key):
        self.failures.append(time.time())
        raise APIError("Invalid local key", 401, "unauthorized", "authentication_error")
      if len(self.sessions) >= 64:
        self.sessions.pop(next(iter(self.sessions)))
      token = secrets.token_urlsafe(36)
      self.sessions[token] = time.time() + 43200
      return token

  def logout(self, value: str) -> None:
    with self.lock:
      self.sessions.pop(value, None)

  def start(self, origin: str, label: str) -> dict[str, Any]:
    if not isinstance(label, str) or len(label) > 80 or any(ord(c) < 32 for c in label):
      raise APIError("Invalid account label")
    with self.lock:
      self.prune()
      if len(self.logins) >= 8:
        raise APIError("Too many pending authorizations", 429)
      verifier = secrets.token_urlsafe(32)
      challenge = base64.urlsafe_b64encode(hashlib.sha256(verifier.encode()).digest()).decode().rstrip("=")
      login = Login("login_" + secrets.token_hex(16), secrets.token_urlsafe(32), verifier, label, expires_at=time.time() + 600)
      self.logins[login.id] = login
      query = urlencode({"redirect_uri": origin + "/api/auth/callback", "prompt": "select_account",
        "code_challenge": challenge, "code_challenge_method": "S256", "state": login.state})
      return {"login_id": login.id, "authorize_url": "https://app.devin.ai/auth/cli/continue?" + query,
        "expires_at": login.expires_at, "verified_live": False}

  def callback(self, state: str, code: str) -> None:
    if not code or len(code) > 8192 or any(ord(c) < 33 for c in code):
      raise APIError("Invalid authorization code")
    with self.lock:
      self.prune()
      login = next((value for value in self.logins.values() if secrets.compare_digest(value.state.encode(), state.encode())), None)
      if login is None or login.code:
        raise APIError("Invalid, expired or used OAuth state")
      login.code = code

  def pending(self, login_id: str) -> dict[str, Any]:
    with self.lock:
      self.prune()
      login = self.logins.get(login_id)
      if login is None:
        raise APIError("Authorization expired or not found", 404)
      return {"login_id": login.id, "status": "code_received" if login.code else "pending", "expires_at": login.expires_at}

  def complete(self, login_id: str, code: str = "") -> dict[str, Any]:
    with self.lock:
      self.prune()
      login = self.logins.get(login_id)
      if login is None:
        raise APIError("Authorization expired or not found", 404)
      selected = code or login.code
      if not selected or len(selected) > 8192 or any(ord(c) < 33 for c in selected):
        raise APIError("Authorization code is missing or invalid")
      del self.logins[login_id]
    conn = connection(self.api_base, 30)
    try:
      body = json.dumps({"code": selected, "code_verifier": login.verifier}).encode()
      conn.request("POST", "/api/auth/cli/token", body, {"Content-Type": "application/json", "Accept-Encoding": "identity"})
      response = conn.getresponse()
      if response.status != 200:
        raise status_error(response.status)
      data = response.read(1024 * 1024 + 1)
      if len(data) > 1024 * 1024:
        raise upstream("Authorization response too large")
      try:
        payload = json.loads(data)
        token = session_token(payload.get("token"))
      except (ValueError, AttributeError, APIError, RecursionError):
        raise upstream("Authorization response has no valid CLI token") from None
      return {"account": self.pool.add(token, login.label)}
    except APIError:
      raise
    except (OSError, http.client.HTTPException):
      raise upstream("Authorization exchange failed") from None
    finally:
      conn.close()
