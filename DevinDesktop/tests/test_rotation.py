from __future__ import annotations
import sys
import tempfile
import unittest
from pathlib import Path
from typing import Any
sys.path.insert(0, '/var/minis/workspace/devin-desktop')
from server.app import Application
from server.protocols import parse
from server.types import APIError, Result

TOKEN_A = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.sig_a'
TOKEN_B = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJiIn0.sig_b'


class RotationTests(unittest.TestCase):
  def test_quota_exhausted_rotates_within_request(self):
    with tempfile.TemporaryDirectory() as directory:
      app = Application(Path(directory))
      app.pool.add(TOKEN_A, 'A')
      app.pool.add(TOKEN_B, 'B')
      calls: list[str] = []
      class Client:
        def __init__(self, *args: Any) -> None:
          self.idle_timeout = 20
        def complete(self, req: Any, token: str) -> Result:
          calls.append(token)
          if token.endswith(TOKEN_A):
            raise APIError('quota', 429, 'quota_exhausted', 'upstream_error')
          return Result('ok-b')
      app.client_factory = Client
      result = app.complete(parse('chat', {'messages': [{'role': 'user', 'content': 'hi'}]}))
      self.assertEqual(result.text, 'ok-b')
      self.assertEqual(len(calls), 2)
      statuses = {row['label']: row['status'] for row in app.pool.public()}
      self.assertEqual(statuses['A'], 'quota_exhausted')
      self.assertEqual(statuses['B'], 'ready')
      totals = app.ledger.public()['totals']
      self.assertEqual((totals['succeeded'], totals['failed']), (1, 1))

  def test_timeout_does_not_rotate_and_does_not_cooldown(self):
    with tempfile.TemporaryDirectory() as directory:
      app = Application(Path(directory))
      app.pool.add(TOKEN_A, 'A')
      app.pool.add(TOKEN_B, 'B')
      calls: list[str] = []
      class Client:
        def __init__(self, *args: Any) -> None:
          self.idle_timeout = 20
        def complete(self, req: Any, token: str) -> Result:
          calls.append(token)
          raise APIError('timeout', 504, 'upstream_timeout', 'upstream_error')
      app.client_factory = Client
      with self.assertRaises(APIError) as caught:
        app.complete(parse('chat', {'messages': [{'role': 'user', 'content': 'hi'}]}))
      self.assertEqual(caught.exception.code, 'upstream_timeout')
      self.assertEqual(len(calls), 1)
      for row in app.pool.public():
        self.assertIsNone(row['cooldown_until'])
        self.assertEqual(row['status'], 'ready')

  def test_all_accounts_exhausted_returns_last_error(self):
    with tempfile.TemporaryDirectory() as directory:
      app = Application(Path(directory))
      app.pool.add(TOKEN_A, 'A')
      app.pool.add(TOKEN_B, 'B')
      calls: list[str] = []
      class Client:
        def __init__(self, *args: Any) -> None:
          self.idle_timeout = 20
        def complete(self, req: Any, token: str) -> Result:
          calls.append(token)
          raise APIError('quota', 429, 'quota_exhausted', 'upstream_error')
      app.client_factory = Client
      with self.assertRaises(APIError) as caught:
        app.complete(parse('chat', {'messages': [{'role': 'user', 'content': 'hi'}]}))
      self.assertEqual(caught.exception.code, 'quota_exhausted')
      self.assertEqual(len(calls), 2)
      self.assertTrue(all(row['status'] == 'quota_exhausted' for row in app.pool.public()))


if __name__ == '__main__':
  unittest.main()
