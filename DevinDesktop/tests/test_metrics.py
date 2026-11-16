from __future__ import annotations
import http.client
import json
import sys
import tempfile
import threading
import unittest
from pathlib import Path
sys.path.insert(0, '/var/minis/workspace/devin-desktop')
from server.app import Application, Server


class MetricsTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.app = Application(Path(self.temp.name))
    self.app.pool.add('eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtIn0.sig', 'A')
    self.server = Server(('127.0.0.1', 0), self.app)
    threading.Thread(target=self.server.serve_forever, daemon=True).start()

  def tearDown(self) -> None:
    self.server.shutdown()
    self.server.server_close()
    self.temp.cleanup()

  def call(self, method: str, path: str, body: object = None) -> tuple[int, dict[str, str], bytes]:
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    headers = {'Authorization': 'Bearer ' + self.app.auth.key}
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

  def test_metrics_and_audit(self) -> None:
    status, _, raw = self.call('GET', '/api/metrics')
    self.assertEqual(status, 200)
    data = json.loads(raw)
    self.assertIn('uptime_seconds', data)
    self.assertIn('by_status', data['accounts'])
    status, _, raw = self.call('POST', '/api/keys', {'label': 'audit', 'rpm': 10, 'models': []})
    self.assertEqual(status, 201)
    key_id = json.loads(raw)['client']['id']
    self.assertEqual(self.call('DELETE', f'/api/keys/{key_id}')[0], 200)
    status, _, raw = self.call('GET', '/api/audit')
    self.assertEqual(status, 200)
    actions = [row['action'] for row in json.loads(raw)['entries']]
    self.assertIn('client_key.create', actions)
    self.assertIn('client_key.revoke', actions)
    self.assertNotIn('sk-devin-', raw.decode())

  def test_prometheus_metrics_require_admin(self) -> None:
    status, headers, raw = self.call('GET', '/metrics')
    self.assertEqual(status, 200)
    self.assertTrue(headers.get('Content-Type', '').startswith('text/plain'))
    text = raw.decode()
    self.assertIn('devin_uptime_seconds', text)
    self.assertIn('devin_requests_total{status="ok"}', text)
    self.assertIn('devin_accounts{status=', text)
    connection = http.client.HTTPConnection('127.0.0.1', self.server.server_port, timeout=5)
    connection.request('GET', '/metrics')
    self.assertEqual(connection.getresponse().status, 401)
    connection.close()


if __name__ == '__main__':
  unittest.main()
