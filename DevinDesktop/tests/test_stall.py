from __future__ import annotations
import io
import sys
import time
import unittest
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, '/var/minis/workspace/devin-desktop')
from server.direct import blob, frame, integer, receive
from server.protocols import parse
from server.types import APIError


def request():
  req = parse('chat', {'messages': [{'role': 'user', 'content': 'hi'}]})
  req.deadline = time.monotonic() + 30
  req.last_activity = time.monotonic()
  req.idle_expired = False
  return req


class StallTests(unittest.TestCase):
  def test_empty_frames_stall_instead_of_looping(self):
    with patch('server.direct.EMPTY_FRAME_LIMIT', 3):
      with self.assertRaises(APIError) as caught:
        receive(io.BytesIO(frame(b'', 0) * 4), request())
    self.assertEqual((caught.exception.status, caught.exception.code), (504, 'upstream_stalled'))

  def test_many_frames_without_finish_hits_guard(self):
    with patch('server.direct.MAX_FRAMES', 5):
      with self.assertRaises(APIError) as caught:
        receive(io.BytesIO(frame(integer(5, 0), 0) * 6), request())
    self.assertEqual((caught.exception.status, caught.exception.code), (504, 'upstream_stalled'))

  def test_normal_stream_unaffected(self):
    result = receive(io.BytesIO(frame(blob(3, 'hello'), 0) + frame(b'{}', 2)), request())
    self.assertEqual(result.text, 'hello')


if __name__ == '__main__':
  unittest.main()
