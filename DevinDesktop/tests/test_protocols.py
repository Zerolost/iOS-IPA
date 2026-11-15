from __future__ import annotations

import json
import unittest
from typing import Any

from server.protocols import output, parse, sse
from server.types import APIError, Result, ToolCall


def base(protocol: str = "chat") -> dict[str, Any]:
  if protocol == "responses":
    return {"input": "hello"}
  value: dict[str, Any] = {"messages": [{"role": "user", "content": "hello"}]}
  if protocol == "messages":
    value["max_tokens"] = 300
  return value


def tool(protocol: str = "chat") -> dict[str, Any]:
  value = {"name": "weather", "description": "Find weather", "parameters": {"type": "object", "properties": {"city": {"type": "string"}}}}
  if protocol == "chat":
    return {"type": "function", "function": value}
  if protocol == "responses":
    return {"type": "function", **value}
  return {"name": value["name"], "description": value["description"], "input_schema": value["parameters"]}


class ProtocolTests(unittest.TestCase):
  def test_limits_and_sampling_preserved(self) -> None:
    for protocol, key in (("chat", "max_tokens"), ("responses", "max_output_tokens"), ("messages", "max_tokens")):
      with self.subTest(protocol=protocol):
        req = parse(protocol, {**base(protocol), key: 197, "temperature": 0, "top_p": 0.2})
        self.assertEqual((req.max_tokens, req.temperature, req.top_p), (197, 0, 0.2))
    self.assertEqual(parse("chat", {**base(), "max_completion_tokens": 99}).max_tokens, 99)

  def test_unknown_and_nonfinite_fields_rejected(self) -> None:
    for protocol in ("chat", "responses", "messages"):
      for field, value in (("metadata", {}), ("stop", ["x"]), ("temperature", float("nan")), ("top_p", 0), ("stream", 1), ("temperature", True)):
        with self.subTest(protocol=protocol, field=field), self.assertRaises(APIError):
          parse(protocol, {**base(protocol), field: value})
    with self.assertRaises(APIError):
      parse("chat", {**base(), "max_tokens": 4, "max_completion_tokens": 4})
    with self.assertRaises(APIError):
      parse("responses", {**base("responses"), "previous_response_id": "resp_x"})

  def test_tool_choice_all_protocols(self) -> None:
    for protocol in ("chat", "responses", "messages"):
      choice: Any = {"type": "function", "function": {"name": "weather"}} if protocol == "chat" else {"type": "function", "name": "weather"} if protocol == "responses" else {"type": "tool", "name": "weather", "disable_parallel_tool_use": True}
      body = {**base(protocol), "tools": [tool(protocol)], "tool_choice": choice}
      if protocol != "messages":
        body["parallel_tool_calls"] = False
      req = parse(protocol, body)
      self.assertEqual((req.choice, req.forced, req.parallel), ("function", "weather", False))
    with self.assertRaises(APIError):
      parse("chat", {**base(), "tool_choice": "required"})
    with self.assertRaises(APIError):
      parse("chat", {**base(), "tools": [{"type": "function", "function": {"name": "x", "strict": True}}]})

  def test_chat_tool_history(self) -> None:
    body = {"messages": [{"role": "system", "content": "sys"}, {"role": "user", "content": "weather"},
      {"role": "assistant", "content": None, "tool_calls": [{"id": "c1", "type": "function", "function": {"name": "weather", "arguments": "{\"city\":\"Tokyo\"}"}}]},
      {"role": "tool", "tool_call_id": "c1", "content": "sunny"}], "tools": [tool()]}
    req = parse("chat", body)
    self.assertEqual(req.system, "sys")
    self.assertEqual(req.turns[-1].call_id, "c1")
    self.assertEqual(req.turns[-2].calls[0].name, "weather")
    body["messages"].append({"role": "tool", "tool_call_id": "c1", "content": "duplicate"})
    with self.assertRaises(APIError):
      parse("chat", body)

  def test_responses_roundtrip_history(self) -> None:
    req = parse("responses", {"input": "weather", "tools": [tool("responses")]})
    generated = output(req, Result("Checking.", [ToolCall("c1", "weather", '{"city":"Tokyo"}')], "tool_calls"))
    history = [{"role": "user", "content": "weather"}] + generated["output"] + [{"type": "function_call_output", "call_id": "c1", "output": "sunny"}]
    converted = parse("responses", {"input": history, "tools": [tool("responses")]})
    self.assertEqual(converted.turns[1].text, "Checking.")
    self.assertEqual(converted.turns[1].calls[0].id, "c1")
    self.assertEqual(converted.turns[-1].text, "sunny")

  def test_anthropic_tool_result(self) -> None:
    body = {"max_tokens": 42, "tools": [tool("messages")], "messages": [
      {"role": "user", "content": "weather"},
      {"role": "assistant", "content": [{"type": "tool_use", "id": "c1", "name": "weather", "input": {"city": "Tokyo"}}]},
      {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "c1", "content": [{"type": "text", "text": "failed"}], "is_error": True}]}]}
    req = parse("messages", body)
    self.assertEqual(req.turns[-1].role, "tool")
    self.assertTrue(json.loads(req.turns[-1].text)["is_error"])

  def test_unsupported_content_and_arguments(self) -> None:
    invalid = [
      {"messages": [{"role": "user", "content": [{"type": "image_url", "image_url": {"url": "x"}}]}]},
      {"messages": [{"role": "tool", "content": "orphan", "tool_call_id": "c1"}]},
      {"messages": [{"role": "assistant", "tool_calls": [{"id": "c1", "type": "function", "function": {"name": "x", "arguments": '{"x":NaN}'}}]}]},
    ]
    for body in invalid:
      with self.assertRaises(APIError):
        parse("chat", body)

  def test_json_and_sse_protocol_shapes(self) -> None:
    for protocol in ("chat", "responses", "messages"):
      req = parse(protocol, {**base(protocol), "tools": [tool(protocol)], "stream": True})
      result = Result("你好", [ToolCall("c1", "weather", '{"city":"Tokyo"}')], "tool_calls")
      data = output(req, result)
      wire = b"".join(sse(req, result, data)).decode()
      self.assertIn("你好", wire)
      self.assertIn("weather", wire)
      self.assertIn("null", wire)
      if protocol == "chat":
        self.assertTrue(wire.endswith("data: [DONE]\n\n"))
      elif protocol == "responses":
        self.assertIn("event: response.function_call_arguments.done", wire)
        self.assertIn("event: response.completed", wire)
        events = [json.loads(line[6:]) for line in wire.splitlines() if line.startswith("data: ")]
        self.assertEqual([event["sequence_number"] for event in events], list(range(len(events))))
      else:
        self.assertIn("event: message_start", wire)
        self.assertIn("event: content_block_stop", wire)
        self.assertTrue(wire.endswith('data: {"type":"message_stop"}\n\n'))

  def test_responses_incomplete_sse(self) -> None:
    req = parse("responses", {"input": "long", "stream": True})
    result = Result("partial", finish="length")
    data = output(req, result)
    self.assertEqual(data["status"], "incomplete")
    self.assertIn(b"event: response.incomplete", b"".join(sse(req, result, data)))

  def test_usage_cache_totals_and_anthropic_components(self) -> None:
    result = Result("ok")
    result.usage.update(input_tokens=11, output_tokens=7, cache_read_tokens=13, cache_write_tokens=5)
    for protocol in ("chat", "responses", "messages"):
      req = parse(protocol, {**base(protocol), "stream": True, **({"stream_options": {"include_usage": True}} if protocol == "chat" else {})})
      data = output(req, result)
      measured = data["usage"]
      if protocol == "messages":
        self.assertEqual(measured, {"input_tokens": 11, "output_tokens": 7, "cache_read_input_tokens": 13, "cache_creation_input_tokens": 5})
      else:
        self.assertEqual(measured["prompt_tokens" if protocol == "chat" else "input_tokens"], 29)
        self.assertEqual(measured["total_tokens"], 36)
        details = measured["prompt_tokens_details" if protocol == "chat" else "input_tokens_details"]
        self.assertEqual(details["cached_tokens"], 13)
      streamed = [json.loads(line[6:]) for line in b"".join(sse(req, result, data)).decode().splitlines() if line.startswith("data: ") and line != "data: [DONE]"]
      last_usage = streamed[-1]["response"]["usage"] if protocol == "responses" else next(event["usage"] for event in reversed(streamed) if "usage" in event)
      self.assertEqual(last_usage, measured)

  def test_usage_missing_component_keeps_totals_unknown(self) -> None:
    for missing in ("input_tokens", "cache_read_tokens", "cache_write_tokens", "output_tokens"):
      result = Result("ok")
      result.usage.update(input_tokens=11, output_tokens=7, cache_read_tokens=13, cache_write_tokens=5)
      result.usage[missing] = None
      for protocol in ("chat", "responses", "messages"):
        measured = output(parse(protocol, base(protocol)), result)["usage"]
        if protocol == "messages":
          mapped = {"cache_read_tokens": "cache_read_input_tokens", "cache_write_tokens": "cache_creation_input_tokens"}.get(missing, missing)
          self.assertIsNone(measured[mapped])
          if missing != "input_tokens":
            self.assertEqual(measured["input_tokens"], 11)
        else:
          self.assertIsNone(measured["total_tokens"])
          prompt = measured["prompt_tokens" if protocol == "chat" else "input_tokens"]
          self.assertEqual(prompt, 29 if missing == "output_tokens" else None)

  def test_chat_usage_only_when_requested(self) -> None:
    req = parse("chat", {**base(), "stream": True, "stream_options": {"include_usage": True}})
    result = Result("ok")
    result.usage.update(input_tokens=0, output_tokens=5, cache_read_tokens=0, cache_write_tokens=0)
    data = output(req, result)
    self.assertEqual(data["usage"]["total_tokens"], 5)
    self.assertIn(b'"choices":[],"usage"', b"".join(sse(req, result, data)))


if __name__ == "__main__":
  unittest.main()
