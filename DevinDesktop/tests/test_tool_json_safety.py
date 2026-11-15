from __future__ import annotations

import http.client
import io
import json
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

from server.app import Application, Server
from server.direct import Decoder, blob, frame, integer, receive
from server.protocols import json_object, output, parse, sse
from server.types import APIError

TOKEN = "mock.mock.mock"
INVALID = [
  '{"x":1e999}', '{"x":-1e999}', '{"x":NaN}', '{"x":Infinity}',
  '{"x":{"items":[{"y":1e999}]}}',
  '{"x":"\\ud800"}', '{"x":[{"y":"\\udfff"}]}', '{"\\ud800":1}',
  '{"x":1,"x":2}', '{"x":{"y":1,"y":2}}', '{"x":1,"\\u0078":2}',
]


def tool(protocol):
  fields = {"name": "lookup", "parameters": {"type": "object"}}
  if protocol == "chat":
    return {"type": "function", "function": fields}
  if protocol == "responses":
    return {"type": "function", **fields}
  return {"name": "lookup", "input_schema": {"type": "object"}}


def body(protocol):
  value = {"tools": [tool(protocol)]}
  if protocol == "responses":
    value["input"] = "hello"
  else:
    value["messages"] = [{"role": "user", "content": "hello"}]
    if protocol == "messages": value["max_tokens"] = 32
  return value


def tool_wire(arguments, call_id="c1"):
  return blob(6, blob(1, call_id) + blob(2, "lookup") + blob(3, arguments))


class ToolJsonSafetyTests(unittest.TestCase):
  def test_invalid_nested_json_is_rejected_without_echoing_values(self):
    for value in INVALID:
      with self.subTest(value=value), self.assertRaises(APIError) as caught:
        json_object(value, "arguments")
      self.assertEqual(caught.exception.status, 400)
      self.assertNotIn(value, caught.exception.message)
    for value in ({"x": float("inf")}, {"x": ["\ud800"]}, {"\udfff": 1}, {1: "not a JSON key"}):
      with self.subTest(value=repr(value)), self.assertRaises(APIError):
        json_object(value, "arguments")

  def test_tool_history_rejects_invalid_arguments_in_each_protocol(self):
    for protocol in ("chat", "responses", "messages"):
      for arguments in INVALID:
        value = body(protocol)
        if protocol == "chat":
          value["messages"] += [{"role": "assistant", "tool_calls": [{"type": "function", "id": "c1", "function": {"name": "lookup", "arguments": arguments}}]}, {"role": "tool", "tool_call_id": "c1", "content": "result"}]
        elif protocol == "responses":
          value["input"] = [{"role": "user", "content": "hello"}, {"type": "function_call", "call_id": "c1", "name": "lookup", "arguments": arguments}, {"type": "function_call_output", "call_id": "c1", "output": "result"}]
        else:
          value["messages"] += [{"role": "assistant", "content": [{"type": "tool_use", "id": "c1", "name": "lookup", "input": arguments}]}, {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "c1", "content": "result"}]}]
        with self.subTest(protocol=protocol, arguments=arguments), self.assertRaises(APIError) as caught:
          parse(protocol, value)
        self.assertEqual(caught.exception.status, 400)

  def test_nested_schema_values_are_validated(self):
    for protocol in ("chat", "responses", "messages"):
      for invalid in (float("inf"), "\ud800", {"\udfff": "value"}):
        value = body(protocol)
        schema = {"type": "object", "properties": {"x": {"default": invalid}}}
        if protocol == "chat": value["tools"][0]["function"]["parameters"] = schema
        elif protocol == "responses": value["tools"][0]["parameters"] = schema
        else: value["tools"][0]["input_schema"] = schema
        with self.subTest(protocol=protocol, invalid=repr(invalid)), self.assertRaises(APIError):
          parse(protocol, value)

  def test_upstream_invalid_tool_never_publishes_partial_calls(self):
    for arguments in INVALID:
      req = parse("chat", body("chat"))
      decoder = Decoder(req)
      decoder.consume(blob(3, "unvalidated text") + tool_wire('{"ok":true}', "c0") + tool_wire(arguments) + integer(5, 10))
      with self.subTest(arguments=arguments), self.assertRaises(APIError) as caught:
        decoder.finish()
      self.assertEqual((caught.exception.status, caught.exception.code), (502, "upstream_protocol_error"))
      self.assertEqual(decoder.result.calls, [])
      self.assertEqual(decoder.result.text, "")
      self.assertNotIn(arguments, caught.exception.message)

  def test_valid_nested_unicode_and_finite_numbers_roundtrip(self):
    arguments = '{"emoji":"\\ud83d\\ude80","values":[1e308,-2.5,0,null,true,{"city":"東京"}]}'
    canonical = json_object(arguments, "arguments")
    self.assertEqual(json.loads(canonical)["emoji"], "🚀")
    for protocol in ("chat", "responses", "messages"):
      req = parse(protocol, {**body(protocol), "stream": True})
      result = receive(io.BytesIO(frame(tool_wire(arguments) + integer(5, 10)) + frame(b"{}", 2)), req)
      self.assertEqual(result.calls[0].arguments, arguments)
      data = output(req, result)
      json.dumps(data, ensure_ascii=False, allow_nan=False).encode("utf-8")
      wire = b"".join(sse(req, result, data))
      self.assertIn(b"lookup", wire)
      self.assertNotIn(b"event: error", wire)

  def test_http_upstream_invalid_tools_are_502_or_sse_error_without_retry(self):
    selected = {"arguments": INVALID[0], "calls": 0}
    class Mock(BaseHTTPRequestHandler):
      def do_POST(self):
        self.rfile.read(int(self.headers["Content-Length"]))
        selected["calls"] += 1
        payload = frame(blob(3, "must remain private") + tool_wire(selected["arguments"]) + integer(5, 10)) + frame(b"{}", 2)
        self.send_response(200)
        self.send_header("Content-Type", "application/connect+proto")
        self.send_header("Content-Length", str(len(payload)))
        self.end_headers()
        self.wfile.write(payload)
      def log_message(self, *args): pass
    upstream = ThreadingHTTPServer(("127.0.0.1", 0), Mock)
    upstream.daemon_threads = True
    upthread = threading.Thread(target=upstream.serve_forever, daemon=True)
    upthread.start()
    try:
      with tempfile.TemporaryDirectory() as directory:
        app = Application(Path(directory), base_url=f"http://127.0.0.1:{upstream.server_port}")
        app.pool.add(TOKEN)
        app.pool.add(TOKEN + "2")
        server = Server(("127.0.0.1", 0), app)
        worker = threading.Thread(target=server.serve_forever, daemon=True)
        worker.start()
        expected = 0
        try:
          for protocol, path in (("chat", "/v1/chat/completions"), ("responses", "/v1/responses"), ("messages", "/v1/messages")):
            for arguments in ('{"x":1e999}', '{"nested":["\\ud800"]}', '{"x":1,"x":2}'):
              selected["arguments"] = arguments
              for streaming in (False, True):
                with self.subTest(protocol=protocol, arguments=arguments, streaming=streaming):
                  for account in app.pool.accounts:
                    account.cooldown_until = None
                  connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=3)
                  try:
                    connection.request("POST", path, json.dumps({**body(protocol), "stream": streaming}), {"Authorization": "Bearer " + app.auth.key, "Content-Type": "application/json"})
                    response = connection.getresponse()
                    data = response.read()
                    self.assertEqual(response.status, 200 if streaming else 502)
                    self.assertTrue(response.getheader("X-Devin-Request-Id").startswith("req_"))
                    self.assertIn(b"upstream_protocol_error", data)
                    for marker in (b"must remain private", b"lookup", b"[DONE]", b"response.completed", b"message_stop", b"content_block_start"):
                      self.assertNotIn(marker, data)
                    if streaming:
                      self.assertIn(b"event: error\n", data)
                    elif protocol == "messages":
                      self.assertEqual(json.loads(data)["type"], "error")
                    expected += 1
                    self.assertEqual(selected["calls"], expected)
                    stats = app.ledger.public()
                    self.assertEqual(stats["totals"]["requests"], expected)
                    self.assertEqual(stats["totals"]["failed"], expected)
                    self.assertEqual(stats["totals"]["succeeded"], 0)
                    self.assertEqual(stats["recent"][0]["error_code"], "upstream_protocol_error")
                    self.assertEqual(stats["recent"][0]["id"], response.getheader("X-Devin-Request-Id"))
                    self.assertTrue(all(row["inflight"] == 0 for row in app.pool.public()))
                  finally: connection.close()
        finally:
          server.shutdown(); server.server_close(); worker.join()
    finally:
      upstream.shutdown(); upstream.server_close(); upthread.join()


if __name__ == "__main__":
  unittest.main()
