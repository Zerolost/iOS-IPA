from __future__ import annotations
import http.client
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
from typing import Any
sys.path.insert(0, '/var/minis/workspace/devin-desktop')
from server.app import Application, Server
from server.types import Result

TOKEN = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtIn0.sig'
BODY = {"messages": [{"role": "user", "content": "hi"}]}


class FakeClient:
  calls: int = 0
  def __init__(self, *args: Any) -> None:
    self.idle_timeout = 20
  def complete(self, req: Any, token: str) -> Result:
    FakeClient.calls += 1
    return Result('ok')


class ClientKeyTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.app = Application(Path(self.temp.name))
    self.app.client_factory = FakeClient
    FakeClient.calls = 0
    self.app.pool.add(TOKEN, 'A')
    self.server = Server(('127.0.0.1', 0), self.app)
    threading.Thread(target=self.server.serve_forever, daemon=True).start()

  def tearDown(self) -> None:
    self.server.shutdown()
    self.server.server_close()
    self.temp.cleanup()

  def call(self, method: str, path: str, body: Any = None, token: str = '') -> tuple[int, dict[str, str], bytes]:
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    headers = {'Authorization': 'Bearer ' + (token or self.app.auth.key)}
    raw = None
    if body is not None:
      raw = json.dumps(body).encode()
      headers['Content-Type'] = 'application/json'
    try:
      connection.request(method, path, raw, headers)
      response = connection.getresponse()
      return response.status, dict(response.getheaders()), response.read()
    finally:
      connection.close()

  def create(self, label: str = 'test', rpm: int = 60, models: list[str] | None = None) -> tuple[str, str]:
    status, _, raw = self.call('POST', '/api/keys', {'label': label, 'rpm': rpm, 'models': models or []})
    self.assertEqual(status, 201)
    data = json.loads(raw)
    return data['client']['id'], data['key']

  def test_create_list_and_no_secret_on_disk(self) -> None:
    key_id, secret = self.create('alpha', 30, ['swe-2-flash-medium'])
    status, _, raw = self.call('GET', '/api/keys')
    self.assertEqual(status, 200)
    rows = json.loads(raw)['keys']
    self.assertEqual(rows[0]['id'], key_id)
    self.assertNotIn('hash', rows[0])
    self.assertNotIn(secret, raw.decode())
    stored = (Path(self.temp.name) / 'client_keys.json').read_text()
    self.assertNotIn(secret, stored)
    restored = Application(Path(self.temp.name))
    self.assertEqual(restored.client_keys.public()[0]['id'], key_id)
    self.assertIsNotNone(restored.client_keys.authenticate(secret))

  def test_client_key_inference_and_model_allowlist(self) -> None:
    _, secret = self.create('alpha', 60, ['swe-2-flash-medium'])
    status, _, raw = self.call('POST', '/v1/chat/completions', BODY, token=secret)
    self.assertEqual(status, 200)
    self.assertEqual(FakeClient.calls, 1)
    status, _, _ = self.call('POST', '/v1/chat/completions', {'model': 'other-model', **BODY}, token=secret)
    self.assertEqual(status, 403)
    status, _, _ = self.call('GET', '/api/accounts', token=secret)
    self.assertEqual(status, 403)
    status, _, _ = self.call('GET', '/api/keys', token=secret)
    self.assertEqual(status, 403)
    status, _, _ = self.call('POST', '/workbuddy/v1/chat/completions', BODY, token=secret)
    self.assertEqual(status, 403)

  def test_rate_window_resets_after_sixty_seconds(self) -> None:
    key_id, _ = self.create('window', 1, [])
    self.assertEqual(self.app.client_keys.check_rate(key_id, 1, now=100.0), 0)
    self.assertGreater(self.app.client_keys.check_rate(key_id, 1, now=101.0), 0)
    self.assertEqual(self.app.client_keys.check_rate(key_id, 1, now=161.0), 0)

  def test_rate_limit_and_revoke(self) -> None:
    key_id, secret = self.create('limited', 1)
    self.assertEqual(self.call('POST', '/v1/chat/completions', BODY, token=secret)[0], 200)
    status, headers, raw = self.call('POST', '/v1/chat/completions', {'messages': [{'role': 'user', 'content': 'second'}]}, token=secret)
    self.assertEqual(status, 429)
    self.assertIn('client_rate_limited', raw.decode())
    self.assertGreaterEqual(int(headers.get('Retry-After', '0')), 1)
    self.assertEqual(self.call('DELETE', f'/api/keys/{key_id}')[0], 200)
    self.assertIn(self.call('POST', '/v1/chat/completions', BODY, token=secret)[0], {401, 403})


if __name__ == '__main__':
  unittest.main()
