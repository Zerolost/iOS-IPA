import ctypes as C
import json
import unittest
from pathlib import Path

lib = C.CDLL(str(Path(__file__).with_name('tool_runtime.so')))
validator_type = C.CFUNCTYPE(C.c_int, C.c_void_p, C.c_size_t)
@validator_type
def valid_object(pointer, length):
  try:
    value = json.loads(C.string_at(pointer, length).decode('utf-8'), parse_constant=lambda x: (_ for _ in ()).throw(ValueError(x)))
    return isinstance(value, dict)
  except (ValueError, UnicodeError, RecursionError):
    return 0

lib.dc_create.restype = C.c_void_p
lib.dc_destroy.argtypes = [C.c_void_p]
lib.dc_feed.argtypes = [C.c_void_p, C.c_void_p, C.c_size_t, validator_type]
lib.dc_validate.argtypes = [C.c_void_p, validator_type]
lib.dc_count.argtypes = [C.c_void_p]
lib.dc_count.restype = C.c_size_t
for name in ['id', 'name', 'args', 'length']:
  function = getattr(lib, 'dc_'+name)
  function.argtypes = [C.c_void_p, C.c_size_t]
  function.restype = C.c_size_t if name == 'length' else C.c_void_p

def varint(value):
  out = bytearray()
  while value > 127:
    out.append((value & 127) | 128)
    value >>= 7
  return bytes(out + bytes([value]))

def field(number, value):
  if isinstance(value, str):
    value = value.encode()
  return varint(number * 8 + 2) + varint(len(value)) + value

class Tools(unittest.TestCase):
  def setUp(self):
    self.tracker = lib.dc_create()
    self.assertTrue(self.tracker)
  def tearDown(self):
    lib.dc_destroy(self.tracker)
  def feed(self, id=None, name=None, args=None, invalid=None, wire=None):
    if wire is None:
      wire = b''.join(field(i, value) for i, value in enumerate([id, name, args, invalid], 1) if value is not None)
    return bool(lib.dc_feed(self.tracker, wire, len(wire), valid_object))
  def valid(self):
    return bool(lib.dc_validate(self.tracker, valid_object))
  def calls(self):
    result = []
    for index in range(lib.dc_count(self.tracker)):
      result.append({
        'id': C.string_at(lib.dc_id(self.tracker, index)).decode(),
        'name': C.string_at(lib.dc_name(self.tracker, index)).decode(),
        'arguments': C.string_at(lib.dc_args(self.tracker, index), lib.dc_length(self.tracker, index)).decode()
      })
    return result
  def test_interleaved_ids_and_idless(self):
    self.assertTrue(self.feed('a', 'weather', '{"city":'))
    self.assertTrue(self.feed('b', 'clock', '{"zone":'))
    self.assertTrue(self.feed('a', args='"上海"'))
    self.assertTrue(self.feed(args='}'))
    self.assertTrue(self.feed('b', args='"UTC"}'))
    self.assertTrue(self.valid())
    self.assertEqual(self.calls(), [
      {'id':'a','name':'weather','arguments':'{"city":"上海"}'},
      {'id':'b','name':'clock','arguments':'{"zone":"UTC"}'}])
  def test_split_every_utf8_byte(self):
    raw = '{"city":"上海😀","nested":{"x":[1,null,true]}}'.encode()
    self.assertTrue(self.feed('a', 'weather'))
    for byte in raw:
      self.assertTrue(self.feed(args=bytes([byte])))
    self.assertTrue(self.valid())
    self.assertEqual(self.calls()[0]['arguments'].encode(), raw)
  def test_late_id_and_name(self):
    self.assertTrue(self.feed(args='{"x":'))
    self.assertTrue(self.feed('late', 'weather', '1}'))
    self.assertTrue(self.valid())
    self.assertEqual(self.calls()[0]['id'], 'late')
  def test_missing_id_can_be_synthesized_by_wrapper(self):
    self.assertTrue(self.feed(name='weather', args='{}'))
    self.assertTrue(self.valid())
    self.assertEqual(self.calls()[0]['id'], '')
  def test_repeated_idless_name_starts_another_call(self):
    self.assertTrue(self.feed(name='weather', args='{}'))
    self.assertTrue(self.feed(name='weather', args='{"x":1}'))
    self.assertTrue(self.valid())
    self.assertEqual(len(self.calls()), 2)
  def test_nested_named_continuation(self):
    self.assertTrue(self.feed(name='weather', args='{"nested":'))
    self.assertTrue(self.feed(name='weather', args='{"x":1}}'))
    self.assertTrue(self.valid())
    self.assertEqual(len(self.calls()), 1)
  def test_duplicate_id_new_object_rejected(self):
    self.assertTrue(self.feed('a','weather','{}'))
    self.assertFalse(self.feed('a','weather','{}'))
  def test_conflicting_name_rejected(self):
    self.assertTrue(self.feed('a','weather','{'))
    self.assertFalse(self.feed('a','clock','}'))
  def test_invalid_arguments_field_rejected(self):
    self.assertFalse(self.feed('a','weather', invalid='{}'))
  def test_incomplete_rejected(self):
    self.assertTrue(self.feed('a','weather','{"x":'))
    self.assertFalse(self.valid())
  def test_array_rejected(self):
    self.assertTrue(self.feed('a','weather','[]'))
    self.assertFalse(self.valid())
  def test_scalar_rejected(self):
    self.assertTrue(self.feed('a','weather','null'))
    self.assertFalse(self.valid())
  def test_trailing_junk_rejected(self):
    self.assertTrue(self.feed('a','weather','{} garbage'))
    self.assertFalse(self.valid())
  def test_invalid_utf8_rejected(self):
    self.assertTrue(self.feed('a','weather',b'{"x":"\xff"}'))
    self.assertFalse(self.valid())
  def test_missing_name_rejected(self):
    self.assertTrue(self.feed('a',args='{}'))
    self.assertFalse(self.valid())
  def test_missing_arguments_rejected(self):
    self.assertTrue(self.feed('a','weather'))
    self.assertFalse(self.valid())
  def test_long_id_rejected(self):
    self.assertFalse(self.feed('a'*129,'weather','{}'))
  def test_long_name_rejected(self):
    self.assertFalse(self.feed('a','n'*65,'{}'))
  def test_name_syntax_rejected(self):
    self.assertFalse(self.feed('a','weather.x','{}'))
  def test_id_control_rejected(self):
    self.assertFalse(self.feed('a\n','weather','{}'))
  def test_max_identifier_lengths_accepted(self):
    self.assertTrue(self.feed('a'*128,'n'*64,'{}'))
    self.assertTrue(self.valid())
  def test_duplicate_protobuf_field_rejected(self):
    self.assertFalse(self.feed(wire=field(1,'a')+field(1,'b')))
  def test_wrong_wire_rejected(self):
    self.assertFalse(self.feed(wire=b'\x08\x01'))
  def test_malformed_proto_rejected(self):
    self.assertFalse(self.feed(wire=b'\x0a\x03a'))
  def test_unknown_proto_field_tolerated(self):
    self.assertTrue(self.feed(wire=field(10,'future')+field(1,'a')+field(2,'weather')+field(3,'{}')))
    self.assertTrue(self.valid())
  def test_128_calls_and_overflow(self):
    for i in range(128):
      self.assertTrue(self.feed(str(i),'weather','{}'))
    self.assertTrue(self.valid())
    self.assertFalse(self.feed('extra','weather','{}'))
  def test_more_than_128_fragments(self):
    self.assertTrue(self.feed('a','weather','{"s":"'))
    for _ in range(256):
      self.assertTrue(self.feed(args='x'))
    self.assertTrue(self.feed(args='"}'))
    self.assertTrue(self.valid())
  def test_fragment_cap(self):
    for _ in range(65536):
      self.assertTrue(self.feed())
    self.assertFalse(self.feed())
  def test_per_call_argument_limit(self):
    self.assertTrue(self.feed('a','weather',b' '*((16<<20)-1)))
    self.assertFalse(self.feed(args='{}'))
  def test_trailing_whitespace_fragment(self):
    self.assertTrue(self.feed('a','weather','{}'))
    self.assertTrue(self.feed(args=' \n\t'))
    self.assertTrue(self.valid())
    self.assertFalse(self.feed('a','weather','{}'))
  def test_embedded_nul_rejected(self):
    self.assertTrue(self.feed('a','weather',b'{"x":"a\x00b"}'))
    self.assertFalse(self.valid())
  def test_unclosed_first_call_not_hidden_by_second(self):
    self.assertTrue(self.feed(name='weather',args='{"x":"oops'))
    self.assertTrue(self.feed(name='weather',args='{}'))
    self.assertEqual(len(self.calls()), 2)
    self.assertFalse(self.valid())
  def test_observed_native_tool_payload(self):
    self.assertTrue(self.feed('call_a8a3ac0d3fe323c9','add_numbers','{"a": 2, "b": 3}'))
    self.assertTrue(self.valid())
    self.assertEqual(self.calls(), [{'id':'call_a8a3ac0d3fe323c9','name':'add_numbers','arguments':'{"a": 2, "b": 3}'}])
  def test_random_interleaved_chunks(self):
    import random
    rng = random.Random(29)
    payloads = {str(i): json.dumps({'i': i, 'text': '中文😀', 'nested': [{'a':[True,None,1]}]},ensure_ascii=False).encode() for i in range(12)}
    remaining = dict(payloads)
    for call_id in remaining:
      self.assertTrue(self.feed(call_id,'weather'))
    while remaining:
      call_id = rng.choice(list(remaining))
      amount = rng.randint(1, 8)
      raw = remaining[call_id]
      self.assertTrue(self.feed(call_id,args=raw[:amount]))
      if amount >= len(raw):
        del remaining[call_id]
      else:
        remaining[call_id] = raw[amount:]
    self.assertTrue(self.valid())
    self.assertEqual({call['id']:call['arguments'].encode() for call in self.calls()},payloads)
  def test_plain_text_no_calls_valid(self):
    self.assertTrue(self.valid())
    self.assertEqual(self.calls(), [])

if __name__ == '__main__':
  unittest.main(verbosity=2)
