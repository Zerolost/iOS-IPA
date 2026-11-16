from __future__ import annotations
import http.client
import json
import sys
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any
sys.path.insert(0, '/var/minis/workspace/devin-desktop')
from server.app import Application, Server
from server.direct import blob, frame

TOKEN_A = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.sig_a'
TOKEN_B = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJiIn0.sig_b'
SUCCESS = frame(blob(3, 'hello from B') + b'\x28\x02') + frame(b'{}', 2)


class RotationE2E(unittest.TestCase):
  def setUp(self) -> None:
    seen: list[str] = []
    class Mock(BaseHTTPRequestHandler):
      protocol_version = 'HTTP/1.1'
      def do_POST(self) -> None:
        self.rfile.read(int(self.headers.get('Content-Length', '0')))
        auth = self.headers.get('Authorization', '')
        seen.append(auth)
        if TOKEN_B in auth:
          data = SUCCESS
        else:
          data = frame(b'{"error":{"code":"resource_exhausted","message":"daily usage quota has been exhausted"}}', 2)
        self.send_response(200)
        self.send_header('Content-Type', 'application/connect+proto')
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)
      def log_message(self, *args: Any) -> None:
        return
    self.seen = seen
    self.upstream = ThreadingHTTPServer(('127.0.0.1', 0), Mock)
    threading.Thread(target=self.upstream.serve_forever, daemon=True).start()
    self.temp = tempfile.TemporaryDirectory()
    self.app = Application(Path(self.temp.name), base_url=f'http://127.0.0.1:{self.upstream.server_port}')
    self.app.pool.add(TOKEN_A, 'A')
    self.app.pool.add(TOKEN_B, 'B')
    self.server = Server(('127.0.0.1', 0), self.app)
    threading.Thread(target=self.server.serve_forever, daemon=True).start()

  def tearDown(self) -> None:
    self.server.shutdown()
    self.server.server_close()
    self.upstream.shutdown()
    self.upstream.server_close()
    self.temp.cleanup()

  def test_quota_rotates_to_second_account_and_succeeds(self) -> None:
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=10)
    connection.request('POST', '/v1/chat/completions', json.dumps({'messages': [{'role': 'user', 'content': 'hi'}]}),
      {'Authorization': 'Bearer ' + self.app.auth.key, 'Content-Type': 'application/json'})
    response = connection.getresponse()
    body = response.read().decode()
    connection.close()
    self.assertEqual(response.status, 200, body)
    self.assertIn('hello from B', body)
    statuses = {row['label']: row['status'] for row in self.app.pool.public()}
    self.assertEqual(statuses['A'], 'quota_exhausted')
    self.assertEqual(statuses['B'], 'ready')
    totals = self.app.ledger.public()['totals']
    self.assertEqual((totals['succeeded'], totals['failed']), (1, 1))
    self.assertEqual(len(self.seen), 2)


if __name__ == '__main__':
  unittest.main()
