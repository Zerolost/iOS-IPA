from __future__ import annotations

import io
import json
import struct
import threading
import time
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from typing import Any

from server.direct import DirectClient, RPC, blob, decode, encode, frame, integer, receive, session_token, status_error
from server.protocols import parse
from server.types import APIError

TOKEN = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtb2NrIn0.mock_signature"


def request(tools: bool = False, **extra: Any) -> Any:
  body: dict[str, Any] = {"messages": [{"role": "user", "content": "hello"}], **extra}
  if tools:
    body["tools"] = [{"type": "function", "function": {"name": "lookup", "parameters": {"type": "object"}}}]
  return parse("chat", body)


def stream(*messages: bytes, eos: bytes = b"{}") -> bytes:
  return b"".join(frame(message) for message in messages) + frame(eos, 2)


class FragmentReader(io.BytesIO):
  def read(self, size: int = -1) -> bytes:
    return super().read(min(size, 2) if size >= 0 else 2)


class DirectTests(unittest.TestCase):
  def test_raw_token_prefix_and_validation(self) -> None:
    self.assertEqual(session_token(TOKEN), "devin-session-token$" + TOKEN)
    self.assertEqual(session_token(session_token(TOKEN)), session_token(TOKEN))
    for value in ("Bearer xxx", "abc", "x.y.", "x.y.z\r\n"):
      with self.assertRaises(APIError):
        session_token(value)

  def test_encoded_metadata_and_generation_semantics(self) -> None:
    req = request(True, max_tokens=123, temperature=0, top_p=0.7, tool_choice={"type": "function", "function": {"name": "lookup"}}, parallel_tool_calls=False)
    payload = encode(req, TOKEN, "ios")
    self.assertEqual(struct.unpack(">I", payload[1:5])[0], len(payload) - 5)
    values = {key: (wire, value) for key, wire, value in decode(payload[5:])}
    meta = {key: value for key, _, value in decode(values[1][1])}
    self.assertEqual((meta[1], meta[2], meta[5]), (b"chisel", b"3000.2.17", b"ios"))
    self.assertEqual(meta[3], session_token(TOKEN).encode())
    self.assertEqual(len(meta[31]), 732)
    cfg = {key: value for key, _, value in decode(values[8][1])}
    self.assertEqual(cfg[2], 123)
    self.assertEqual(struct.unpack("<d", cfg[5])[0], 0)
    self.assertEqual(struct.unpack("<d", cfg[8])[0], 0.7)
    self.assertEqual(values[11][1], 1)
    self.assertEqual(list(decode(values[12][1])), [(2, 2, b"lookup")])
    self.assertEqual(values[21][1], b"swe-2-flash-medium")

  def test_none_suppresses_tools_and_encodes_choice(self) -> None:
    payload = encode(request(True, tool_choice="none"), TOKEN)
    fields = {key: value for key, _, value in decode(payload[5:])}
    self.assertNotIn(10, fields)
    self.assertEqual(list(decode(fields[12])), [(1, 2, b"none")])

  def test_fragmented_utf8_and_actual_usage_fields(self) -> None:
    encoded = "你好".encode()
    usage = integer(2, 11) + integer(3, 7) + integer(4, 0) + integer(5, 4)
    result = receive(FragmentReader(stream(blob(3, encoded[:2]), blob(3, encoded[2:]) + blob(7, usage) + integer(14, 2))), request())
    self.assertEqual(result.text, "你好")
    self.assertEqual(result.usage, {"input_tokens": 11, "output_tokens": 7, "cache_write_tokens": 0, "cache_read_tokens": 4, "credit_cost": 2})
    self.assertIsNone(receive(io.BytesIO(stream(blob(3, "hi"))), request()).usage["input_tokens"])

  def test_usage_repeated_snapshots_do_not_accumulate(self) -> None:
    first = blob(7, integer(2, 11) + integer(3, 3) + integer(4, 5) + integer(5, 13))
    updated = blob(7, integer(3, 7))
    placeholder = blob(7, integer(2, 0) + integer(3, 0) + integer(4, 0) + integer(5, 0))
    result = receive(io.BytesIO(stream(first, first, updated, updated, placeholder)), request())
    self.assertEqual(result.usage, {"input_tokens": 11, "output_tokens": 7, "cache_write_tokens": 5, "cache_read_tokens": 13, "credit_cost": None})
    self.assertEqual(receive(io.BytesIO(stream(placeholder)), request()).usage["input_tokens"], 0)
    partial = receive(io.BytesIO(stream(updated, updated)), request())
    self.assertEqual(partial.usage["output_tokens"], 7)
    self.assertIsNone(partial.usage["input_tokens"])
    self.assertIsNone(partial.usage["cache_read_tokens"])
    self.assertIsNone(partial.usage["cache_write_tokens"])

  def test_tool_fragments_and_id_interleaving(self) -> None:
    chunks = [blob(6, blob(1, "c1") + blob(2, "lookup") + blob(3, '{"x":')),
      blob(6, blob(1, "c2") + blob(2, "lookup") + blob(3, '{"x":2}')),
      blob(6, blob(1, "c1") + blob(3, '1}')) + integer(5, 10)]
    result = receive(io.BytesIO(stream(*chunks)), request(True))
    self.assertEqual([(call.id, json.loads(call.arguments)) for call in result.calls], [("c1", {"x": 1}), ("c2", {"x": 2})])
    with self.assertRaises(APIError):
      receive(io.BytesIO(stream(*chunks)), request(True, parallel_tool_calls=False))

  def test_name_only_separate_calls_not_merged(self) -> None:
    piece = blob(6, blob(2, "lookup") + blob(3, "{}"))
    result = receive(io.BytesIO(stream(piece, piece + integer(5, 10))), request(True))
    self.assertEqual(len(result.calls), 2)
    self.assertNotEqual(result.calls[0].id, result.calls[1].id)

  def test_connect_errors_are_sanitized_and_permission_mapped(self) -> None:
    wire = stream(blob(3, "partial"), eos=json.dumps({"error": {"code": "permission_denied", "message": TOKEN}}).encode())
    with self.assertRaises(APIError) as caught:
      receive(io.BytesIO(wire), request())
    self.assertEqual((caught.exception.status, caught.exception.code), (403, "permission_denied"))
    self.assertNotIn(TOKEN, str(caught.exception))
    quota_wire = stream(blob(3, "partial"), eos=json.dumps({"error": {"code": "permission_denied", "message": "daily usage quota has been exhausted"}}).encode())
    with self.assertRaises(APIError) as quota:
      receive(io.BytesIO(quota_wire), request())
    self.assertEqual((quota.exception.status, quota.exception.code), (429, "quota_exhausted"))

  def test_malformed_and_truncated_streams_rejected(self) -> None:
    wires = [frame(blob(3, "no EOS")), frame(b"{}", 3), frame(b"{}", 2) + b"trailing", frame(b"[]", 2),
      b"\0\x01\xff\xff\xff", stream(b"\x1a\x04x"), stream(integer(3, 2)), stream(integer(5, 13))]
    for wire in wires:
      with self.subTest(wire=wire), self.assertRaises(APIError):
        receive(io.BytesIO(wire), request())

  def test_invalid_tools_and_constraints_rejected(self) -> None:
    wires = [stream(blob(6, blob(1, "c") + blob(2, "lookup") + blob(3, "[]"))),
      stream(blob(6, blob(1, "c") + blob(2, "unknown") + blob(3, "{}"))),
      stream(blob(6, blob(1, "c") + blob(2, "lookup") + blob(4, "invalid"))),
      stream(integer(5, 10))]
    for wire in wires:
      with self.assertRaises(APIError):
        receive(io.BytesIO(wire), request(True))
    with self.assertRaises(APIError):
      receive(io.BytesIO(stream(blob(3, "no tool"))), request(True, tool_choice="required"))

  def test_quota_error_classification_and_idle_timeout(self) -> None:
    for status, message, expected in [(400, "failed_precondition: Your daily usage quota has been exhausted", "quota"),
      (402, "", "quota"), (429, "Reached overall message rate limit; reset in 3 seconds", "rate")]:
      with self.subTest(message=message):
        error = status_error(status, "3", message)
        if expected == "quota":
          self.assertEqual((error.status, error.code), (429, "quota_exhausted"))
        else:
          self.assertEqual((error.status, error.code), (429, "resource_exhausted"))
          self.assertEqual(error.retry_after, 3)
  def test_standalone_http_transport_uses_only_connect_rpc(self) -> None:
    observed: list[dict[str, Any]] = []
    class Mock(BaseHTTPRequestHandler):
      def do_POST(self) -> None:
        payload = self.rfile.read(int(self.headers["Content-Length"]))
        observed.append({"path": self.path, "authorization": self.headers["Authorization"], "body": payload, "connect": self.headers["Connect-Protocol-Version"]})
        response = stream(blob(3, "mock answer") + blob(7, integer(2, 8) + integer(3, 2)))
        self.send_response(200)
        self.send_header("Content-Type", "application/connect+proto")
        self.send_header("Content-Length", str(len(response)))
        self.end_headers()
        self.wfile.write(response)
      def log_message(self, format: str, *args: Any) -> None:
        return
    server = ThreadingHTTPServer(("127.0.0.1", 0), Mock)
    worker = threading.Thread(target=server.serve_forever, daemon=True)
    worker.start()
    try:
      client = DirectClient(f"http://127.0.0.1:{server.server_port}")
      result = client.complete(request(), TOKEN)
      self.assertEqual(result.text, "mock answer")
      self.assertEqual(len(observed), 1)
      self.assertEqual(observed[0]["path"], RPC)
      self.assertEqual(observed[0]["connect"], "1")
      self.assertEqual(observed[0]["authorization"], f"Basic {session_token(TOKEN)}-{session_token(TOKEN)}")
    finally:
      server.shutdown()
      server.server_close()
      worker.join()


if __name__ == "__main__":
  unittest.main()
