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

TOKEN = 'workbuddy-test-token'
BODY = {"model": "default", "messages": [{"role": "user", "content": "hi"}]}


class WorkBuddyTests(unittest.TestCase):
  def setUp(self) -> None:
    self.seen: list[dict[str, Any]] = []
    outer = self
    class Mock(BaseHTTPRequestHandler):
      protocol_version = 'HTTP/1.1'
      def do_POST(self) -> None:
        raw = self.rfile.read(int(self.headers.get('Content-Length', '0')))
        if self.path == '/v2/plugin/auth/token/refresh':
          outer.seen.append({'path': self.path, 'refresh': self.headers.get('X-Refresh-Token'), 'source': self.headers.get('X-Auth-Refresh-Source')})
          data = json.dumps({'accessToken': 'new-token', 'refreshToken': 'new-refresh'}).encode()
          self.send_response(200)
          self.send_header('Content-Type', 'application/json')
          self.send_header('Content-Length', str(len(data)))
          self.end_headers()
          self.wfile.write(data)
          return
        payload = json.loads(raw)
        if self.headers.get('Authorization') == 'Bearer old-token':
          self.send_response(401)
          self.send_header('Content-Length', '0')
          self.end_headers()
          return
        outer.seen.append({'path': self.path, 'authorization': self.headers.get('Authorization'), 'body': payload, 'product': self.headers.get('X-Product')})
        if payload.get('stream') is True:
          data = b'data: {"choices":[{"delta":{"content":"hello"}}]}\n\ndata: [DONE]\n\n'
          kind = 'text/event-stream'
        else:
          data = json.dumps({'choices': [{'message': {'role': 'assistant', 'content': 'hello'}}],
            'usage': {'prompt_tokens': 5, 'completion_tokens': 2, 'prompt_tokens_details': {'cached_tokens': 1}}}).encode()
          kind = 'application/json'
        self.send_response(200)
        self.send_header('Content-Type', kind)
        self.send_header('Content-Length', str(len(data)))
        self.end_headers()
        self.wfile.write(data)
      def log_message(self, *args: Any) -> None:
        return
    self.upstream = ThreadingHTTPServer(('127.0.0.1', 0), Mock)
    threading.Thread(target=self.upstream.serve_forever, daemon=True).start()
    self.temp = tempfile.TemporaryDirectory()
    self.app = Application(Path(self.temp.name))
    self.app.workbuddy.base = f'http://127.0.0.1:{self.upstream.server_port}'
    self.app.workbuddy.token = ''
    self.server = Server(('127.0.0.1', 0), self.app)
    threading.Thread(target=self.server.serve_forever, daemon=True).start()

  def tearDown(self) -> None:
    self.server.shutdown()
    self.server.server_close()
    self.upstream.shutdown()
    self.upstream.server_close()
    self.temp.cleanup()

  def call(self, body: dict[str, Any], token: str = TOKEN) -> tuple[int, dict[str, str], bytes]:
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=10)
    headers = {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + self.app.auth.key}
    if token:
      headers['X-WorkBuddy-Token'] = token
    try:
      connection.request('POST', '/workbuddy/v1/chat/completions', json.dumps(body), headers)
      response = connection.getresponse()
      return response.status, dict(response.getheaders()), response.read()
    finally:
      connection.close()

  def test_non_stream_json_passthrough(self) -> None:
    status, _, raw = self.call(BODY)
    self.assertEqual(status, 200)
    self.assertEqual(json.loads(raw)['choices'][0]['message']['content'], 'hello')
    self.assertEqual(self.seen[0]['path'], '/v2/chat/completions')
    self.assertEqual(self.seen[0]['authorization'], 'Bearer ' + TOKEN)
    self.assertEqual(self.seen[0]['product'], 'WorkBuddy')
    totals = self.app.ledger.public()['totals']
    self.assertEqual((totals['input_tokens'], totals['output_tokens'], totals['cache_read_tokens']), (5, 2, 1))
    self.assertEqual(self.app.ledger.public()['by_account'][0]['account_id'], 'workbuddy')

  def test_stream_forwarded(self) -> None:
    status, headers, raw = self.call({**BODY, 'stream': True})
    self.assertEqual(status, 200)
    self.assertTrue(headers.get('Content-Type', '').startswith('text/event-stream'))
    self.assertIn(b'"content":"hello"', raw)
    self.assertTrue(raw.rstrip().endswith(b'data: [DONE]'))

  def test_missing_token_returns_503(self) -> None:
    status, _, raw = self.call(BODY, token='')
    self.assertEqual(status, 503)
    self.assertIn(b'workbuddy_token_missing', raw)

  def test_401_refreshes_and_retries_once(self) -> None:
    self.app.workbuddy.token = 'old-token'
    self.app.workbuddy.refresh_token = 'refresh-token'
    status, _, raw = self.call(BODY, token='old-token')
    self.assertEqual(status, 200)
    self.assertEqual(self.app.workbuddy.token, 'new-token')
    self.assertTrue(any(row.get('path') == '/v2/plugin/auth/token/refresh' for row in self.seen))
    refresh = next(row for row in self.seen if row.get('path') == '/v2/plugin/auth/token/refresh')
    self.assertEqual(refresh.get('refresh'), 'refresh-token')
    self.assertEqual(refresh.get('source'), 'plugin')

  def test_runtime_config_and_clear_do_not_echo_token(self) -> None:
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    connection.request('POST', '/api/workbuddy/config', json.dumps({'token': 'runtime-token', 'refresh_token': 'r', 'models': ['m1', 'm2'], 'tokens': ['second-token']}), {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + self.app.auth.key})
    response = connection.getresponse()
    raw = response.read()
    self.assertEqual(response.status, 200)
    self.assertNotIn(b'runtime-token', raw)
    self.assertTrue(self.app.workbuddy.configured())
    self.assertEqual(self.app.workbuddy.models, ['m1', 'm2'])
    self.assertEqual(len(self.app.workbuddy.token_pool), 2)
    connection.close()
    self.assertEqual(self.call(BODY, token='')[0], 200)
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    connection.request('POST', '/api/workbuddy/clear', '{}', {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + self.app.auth.key})
    self.assertEqual(connection.getresponse().status, 200)
    connection.close()
    self.assertFalse(self.app.workbuddy.configured())
    self.assertEqual(self.call(BODY, token='')[0], 503)

  def test_401_without_refresh_token_is_reported(self) -> None:
    self.app.workbuddy.token = 'old-token'
    self.app.workbuddy.refresh_token = ''
    status, _, raw = self.call(BODY, token='old-token')
    self.assertEqual(status, 401)
    self.assertIn(b'workbuddy_unauthenticated', raw)

  def test_runtime_token_is_not_exported(self) -> None:
    self.app.workbuddy.configure('very-secret-workbuddy-token', refresh_token='secret-refresh')
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    connection.request('GET', '/api/config/export', headers={'Authorization': 'Bearer ' + self.app.auth.key})
    response = connection.getresponse()
    raw = response.read()
    self.assertEqual(response.status, 200)
    self.assertNotIn(b'very-secret-workbuddy-token', raw)
    self.assertNotIn(b'secret-refresh', raw)
    connection.close()

  def test_401_rotates_to_second_token(self) -> None:
    self.app.workbuddy = type(self.app.workbuddy)(base=f'http://127.0.0.1:{self.upstream.server_port}', token='old-token', tokens=['second-token'], timeout=5, idle_timeout=5)
    status, _, raw = self.call(BODY, token='old-token')
    self.assertEqual(status, 200)
    self.assertEqual(self.app.workbuddy.token, 'second-token')
    self.assertEqual(len(self.app.workbuddy.token_pool), 2)

  def test_models_endpoint(self) -> None:
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    connection.request('GET', '/workbuddy/v1/models', headers={'Authorization': 'Bearer ' + self.app.auth.key})
    response = connection.getresponse()
    self.assertEqual(response.status, 200)
    self.assertEqual(json.loads(response.read())['data'][0]['owned_by'], 'workbuddy')
    connection.close()

  def test_token_header_requires_loopback_route(self) -> None:
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    connection.request('POST', '/v1/chat/completions', json.dumps(BODY), {'Content-Type': 'application/json', 'X-WorkBuddy-Token': TOKEN})
    self.assertEqual(connection.getresponse().status, 403)
    connection.close()


if __name__ == '__main__':
  unittest.main()
