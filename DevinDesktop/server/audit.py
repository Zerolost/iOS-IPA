from __future__ import annotations
import threading
import time
from collections import deque
from typing import Any


class AuditLog:
  def __init__(self, limit: int = 200) -> None:
    self.lock = threading.Lock()
    self.rows: deque[dict[str, Any]] = deque(maxlen=limit)

  def record(self, action: str, target: str = "", outcome: str = "ok") -> None:
    if not action or len(action) > 64 or len(target) > 128:
      return
    with self.lock:
      self.rows.appendleft({"at": time.time(), "action": action, "target": target, "outcome": outcome})

  def public(self) -> list[dict[str, Any]]:
    with self.lock:
      return [dict(row) for row in self.rows]
