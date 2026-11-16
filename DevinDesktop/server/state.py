from __future__ import annotations

import json
import os
import secrets
import stat
import threading
import time
import uuid
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any

from .direct import session_token
from .types import APIError, Result


def private_directory(path: Path) -> None:
  path.mkdir(parents=True, exist_ok=True, mode=0o700)
  if path.is_symlink():
    raise RuntimeError("Data directory must not be a symlink")
  if os.name != "nt":
    path.chmod(0o700)


def private_read(path: Path) -> bytes:
  if path.is_symlink():
    raise RuntimeError("Secret file must not be a symlink")
  if os.name != "nt" and stat.S_IMODE(path.stat().st_mode) & 0o077:
    raise RuntimeError("Secret file permissions must be 600")
  return path.read_bytes()


def private_write(path: Path, data: bytes) -> None:
  temporary = path.with_name(path.name + "." + secrets.token_hex(8) + ".tmp")
  fd = os.open(temporary, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
  try:
    with os.fdopen(fd, "wb") as stream:
      stream.write(data)
      stream.flush()
      os.fsync(stream.fileno())
    os.replace(temporary, path)
  finally:
    temporary.unlink(missing_ok=True)


def local_key(directory: Path) -> str:
  path = directory / "local.key"
  if not path.exists():
    try:
      fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
      with os.fdopen(fd, "wb") as stream:
        stream.write(secrets.token_urlsafe(36).encode("ascii"))
    except FileExistsError:
      pass
  value = private_read(path).decode("ascii").strip()
  if len(value) < 32:
    raise RuntimeError("Invalid local key file")
  return value


class Vault:
  def __init__(self, directory: Path, mode: str) -> None:
    self.path = directory / "accounts.enc"
    self.mode = mode
    self.cipher: Any = None
    if mode == "fernet":
      try:
        from cryptography.fernet import Fernet
      except ImportError:
        raise RuntimeError("Encrypted storage requires optional cryptography package") from None
      key_path = directory / "vault.key"
      if not key_path.exists():
        if self.path.exists():
          raise RuntimeError("Encrypted accounts exist but vault key is missing")
        private_write(key_path, Fernet.generate_key())
      self.cipher = Fernet(private_read(key_path))
    elif mode != "memory":
      raise RuntimeError("Storage must be memory or fernet")

  def load(self) -> list[dict[str, Any]]:
    if self.cipher is None or not self.path.exists():
      return []
    try:
      value = json.loads(self.cipher.decrypt(private_read(self.path)))
      if not isinstance(value, list):
        raise ValueError()
      return value
    except Exception:
      raise RuntimeError("Encrypted account vault could not be read") from None

  def save(self, rows: list[dict[str, Any]]) -> None:
    if self.cipher is not None:
      private_write(self.path, self.cipher.encrypt(json.dumps(rows, ensure_ascii=False).encode("utf-8")))


@dataclass
class Account:
  id: str
  label: str
  token: str = field(repr=False)
  enabled: bool = True
  inflight: int = 0
  last_checked: float | None = None
  cooldown_until: float | None = None
  last_error: str | None = None
  keepalive_blocked: bool = False
  needs_login: bool = False
  blocked: bool = False
  blocked_models: set[str] = field(default_factory=set)
  quota_exhausted: bool = False
  consecutive_failures: int = 0
  last_duration_ms: float | None = None
  weight: int = 1
  current_weight: float = field(default=0.0, repr=False, compare=False)

  def public(self, persistent: bool) -> dict[str, Any]:
    return {"id": self.id, "label": self.label, "enabled": self.enabled,
      "status": "disabled" if not self.enabled else "needs_login" if self.needs_login else "quota_exhausted" if self.quota_exhausted else "blocked" if self.blocked else "cooldown" if self.cooldown_until and self.cooldown_until > time.time() else "ready",
      "inflight": self.inflight, "last_checked": self.last_checked, "cooldown_until": self.cooldown_until,
      "last_error": self.last_error, "persistent": persistent, "keepalive_blocked": self.keepalive_blocked,
      "blocked_models": sorted(self.blocked_models), "max_inflight": 1, "quota_exhausted": self.quota_exhausted,
      "weight": self.weight, "last_duration_ms": self.last_duration_ms,
      "consecutive_failures": self.consecutive_failures}


@dataclass
class Lease:
  account: Account = field(repr=False)
  model: str = ""
  released: bool = False

  @property
  def id(self) -> str:
    return self.account.id

  @property
  def token(self) -> str:
    return self.account.token


class AccountPool:
  def __init__(self, vault: Vault) -> None:
    self.vault = vault
    self.lock = threading.RLock()
    self.accounts: list[Account] = []
    self.cursor = 0
    for row in vault.load():
      try:
        self.accounts.append(Account(row["id"], row["label"], session_token(row["token"]), bool(row["enabled"]),
          last_checked=row.get("last_checked"), cooldown_until=row.get("cooldown_until"),
          last_error=row.get("last_error"), keepalive_blocked=bool(row.get("keepalive_blocked", False)),
          needs_login=bool(row.get("needs_login", False)), blocked=bool(row.get("blocked", False)),
          blocked_models=set(row.get("blocked_models", [])), quota_exhausted=bool(row.get("quota_exhausted", False)),
          weight=max(1, min(100, int(row.get("weight", 1))))))
      except (KeyError, TypeError, APIError):
        raise RuntimeError("Invalid encrypted account record") from None

  def save(self) -> None:
    self.vault.save([{"id": a.id, "label": a.label, "token": a.token, "enabled": a.enabled,
      "last_checked": a.last_checked, "cooldown_until": a.cooldown_until, "last_error": a.last_error,
      "keepalive_blocked": a.keepalive_blocked, "needs_login": a.needs_login, "blocked": a.blocked,
      "blocked_models": sorted(a.blocked_models), "quota_exhausted": a.quota_exhausted,
      "weight": a.weight} for a in self.accounts])

  def public(self) -> list[dict[str, Any]]:
    with self.lock:
      return [a.public(self.vault.mode != "memory") for a in self.accounts]

  def add(self, token: str, label: str = "") -> dict[str, Any]:
    token = session_token(token)
    if not isinstance(label, str) or len(label) > 80 or any(ord(c) < 32 for c in label):
      raise APIError("Account label must be at most 80 printable characters")
    with self.lock:
      if len(self.accounts) >= 128:
        raise APIError("At most 128 accounts supported")
      if any(secrets.compare_digest(a.token, token) for a in self.accounts):
        raise APIError("Account already imported", 409, "duplicate_account")
      account = Account("acc_" + uuid.uuid4().hex, label or f"Account {len(self.accounts) + 1}", token)
      self.accounts.append(account)
      try:
        self.save()
      except Exception:
        self.accounts.remove(account)
        raise
      return account.public(self.vault.mode != "memory")

  def change(self, account_id: str, enabled: bool | None = None, delete: bool = False) -> dict[str, Any]:
    with self.lock:
      account = next((a for a in self.accounts if a.id == account_id), None)
      if account is None:
        raise APIError("Account not found", 404)
      if delete and account.inflight:
        raise APIError("Account has an in-flight request", 409, "account_busy")
      old = account.enabled
      index = self.accounts.index(account)
      if delete:
        self.accounts.remove(account)
      else:
        account.enabled = not account.enabled if enabled is None else enabled
      try:
        self.save()
      except Exception:
        if delete:
          self.accounts.insert(index, account)
        account.enabled = old
        raise
      return {"deleted": True} if delete else {"account": account.public(self.vault.mode != "memory")}

  @staticmethod
  def eligible(account: Account) -> bool:
    return account.enabled and not account.needs_login and not account.blocked and not account.quota_exhausted and not account.inflight and (account.cooldown_until is None or account.cooldown_until <= time.time())

  def recover_manual(self, account_id: str) -> dict[str, Any]:
    with self.lock:
      account = next((a for a in self.accounts if a.id == account_id), None)
      if account is None:
        raise APIError("Account not found", 404)
      account.needs_login = False
      account.blocked = False
      account.blocked_models.clear()
      account.quota_exhausted = False
      account.cooldown_until = None
      account.keepalive_blocked = False
      account.last_error = None
      try:
        self.save()
      except OSError:
        account.last_error = "account_persistence_error"
        account.keepalive_blocked = True
      return account.public(self.vault.mode != "memory")

  def lease_one(self, account_id: str) -> Lease:
    with self.lock:
      account = next((a for a in self.accounts if a.id == account_id), None)
      if account is None:
        raise APIError("Account not found", 404)
      if account.inflight:
        raise APIError("Account has an in-flight request", 409, "account_busy")
      account.inflight = 1
      return Lease(account)

  def acquire_specific(self, account_id: str) -> Lease:
    with self.lock:
      account = next((a for a in self.accounts if a.id == account_id), None)
      if account is None:
        raise APIError("Account not found", 404)
      if not account.enabled:
        raise APIError("Account is disabled", 409, "account_disabled")
      if account.inflight:
        raise APIError("Account has an in-flight request", 409, "account_busy")
      account.inflight = 1
      return Lease(account)

  def acquire_probe(self, cursor: int) -> tuple[Lease | None, int]:
    with self.lock:
      count = len(self.accounts)
      for step in range(count):
        index = (cursor + step) % count
        account = self.accounts[index]
        if self.eligible(account) and not account.keepalive_blocked:
          account.inflight = 1
          return Lease(account), (index + 1) % count
      return None, cursor

  def set_weight(self, account_id: str, weight: int) -> dict[str, Any]:
    if type(weight) is not int or not 1 <= weight <= 100:
      raise APIError("weight must be an integer in 1..100")
    with self.lock:
      account = next((a for a in self.accounts if a.id == account_id), None)
      if account is None:
        raise APIError("Account not found", 404)
      previous = account.weight
      account.weight = weight
      try:
        self.save()
      except OSError:
        account.weight = previous
        raise
      return account.public(self.vault.mode != "memory")

  @staticmethod
  def priority(account: Account) -> float:
    return account.weight / (1 + min(account.consecutive_failures, 5))

  def acquire(self, model: str = "swe-2-flash-medium") -> Lease:
    with self.lock:
      candidates: list[Account] = [account for account in self.accounts
        if self.eligible(account) and model not in account.blocked_models]
      if not candidates:
        raise APIError("No enabled healthy account available for this model", 503, "no_healthy_account", "service_unavailable")
      scored: list[tuple[Account, float]] = [(account, self.priority(account)) for account in candidates]
      total: float = sum(score for _, score in scored)
      for account, score in scored:
        account.current_weight += score
      chosen: Account = max(scored, key=lambda pair: pair[0].current_weight)[0]
      chosen.current_weight -= total
      chosen.inflight = 1
      return Lease(chosen, model)

  def release(self, lease: Lease, error: APIError | None, duration: float | None = None) -> None:
    with self.lock:
      if lease.released:
        return
      lease.released = True
      account = lease.account
      account.inflight = 0
      if duration is not None:
        account.last_duration_ms = round(duration * 1000, 1)
      if error and error.code in {"canceled", "upstream_timeout", "upstream_idle_timeout", "upstream_stalled", "upstream_connection_error", "probe_failed"}:
        account.last_checked = time.time()
        account.last_error = error.code
        if error.code != "canceled":
          account.consecutive_failures = min(account.consecutive_failures + 1, 100)
        return
      account.last_checked = time.time()
      account.last_error = error.code if error else None
      if error:
        account.consecutive_failures = min(account.consecutive_failures + 1, 100)
      else:
        account.consecutive_failures = 0
      if error:
        if error.code == "quota_exhausted":
          account.quota_exhausted = True
          account.keepalive_blocked = True
        elif error.status == 401:
          account.needs_login = True
          account.keepalive_blocked = True
        elif error.code == "permission_denied" and error.status == 403:
          if not lease.model:
            account.blocked = True
          elif error.code == "quota_exhausted":
            account.quota_exhausted = True
          elif error.code in {"permission_denied", "model_not_allowed"}:
            account.blocked_models.add(lease.model)
          else:
            account.cooldown_until = time.time() + 15
          account.keepalive_blocked = True
        elif error.status == 429:
          account.cooldown_until = time.time() + (error.retry_after if error.retry_after is not None else 60)
          account.keepalive_blocked = True
        else:
          account.cooldown_until = time.time() + min(15, max(0, error.retry_after or 0))
          account.keepalive_blocked = True
      else:
        account.keepalive_blocked = False
        account.cooldown_until = None
      try:
        self.save()
      except OSError:
        account.last_error = "account_persistence_error"
        account.keepalive_blocked = True


class Ledger:
  TOKEN_FIELDS = ("input_tokens", "output_tokens", "cache_read_tokens", "cache_write_tokens", "prompt_tokens", "total_tokens")
  NEW_FIELDS = {"prompt_tokens", "total_tokens", "unknown_prompt_requests", "unknown_total_requests"}

  def __init__(self, path: Path | None = None) -> None:
    self.lock = threading.Lock()
    self.path = path
    self.persistence_error = False
    self.totals = self.empty()
    self.models: dict[str, dict[str, Any]] = {}
    self.accounts: dict[str, dict[str, Any]] = {}
    self.daily: dict[str, dict[str, Any]] = {}
    self.recent: list[dict[str, Any]] = []
    if path and path.exists():
      try:
        if path.stat().st_size > 16 * 1024 * 1024:
          raise ValueError()
        raw = private_read(path)
        if len(raw) > 16 * 1024 * 1024:
          raise ValueError()
        value = json.loads(raw, object_pairs_hook=self.unique_object, parse_constant=self.invalid_constant)
        base = {"totals", "models", "accounts", "recent"}
        if not isinstance(value, dict) or set(value) not in (base, base | {"version", "daily"}):
          raise ValueError()
        legacy = "version" not in value
        if not legacy and (type(value["version"]) is not int or value["version"] != 2 or not isinstance(value["daily"], dict) or len(value["daily"]) > 366):
          raise ValueError()
        if not isinstance(value["models"], dict) or not isinstance(value["accounts"], dict) or not isinstance(value["recent"], list) or len(value["recent"]) > 100:
          raise ValueError()
        self.totals = self.load_counters(value["totals"], legacy)
        self.models = {self.identifier(key, 160, "_./-"): self.load_counters(row, legacy) for key, row in value["models"].items()}
        self.accounts = {self.identifier(key, 128, "_-"): self.load_counters(row, legacy) for key, row in value["accounts"].items()}
        for day, row in value.get("daily", {}).items():
          if len(day) != 10 or time.strftime("%Y-%m-%d", time.strptime(day, "%Y-%m-%d")) != day:
            raise ValueError()
          self.daily[day] = self.load_counters(row, False)
        self.recent = [self.load_recent(row, legacy) for row in value["recent"]]
        if self.prune(time.time()):
          self.persist()
      except Exception:
        raise RuntimeError("Local usage ledger is invalid or unreadable") from None

  @staticmethod
  def unique_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    value: dict[str, Any] = {}
    for key, item in pairs:
      if key in value:
        raise ValueError()
      value[key] = item
    return value

  @staticmethod
  def invalid_constant(value: str) -> Any:
    raise ValueError()

  @staticmethod
  def identifier(value: Any, limit: int, punctuation: str) -> str:
    if not isinstance(value, str) or not 1 <= len(value) <= limit or not value.isascii() or not all(character.isalnum() or character in punctuation for character in value):
      raise ValueError()
    return value

  @staticmethod
  def valid_request_id(value: Any) -> bool:
    return isinstance(value, str) and len(value) == 36 and value.startswith("req_") and all(character in "0123456789abcdef" for character in value[4:])

  @classmethod
  def load_recent(cls, row: Any, legacy: bool) -> dict[str, Any]:
    expected = {"id", "at", "account_id", "model", "protocol", "duration_ms", "status", "error_code", "usage"}
    if not isinstance(row, dict) or set(row) != expected or not cls.valid_request_id(row["id"]):
      raise ValueError()
    for key in ("at", "duration_ms"):
      if type(row[key]) not in (int, float) or not 0 <= row[key] < float("inf"):
        raise ValueError()
    cls.identifier(row["account_id"], 128, "_-")
    cls.identifier(row["model"], 160, "_./-")
    if row["protocol"] not in ("chat", "responses", "messages") or row["status"] not in ("ok", "error"):
      raise ValueError()
    if row["status"] == "ok":
      if row["error_code"] is not None:
        raise ValueError()
    else:
      cls.identifier(row["error_code"], 128, "_-.")
    usage = row["usage"]
    fields = set(Result().usage) | (set() if legacy else {"prompt_tokens", "total_tokens"})
    if not isinstance(usage, dict) or set(usage) != fields:
      raise ValueError()
    if any(value is not None and (type(value) is not int or value < 0) for value in usage.values()):
      raise ValueError()
    measured = cls.measured(usage)
    if not legacy and any(usage[key] != measured[key] for key in ("prompt_tokens", "total_tokens")):
      raise ValueError()
    return {key: measured if key == "usage" else row[key] for key in expected}

  @classmethod
  def load_counters(cls, value: Any, legacy: bool) -> dict[str, Any]:
    expected = set(cls.empty()) - (cls.NEW_FIELDS if legacy else set())
    if not isinstance(value, dict) or set(value) != expected:
      raise ValueError()
    for key, count in value.items():
      if count is None and key in cls.TOKEN_FIELDS:
        continue
      if type(count) is not int or count < 0:
        raise ValueError()
    if value["succeeded"] + value["failed"] != value["requests"]:
      raise ValueError()
    row = {**cls.empty(), **value}
    if legacy:
      row["unknown_prompt_requests"] = row["unknown_total_requests"] = row["requests"]
    if any(row[key] > row["requests"] for key in ("unknown_usage_requests", "unknown_prompt_requests", "unknown_total_requests")):
      raise ValueError()
    return row

  def prune(self, now: float) -> bool:
    today = time.strftime("%Y-%m-%d", time.gmtime(now))
    oldest = time.strftime("%Y-%m-%d", time.gmtime(now - 365 * 86400))
    expired = [day for day in self.daily if not oldest <= day <= today]
    for day in expired:
      del self.daily[day]
    return bool(expired)

  def persist(self) -> None:
    if self.path is None:
      return
    try:
      private_write(self.path, json.dumps({"version": 2, "totals": self.totals, "models": self.models,
        "accounts": self.accounts, "daily": self.daily, "recent": self.recent}, allow_nan=False).encode())
      self.persistence_error = False
    except (OSError, ValueError):
      self.persistence_error = True

  @staticmethod
  def empty() -> dict[str, Any]:
    return {"requests": 0, "succeeded": 0, "failed": 0, "input_tokens": None, "output_tokens": None,
      "cache_read_tokens": None, "cache_write_tokens": None, "prompt_tokens": None, "total_tokens": None,
      "unknown_usage_requests": 0, "unknown_prompt_requests": 0, "unknown_total_requests": 0}

  @staticmethod
  def measured(usage: dict[str, Any]) -> dict[str, Any]:
    values = {key: usage.get(key) for key in Result().usage}
    inputs = [values[key] for key in ("input_tokens", "cache_read_tokens", "cache_write_tokens")]
    values["prompt_tokens"] = sum(inputs) if all(value is not None for value in inputs) else None
    values["total_tokens"] = (values["prompt_tokens"] + values["output_tokens"]
      if values["prompt_tokens"] is not None and values["output_tokens"] is not None else None)
    return values

  def record(self, account_id: str, model: str, protocol: str, duration: float, result: Result | None, error: APIError | None, request_id: str | None = None) -> None:
    values = self.measured(result.usage if result else {})
    safe_id = request_id if self.valid_request_id(request_id) else "req_" + uuid.uuid4().hex
    with self.lock:
      now = time.time()
      self.prune(now)
      day = time.strftime("%Y-%m-%d", time.gmtime(now))
      for counters in (self.totals, self.models.setdefault(model, self.empty()), self.accounts.setdefault(account_id, self.empty()), self.daily.setdefault(day, self.empty())):
        counters["requests"] += 1
        counters["failed" if error else "succeeded"] += 1
        if values["input_tokens"] is None or values["output_tokens"] is None:
          counters["unknown_usage_requests"] += 1
        for field, missing in (("prompt_tokens", "unknown_prompt_requests"), ("total_tokens", "unknown_total_requests")):
          if values[field] is None:
            counters[missing] += 1
        for key in self.TOKEN_FIELDS:
          if values[key] is not None:
            counters[key] = (counters[key] or 0) + values[key]
      self.recent.insert(0, {"id": safe_id, "at": now, "account_id": account_id,
        "model": model, "protocol": protocol, "duration_ms": round(duration * 1000, 2),
        "status": "error" if error else "ok", "error_code": error.code if error else None, "usage": values})
      del self.recent[100:]
      self.persist()

  def public(self) -> dict[str, Any]:
    with self.lock:
      if self.prune(time.time()):
        self.persist()
      return {"totals": dict(self.totals), "by_model": [{"model": key, **value} for key, value in self.models.items()],
        "by_account": [{"account_id": key, **value} for key, value in self.accounts.items()],
        "daily": [{"date": day, **value} for day, value in sorted(self.daily.items())], "day_timezone": "UTC",
        "recent": [{**row, "usage": dict(row["usage"])} for row in self.recent], "quota": {"status": "unknown", "remaining": None},
        "persistence": "error" if self.persistence_error else "disk" if self.path else "memory"}
