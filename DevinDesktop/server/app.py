from __future__ import annotations

import argparse
import hashlib
import ipaddress
import json
import mimetypes
import os
import select
import socket
import threading
import time
import uuid
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
from urllib.parse import parse_qs, unquote, urlsplit

from .auth import Auth
from .direct import DirectClient, check_request, safe_base, true_os
from .protocols import boolean, fields, output, parse, sse, sse_event, text
from .state import AccountPool, Ledger, Vault, local_key, private_directory, private_write
from .audit import AuditLog
from .clientkeys import ClientKeyStore
from .types import APIError, Request, Result
from .workbuddy import WorkBuddyProxy

VERSION = "0.1.0"
BODY_LIMIT = 2 * 1024 * 1024
INFERENCE_PATHS = {"/v1/chat/completions", "/v1/responses", "/v1/messages"}
WORKBUDDY_PATHS = {"/workbuddy/v1/chat/completions", "/workbuddy/v1/models"}
ROOT = Path(__file__).resolve().parent.parent


def strict_json(data: bytes) -> Any:
  def pairs(items: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, value in items:
      if key in result:
        raise ValueError("Duplicate JSON key")
      result[key] = value
    return result
  def invalid(value: str) -> None:
    raise ValueError("Nonfinite JSON number")
  try:
    return json.loads(data, object_pairs_hook=pairs, parse_constant=invalid)
  except (ValueError, UnicodeError, RecursionError):
    raise APIError("Body must be valid UTF-8 JSON without duplicate keys or nonfinite numbers") from None


class Application:
  def __init__(self, directory: Path, storage: str = "memory", base_url: str = "https://server.codeium.com", client_os: str | None = None, frontend: Path | None = None) -> None:
    private_directory(directory)
    self.directory = directory
    self.frontend = frontend or ROOT / "frontend"
    self.config_lock = threading.RLock()
    self.origin = ""
    self.settings: dict[str, Any] = {"mode": "direct", "default_model": "swe-2-flash-medium", "direct_base_url": base_url,
      "client_os": client_os or true_os(), "timeout": 120, "idle_timeout": 20, "storage": storage, "keepalive": False,
      "keepalive_interval": 300, "streaming": "aggregate_sse",
      "allow_anonymous_local": False, "allow_stateless_token": False}
    safe_base(base_url)
    path = directory / "settings.json"
    if path.exists():
      saved = strict_json(path.read_bytes())
      self.update_settings(saved, persist=False)
    self.pool = AccountPool(Vault(directory, storage))
    self.auth = Auth(local_key(directory), self.pool)
    self.client_keys = ClientKeyStore(directory)
    self.audit = AuditLog()
    self.started = time.time()
    self.ledger = Ledger(directory / "usage.json")
    self.loop_lock = threading.Lock()
    self.loop_seen: dict[str, list[float]] = {}
    self.workbuddy = WorkBuddyProxy(timeout=float(self.settings["timeout"]), idle_timeout=float(self.settings["idle_timeout"]))
    self.client_factory: Any = DirectClient
    from .keepalive import Keepalive
    self.keepalive = Keepalive(self)
    from .config_transfer import ConfigTransfer
    self.config_transfer = ConfigTransfer(self)

  def config(self) -> dict[str, Any]:
    with self.config_lock:
      return dict(self.settings)

  def update_settings(self, body: Any, persist: bool = True) -> dict[str, Any]:
    fields(body, {"default_model", "timeout", "idle_timeout", "keepalive", "keepalive_interval", "allow_anonymous_local", "allow_stateless_token", "streaming"}, "settings")
    with self.config_lock:
      candidate = dict(self.settings)
      if "default_model" in body:
        parse("chat", {"model": body["default_model"], "messages": [{"role": "user", "content": "validate"}]})
        candidate["default_model"] = body["default_model"]
      if "timeout" in body:
        if type(body["timeout"]) is not int or not 5 <= body["timeout"] <= 300:
          raise APIError("timeout must be an integer in 5..300")
        candidate["timeout"] = body["timeout"]
      if "idle_timeout" in body:
        if type(body["idle_timeout"]) is not int or not 5 <= body["idle_timeout"] <= 120:
          raise APIError("idle_timeout must be an integer in 5..120")
        candidate["idle_timeout"] = body["idle_timeout"]
      if "keepalive" in body:
        candidate["keepalive"] = boolean(body["keepalive"], "keepalive")
      if "keepalive_interval" in body:
        if type(body["keepalive_interval"]) is not int or not 300 <= body["keepalive_interval"] <= 86400:
          raise APIError("keepalive_interval must be an integer in 300..86400 seconds")
        candidate["keepalive_interval"] = body["keepalive_interval"]
      if "allow_anonymous_local" in body:
        candidate["allow_anonymous_local"] = boolean(body["allow_anonymous_local"], "allow_anonymous_local")
      if "allow_stateless_token" in body:
        candidate["allow_stateless_token"] = boolean(body["allow_stateless_token"], "allow_stateless_token")
      if "streaming" in body:
        if body["streaming"] not in {"aggregate_sse", "incremental"}:
          raise APIError("streaming must be aggregate_sse or incremental")
        candidate["streaming"] = body["streaming"]
      if persist:
        private_write(self.directory / "settings.json", json.dumps({key: candidate[key] for key in ("default_model", "timeout", "idle_timeout", "keepalive", "keepalive_interval", "allow_anonymous_local", "allow_stateless_token", "streaming")}).encode())
      self.settings = candidate
    if hasattr(self, "workbuddy"):
      self.workbuddy.timeout = float(candidate["timeout"])
      self.workbuddy.idle_timeout = float(candidate["idle_timeout"])
    if persist and hasattr(self, "keepalive"):
      self.keepalive.reset()
    return dict(candidate)

  def status(self) -> dict[str, Any]:
    settings = self.config()
    accounts = self.pool.public()
    return {"version": VERSION, "mode": settings["mode"], "endpoint": self.origin + "/v1",
      "protocols": ["chat", "responses", "messages"], "keepalive": settings["keepalive"], "keepalive_status": self.keepalive.public(),
      "default_model": settings["default_model"], "timeout": settings["timeout"], "idle_timeout": settings["idle_timeout"], "storage": settings["storage"], "streaming": settings["streaming"],
      "allow_anonymous_local": settings["allow_anonymous_local"], "allow_stateless_token": settings["allow_stateless_token"],
      "workbuddy": self.workbuddy.status(),
      "accounts": {"total": len(accounts), "enabled": sum(a["enabled"] for a in accounts), "healthy": sum(a["status"] == "ready" for a in accounts)},
      "web_sessions_created": 0, "login": {"available": True, "verified_live": False, "method": "official_cli_pkce"}}

  RETRYABLE_ACCOUNT_ERRORS = {"quota_exhausted", "unauthenticated"}

  def check_loop(self, body: Any) -> None:
    canonical: bytes = json.dumps(body, sort_keys=True, separators=(",", ":"), ensure_ascii=False).encode()
    digest: str = hashlib.sha256(canonical).hexdigest()
    now: float = time.monotonic()
    with self.loop_lock:
      rows: list[float] = [stamp for stamp in self.loop_seen.get(digest, []) if now - stamp < 10]
      rows.append(now)
      self.loop_seen[digest] = rows
      if len(self.loop_seen) > 256:
        for key in list(self.loop_seen)[:64]:
          del self.loop_seen[key]
    if len(rows) > 6:
      error = APIError("Identical requests repeated too quickly; possible client loop", 429, "possible_request_loop", "rate_limit_error")
      error.retry_after = 2
      raise error

  @staticmethod
  def tool_signature(calls: list[Any]) -> tuple[tuple[str, str], ...]:
    return tuple(sorted((call.name, call.arguments) for call in calls))

  def check_tool_loop(self, req: Request, result: Result) -> None:
    if not result.calls:
      return
    current: tuple[tuple[str, str], ...] = self.tool_signature(result.calls)
    trailing: list[tuple[tuple[str, str], ...]] = []
    for turn in reversed(req.turns):
      if turn.role == "assistant" and turn.calls:
        trailing.append(self.tool_signature(turn.calls))
        if len(trailing) >= 2:
          break
      elif turn.role == "assistant":
        break
    if len(trailing) >= 2 and all(signature == current for signature in trailing):
      raise APIError("Upstream repeated identical tool calls; possible agent loop", 502, "upstream_tool_loop", "upstream_error")

  def probe_account(self, account_id: str) -> dict[str, Any]:
    settings = self.config()
    lease = self.pool.lease_one(account_id)
    error: APIError | None = None
    try:
      client = self.client_factory(settings["direct_base_url"], min(settings["timeout"], 30), settings["client_os"])
      if type(client).__name__ == "DirectClient":
        client.idle_timeout = min(settings["idle_timeout"], 30)
      client.probe(lease.token)
      lease.account.needs_login = False
      lease.account.last_error = None
    except APIError as exc:
      error = exc
    except Exception:
      error = APIError("Read-only probe failed", 502, "probe_failed", "upstream_error")
    finally:
      self.pool.release(lease, error)
    row = next((item for item in self.pool.public() if item["id"] == account_id), None)
    if row is None:
      raise APIError("Account not found", 404)
    return row

  def probe_account(self, account_id: str) -> dict[str, Any]:
    settings = self.config()
    lease = self.pool.acquire_specific(account_id)
    error: APIError | None = None
    try:
      client = self.client_factory(settings["direct_base_url"], min(settings["timeout"], 30), settings["client_os"])
      if type(client).__name__ == "DirectClient":
        client.idle_timeout = settings["idle_timeout"]
      client.probe(lease.token)
      return lease.account.public(self.pool.vault.mode != "memory")
    except APIError as exc:
      error = exc
      raise
    finally:
      self.pool.release(lease, error)

  def metrics(self) -> dict[str, Any]:
    rows = self.pool.public()
    by_status: dict[str, int] = {}
    for row in rows:
      by_status[row["status"]] = by_status.get(row["status"], 0) + 1
    return {"uptime_seconds": round(time.time() - self.started, 1), "requests": self.ledger.public()["totals"],
      "accounts": {"total": len(rows), "by_status": by_status}, "client_keys": len(self.client_keys.public()),
      "workbuddy_configured": self.workbuddy.configured()}

  def prometheus(self) -> str:
    data = self.metrics()
    requests = data["requests"]
    lines: list[str] = [
      "# HELP devin_uptime_seconds Service uptime in seconds.",
      "# TYPE devin_uptime_seconds gauge",
      f"devin_uptime_seconds {data['uptime_seconds']}",
      "# HELP devin_requests_total Requests by outcome.",
      "# TYPE devin_requests_total counter",
      f'devin_requests_total{{status="ok"}} {requests["succeeded"]}',
      f'devin_requests_total{{status="error"}} {requests["failed"]}',
      "# HELP devin_accounts Accounts by status.",
      "# TYPE devin_accounts gauge",
    ]
    for status, count in sorted(data["accounts"]["by_status"].items()):
      lines.append(f'devin_accounts{{status="{status}"}} {count}')
    lines.extend([
      "# HELP devin_client_keys_total Client API keys configured.",
      "# TYPE devin_client_keys_total gauge",
      f"devin_client_keys_total {data['client_keys']}",
      "# HELP devin_workbuddy_configured WorkBuddy upstream token configured.",
      "# TYPE devin_workbuddy_configured gauge",
      f"devin_workbuddy_configured {1 if data['workbuddy_configured'] else 0}",
    ])
    return "\n".join(lines) + "\n"

  def complete(self, req: Request) -> Result:
    if len(req.turns) > 200:
      raise APIError("Conversation history exceeds 200 turns", 400, "conversation_too_long")
    settings = self.config()
    attempts: int = max(1, min(3, len(self.pool.accounts)))
    last_error: APIError | None = None
    if req.upstream_token:
      start = time.monotonic()
      result: Result | None = None
      error: APIError | None = None
      try:
        client = self.client_factory(settings["direct_base_url"], settings["timeout"], settings["client_os"])
        if type(client).__name__ == "DirectClient":
          client.idle_timeout = settings["idle_timeout"]
        result = client.complete(req, req.upstream_token)
        check_request(req)
        self.check_tool_loop(req, result)
        return result
      except APIError as exc:
        error = exc
        raise
      except Exception:
        error = APIError("Internal request processing failed", 500, "internal_error", "server_error")
        raise error from None
      finally:
        self.ledger.record("stateless", req.model, req.protocol, time.monotonic() - start, result, error, request_id=req.request_id)
    for _ in range(attempts):
      account = self.pool.acquire(req.model)
      start = time.monotonic()
      result: Result | None = None
      error: APIError | None = None
      try:
        client = self.client_factory(settings["direct_base_url"], settings["timeout"], settings["client_os"])
        if type(client).__name__ == "DirectClient":
          client.idle_timeout = settings["idle_timeout"]
        result = client.complete(req, account.token)
        check_request(req)
        self.check_tool_loop(req, result)
        return result
      except APIError as exc:
        error = exc
      except Exception:
        error = APIError("Internal request processing failed", 500, "internal_error", "server_error")
      finally:
        elapsed = time.monotonic() - start
        self.pool.release(account, error, elapsed)
        self.ledger.record(account.id, req.model, req.protocol, elapsed, result, error, request_id=req.request_id)
      if error is None:
        return result or Result()
      last_error = error
      if error.status == 499 or error.code not in self.RETRYABLE_ACCOUNT_ERRORS:
        raise error
    raise last_error or APIError("No account available", 503, "no_healthy_account", "service_unavailable")


class Server(ThreadingHTTPServer):
  daemon_threads = True
  allow_reuse_address = True
  request_queue_size = 32

  def __init__(self, address: tuple[str, int], app: Application, public_origin: str = "") -> None:
    self.app = app
    self.slots = threading.BoundedSemaphore(32)
    if ":" in address[0]:
      self.address_family = socket.AF_INET6
    super().__init__(address, Handler)
    host = f"[{address[0]}]" if ":" in address[0] else address[0]
    self.origin = public_origin or f"http://{host}:{self.server_port}"
    parsed = urlsplit(self.origin)
    if parsed.scheme not in {"http", "https"} or not parsed.hostname or parsed.username or parsed.password or parsed.path or parsed.query or parsed.fragment:
      self.server_close()
      raise RuntimeError("Public origin must be a bare HTTP(S) origin without trailing slash")
    self.authority = parsed.netloc
    app.origin = self.origin
    app.keepalive.start()

  def server_close(self) -> None:
    self.app.keepalive.close()
    super().server_close()

  def process_request(self, request: socket.socket, client_address: Any) -> None:
    if not self.slots.acquire(blocking=False):
      try:
        request.sendall(b"HTTP/1.1 503 Service Unavailable\r\nConnection: close\r\nContent-Length: 0\r\n\r\n")
      except OSError:
        pass
      self.shutdown_request(request)
      return
    try:
      super().process_request(request, client_address)
    except Exception:
      self.slots.release()
      raise

  def process_request_thread(self, request: socket.socket, client_address: Any) -> None:
    try:
      super().process_request_thread(request, client_address)
    finally:
      self.slots.release()

  def handle_error(self, request: Any, client_address: Any) -> None:
    return


class Handler(BaseHTTPRequestHandler):
  server: Server
  protocol_version = "HTTP/1.1"
  server_version = "DevinDesktop/0.1"
  sys_version = ""

  def setup(self) -> None:
    super().setup()
    self.connection.settimeout(15)

  def log_message(self, format: str, *args: Any) -> None:
    return

  def send_error(self, code: int, message: str | None = None, explain: str | None = None) -> None:
    self.send_json({"error": {"type": "invalid_request_error", "code": "http_error", "message": "Invalid HTTP request"}}, code)

  @property
  def app(self) -> Application:
    return self.server.app

  def headers_common(self) -> None:
    self.send_header("Cache-Control", "no-store")
    self.send_header("X-Content-Type-Options", "nosniff")
    self.send_header("Referrer-Policy", "no-referrer")
    self.send_header("X-Frame-Options", "DENY")
    self.send_header("Content-Security-Policy", "default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline'; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
    self.send_header("Connection", "close")
    if getattr(self, "_request_id", None):
      self.send_header("X-Devin-Request-Id", self._request_id)
    self.close_connection = True

  def send_bytes(self, data: bytes, kind: str, status: int = 200, cookie: str = "", retry_after: float | None = None) -> None:
    self.send_response(status)
    self.headers_common()
    self.send_header("Content-Type", kind)
    self.send_header("Content-Length", str(len(data)))
    if retry_after is not None:
      self.send_header("Retry-After", str(max(1, int(retry_after + 0.999))))
    if cookie:
      self.send_header("Set-Cookie", cookie)
    self.end_headers()
    if self.command != "HEAD":
      self.wfile.write(data)

  def send_json(self, data: Any, status: int = 200, cookie: str = "", retry_after: float | None = None) -> None:
    self.send_bytes(json.dumps(data, ensure_ascii=False, allow_nan=False, separators=(",", ":")).encode("utf-8"), "application/json; charset=utf-8", status, cookie, retry_after)

  def cookie(self) -> str:
    jar = SimpleCookie()
    try:
      jar.load(self.headers.get("Cookie", ""))
      return jar["devin_admin"].value if "devin_admin" in jar else ""
    except Exception:
      return ""

  def authenticated(self) -> tuple[bool, bool]:
    auth = self.headers.get("Authorization", "")
    key = auth[7:] if auth.startswith("Bearer ") else self.headers.get("x-api-key", "") if self.path.split("?", 1)[0] == "/v1/messages" else ""
    self._client_key: dict[str, Any] | None = None
    if key:
      if self.app.auth.key_valid(key):
        return True, True
      record = self.app.client_keys.authenticate(key)
      if record is not None:
        self._client_key = record
        return True, False
    return self.app.auth.logged_in(self.cookie()), False

  def boundary(self) -> tuple[bool, bool]:
    path: str = self.path.split("?", 1)[0]
    if len(self.headers.get_all("Host", [])) != 1 or self.headers.get("Host") != self.server.authority:
      raise APIError("Invalid Host", 403, "invalid_host")
    for name in ("Origin", "Authorization", "Content-Length", "Content-Type", "Cookie", "x-api-key", "X-Devin-Upstream-Token", "X-WorkBuddy-Token"):
      if len(self.headers.get_all(name, [])) > 1:
        raise APIError("Duplicate security-sensitive header")
    origin = self.headers.get("Origin")
    if origin is not None and origin != self.server.origin:
      raise APIError("Origin is not allowed", 403, "invalid_origin")
    if self.headers.get("Sec-Fetch-Site") == "cross-site" and path != "/api/auth/callback":
      raise APIError("Cross-site request rejected", 403, "invalid_origin")
    valid, bearer = self.authenticated()
    settings = self.app.config()
    loopback: bool = self.loopback()
    client_key: dict[str, Any] | None = getattr(self, "_client_key", None)
    if client_key is not None and (path.startswith("/api/") or path.startswith("/workbuddy/") or path == "/metrics"):
      raise APIError("Client key cannot access this route", 403, "client_key_scope")
    inference: bool = path == "/v1/models" or path in INFERENCE_PATHS
    workbuddy: bool = path in WORKBUDDY_PATHS
    self._anonymous_inference = bool((inference or workbuddy) and loopback and settings["allow_anonymous_local"])
    self._stateless_token = ""
    token_header: str = self.headers.get("X-Devin-Upstream-Token", "")
    if token_header:
      if not (settings["allow_stateless_token"] and loopback and path in INFERENCE_PATHS):
        raise APIError("Stateless upstream token is not allowed", 403, "stateless_token_disabled")
      self._stateless_token = token_header
    self._workbuddy_token = ""
    workbuddy_header: str = self.headers.get("X-WorkBuddy-Token", "")
    if workbuddy_header:
      if not (loopback and workbuddy):
        raise APIError("WorkBuddy token header is only allowed on loopback WorkBuddy routes", 403, "workbuddy_token_header_denied")
      self._workbuddy_token = workbuddy_header
    if self.command in {"POST", "PATCH", "DELETE"} and origin is None and not bearer and not (self._anonymous_inference or self._stateless_token or getattr(self, "_client_key", None)):
      raise APIError("Browser writes require exact Origin", 403, "origin_required")
    return valid, bearer

  def loopback(self) -> bool:
    host: str = self.client_address[0]
    return host in {"127.0.0.1", "::1"} or host.startswith("::ffff:127.")

  def body(self) -> dict[str, Any]:
    if self.headers.get("Transfer-Encoding") is not None:
      raise APIError("Transfer-Encoding is unsupported")
    if self.headers.get("Content-Encoding", "identity") != "identity":
      raise APIError("Compressed request bodies are unsupported")
    length = self.headers.get("Content-Length", "")
    if not length.isascii() or not length.isdecimal():
      raise APIError("Content-Length is required", 411)
    size = int(length)
    limit: int = 16 * 1024 if self.path.split("?", 1)[0].startswith("/api/config/") else BODY_LIMIT
    if size > limit:
      raise APIError("Request body exceeds the allowed limit", 413, "body_too_large")
    if self.headers.get("Content-Type", "").split(";", 1)[0].strip().lower() != "application/json":
      raise APIError("Content-Type must be application/json", 415)
    raw = self.rfile.read(size)
    if len(raw) != size:
      raise APIError("Truncated request body")
    value = strict_json(raw)
    if not isinstance(value, dict):
      raise APIError("JSON body must be an object")
    return value

  HEARTBEAT_INTERVAL = 1.0

  def peer_reset(self) -> bool:
    try:
      if self.connection.getsockopt(socket.SOL_SOCKET, socket.SO_ERROR):
        return True
      readable, _, _ = select.select([self.connection], [], [], 0)
      if readable:
        self.connection.recv(1, socket.MSG_PEEK | getattr(socket, "MSG_DONTWAIT", 0))
      return False
    except (BlockingIOError, InterruptedError):
      return False
    except OSError:
      return True

  def run_request(self, req: Request, on_text: Any = None) -> Result:
    self._request_id = "req_" + uuid.uuid4().hex
    self._write_lock = threading.Lock()
    req.request_id = self._request_id
    req.on_text = on_text
    req.cancel_event = threading.Event()
    req.deadline = time.monotonic() + self.app.config()["timeout"]
    finished = threading.Event()
    if req.stream:
      self.send_response(200)
      self.headers_common()
      self.send_header("Content-Type", "text/event-stream; charset=utf-8")
      self.send_header("X-Accel-Buffering", "no")
      self.end_headers()
      self._stream_started = True
      self.wfile.write(b": keepalive\n\n")
      self.wfile.flush()
    def monitor() -> None:
      next_heartbeat = time.monotonic() + self.HEARTBEAT_INTERVAL
      while not finished.wait(0.025):
        disconnected = self.peer_reset()
        if req.stream and not disconnected and time.monotonic() >= next_heartbeat:
          try:
            with self._write_lock:
              self.wfile.write(b": keepalive\n\n")
              self.wfile.flush()
          except OSError:
            disconnected = True
          next_heartbeat = time.monotonic() + self.HEARTBEAT_INTERVAL
        if disconnected:
          req.cancel_event.set()
          callback = req.cancel_callback
          if callback is not None:
            callback()
          return
    watcher = threading.Thread(target=monitor, name="client-lifecycle", daemon=True)
    watcher.start()
    try:
      return self.app.complete(req)
    finally:
      finished.set()
      watcher.join()

  def enforce_client_key(self, model: str) -> None:
    record: dict[str, Any] | None = getattr(self, "_client_key", None)
    if record is None:
      return
    allowed: list[str] = list(record.get("models") or [])
    if allowed and "*" not in allowed and model not in allowed:
      raise APIError("Model not allowed for this client key", 403, "model_not_allowed")
    retry: float = self.app.client_keys.check_rate(record["id"], int(record["rpm"]))
    if retry > 0:
      error = APIError("Client key rate limit exceeded", 429, "client_rate_limited", "rate_limit_error")
      error.retry_after = retry
      raise error

  def proxy_workbuddy(self, body: dict[str, Any]) -> None:
    stream = body.get("stream") is True
    token: str = getattr(self, "_workbuddy_token", "")
    start: float = time.monotonic()
    result: Result = Result()
    error: APIError | None = None
    model: str = str(body.get("model") or "default")
    request_id: str = "req_" + uuid.uuid4().hex
    self._request_id = request_id
    try:
      if stream:
        response, connection = self.app.workbuddy.stream(body, token)
        try:
          self.send_response(200)
          self.headers_common()
          self.send_header("Content-Type", "text/event-stream; charset=utf-8")
          self.send_header("X-Accel-Buffering", "no")
          self.end_headers()
          self._stream_started = True
          lines = 0
          total = 0
          deadline = time.monotonic() + self.app.workbuddy.timeout
          while True:
            line = response.readline()
            if not line:
              break
            lines += 1
            total += len(line)
            if lines > 200000 or total > 64 * 1024 * 1024 or time.monotonic() > deadline:
              break
            self.wfile.write(line)
            if line.strip() == b"data: [DONE]":
              break
          self.wfile.flush()
        except (OSError, TimeoutError):
          self.close_connection = True
        finally:
          connection.close()
        return
      data = self.app.workbuddy.complete(body, token)
      try:
        payload: Any = json.loads(data)
      except (ValueError, UnicodeError):
        payload = None
      if isinstance(payload, dict) and isinstance(payload.get("usage"), dict):
        usage = payload["usage"]
        prompt, completion = usage.get("prompt_tokens"), usage.get("completion_tokens")
        if type(prompt) is int and prompt >= 0:
          result.usage["input_tokens"] = prompt
        if type(completion) is int and completion >= 0:
          result.usage["output_tokens"] = completion
        details = usage.get("prompt_tokens_details")
        if isinstance(details, dict) and type(details.get("cached_tokens")) is int:
          result.usage["cache_read_tokens"] = details["cached_tokens"]
      self.send_bytes(data, "application/json; charset=utf-8")
    except APIError as exc:
      error = exc
      raise
    except Exception:
      error = APIError("WorkBuddy proxy failed", 500, "workbuddy_proxy_error", "server_error")
      raise error from None
    finally:
      self.app.ledger.record("workbuddy", model, "chat", time.monotonic() - start,
        result if error is None else None, error, request_id=request_id)

  def dispatch(self) -> None:
    valid, bearer = self.boundary()
    parsed = urlsplit(self.path)
    path = parsed.path
    if parsed.query and path != "/api/auth/callback":
      raise APIError("Query parameters are unsupported")
    if self.command in {"GET", "HEAD"} and path == "/health":
      self.send_json({"status": "ok", "version": VERSION})
      return
    if self.command == "GET" and path == "/api/session":
      self.send_json({"authenticated": valid})
      return
    if self.command == "GET" and path == "/api/auth/callback":
      query = parse_qs(parsed.query, max_num_fields=8)
      if set(query) != {"state", "code"} or any(len(values) != 1 for values in query.values()):
        raise APIError("Callback requires a single state and code")
      self.app.auth.callback(query["state"][0], query["code"][0])
      self.send_bytes(b"Authorization code received. Return to the local app and complete authorization.", "text/plain; charset=utf-8")
      return
    if self.command == "POST" and path == "/api/login":
      body = fields(self.body(), {"key"}, "login")
      token = self.app.auth.login(body.get("key"))
      secure = "; Secure" if self.server.origin.startswith("https:") else ""
      self.send_json({"authenticated": True}, cookie=f"devin_admin={token}; HttpOnly; SameSite=Strict; Path=/; Max-Age=43200{secure}")
      return
    protected = path.startswith("/api/") or path.startswith("/v1/") or path.startswith("/workbuddy/") or path == "/metrics"
    stateless: bool = bool(getattr(self, "_stateless_token", "")) and path in INFERENCE_PATHS
    anonymous: bool = bool(getattr(self, "_anonymous_inference", False)) and (path == "/v1/models" or path in INFERENCE_PATHS or path in WORKBUDDY_PATHS)
    if protected and not valid and not stateless and not anonymous:
      raise APIError("Local authentication required", 401, "unauthorized", "authentication_error")
    if self.command == "GET":
      if path == "/api/status":
        self.send_json(self.app.status())
      elif path == "/api/accounts":
        self.send_json({"accounts": self.app.pool.public()})
      elif path == "/api/usage":
        self.send_json(self.app.ledger.public())
      elif path == "/api/keys":
        self.send_json({"keys": self.app.client_keys.public()})
      elif path == "/api/metrics":
        self.send_json(self.app.metrics())
      elif path == "/api/audit":
        self.send_json({"entries": self.app.audit.public()})
      elif path == "/metrics":
        self.send_bytes(self.app.prometheus().encode("utf-8"), "text/plain; version=0.0.4; charset=utf-8")
      elif path == "/api/settings":
        self.send_json(self.app.config())
      elif path == "/api/config/export":
        self.send_json(self.app.config_transfer.export())
      elif path.startswith("/api/auth/pending/"):
        self.send_json(self.app.auth.pending(path.removeprefix("/api/auth/pending/")))
      elif path == "/v1/models":
        models = sorted({"swe-2-flash-medium", self.app.config()["default_model"]})
        record: dict[str, Any] | None = getattr(self, "_client_key", None)
        if record is not None:
          allowed: list[str] = list(record.get("models") or [])
          if allowed and "*" not in allowed:
            models = [model for model in models if model in allowed]
        self.send_json({"object": "list", "data": [{"id": model, "object": "model", "created": 0, "owned_by": "devin"} for model in models]})
      elif path == "/workbuddy/v1/models":
        self.send_json({"object": "list", "data": [{"id": model, "object": "model", "created": 0, "owned_by": "workbuddy"} for model in self.app.workbuddy.models]})
      elif path == "/workbuddy/health":
        self.send_json(self.app.workbuddy.status())
      elif protected:
        raise APIError("Route not found", 404, "not_found")
      else:
        self.static(path)
      return
    if self.command == "HEAD" and not protected:
      self.static(path)
      return
    if self.command == "DELETE" and path.startswith("/api/accounts/"):
      if self.headers.get("Transfer-Encoding") or self.headers.get("Content-Length", "0") != "0":
        fields(self.body(), set(), "delete")
      account_id = path.removeprefix("/api/accounts/")
      result = self.app.pool.change(account_id, delete=True)
      self.app.audit.record("account.delete", account_id)
      self.send_json(result)
      return
    if self.command == "DELETE" and path.startswith("/api/keys/"):
      key_id = path.removeprefix("/api/keys/")
      result = self.app.client_keys.revoke(key_id)
      self.app.audit.record("client_key.revoke", key_id)
      self.send_json(result)
      return
    if self.command == "PATCH" and path == "/api/settings":
      result = self.app.update_settings(self.body())
      self.app.audit.record("settings.update")
      self.send_json(result)
      return
    if self.command != "POST":
      raise APIError("Method or route unsupported", 405, "method_not_allowed")
    body = self.body()
    if path == "/api/logout":
      fields(body, set(), "logout")
      self.app.auth.logout(self.cookie())
      self.send_json({"authenticated": False}, cookie="devin_admin=; HttpOnly; SameSite=Strict; Path=/; Max-Age=0")
    elif path in {"/api/config/preview", "/api/config/apply"}:
      owner: str = "admin-key" if bearer else hashlib.sha256(self.cookie().encode()).hexdigest()
      if path == "/api/config/preview":
        self.send_json(self.app.config_transfer.preview(body, owner))
      else:
        self.send_json(self.app.config_transfer.apply(body, owner))
    elif path == "/api/workbuddy/config":
      fields(body, {"token", "refresh_token", "uid", "domain", "enterprise_id", "models", "tokens"}, "workbuddy config")
      status = self.app.workbuddy.configure(body.get("token"), body.get("refresh_token", ""), body.get("uid", ""), body.get("domain", ""), body.get("enterprise_id", ""), body.get("models"), body.get("tokens"))
      self.app.audit.record("workbuddy.configure")
      self.send_json(status)
    elif path == "/api/workbuddy/clear":
      fields(body, set(), "workbuddy clear")
      status = self.app.workbuddy.clear()
      self.app.audit.record("workbuddy.clear")
      self.send_json(status)
    elif path == "/api/keys":
      fields(body, {"label", "models", "rpm"}, "client key")
      models = body.get("models", [])
      if not isinstance(models, list):
        raise APIError("models must be an array")
      record, secret = self.app.client_keys.add(str(body.get("label", "")), models, body.get("rpm", 60))
      self.app.audit.record("client_key.create", record["id"])
      self.send_json({"key": secret, "client": record}, 201)
    elif path == "/api/accounts/import":
      fields(body, {"token", "label"}, "account import")
      result = self.app.pool.add(body.get("token"), body.get("label", ""))
      self.app.audit.record("account.import", result["id"])
      self.send_json({"account": result}, 201)
    elif path.startswith("/api/accounts/") and path.endswith("/probe"):
      fields(body, set(), "account probe")
      account_id = path[len("/api/accounts/"):-len("/probe")]
      result = self.app.probe_account(account_id)
      self.app.audit.record("account.probe", account_id)
      self.send_json({"account": result})
    elif path.startswith("/api/accounts/") and path.endswith("/recover"):
      fields(body, set(), "account recovery")
      account_id = path[len("/api/accounts/"):-len("/recover")]
      result = self.app.pool.recover_manual(account_id)
      self.app.audit.record("account.recover", account_id)
      self.send_json({"account": result})
    elif path.startswith("/api/accounts/") and path.endswith("/weight"):
      fields(body, {"weight"}, "account weight")
      account_id = path[len("/api/accounts/"):-len("/weight")]
      result = self.app.pool.set_weight(account_id, body["weight"])
      self.app.audit.record("account.weight", account_id)
      self.send_json({"account": result})
    elif path.startswith("/api/accounts/") and path.endswith("/toggle"):
      fields(body, {"enabled"}, "account toggle")
      enabled = boolean(body["enabled"], "enabled") if "enabled" in body else None
      account_id = path[len("/api/accounts/"):-len("/toggle")]
      result = self.app.pool.change(account_id, enabled)
      self.app.audit.record("account.toggle", account_id)
      self.send_json(result)
    elif path == "/api/auth/start":
      fields(body, {"label"}, "authorization")
      self.send_json(self.app.auth.start(self.server.origin, body.get("label", "")))
    elif path == "/api/auth/complete":
      fields(body, {"login_id", "code"}, "authorization")
      self.send_json(self.app.auth.complete(text(body.get("login_id"), "login_id", False), text(body.get("code", ""), "code")))
    elif path == "/api/test":
      fields(body, {"protocol", "model", "prompt"}, "test")
      protocol = body.get("protocol", "chat")
      if protocol not in ("chat", "responses", "messages"):
        raise APIError("Unknown test protocol")
      prompt = text(body.get("prompt", "Reply with a short greeting."), "prompt", False)
      request: dict[str, Any] = {"model": body.get("model", self.app.config()["default_model"])}
      if protocol == "responses":
        request.update({"input": prompt, "max_output_tokens": 256})
      else:
        request.update({"messages": [{"role": "user", "content": prompt}], "max_tokens": 256})
      req = parse(protocol, request)
      start = time.monotonic()
      result = self.run_request(req)
      self.send_json({"ok": True, "protocol": protocol, "model": req.model, "duration_ms": round((time.monotonic() - start) * 1000, 2),
        "text": result.text, "tool_calls": [call.chat() for call in result.calls], "usage": result.usage})
    elif path == "/workbuddy/v1/chat/completions":
      self.app.check_loop(body)
      self.proxy_workbuddy(body)
    elif path in {"/v1/chat/completions", "/v1/responses", "/v1/messages"}:
      self.app.check_loop(body)
      protocol = {"/v1/chat/completions": "chat", "/v1/responses": "responses", "/v1/messages": "messages"}[path]
      req = parse(protocol, body, self.app.config()["default_model"])
      req.upstream_token = getattr(self, "_stateless_token", "") or None
      self.enforce_client_key(req.model)
      incremental: bool = req.stream and protocol == "chat" and self.app.config()["streaming"] == "incremental"
      if incremental:
        identifier = "chatcmpl-" + uuid.uuid4().hex
        created = int(time.time())
        sent_role = False
        def emit(delta: dict[str, Any], finish: str | None = None) -> None:
          payload = {"id": identifier, "object": "chat.completion.chunk", "created": created, "model": req.model,
            "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}
          with self._write_lock:
            self.wfile.write(b"data: " + json.dumps(payload, ensure_ascii=False, separators=(",", ":")).encode() + b"\n\n")
            self.wfile.flush()
        def on_text(text: str) -> None:
          nonlocal sent_role
          try:
            if not sent_role:
              emit({"role": "assistant"})
              sent_role = True
            emit({"content": text})
          except OSError:
            raise APIError("Client disconnected", 499, "canceled", "request_canceled") from None
        result = self.run_request(req, on_text)
        try:
          if result.calls:
            if not sent_role:
              emit({"role": "assistant"})
            emit({"tool_calls": [call.chat() for call in result.calls]}, "tool_calls")
          else:
            emit({}, result.finish)
          if req.include_usage:
            usage_fields = [key for key in ("input_tokens", "output_tokens", "cache_write_tokens", "cache_read_tokens") if result.usage.get(key) is not None]
            usage_event = {"id": identifier, "object": "chat.completion.chunk", "created": created, "model": req.model,
              "choices": [], "usage": result.usage, "usage_source": "actual" if usage_fields else "unknown", "usage_fields": usage_fields}
            self.wfile.write(b"data: " + json.dumps(usage_event, ensure_ascii=False, separators=(",", ":")).encode() + b"\n\n")
          self.wfile.write(b"data: [DONE]\n\n")
          self.wfile.flush()
        except OSError:
          pass
      else:
        result = self.run_request(req)
        data = output(req, result)
        if req.stream:
          for event in sse(req, result, data):
            self.wfile.write(event)
          self.wfile.flush()
        else:
          self.send_json(data)
    else:
      raise APIError("Route not found", 404, "not_found")

  def static(self, path: str) -> None:
    try:
      relative = unquote(path, errors="strict").lstrip("/") or "index.html"
      if "\\" in relative or "\x00" in relative or any(part.startswith(".") for part in Path(relative).parts):
        raise ValueError()
      root = self.app.frontend.resolve()
      target = (root / relative).resolve()
      if not target.is_relative_to(root) or not target.is_file() or target.stat().st_size > 8 * 1024 * 1024:
        raise ValueError()
      kind = {".js": "text/javascript", ".css": "text/css", ".html": "text/html"}.get(target.suffix, mimetypes.guess_type(str(target))[0] or "application/octet-stream")
      self.send_bytes(target.read_bytes(), kind + ("; charset=utf-8" if kind.startswith("text/") else ""))
    except (ValueError, OSError, UnicodeError):
      raise APIError("Static resource not found", 404, "not_found") from None

  def request_error(self, exc: APIError) -> None:
    self.close_connection = True
    if exc.status == 499:
      return
    payload = exc.payload()
    if self.path.split("?", 1)[0] == "/v1/messages":
      payload["type"] = "error"
    try:
      if getattr(self, "_stream_started", False):
        payload["type"] = "error"
        self.wfile.write(sse_event(payload, "error"))
        self.wfile.flush()
      else:
        self.send_json(payload, exc.status, retry_after=exc.retry_after)
    except (OSError, TimeoutError):
      pass

  def handle_request(self) -> None:
    self._stream_started = False
    self._request_id = None
    try:
      self.dispatch()
    except APIError as exc:
      self.request_error(exc)
    except (BrokenPipeError, ConnectionResetError, TimeoutError):
      self.close_connection = True
    except Exception:
      self.request_error(APIError("Internal server error", 500, "internal_error", "server_error"))

  do_GET = handle_request
  do_HEAD = handle_request
  do_POST = handle_request
  do_PATCH = handle_request
  do_DELETE = handle_request
  do_OPTIONS = handle_request


def main() -> None:
  parser = argparse.ArgumentParser(prog="devin-desktop")
  parser.add_argument("--host", default="127.0.0.1")
  parser.add_argument("--port", type=int, default=8765)
  parser.add_argument("--data-dir", type=Path, default=Path.home() / ".devin-desktop")
  parser.add_argument("--storage", choices=("memory", "fernet"), default="memory")
  parser.add_argument("--upstream-base", default="https://server.codeium.com")
  parser.add_argument("--client-os", choices=("linux", "mac", "windows", "ios"), default=true_os())
  parser.add_argument("--allow-network", action="store_true")
  parser.add_argument("--public-origin", default="")
  parser.add_argument("--allow-anonymous-local", action="store_true")
  parser.add_argument("--allow-stateless-token", action="store_true")
  args = parser.parse_args()
  try:
    local = args.host == "localhost" or ipaddress.ip_address(args.host).is_loopback
  except ValueError:
    parser.error("--host must be localhost or a literal IP")
  if not local and not (args.allow_network and args.public_origin):
    parser.error("Nonloopback binding requires explicit --allow-network and --public-origin")
  if not 1 <= args.port <= 65535:
    parser.error("--port must be in 1..65535")
  try:
    app = Application(args.data_dir, args.storage, args.upstream_base, args.client_os)
    if args.allow_anonymous_local or args.allow_stateless_token:
      if not local:
        parser.error("Anonymous local inference and stateless tokens require loopback binding")
      app.update_settings({"allow_anonymous_local": bool(args.allow_anonymous_local),
        "allow_stateless_token": bool(args.allow_stateless_token)}, persist=False)
    server = Server((args.host, args.port), app, args.public_origin)
  except (RuntimeError, APIError, OSError):
    parser.exit(1, "Startup failed: check data directory permissions, configuration and optional cryptography dependency.\n")
  print(f"Devin Desktop {VERSION}: {server.origin}", flush=True)
  print(f"Local key file: {args.data_dir / 'local.key'}", flush=True)
  print(f"Account storage: {args.storage}; no background upstream calls", flush=True)
  try:
    server.serve_forever(poll_interval=0.25)
  except KeyboardInterrupt:
    pass
  finally:
    server.server_close()


if __name__ == "__main__":
  main()
