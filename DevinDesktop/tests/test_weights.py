from __future__ import annotations
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0, '/var/minis/workspace/devin-desktop')
from server.app import Application
from server.types import APIError

TOKEN_A = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.sig_a'
TOKEN_B = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJiIn0.sig_b'


class WeightTests(unittest.TestCase):
  def test_smooth_weighted_ratio_and_validation(self):
    with tempfile.TemporaryDirectory() as directory:
      app = Application(Path(directory))
      first = app.pool.add(TOKEN_A, 'A')
      second = app.pool.add(TOKEN_B, 'B')
      app.pool.set_weight(first['id'], 3)
      app.pool.set_weight(second['id'], 1)
      counts = {first['id']: 0, second['id']: 0}
      for _ in range(400):
        lease = app.pool.acquire('model')
        counts[lease.id] += 1
        app.pool.release(lease, None)
      self.assertEqual(counts[first['id']], 300)
      self.assertEqual(counts[second['id']], 100)
      for bad in (0, 101, -1, True, 1.5, '3'):
        with self.assertRaises(APIError):
          app.pool.set_weight(first['id'], bad)  # type: ignore[arg-type]
      self.assertEqual(app.pool.public()[0]['weight'], 3)

  def test_consecutive_failures_lower_priority_and_cancel_is_neutral(self):
    with tempfile.TemporaryDirectory() as directory:
      app = Application(Path(directory))
      app.pool.add(TOKEN_A, 'A')
      account = app.pool.accounts[0]
      self.assertEqual(app.pool.priority(account), 1.0)
      account.consecutive_failures = 5
      self.assertAlmostEqual(app.pool.priority(account), 1 / 6)
      lease = app.pool.acquire('model')
      app.pool.release(lease, APIError('canceled', 499, 'canceled'))
      self.assertEqual(account.consecutive_failures, 5)
      lease = app.pool.acquire('model')
      app.pool.release(lease, APIError('timeout', 504, 'upstream_timeout'))
      self.assertEqual(account.consecutive_failures, 6)

  def test_weight_persists_with_encrypted_storage(self):
    with tempfile.TemporaryDirectory() as directory:
      app = Application(Path(directory), storage='fernet')
      first = app.pool.add(TOKEN_A, 'A')
      second = app.pool.add(TOKEN_B, 'B')
      app.pool.set_weight(first['id'], 7)
      app.pool.set_weight(second['id'], 2)
      restored = Application(Path(directory), storage='fernet')
      weights = {row['label']: row['weight'] for row in restored.pool.public()}
      self.assertEqual(weights, {'A': 7, 'B': 2})

  def test_default_weight_is_one(self):
    with tempfile.TemporaryDirectory() as directory:
      app = Application(Path(directory))
      app.pool.add(TOKEN_A, 'A')
      self.assertEqual(app.pool.public()[0]['weight'], 1)


if __name__ == '__main__':
  unittest.main()
