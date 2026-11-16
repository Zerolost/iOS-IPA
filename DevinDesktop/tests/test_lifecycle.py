from __future__ import annotations

import http.client
import json
import socket
import struct
import tempfile
import threading
import time
import unittest
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from unittest.mock import patch

from server.app import Application, Handler, Server
from server.direct import DirectClient, blob, frame, integer
from server.protocols import parse
from server.types import APIError

TOKEN = "mock.mock.mock"
BODY = {"messages": [{"role": "user", "content": "hello"}]}
WIRE = frame(blob(3, "validated answer") + integer(5, 2)) + frame(b"{}", 2)


@contextmanager
def upstream(action):
  class Mock(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def do_POST(self):
      self.rfile.read(int(self.headers["Content-Length"]))
      try:
        action(self)
      except (OSError, TimeoutError):
        pass
      finally:
        self.close_connection = True
    def log_message(self, *args):
      pass
  server = ThreadingHTTPServer(("127.0.0.1", 0), Mock)
  server.daemon_threads = True
  thread = threading.Thread(target=server.serve_forever, daemon=True)
  thread.start()
  try:
    yield f"http://127.0.0.1:{server.server_port}"
  finally:
    server.shutdown()
    server.server_close()
    thread.join()


def headers(handler, size=None, close=False):
  handler.send_response(200)
  handler.send_header("Content-Type", "application/connect+proto")
  if size is not None:
    handler.send_header("Content-Length", str(size))
  if close:
    handler.send_header("Connection", "close")
  handler.end_headers()
  handler.wfile.flush()


@contextmanager
def desktop(base, timeout=2):
  with tempfile.TemporaryDirectory() as directory:
    app = Application(Path(directory), base_url=base)
    app.settings["timeout"] = timeout
    app.pool.add(TOKEN)
    server = Server(("127.0.0.1", 0), app)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
      yield app, server
    finally:
      server.shutdown()
      server.server_close()
      thread.join()


def request(server, app, streaming=False, path="/v1/chat/completions", body=None):
  connection = http.client.HTTPConnection("127.0.0.1", server.server_port, timeout=2)
  connection.request("POST", path, json.dumps(body or {**BODY, "stream": streaming}),
    {"Authorization": "Bearer " + app.auth.key, "Content-Type": "application/json"})
  return connection, connection.getresponse()


def raw_request(server, app, streaming=False):
  sock = socket.create_connection(("127.0.0.1", server.server_port), timeout=2)
  body = json.dumps({**BODY, "stream": streaming}).encode()
  wire = (f"POST /v1/chat/completions HTTP/1.1\r\nHost: {server.authority}\r\n"
    f"Authorization: Bearer {app.auth.key}\r\nContent-Type: application/json\r\n"
    f"Content-Length: {len(body)}\r\n\r\n").encode() + body
  sock.sendall(wire)
  return sock


def wait_for(check, seconds=1):
  end = time.monotonic() + seconds
  while time.monotonic() < end:
    if check():
      return True
    threading.Event().wait(.01)
  return bool(check())


class LifecycleTests(unittest.TestCase):
  def test_idle_timeout_interrupts_silent_upstream(self):
    def silent(handler):
      threading.Event().wait(.15)
    with upstream(silent) as base:
      started = time.monotonic()
      with self.assertRaises(APIError) as caught:
        DirectClient(base, timeout=2, idle_timeout=.05).complete(parse("chat", BODY), TOKEN)
    self.assertEqual((caught.exception.status, caught.exception.code), (504, "upstream_idle_timeout"))
    self.assertLess(time.monotonic() - started, .8)

  def test_incremental_chat_streams_text_before_eos(self):
    ready, proceed = threading.Event(), threading.Event()
    split = len(frame(blob(3, "validated answer") + integer(5, 2)))
    def action(handler):
      headers(handler, len(WIRE))
      handler.wfile.write(WIRE[:split]); handler.wfile.flush()
      ready.set(); proceed.wait(2)
      handler.wfile.write(WIRE[split:]); handler.wfile.flush()
    with upstream(action) as base, desktop(base) as (app, server):
      app.settings["streaming"] = "incremental"
      conn, response = request(server, app, True)
      try:
        self.assertTrue(ready.wait(1))
        content = None
        for _ in range(10):
          line = response.readline()
          if not line:
            break
          if line.startswith(b"data: "):
            event = json.loads(line[6:])
            choices = event.get("choices") or []
            if choices and "validated answer" in json.dumps(choices[0].get("delta") or {}):
              content = event
              break
        self.assertIsNotNone(content, "text chunk must arrive before upstream EOS")
        proceed.set()
        rest = response.read()
        self.assertTrue(rest.endswith(b"data: [DONE]\n\n"))
        self.assertNotIn(b"validated answer", rest)
      finally:
        proceed.set(); conn.close()

  def test_incremental_chat_streams_tool_calls(self):
    ready, proceed = threading.Event(), threading.Event()
    first = frame(blob(6, blob(1, "c1") + blob(2, "lookup") + blob(3, "{}")) + integer(5, 10))
    tool_wire = first + frame(b"{}", 2)
    split = len(first)
    def action(handler):
      headers(handler, len(tool_wire))
      handler.wfile.write(tool_wire[:split]); handler.wfile.flush()
      ready.set(); proceed.wait(2)
      handler.wfile.write(tool_wire[split:]); handler.wfile.flush()
    body = {"messages": [{"role": "user", "content": "go"}], "tools": [{"type": "function", "function": {"name": "lookup", "parameters": {"type": "object"}}}], "stream": True}
    with upstream(action) as base, desktop(base) as (app, server):
      app.settings["streaming"] = "incremental"
      conn, response = request(server, app, True, body=body)
      try:
        self.assertTrue(ready.wait(1))
        proceed.set()
        rest = response.read()
        self.assertIn(b'"tool_calls"', rest)
        self.assertIn(b'"name":"lookup"', rest)
        self.assertIn(b'"finish_reason":"tool_calls"', rest)
        self.assertTrue(rest.endswith(b"data: [DONE]\n\n"))
      finally:
        proceed.set(); conn.close()

  def test_stream_headers_heartbeats_precede_aggregate_content(self):
    ready, proceed = threading.Event(), threading.Event()
    def action(handler):
      headers(handler, len(WIRE))
      # Even an upstream partial text frame must not escape before EOS.
      split = len(frame(blob(3, "validated answer") + integer(5, 2)))
      handler.wfile.write(WIRE[:split]); handler.wfile.flush()
      ready.set(); proceed.wait(2)
      handler.wfile.write(WIRE[split:]); handler.wfile.flush()
    with upstream(action) as base, desktop(base) as (app, server), patch.object(Handler, "HEARTBEAT_INTERVAL", .04):
      start = time.monotonic()
      conn, response = request(server, app, True)
      try:
        self.assertLess(time.monotonic() - start, .5)
        self.assertEqual(response.status, 200)
        self.assertIsNone(response.getheader("Content-Length"))
        self.assertTrue(response.getheader("X-Devin-Request-Id").startswith("req_"))
        self.assertTrue(ready.wait(1))
        self.assertEqual(response.readline(), b": keepalive\n")
        self.assertEqual(response.readline(), b"\n")
        self.assertEqual(response.readline(), b": keepalive\n")
        self.assertEqual(response.readline(), b"\n")
        self.assertEqual(app.pool.public()[0]["inflight"], 1)
        proceed.set()
        data = response.read()
        self.assertIn(b"validated answer", data)
        self.assertTrue(data.endswith(b"data: [DONE]\n\n"))
        self.assertEqual(app.ledger.public()["totals"]["succeeded"], 1)
      finally:
        proceed.set(); conn.close()

  def test_stream_error_after_headers_has_error_and_never_done(self):
    wire = frame(blob(3, "unvalidated partial")) + frame(b'{"error":{"code":"permission_denied"}}', 2)
    def action(handler):
      threading.Event().wait(.06)
      headers(handler, len(wire)); handler.wfile.write(wire)
    paths = [("/v1/chat/completions", {**BODY, "stream": True}),
      ("/v1/responses", {"input": "hello", "stream": True}),
      ("/v1/messages", {**BODY, "max_tokens": 8, "stream": True})]
    with upstream(action) as base:
      for path, body in paths:
        with self.subTest(path=path), desktop(base) as (app, server):
          conn, response = request(server, app, True, path, body)
          try:
            data = response.read()
            self.assertEqual(response.status, 200)
            self.assertTrue(response.getheader("X-Devin-Request-Id").startswith("req_"))
            self.assertIn(b"event: error\n", data)
            self.assertIn(b'"code":"permission_denied"', data)
            self.assertNotIn(b"[DONE]", data)
            self.assertNotIn(b"response.completed", data)
            self.assertNotIn(b"message_stop", data)
            self.assertNotIn(b"unvalidated partial", data)
            self.assertEqual(app.ledger.public()["totals"]["failed"], 1)
          finally: conn.close()

  def test_total_timeout_covers_headers_drip_and_eos_close(self):
    def slow_headers(handler):
      threading.Event().wait(.6)
      headers(handler, len(WIRE)); handler.wfile.write(WIRE)
    def drip(handler):
      headers(handler, len(WIRE))
      for byte in WIRE:
        handler.wfile.write(bytes([byte])); handler.wfile.flush()
        threading.Event().wait(.025)
    def eos_without_http_end(handler):
      headers(handler, close=True)
      handler.wfile.write(WIRE); handler.wfile.flush()
      threading.Event().wait(.6)
    for action in (slow_headers, drip, eos_without_http_end):
      with self.subTest(action=action.__name__), upstream(action) as base:
        start = time.monotonic()
        with self.assertRaises(APIError) as caught:
          DirectClient(base, timeout=.16).complete(parse("chat", BODY), TOKEN)
        self.assertEqual((caught.exception.status, caught.exception.code), (504, "upstream_timeout"))
        self.assertLess(time.monotonic() - start, .45)

  def test_stream_timeout_is_error_event_no_done(self):
    def action(handler):
      headers(handler, len(WIRE)); threading.Event().wait(.6)
      handler.wfile.write(WIRE)
    with upstream(action) as base, desktop(base, .16) as (app, server), patch.object(Handler, "HEARTBEAT_INTERVAL", .04):
      conn, response = request(server, app, True)
      try:
        data = response.read()
        self.assertIn(b"event: error", data)
        self.assertIn(b"upstream_timeout", data)
        self.assertNotIn(b"[DONE]", data)
        self.assertEqual(app.pool.public()[0]["inflight"], 0)
        self.assertEqual(app.ledger.public()["totals"]["requests"], 1)
        self.assertEqual(app.ledger.public()["recent"][0]["error_code"], "upstream_timeout")
      finally: conn.close()

  def test_client_rst_cancels_upstream_and_records_once(self):
    for streaming in (False, True):
      ready, closed = threading.Event(), threading.Event()
      def action(handler):
        headers(handler, close=True)
        handler.wfile.write(frame(blob(3, "must not be delivered"))); handler.wfile.flush()
        ready.set()
        handler.connection.settimeout(1.3)
        try:
          if handler.connection.recv(1) == b"": closed.set()
        except ConnectionResetError: closed.set()
      with self.subTest(stream=streaming), upstream(action) as base, desktop(base, 1.5) as (app, server):
        original_release = app.pool.release
        with patch.object(app.pool, "release", wraps=original_release) as release:
          sock = raw_request(server, app, streaming)
          self.assertTrue(ready.wait(1))
          sock.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
          sock.close()
          self.assertTrue(closed.wait(.8), "upstream socket was not closed on cancellation")
          self.assertTrue(wait_for(lambda: app.ledger.public()["totals"]["requests"] == 1))
          stats = app.ledger.public()
          self.assertEqual(stats["totals"]["failed"], 1)
          self.assertEqual(stats["recent"][0]["error_code"], "canceled")
          self.assertEqual(release.call_count, 1)
          self.assertEqual(release.call_args.args[1].status, 499)
          account = app.pool.public()[0]
          self.assertEqual(account["inflight"], 0)
          self.assertIsNone(account["cooldown_until"])
          self.assertEqual(account["last_error"], "canceled")
          self.assertIsNotNone(account["last_checked"])

  def test_stream_fin_close_detected_by_heartbeat(self):
    ready, closed = threading.Event(), threading.Event()
    def action(handler):
      headers(handler, close=True);ready.set();handler.connection.settimeout(1.5)
      try:
        if handler.connection.recv(1) == b"": closed.set()
      except ConnectionResetError: closed.set()
    with upstream(action) as base, desktop(base) as (app, server), patch.object(Handler, "HEARTBEAT_INTERVAL", .04):
      conn, response = request(server, app, True)
      self.assertTrue(ready.wait(1))
      self.assertEqual(response.readline(), b": keepalive\n")
      response.close(); conn.close()
      self.assertTrue(closed.wait(1))
      self.assertTrue(wait_for(lambda: app.ledger.public()["totals"]["requests"] == 1))
      self.assertEqual(app.ledger.public()["recent"][0]["error_code"], "canceled")

  def test_client_write_half_close_is_valid_json_and_sse(self):
    def action(handler):
      threading.Event().wait(.12)
      headers(handler, len(WIRE));handler.wfile.write(WIRE)
    for streaming in (False, True):
      with self.subTest(stream=streaming), upstream(action) as base, desktop(base) as (app, server), patch.object(Handler, "HEARTBEAT_INTERVAL", .04):
        sock = raw_request(server, app, streaming)
        try:
          sock.shutdown(socket.SHUT_WR)
          parts = []
          while True:
            data = sock.recv(65536)
            if not data: break
            parts.append(data)
          data = b"".join(parts)
          self.assertIn(b"HTTP/1.1 200", data)
          self.assertIn(b"validated answer", data)
          self.assertEqual(app.ledger.public()["totals"]["succeeded"], 1)
          self.assertEqual(app.ledger.public()["totals"]["failed"], 0)
          self.assertEqual(app.pool.public()[0]["inflight"], 0)
        finally: sock.close()

  def test_slow_resolver_wait_is_bounded_and_never_sends_late_rpc(self):
    entered, finish, closed = threading.Event(), threading.Event(), threading.Event()
    class DelayedConnection:
      sock = None
      requests = 0
      def connect(self):
        entered.set()
        finish.wait(1)
      def close(self):
        closed.set()
      def request(self, *args):
        self.requests += 1
        raise AssertionError("RPC sent after deadline")
    conn = DelayedConnection()
    try:
      with patch("server.direct.connection", return_value=conn):
        start = time.monotonic()
        with self.assertRaises(APIError) as caught:
          DirectClient("http://127.0.0.1:1", .08).complete(parse("chat", BODY), TOKEN)
        self.assertTrue(entered.is_set())
        self.assertEqual((caught.exception.status, caught.exception.code), (504, "upstream_timeout"))
        self.assertLess(time.monotonic() - start, .3)
        self.assertEqual(conn.requests, 0)
    finally:
      finish.set()
    self.assertTrue(closed.wait(.3))


if __name__ == "__main__":
  unittest.main()
