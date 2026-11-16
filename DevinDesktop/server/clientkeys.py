from __future__ import annotations
import hashlib
import json
import re
import secrets
import threading
import time
from collections import deque
from pathlib import Path
from typing import Any

from .state import private_read, private_write
from .types import APIError

MODEL = re.compile(r"[A-Za-z0-9_./*-]{1,160}")


class ClientKeyStore:
  def __init__(self, directory: Path) -> None:
    self.path = directory / "client_keys.json"
    self.lock = threading.Lock()
    self.rows: list[dict[str, Any]] = []
    self.windows: dict[str, deque[float]] = {}
    if self.path.exists():
      try:
        value = json.loads(private_read(self.path))
        if not isinstance(value, list):
          raise ValueError()
        for row in value:
          self._validate_row(row)
        self.rows = value
      except Exception:
        raise RuntimeError("Client key store is invalid or unreadable") from None

  @staticmethod
  def _validate_row(row: Any) -> None:
    if not isinstance(row, dict):
      raise ValueError()
    if set(row) != {"id", "label", "hash", "enabled", "models", "rpm", "created_at", "last_used_at"}:
      raise ValueError()
    if not isinstance(row["id"], str) or not re.fullmatch(r"ck_[0-9a-f]{32}", row["id"]):
      raise ValueError()
    if not isinstance(row["hash"], str) or not re.fullmatch(r"[0-9a-f]{64}", row["hash"]):
      raise ValueError()
    if not isinstance(row["label"], str) or len(row["label"]) > 80:
      raise ValueError()
    if type(row["enabled"]) is not bool or type(row["rpm"]) is not int or not 1 <= row["rpm"] <= 6000:
      raise ValueError()
    if not isinstance(row["models"], list) or len(row["models"]) > 32:
      raise ValueError()
    for model in row["models"]:
      if not isinstance(model, str) or MODEL.fullmatch(model) is None:
        raise ValueError()

  def _save(self) -> None:
    private_write(self.path, json.dumps(self.rows, ensure_ascii=False, allow_nan=False).encode("utf-8"))

  @staticmethod
  def _public(row: dict[str, Any]) -> dict[str, Any]:
    return {key: row[key] for key in ("id", "label", "enabled", "models", "rpm", "created_at", "last_used_at")}

  def public(self) -> list[dict[str, Any]]:
    with self.lock:
      return [self._public(row) for row in self.rows]

  def add(self, label: str, models: list[str] | None = None, rpm: int = 60) -> tuple[dict[str, Any], str]:
    if not isinstance(label, str) or len(label) > 80 or any(ord(char) < 32 for char in label):
      raise APIError("label must be at most 80 printable characters")
    clean = []
    for model in models or []:
      if not isinstance(model, str) or MODEL.fullmatch(model) is None:
        raise APIError("models must contain model identifiers")
      clean.append(model)
    if len(clean) > 32:
      raise APIError("At most 32 models per key")
    if type(rpm) is not int or not 1 <= rpm <= 6000:
      raise APIError("rpm must be an integer in 1..6000")
    secret = "sk-devin-" + secrets.token_hex(24)
    row: dict[str, Any] = {"id": "ck_" + secrets.token_hex(16), "label": label or "Client key",
      "hash": hashlib.sha256(secret.encode()).hexdigest(), "enabled": True, "models": clean,
      "rpm": rpm, "created_at": time.time(), "last_used_at": None}
    with self.lock:
      if len(self.rows) >= 64:
        raise APIError("At most 64 client keys")
      self.rows.append(row)
      try:
        self._save()
      except OSError:
        self.rows.remove(row)
        raise
    return self._public(row), secret

  def revoke(self, key_id: str) -> dict[str, Any]:
    with self.lock:
      row = next((item for item in self.rows if item["id"] == key_id), None)
      if row is None:
        raise APIError("Client key not found", 404)
      self.rows.remove(row)
      try:
        self._save()
      except OSError:
        self.rows.append(row)
        raise
      self.windows.pop(key_id, None)
    return {"deleted": True}

  def authenticate(self, secret: str) -> dict[str, Any] | None:
    if not secret or len(secret) > 256:
      return None
    digest = hashlib.sha256(secret.encode()).hexdigest()
    with self.lock:
      for row in self.rows:
        if row["enabled"] and secrets.compare_digest(row["hash"], digest):
          row["last_used_at"] = time.time()
          return self._public(row)
    return None

  def check_rate(self, key_id: str, rpm: int, now: float | None = None) -> float:
    stamp = time.monotonic() if now is None else now
    with self.lock:
      window = self.windows.setdefault(key_id, deque())
      while window and stamp - window[0] >= 60:
        window.popleft()
      if len(window) >= rpm:
        return max(0.1, 60 - (stamp - window[0]))
      window.append(stamp)
      return 0.0
