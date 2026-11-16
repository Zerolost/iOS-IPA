from __future__ import annotations
import sys
import tempfile
import unittest
from pathlib import Path
sys.path.insert(0, '/var/minis/workspace/devin-desktop')
from server.app import Application
from server.protocols import parse
from server.types import APIError, Result, ToolCall

TOKEN = 'eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJtIn0.sig'


def req_with_history(repeats: int):
  req = parse('chat', {'messages': [{'role': 'user', 'content': 'go'}]})
  for _ in range(repeats):
    req.turns.append(type(req.turns[0])('assistant', '', [ToolCall('c1', 'lookup', '{"q":"x"}')]))
    req.turns.append(type(req.turns[0])('tool', 'same result', [], 'c1'))
  return req


class ToolLoopTests(unittest.TestCase):
  def setUp(self) -> None:
    self.temp = tempfile.TemporaryDirectory()
    self.app = Application(Path(self.temp.name))
    self.addCleanup(self.temp.cleanup)

  def test_repeated_identical_tool_calls_are_rejected(self):
    req = req_with_history(2)
    result = Result('', [ToolCall('c9', 'lookup', '{"q":"x"}')], 'tool_calls')
    with self.assertRaises(APIError) as caught:
      self.app.check_tool_loop(req, result)
    self.assertEqual((caught.exception.status, caught.exception.code), (502, 'upstream_tool_loop'))

  def test_different_arguments_are_allowed(self):
    req = req_with_history(2)
    result = Result('', [ToolCall('c9', 'lookup', '{"q":"y"}')], 'tool_calls')
    self.app.check_tool_loop(req, result)

  def test_single_history_call_is_allowed(self):
    req = req_with_history(1)
    result = Result('', [ToolCall('c9', 'lookup', '{"q":"x"}')], 'tool_calls')
    self.app.check_tool_loop(req, result)

  def test_conversation_length_guard(self):
    req = req_with_history(101)
    with self.assertRaises(APIError) as caught:
      self.app.complete(req)
    self.assertEqual((caught.exception.status, caught.exception.code), (400, 'conversation_too_long'))


if __name__ == '__main__':
  unittest.main()
