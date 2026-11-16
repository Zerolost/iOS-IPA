from __future__ import annotations

import threading
import time
from typing import Any

from .types import APIError


class Keepalive:
  def __init__(self, app: Any) -> None:
    self.app = app
    self.stop = threading.Event()
    self.lock = threading.Lock()
    self.worker: threading.Thread | None = None
    self.cursor = 0
    self.next_due = time.monotonic() + app.config()["keepalive_interval"]
    self.last_probe_at: float | None = None
    self.last_error: str | None = None

  def start(self) -> None:
    with self.lock:
      if self.worker is not None:
        return
      self.worker = threading.Thread(target=self.run, name="read-only-keepalive", daemon=True)
      self.worker.start()

  def reset(self) -> None:
    with self.lock:
      self.next_due = time.monotonic() + self.app.config()["keepalive_interval"]

  def tick(self, now: float | None = None) -> None:
    settings = self.app.config()
    now = time.monotonic() if now is None else now
    with self.lock:
      if not settings["keepalive"] or now < self.next_due:
        return
      self.next_due = now + settings["keepalive_interval"]
    account, self.cursor = self.app.pool.acquire_probe(self.cursor)
    if account is None:
      return
    error: APIError | None = None
    try:
      probe_client = self.app.client_factory(settings["direct_base_url"], min(settings["timeout"], 30), settings["client_os"])
      if type(probe_client).__name__ == "DirectClient":
        probe_client.idle_timeout = settings["idle_timeout"]
      probe_client.probe(account.token)
    except APIError as exc:
      error = exc
    except Exception:
      error = APIError("Read-only probe failed", 502, "probe_failed", "upstream_error")
    finally:
      self.app.pool.release(account, error)
      with self.lock:
        self.last_probe_at = time.time()
        self.last_error = error.code if error else None

  def run(self) -> None:
    while not self.stop.wait(1):
      self.tick()

  def public(self) -> dict[str, Any]:
    with self.lock:
      return {"last_probe_at": self.last_probe_at, "last_error": self.last_error,
        "kind": "GetUserStatus", "interval_seconds": self.app.config()["keepalive_interval"]}

  def close(self) -> None:
    self.stop.set()
    if self.worker:
      self.worker.join(timeout=1)
