from __future__ import annotations

import tempfile
import time
import unittest
from pathlib import Path

from server.app import Application
from server.direct import status_error
from server.protocols import parse
from server.types import APIError

TOKEN = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtb2NrIn0.signature"


class PoolTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.app = Application(Path(self.temp.name))
    self.app.pool.add(TOKEN)

  def tearDown(self) -> None:
    self.temp.cleanup()

  def test_model_403_does_not_block_other_models(self) -> None:
    lease = self.app.pool.acquire("Fable")
    self.app.pool.release(lease, APIError("Denied", 403, "permission_denied"))
    with self.assertRaises(APIError):
      self.app.pool.acquire("Fable")
    other = self.app.pool.acquire("swe-2-flash-medium")
    self.assertEqual(other.id, lease.id)
    self.app.pool.release(other, None)
    self.assertEqual(self.app.pool.public()[0]["blocked_models"], ["Fable"])

  def test_single_inflight_and_double_release_is_idempotent(self) -> None:
    first = self.app.pool.acquire("model")
    with self.assertRaises(APIError):
      self.app.pool.acquire("model")
    self.app.pool.release(first, None)
    second = self.app.pool.acquire("model")
    self.app.pool.release(first, APIError("stale", 401))
    self.assertEqual(self.app.pool.public()[0]["inflight"], 1)
    self.assertEqual(self.app.pool.public()[0]["status"], "ready")
    self.app.pool.release(second, None)

  def test_retry_after_and_cancellation(self) -> None:
    lease = self.app.pool.acquire("model")
    error = status_error(429, "125")
    start = time.time()
    self.app.pool.release(lease, error)
    self.assertGreaterEqual(lease.account.cooldown_until, start + 125)
    lease.account.cooldown_until = 0
    canceled = self.app.pool.acquire("model")
    previous = self.app.pool.public()[0]
    self.app.pool.release(canceled, APIError("Canceled", 499, "canceled"))
    current = self.app.pool.public()[0]
    self.assertEqual(current["last_error"], previous["last_error"])
    self.assertEqual(current["cooldown_until"], previous["cooldown_until"])
    self.assertEqual(current["inflight"], 0)

  def test_probe_permission_is_account_wide(self) -> None:
    lease, _ = self.app.pool.acquire_probe(0)
    self.app.pool.release(lease, APIError("Denied", 403, "permission_denied"))
    self.assertEqual(self.app.pool.public()[0]["status"], "blocked")
    with self.assertRaises(APIError):
      self.app.pool.acquire("any-model")

  def test_bad_nested_types_are_400(self) -> None:
    cases = [("chat", {"messages": [{"role": [], "content": "x"}]}),
      ("responses", {"input": [{"role": {}, "content": "x"}]}),
      ("messages", {"max_tokens": 3, "messages": [{"role": "user", "content": "x"}], "tool_choice": {"type": []}})]
    for protocol, body in cases:
      with self.assertRaises(APIError) as error:
        parse(protocol, body)
      self.assertEqual(error.exception.status, 400)


if __name__ == "__main__":
  unittest.main()
