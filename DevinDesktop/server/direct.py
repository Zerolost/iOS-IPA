from __future__ import annotations

import hashlib
import http.client
import codecs
import ipaddress
import json
import platform
import re
import socket
import ssl
import struct
import threading
import time
import uuid
from typing import Any, BinaryIO, Iterator
from urllib.parse import urlsplit

from .protocols import json_object
from .types import APIError, Request, Result, ToolCall

LIMIT = 16 * 1024 * 1024
TRAILER_LIMIT = 4096
MAX_FRAMES = 200000
EMPTY_FRAME_LIMIT = 2000
RPC = "/exa.api_server_pb.ApiServerService/GetChatMessage"


QUOTA_PATTERN = re.compile(r"quota|exhaust|credit|acu|balance|billing|payment|subscribe", re.IGNORECASE)


def upstream(message: str, code: str = "upstream_protocol_error", status: int = 502, retry_after: float | None = None) -> APIError:
  error = APIError(message, status, code, "upstream_error")
  error.retry_after = retry_after
  return error


def session_token(value: Any) -> str:
  if not isinstance(value, str) or len(value) > 65536:
    raise APIError("Expected CLI session JWT")
  raw = value.removeprefix("devin-session-token$")
  if not re.fullmatch(r"[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+", raw):
    raise APIError("Expected CLI session JWT, not a Web bearer token")
  return "devin-session-token$" + raw


def true_os() -> str:
  return {"Darwin": "mac", "Windows": "windows"}.get(platform.system(), "linux")


def varint(value: int) -> bytes:
  if value < 0:
    raise ValueError("Unsigned integer required")
  out = bytearray()
  while value > 127:
    out.append((value & 127) | 128)
    value >>= 7
  out.append(value)
  return bytes(out)


def integer(field: int, value: int) -> bytes:
  return varint(field << 3) + varint(value)


def blob(field: int, value: bytes | str) -> bytes:
  data = value.encode("utf-8") if isinstance(value, str) else value
  return varint((field << 3) | 2) + varint(len(data)) + data


def double(field: int, value: float) -> bytes:
  return varint((field << 3) | 1) + struct.pack("<d", value)


def read_varint(data: bytes, offset: int) -> tuple[int, int]:
  value = 0
  for index in range(10):
    if offset >= len(data):
      raise upstream("Truncated protobuf varint")
    byte = data[offset]
    offset += 1
    if index == 9 and byte > 1:
      raise upstream("Overflowing protobuf varint")
    value |= (byte & 127) << (index * 7)
    if byte < 128:
      return value, offset
  raise upstream("Invalid protobuf varint")


def decode(data: bytes) -> Iterator[tuple[int, int, int | bytes]]:
  offset = 0
  while offset < len(data):
    key, offset = read_varint(data, offset)
    field, wire = key >> 3, key & 7
    if not field or field > 536870911:
      raise upstream("Invalid protobuf field")
    if wire == 0:
      value, offset = read_varint(data, offset)
      yield field, wire, value
      continue
    if wire == 2:
      size, offset = read_varint(data, offset)
    elif wire in (1, 5):
      size = 8 if wire == 1 else 4
    else:
      raise upstream("Unsupported protobuf wire type")
    if size > len(data) - offset:
      raise upstream("Truncated protobuf field")
    yield field, wire, data[offset:offset + size]
    offset += size


def frame(data: bytes, flags: int = 0) -> bytes:
  return bytes([flags]) + struct.pack(">I", len(data)) + data


def metadata(token: str, client_os: str | None = None) -> bytes:
  token = session_token(token)
  fingerprint = "".join(hashlib.sha256(f"devin2api-{token}-{i}".encode()).hexdigest() for i in range(12))[:732]
  return b"".join(blob(field, value) for field, value in ((1, "chisel"), (2, "3000.2.17"), (3, token), (4, "en"), (5, client_os or true_os()), (7, "3000.2.17"), (12, "chisel"), (31, fingerprint)))


def encode(req: Request, token: str, client_os: str | None = None) -> bytes:
  out = blob(1, metadata(token, client_os)) + blob(2, req.system or "You are a helpful assistant.") + blob(13, integer(1, 1))
  for index, turn in enumerate(req.turns):
    prompt = blob(1, str(uuid.uuid4())) + integer(2, {"user": 1, "assistant": 2, "tool": 4}[turn.role]) + blob(3, turn.text)
    for call in turn.calls:
      prompt += blob(6, blob(1, call.id) + blob(2, call.name) + blob(3, call.arguments))
    if turn.call_id:
      prompt += blob(7, turn.call_id)
    if index == len(req.turns) - 1:
      prompt += blob(8, integer(1, 1))
    out += blob(3, prompt)
  cfg = integer(1, 1) + integer(2, req.max_tokens) + integer(3, 400) + double(5, req.temperature) + integer(7, 40) + double(8, req.top_p)
  out += integer(7, 5) + blob(8, cfg)
  if req.choice != "none":
    for tool in req.tools:
      out += blob(10, blob(1, tool.name) + blob(2, tool.description) + blob(3, json.dumps(tool.parameters, ensure_ascii=False, separators=(",", ":"))))
  if not req.parallel:
    out += integer(11, 1)
  if req.choice == "function":
    out += blob(12, blob(2, req.forced))
  elif req.choice in {"none", "required"} or not req.tools:
    out += blob(12, blob(1, req.choice if req.tools else "none"))
  sid = str(uuid.uuid4())
  trajectory = blob(1, sid) + integer(2, 1) + integer(3, 4)
  if req.turns[-1].role == "user":
    trajectory += integer(4, 14)
  out += blob(15, trajectory) + blob(16, str(uuid.uuid4())) + integer(20, 1) + blob(21, req.model) + blob(22, str(uuid.uuid4())) + blob(27, sid.replace("-", ""))
  if len(out) > LIMIT:
    raise APIError("Request too large", 413)
  return frame(out)


def safe_base(url: str) -> tuple[str, str, int, str]:
  parsed = urlsplit(url)
  try:
    port = parsed.port
    local = parsed.hostname == "localhost" or ipaddress.ip_address(parsed.hostname or "").is_loopback
  except ValueError:
    local = parsed.hostname == "localhost"
    try:
      port = parsed.port
    except ValueError:
      raise APIError("Invalid upstream port") from None
  if not parsed.hostname or parsed.username or parsed.password or parsed.query or parsed.fragment or (parsed.scheme != "https" and not (local and parsed.scheme == "http")):
    raise APIError("Upstream requires HTTPS or loopback HTTP and no URL credentials")
  if parsed.path not in ("", "/"):
    raise APIError("Upstream base URL must not include a path")
  return parsed.scheme, parsed.hostname, port or (443 if parsed.scheme == "https" else 80), ""


def connection(url: str, timeout: float) -> http.client.HTTPConnection:
  scheme, host, port, _ = safe_base(url)
  if scheme == "https":
    return http.client.HTTPSConnection(host, port, timeout=timeout, context=ssl.create_default_context())
  return http.client.HTTPConnection(host, port, timeout=timeout)


def status_error(status: int, retry_after: str | None = None, message: str = "") -> APIError:
  if status == 402 or QUOTA_PATTERN.search(message):
    error = upstream("Upstream account quota exhausted", "quota_exhausted", 429)
    if retry_after:
      error.retry_after = max(0.0, parse_retry_after(retry_after))
    return error
  code, mapped = {401: ("unauthenticated", 401), 403: ("permission_denied", 403), 429: ("resource_exhausted", 429)}.get(status, ("upstream_http_error", 502))
  error = upstream(f"Upstream request failed (HTTP {status})", code, mapped)
  if status == 429 and retry_after:
    error.retry_after = max(0.0, parse_retry_after(retry_after))
  return error


def parse_retry_after(value: str) -> float:
  from email.utils import parsedate_to_datetime
  try:
    return float(int(value)) if value.isdecimal() else parsedate_to_datetime(value).timestamp() - time.time()
  except (ValueError, TypeError, OverflowError):
    return 0.0


class Decoder:
  def __init__(self, req: Request) -> None:
    self.req = req
    self.result = Result()
    self.text = bytearray()
    self.text_decoder = codecs.getincrementaldecoder("utf-8")("strict")
    self.stop = 0
    self.calls: list[dict[str, Any]] = []
    self.active = -1
    self.by_id: dict[str, int] = {}

  def tool(self, data: bytes) -> None:
    raw: dict[int, bytes] = {}
    for field, wire, value in decode(data):
      if field in (1, 2, 3, 4):
        if wire != 2 or not isinstance(value, bytes) or field in raw:
          raise upstream("Invalid tool fragment")
        raw[field] = value
    try:
      call_id = raw.get(1, b"").decode("utf-8")
      name = raw.get(2, b"").decode("utf-8")
    except UnicodeError:
      raise upstream("Invalid tool identifier encoding") from None
    if raw.get(4):
      raise upstream("Upstream reported invalid tool arguments")
    if not call_id and not name and not raw.get(3):
      return
    if call_id in self.by_id:
      index = self.by_id[call_id]
    elif self.active < 0 or (call_id and self.calls[self.active]["id"]):
      index = len(self.calls)
    elif name and self.calls[self.active]["name"] and self.calls[self.active]["arguments"]:
      try:
        completed = isinstance(json.loads(self.calls[self.active]["arguments"]), dict)
      except (ValueError, UnicodeError, RecursionError):
        completed = False
      if completed:
        index = len(self.calls)
      elif name != self.calls[self.active]["name"]:
        raise upstream("Ambiguous tool boundary before arguments completed")
      else:
        index = self.active
    else:
      index = self.active
    if index == len(self.calls):
      if len(self.calls) >= 64:
        raise upstream("Too many tool calls")
      self.calls.append({"id": call_id, "name": name, "arguments": bytearray()})
      if call_id:
        self.by_id[call_id] = index
    call = self.calls[index]
    if call_id:
      call["id"] = call_id
      self.by_id[call_id] = index
    if name:
      if call["name"] and call["name"] != name:
        raise upstream("Conflicting tool call names")
      call["name"] = name
    call["arguments"].extend(raw.get(3, b""))
    self.active = index

  def consume(self, data: bytes) -> None:
    for field, wire, value in decode(data):
      expected = {3: 2, 5: 0, 6: 2, 7: 2, 8: 0, 9: 2, 14: 0}
      if field in expected and wire != expected[field]:
        raise upstream("Invalid response field wire type")
      if field == 3 and isinstance(value, bytes):
        self.text.extend(value)
        if self.req.on_text is not None:
          try:
            chunk = self.text_decoder.decode(value)
          except UnicodeError:
            raise upstream("Invalid text encoding") from None
          if chunk:
            self.req.on_text(chunk)
      elif field == 5 and isinstance(value, int) and value:
        self.stop = value
      elif field == 6 and isinstance(value, bytes):
        self.tool(value)
      elif field == 7 and isinstance(value, bytes):
        names = {2: "input_tokens", 3: "output_tokens", 4: "cache_write_tokens", 5: "cache_read_tokens"}
        for key, kind, item in decode(value):
          if key in names:
            if kind != 0 or not isinstance(item, int):
              raise upstream("Invalid usage field")
            current = self.result.usage[names[key]]
            if item != 0 or current in (None, 0):
              self.result.usage[names[key]] = item
      elif field == 14 and isinstance(value, int):
        if value > 2147483647:
          raise upstream("Invalid credit cost")
        self.result.usage["credit_cost"] = value
      elif field == 8 and value:
        raise upstream("Upstream redacted the response", "content_redacted")

  def finish(self) -> Result:
    calls: list[ToolCall] = []
    try:
      completed_text = self.text.decode("utf-8")
      for call in self.calls:
        args = call["arguments"].decode("utf-8")
        json_object(args, "upstream tool arguments")
        if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}", call["name"]):
          raise ValueError()
        if call["id"] and not re.fullmatch(r"[A-Za-z0-9_.:-]{1,256}", call["id"]):
          raise ValueError()
        calls.append(ToolCall(call["id"] or "call_" + uuid.uuid4().hex, call["name"], args))
    except (APIError, UnicodeError, ValueError, RecursionError):
      raise upstream("Invalid completed text or tool arguments") from None
    count = len(calls)
    names = {tool.name for tool in self.req.tools}
    if self.stop in (7, 13) or self.stop not in range(14):
      raise upstream("Upstream returned an unsuccessful stop reason")
    if self.stop == 10 and not count:
      raise upstream("Tool stop reason without tool calls")
    if count and self.stop in (1, 3, 5, 9, 11):
      raise upstream("Incomplete or filtered tool arguments")
    if (self.req.choice in {"required", "function"} and not count) or (self.req.choice == "none" and count) or (not self.req.parallel and count > 1):
      raise upstream("Upstream violated tool_choice or parallel tool constraint")
    if any(call.name not in names or (self.req.forced and call.name != self.req.forced) for call in calls):
      raise upstream("Upstream returned an undeclared or unselected tool")
    self.result.text = completed_text
    self.result.calls = calls
    self.result.finish = "tool_calls" if count else "length" if self.stop in (1, 3, 5, 9) else "content_filter" if self.stop == 11 else "stop"
    return self.result


def check_request(req: Request, deadline: float | None = None) -> None:
  if getattr(req, "idle_expired", False):
    raise upstream("Upstream stopped sending data", "upstream_idle_timeout", 504)
  if req.cancel_event is not None and req.cancel_event.is_set():
    raise APIError("Client disconnected", 499, "canceled", "request_canceled")
  limit = req.deadline if deadline is None else deadline
  if limit is not None and time.monotonic() >= limit:
    raise upstream("Upstream total timeout", "upstream_timeout", 504)


def receive(reader: BinaryIO, req: Request, deadline: float | None = None) -> Result:
  decoder = Decoder(req)
  received = 0
  read = getattr(reader, "read1", reader.read)
  def exact(size: int) -> bytes:
    nonlocal received
    chunks = bytearray()
    while len(chunks) < size:
      check_request(req, deadline)
      part = read(min(size - len(chunks), 65536))
      if part and size > 5:
        req.last_activity = time.monotonic()
      check_request(req, deadline)
      if not part:
        raise upstream("Truncated Connect stream or missing end-of-stream")
      chunks.extend(part)
      received += len(part)
      if received > LIMIT * 2:
        raise upstream("Upstream stream exceeds size limit")
    return bytes(chunks)
  frames = 0
  empty_frames = 0
  while True:
    header = exact(5)
    flags, size = header[0], struct.unpack(">I", header[1:])[0]
    if flags not in (0, 2) or size > LIMIT or (flags == 2 and size > TRAILER_LIMIT):
      raise upstream("Unsupported Connect compression/flags or oversized frame")
    frames += 1
    if frames > MAX_FRAMES:
      raise upstream("Upstream sent too many frames", "upstream_stalled", 504)
    if size == 0:
      empty_frames += 1
      if empty_frames >= EMPTY_FRAME_LIMIT:
        raise upstream("Upstream stalled with empty frames", "upstream_stalled", 504)
    else:
      empty_frames = 0
    data = exact(size)
    if flags == 2:
      try:
        trailer = json.loads(data)
        if not isinstance(trailer, dict):
          raise ValueError()
      except (ValueError, UnicodeError, RecursionError):
        raise upstream("Invalid Connect end-of-stream JSON") from None
      if "error" in trailer:
        error = trailer["error"]
        code = error.get("code") if isinstance(error, dict) else None
        message = error.get("message", "") if isinstance(error, dict) else ""
        message = message if isinstance(message, str) else ""
        known = {"canceled", "unknown", "invalid_argument", "deadline_exceeded", "not_found", "already_exists", "permission_denied", "resource_exhausted", "failed_precondition", "aborted", "out_of_range", "unimplemented", "internal", "unavailable", "data_loss", "unauthenticated"}
        code = code if isinstance(code, str) and code in known else "unknown"
        if code in {"resource_exhausted", "failed_precondition", "permission_denied"} and QUOTA_PATTERN.search(message):
          raise upstream("Upstream account quota exhausted", "quota_exhausted", 429)
        status = {"permission_denied": 403, "unauthenticated": 401, "resource_exhausted": 429, "deadline_exceeded": 504, "canceled": 499}.get(code, 502)
        raise upstream("Upstream Connect error", code, status)
      check_request(req, deadline)
      trailing = read(1)
      req.last_activity = time.monotonic()
      check_request(req, deadline)
      if trailing:
        raise upstream("Bytes after Connect end-of-stream")
      result = decoder.finish()
      check_request(req, deadline)
      return result
    decoder.consume(data)


class DirectClient:
  def __init__(self, base_url: str = "https://server.codeium.com", timeout: float = 120, client_os: str | None = None, idle_timeout: float = 20) -> None:
    safe_base(base_url)
    self.base_url = base_url
    self.timeout = timeout
    self.idle_timeout = idle_timeout
    self.client_os = client_os or true_os()
    if self.client_os not in {"linux", "mac", "windows", "ios"}:
      raise APIError("Invalid client OS")

  def complete(self, req: Request, token: str) -> Result:
    deadline = min(req.deadline or float("inf"), time.monotonic() + self.timeout)
    req.deadline = deadline
    check_request(req)
    token = session_token(token)
    body = encode(req, token, self.client_os)
    check_request(req)
    conn = connection(self.base_url, max(0.001, deadline - time.monotonic()))
    transport: socket.socket | None = None
    finished = threading.Event()
    def abort() -> None:
      sock = transport or conn.sock
      if sock is not None:
        try:
          sock.shutdown(socket.SHUT_RDWR)
        except OSError:
          pass
        try:
          sock.close()
        except OSError:
          pass
    req.last_activity = time.monotonic()
    req.idle_expired = False
    req.last_activity = time.monotonic()
    req.idle_expired = False
    def watch() -> None:
      while not finished.wait(0.02):
        now = time.monotonic()
        idle_out = self.idle_timeout and now - getattr(req, "last_activity", now) >= self.idle_timeout
        if idle_out:
          req.idle_expired = True
        if (req.cancel_event is not None and req.cancel_event.is_set()) or now >= deadline or idle_out:
          abort()
    req.cancel_callback = abort
    watcher = threading.Thread(target=watch, name="upstream-deadline", daemon=True)
    watcher.start()
    connected = threading.Event()
    connect_errors: list[Exception] = []
    def establish() -> None:
      try:
        conn.connect()
      except Exception as exc:
        connect_errors.append(exc)
      finally:
        if finished.is_set():
          abort()
          conn.close()
        connected.set()
    connector = threading.Thread(target=establish, name="upstream-connect", daemon=True)
    try:
      connector.start()
      while not connected.wait(0.02):
        check_request(req)
      check_request(req)
      if connect_errors:
        raise connect_errors[0]
      transport = conn.sock
      conn.request("POST", RPC, body, {"Authorization": f"Basic {token}-{token}",
        "Content-Type": "application/connect+proto", "Connect-Protocol-Version": "1",
        "Connect-Accept-Encoding": "identity", "Accept-Encoding": "identity", "Accept": "*/*"})
      check_request(req)
      response = conn.getresponse()
      check_request(req)
      if response.status != 200:
        raise status_error(response.status, response.getheader("Retry-After"))
      if response.getheader("Content-Type", "").split(";", 1)[0].strip() not in {"application/connect+proto", "application/proto"}:
        raise upstream("Unexpected upstream content type")
      return receive(response, req, deadline)
    except APIError:
      check_request(req)
      raise
    except (socket.timeout, TimeoutError):
      check_request(req)
      raise upstream("Upstream timed out", "upstream_timeout", 504) from None
    except (OSError, http.client.HTTPException, ValueError):
      check_request(req)
      raise upstream("Upstream connection failed", "upstream_connection_error") from None
    finally:
      finished.set()
      watcher.join(timeout=0.1)
      req.cancel_callback = None
      conn.close()

  def probe(self, token: str) -> None:
    token = session_token(token)
    conn = connection(self.base_url, min(self.timeout, 30))
    try:
      conn.request("POST", "/exa.seat_management_pb.SeatManagementService/GetUserStatus", blob(1, metadata(token, self.client_os)),
        {"Authorization": "Bearer " + token, "Content-Type": "application/proto", "Connect-Protocol-Version": "1", "Accept-Encoding": "identity"})
      response = conn.getresponse()
      if response.status != 200:
        raise status_error(response.status, response.getheader("Retry-After"))
      if response.getheader("Content-Type", "").split(";", 1)[0].strip() != "application/proto":
        raise upstream("Unexpected status response content type")
      data = response.read(1024 * 1024 + 1)
      if len(data) > 1024 * 1024:
        raise upstream("Status response too large")
      found = False
      for field, wire, value in decode(data):
        if field == 1:
          if wire != 2 or not isinstance(value, bytes):
            raise upstream("Invalid user status response")
          list(decode(value))
          found = True
      if not found:
        raise upstream("User status missing from response")
    except APIError:
      raise
    except (TimeoutError, socket.timeout):
      raise upstream("Read-only probe timed out", "upstream_timeout", 504) from None
    except (OSError, http.client.HTTPException):
      raise upstream("Read-only probe connection failed", "upstream_connection_error") from None
    finally:
      conn.close()
