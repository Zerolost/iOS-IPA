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

TOKEN_A = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.sig_a'
TOKEN_C = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJjIn0.sig_c'
BODY = {"messages": [{"role": "user", "content": "hi"}]}


class Client:
  tokens: list[str] = []
  def __init__(self, *args: Any) -> None:
    self.idle_timeout = 20
  def complete(self, req: Any, token: str) -> Result:
    Client.tokens.append(token)
    return Result('ok')


class DirectUseTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.app = Application(Path(self.temp.name))
    self.app.client_factory = Client
    Client.tokens = []
    self.server = Server(('127.0.0.1', 0), self.app)
    self.worker = threading.Thread(target=self.server.serve_forever, daemon=True)
    self.worker.start()
    self.addCleanup(self.stop)

  def stop(self) -> None:
    self.server.shutdown()
    self.server.server_close()
    self.worker.join(timeout=5)
    self.temp.cleanup()

  def call(self, path: str = '/v1/chat/completions', headers: dict[str, str] | None = None, body: dict[str, Any] | None = None) -> tuple[int, dict[str, str], bytes]:
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    options = {'Content-Type': 'application/json'}
    options.update(headers or {})
    try:
      connection.request('POST', path, json.dumps(body or BODY), options)
      response = connection.getresponse()
      return response.status, dict(response.getheaders()), response.read()
    finally:
      connection.close()

  def test_default_requires_local_key(self) -> None:
    self.assertIn(self.call()[0], {401, 403})

  def test_anonymous_local_inference_without_login(self) -> None:
    self.app.pool.add(TOKEN_A, 'A')
    self.app.update_settings({'allow_anonymous_local': True})
    status, headers, raw = self.call()
    self.assertEqual(status, 200)
    self.assertTrue(headers.get('X-Devin-Request-Id', '').startswith('req_'))
    self.assertTrue(Client.tokens[0].endswith(TOKEN_A))
    self.assertEqual(len(Client.tokens), 1)
    self.assertEqual(self.call('/v1/responses', body={'input': 'hi'})[0], 200)
    self.assertEqual(self.call('/v1/messages', body={'messages': [{'role': 'user', 'content': 'hi'}], 'max_tokens': 8})[0], 200)
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    connection.request('GET', '/api/accounts')
    self.assertEqual(connection.getresponse().status, 401)
    connection.close()

  def test_stateless_token_without_account_or_login(self) -> None:
    self.app.update_settings({'allow_stateless_token': True})
    status, _, raw = self.call(headers={'X-Devin-Upstream-Token': TOKEN_C})
    self.assertEqual(status, 200)
    self.assertEqual(Client.tokens, [TOKEN_C])
    self.assertEqual(self.app.pool.public(), [])
    stats = self.app.ledger.public()
    self.assertEqual(stats['totals']['requests'], 1)
    self.assertEqual(stats['by_account'][0]['account_id'], 'stateless')

  def test_stateless_header_rejected_when_disabled(self) -> None:
    status, _, _ = self.call(headers={'X-Devin-Upstream-Token': TOKEN_C})
    self.assertEqual(status, 403)

  def test_anonymous_setting_does_not_open_management(self) -> None:
    self.app.pool.add(TOKEN_A, 'A')
    self.app.update_settings({'allow_anonymous_local': True})
    for path in ('/api/status', '/api/settings', '/api/usage'):
      connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
      connection.request('GET', path)
      self.assertEqual(connection.getresponse().status, 401, path)
      connection.close()

  def test_identical_request_loop_guard(self) -> None:
    self.app.pool.add(TOKEN_A, 'A')
    self.app.update_settings({'allow_anonymous_local': True})
    statuses: list[int] = []
    for _ in range(7):
      status, headers, _ = self.call()
      statuses.append(status)
      if status == 429:
        self.assertTrue(int(headers.get('Retry-After', '0')) >= 1)
    self.assertEqual(statuses[-1], 429)
    self.assertEqual(statuses.count(200), 6)

  def test_read_only_probe_and_manual_recovery(self) -> None:
    probes: list[str] = []
    class ProbeClient:
      def __init__(self, *args: Any) -> None:
        self.idle_timeout = 20
      def probe(self, token: str) -> None:
        probes.append(token)
    self.app.client_factory = ProbeClient
    account = self.app.pool.add(TOKEN_A, 'A')
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    connection.request('POST', f"/api/accounts/{account['id']}/probe", '{}', {'Content-Type': 'application/json', 'Authorization': 'Bearer ' + self.app.auth.key})
    self.assertEqual(connection.getresponse().status, 200)
    connection.close()
    self.assertEqual(len(probes), 1)
    self.assertIsNotNone(self.app.pool.public()[0]['last_checked'])

  def test_stateless_token_never_persisted(self) -> None:
    self.app.update_settings({'allow_stateless_token': True})
    self.call(headers={'X-Devin-Upstream-Token': TOKEN_C})
    settings = (Path(self.temp.name) / 'settings.json').read_text()
    self.assertNotIn(TOKEN_C, settings)
    self.assertEqual(self.app.pool.public(), [])


if __name__ == '__main__':
  unittest.main()
