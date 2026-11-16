from __future__ import annotations

from dataclasses import dataclass, field
import threading
from typing import Any, Callable


class APIError(Exception):
  def __init__(self, message: str, status: int = 400, code: str = "invalid_request", kind: str = "invalid_request_error") -> None:
    super().__init__(message)
    self.message = message
    self.status = status
    self.code = code
    self.kind = kind
    self.retry_after: float | None = None

  def payload(self) -> dict[str, Any]:
    return {"error": {"type": self.kind, "code": self.code, "message": self.message}}


@dataclass
class ToolCall:
  id: str
  name: str
  arguments: str

  def chat(self) -> dict[str, Any]:
    return {"id": self.id, "type": "function", "function": {"name": self.name, "arguments": self.arguments}}


@dataclass
class Turn:
  role: str
  text: str = ""
  calls: list[ToolCall] = field(default_factory=list)
  call_id: str = ""


@dataclass
class Tool:
  name: str
  description: str
  parameters: dict[str, Any]


@dataclass
class Request:
  protocol: str
  model: str
  turns: list[Turn]
  system: str = ""
  tools: list[Tool] = field(default_factory=list)
  choice: str = "auto"
  forced: str = ""
  parallel: bool = True
  max_tokens: int = 4096
  temperature: float = 1.0
  top_p: float = 0.95
  stream: bool = False
  include_usage: bool = False
  request_id: str | None = None
  upstream_token: str | None = field(default=None, repr=False, compare=False)
  on_text: Callable[[str], None] | None = field(default=None, repr=False, compare=False)
  last_activity: float | None = field(default=None, repr=False, compare=False)
  idle_expired: bool = field(default=False, repr=False, compare=False)
  cancel_event: threading.Event | None = field(default=None, repr=False, compare=False)
  deadline: float | None = field(default=None, repr=False, compare=False)
  cancel_callback: Callable[[], None] | None = field(default=None, repr=False, compare=False)


@dataclass
class Result:
  text: str = ""
  calls: list[ToolCall] = field(default_factory=list)
  finish: str = "stop"
  usage: dict[str, int | None] = field(default_factory=lambda: {
    "input_tokens": None, "output_tokens": None, "cache_read_tokens": None,
    "cache_write_tokens": None, "credit_cost": None,
  })
