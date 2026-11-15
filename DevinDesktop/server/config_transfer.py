from __future__ import annotations

import re
import secrets
import threading
import time
from dataclasses import dataclass
from typing import TYPE_CHECKING, Any

from .config_bundle import ConfigBundle, SafeSettings, export_bundle, preview_bundle
from .types import APIError

if TYPE_CHECKING:
  from .app import Application


@dataclass(frozen=True)
class _Ticket:
  owner: str
  expires_at: float
  bundle: ConfigBundle
  baseline: SafeSettings


class ConfigTransfer:
  TTL = 300
  CAPACITY = 32

  def __init__(self, application: Application) -> None:
    self.application = application
    self._lock = threading.Lock()
    self._tickets: dict[str, _Ticket] = {}

  def _owner(self, owner: Any) -> str:
    if type(owner) is not str or re.fullmatch(r"[A-Za-z0-9_-]{1,128}", owner) is None:
      raise APIError("Invalid preview owner")
    return owner

  def _purge(self, now: float) -> None:
    for key in [key for key, ticket in self._tickets.items() if ticket.expires_at <= now]:
      del self._tickets[key]

  def export(self) -> ConfigBundle:
    return export_bundle(self.application.config())

  def preview(self, body: Any, owner: str) -> dict[str, Any]:
    owner = self._owner(owner)
    current = self.application.config()
    result = preview_bundle(body, current)
    baseline = export_bundle(current)["settings"]
    bundle = export_bundle(result["candidate"])
    with self._lock:
      now = time.monotonic()
      self._purge(now)
      if len(self._tickets) >= self.CAPACITY:
        del self._tickets[next(iter(self._tickets))]
      preview_id = secrets.token_urlsafe(32)
      while preview_id in self._tickets:
        preview_id = secrets.token_urlsafe(32)
      self._tickets[preview_id] = _Ticket(owner, now + self.TTL, bundle, baseline)
    return {**result, "preview_id": preview_id, "expires_in": self.TTL}

  def apply(self, body: Any, owner: str) -> dict[str, Any]:
    owner = self._owner(owner)
    if type(body) is not dict:
      raise APIError("Apply request must be an object")
    if set(body) != {"preview_id", "confirmed"}:
      raise APIError("Apply request requires only preview_id and confirmed")
    if body["confirmed"] is not True:
      raise APIError("confirmed must be true")
    preview_id = body["preview_id"]
    if type(preview_id) is not str or re.fullmatch(r"[A-Za-z0-9_-]{43}", preview_id) is None:
      raise APIError("Invalid preview_id")
    with self._lock:
      self._purge(time.monotonic())
      ticket = self._tickets.get(preview_id)
      if ticket is None or not secrets.compare_digest(ticket.owner, owner):
        raise APIError("Preview unavailable; preview again", 409, "preview_expired")
      del self._tickets[preview_id]
    with self.application.config_lock:
      current = self.application.config()
      if export_bundle(current)["settings"] != ticket.baseline:
        raise APIError("Configuration changed; preview again", 409, "config_changed")
      result = preview_bundle(ticket.bundle, current)
      if not result["diff"]:
        return {"changed": False, "settings": result["candidate"]}
      updated = self.application.update_settings(result["candidate"], persist=True)
      return {"changed": True, "settings": export_bundle(updated)["settings"]}
