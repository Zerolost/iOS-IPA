from __future__ import annotations

import json
import math
import re
import time
import uuid
from typing import Any, Iterator

from .types import APIError, Request, Result, Tool, ToolCall, Turn


def fields(value: Any, allowed: set[str], where: str) -> dict[str, Any]:
  if not isinstance(value, dict):
    raise APIError(f"{where} must be an object")
  unknown = set(value) - allowed
  if unknown:
    raise APIError(f"Unsupported {where} fields: {', '.join(sorted(unknown))}", code="unsupported_field")
  return value


def text(value: Any, where: str, empty: bool = True) -> str:
  if not isinstance(value, str) or (not empty and not value):
    raise APIError(f"{where} must be a {'nonempty ' if not empty else ''}string")
  try:
    value.encode("utf-8")
  except UnicodeError:
    raise APIError(f"{where} must be valid UTF-8") from None
  return value


def array(value: Any, where: str) -> list[Any]:
  if not isinstance(value, list) or len(value) > 1024:
    raise APIError(f"{where} must be an array of at most 1024 items")
  return value


def boolean(value: Any, where: str) -> bool:
  if type(value) is not bool:
    raise APIError(f"{where} must be a boolean")
  return value


def identifier(value: Any, where: str, function: bool = False) -> str:
  value = text(value, where, False)
  if not re.fullmatch(r"[A-Za-z0-9_-]{1,128}" if function else r"[A-Za-z0-9_.:-]{1,256}", value):
    raise APIError(f"Invalid {where}")
  return value


def json_object(value: Any, where: str) -> str:
  def pairs(items: list[tuple[str, Any]]) -> dict[str, Any]:
    result: dict[str, Any] = {}
    for key, item in items:
      if key in result:
        raise ValueError("Duplicate JSON key")
      result[key] = item
    return result
  def invalid_constant(_: str) -> None:
    raise ValueError("Nonfinite JSON number")
  def validate(item: Any) -> None:
    if isinstance(item, str):
      item.encode("utf-8")
    elif isinstance(item, dict):
      for key, child in item.items():
        if not isinstance(key, str):
          raise ValueError("JSON keys must be strings")
        key.encode("utf-8")
        validate(child)
    elif isinstance(item, list):
      for child in item:
        validate(child)
    elif type(item) is float:
      if not math.isfinite(item):
        raise ValueError("Nonfinite JSON number")
    elif item is not None and type(item) not in (bool, int):
      raise ValueError("Invalid JSON value")
  try:
    parsed = json.loads(value, object_pairs_hook=pairs, parse_constant=invalid_constant) if isinstance(value, str) else value
    if not isinstance(parsed, dict):
      raise ValueError("Expected JSON object")
    validate(parsed)
    return json.dumps(parsed, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
  except (ValueError, TypeError, UnicodeError, RecursionError):
    raise APIError(f"{where} must be a finite UTF-8 JSON object without duplicate keys") from None


def content(value: Any, kind: str) -> str:
  if isinstance(value, str):
    return text(value, "content")
  parts = []
  for item in array(value, "content"):
    fields(item, {"type", "text", "annotations"} if kind == "responses" else {"type", "text"}, "text block")
    if "annotations" in item and item["annotations"] != []:
      raise APIError("Nonempty response annotations are unsupported")
    if item.get("type") not in ({"text"} if kind != "responses" else {"input_text", "output_text"}):
      raise APIError("Only text content blocks are supported", code="unsupported_content")
    parts.append(text(item.get("text"), "text"))
  return "".join(parts)


def parse_tools(items: Any, protocol: str) -> list[Tool]:
  tools = []
  names: set[str] = set()
  for item in array(items, "tools"):
    if protocol == "chat":
      fields(item, {"type", "function"}, "tool")
      if item.get("type") != "function":
        raise APIError("Only function tools are supported")
      item = fields(item.get("function"), {"name", "description", "parameters", "strict"}, "function")
    elif protocol == "responses":
      fields(item, {"type", "name", "description", "parameters", "strict"}, "tool")
      if item.get("type") != "function":
        raise APIError("Only function tools are supported")
    else:
      fields(item, {"name", "description", "input_schema"}, "tool")
    if "strict" in item and item["strict"] is not False:
      raise APIError("strict:true schema enforcement is unsupported", code="unsupported_field")
    name = identifier(item.get("name"), "tool name", True)
    if name in names:
      raise APIError("Duplicate tool name")
    names.add(name)
    schema = item.get("input_schema" if protocol == "messages" else "parameters", {"type": "object", "properties": {}})
    tools.append(Tool(name, text(item.get("description", ""), "description"), json.loads(json_object(schema, "tool schema"))))
  if len(tools) > 64:
    raise APIError("At most 64 tools are supported")
  return tools


def chat_turns(items: Any) -> tuple[str, list[Turn]]:
  system: list[str] = []
  turns: list[Turn] = []
  for item in array(items, "messages"):
    fields(item, {"role", "content", "tool_calls", "tool_call_id"}, "message")
    role = item.get("role")
    if role not in {"system", "developer", "user", "assistant", "tool"}:
      raise APIError("Unsupported message role")
    if role in {"system", "developer"}:
      if turns or set(item) - {"role", "content"}:
        raise APIError("System/developer messages must precede conversation")
      system.append(content(item.get("content"), "chat"))
      continue
    calls: list[ToolCall] = []
    if "tool_calls" in item:
      if role != "assistant":
        raise APIError("tool_calls require assistant role")
      for call in array(item["tool_calls"], "tool_calls"):
        fields(call, {"id", "type", "function"}, "tool call")
        if call.get("type") != "function":
          raise APIError("Only function calls supported")
        fn = fields(call.get("function"), {"name", "arguments"}, "function call")
        calls.append(ToolCall(identifier(call.get("id"), "call id"), identifier(fn.get("name"), "function name", True), json_object(fn.get("arguments"), "arguments")))
    raw = item.get("content")
    body = "" if raw is None and calls else content(raw, "chat")
    call_id = identifier(item.get("tool_call_id"), "tool_call_id") if role == "tool" else ""
    if role != "tool" and "tool_call_id" in item:
      raise APIError("tool_call_id requires tool role")
    turns.append(Turn(role, body, calls, call_id))
  return "\n\n".join(system), turns


def response_turns(items: Any) -> list[Turn]:
  if isinstance(items, str):
    return [Turn("user", text(items, "input"))]
  turns: list[Turn] = []
  for item in array(items, "input"):
    if not isinstance(item, dict):
      raise APIError("input items must be objects")
    kind = item.get("type", "message")
    if kind == "message":
      fields(item, {"type", "role", "content", "id", "status"}, "input message")
      if "id" in item:
        identifier(item["id"], "message id")
      if "status" in item and item["status"] != "completed":
        raise APIError("History message must be completed")
      if item.get("role") not in {"user", "assistant"}:
        raise APIError("Use instructions for system messages")
      turns.append(Turn(item["role"], content(item.get("content"), "responses")))
    elif kind == "function_call":
      fields(item, {"type", "id", "call_id", "name", "arguments", "status"}, "function_call")
      if "status" in item and item["status"] != "completed":
        raise APIError("History function_call must be completed")
      if "id" in item:
        identifier(item["id"], "item id")
      call = ToolCall(identifier(item.get("call_id"), "call_id"), identifier(item.get("name"), "function name", True), json_object(item.get("arguments"), "arguments"))
      if turns and turns[-1].role == "assistant":
        turns[-1].calls.append(call)
      else:
        turns.append(Turn("assistant", calls=[call]))
    elif kind == "function_call_output":
      fields(item, {"type", "call_id", "output"}, "function_call_output")
      turns.append(Turn("tool", text(item.get("output"), "output"), call_id=identifier(item.get("call_id"), "call_id")))
    else:
      raise APIError("Unsupported Responses input type", code="unsupported_content")
  return turns


def anthropic_turns(items: Any) -> list[Turn]:
  turns: list[Turn] = []
  for item in array(items, "messages"):
    fields(item, {"role", "content"}, "message")
    role = item.get("role")
    if role not in {"user", "assistant"}:
      raise APIError("Messages role must be user or assistant")
    raw = item.get("content")
    if isinstance(raw, str):
      turns.append(Turn(role, text(raw, "content")))
      continue
    turn = Turn(role)
    results: list[Turn] = []
    for block in array(raw, "content"):
      if not isinstance(block, dict):
        raise APIError("Content blocks must be objects")
      kind = block.get("type")
      if kind == "text":
        fields(block, {"type", "text"}, "text block")
        turn.text += text(block.get("text"), "text")
      elif kind == "tool_use" and role == "assistant":
        fields(block, {"type", "id", "name", "input"}, "tool_use")
        turn.calls.append(ToolCall(identifier(block.get("id"), "tool id"), identifier(block.get("name"), "tool name", True), json_object(block.get("input"), "tool input")))
      elif kind == "tool_result" and role == "user":
        fields(block, {"type", "tool_use_id", "content", "is_error"}, "tool_result")
        body = content(block.get("content", ""), "messages")
        if boolean(block.get("is_error", False), "is_error"):
          body = json.dumps({"is_error": True, "content": body}, ensure_ascii=False)
        results.append(Turn("tool", body, call_id=identifier(block.get("tool_use_id"), "tool_use_id")))
      else:
        raise APIError("Unsupported Messages content block", code="unsupported_content")
    turns.extend(results)
    if turn.text or turn.calls or not results:
      turns.append(turn)
  return turns


def validate_history(turns: list[Turn]) -> None:
  if not turns or turns[-1].role == "assistant":
    raise APIError("History must end with user or tool input")
  seen: set[str] = set()
  pending: set[str] = set()
  for turn in turns:
    if turn.role != "tool" and pending:
      raise APIError("All tool calls need results before the next conversation turn")
    if turn.role == "tool":
      if turn.call_id not in pending:
        raise APIError("Orphan or duplicate tool result")
      pending.remove(turn.call_id)
    for call in turn.calls:
      if call.id in seen:
        raise APIError("Duplicate tool call id")
      seen.add(call.id)
      pending.add(call.id)
  if pending:
    raise APIError("Missing tool results in history")


def _parse(protocol: str, body: Any, default_model: str = "swe-2-flash-medium") -> Request:
  common = {"model", "temperature", "top_p", "tools", "tool_choice", "stream"}
  extra = {
    "chat": {"messages", "max_tokens", "max_completion_tokens", "parallel_tool_calls", "stream_options", "n"},
    "responses": {"input", "instructions", "max_output_tokens", "parallel_tool_calls", "store"},
    "messages": {"messages", "system", "max_tokens"},
  }
  if protocol not in extra:
    raise APIError("Unknown protocol")
  body = fields(body, common | extra[protocol], "request")
  model = text(body.get("model", default_model), "model", False)
  if not re.fullmatch(r"[A-Za-z0-9_./-]{1,160}", model):
    raise APIError("Invalid model identifier")
  req = Request(protocol, model, [])
  req.stream = boolean(body.get("stream", False), "stream")
  req.parallel = boolean(body.get("parallel_tool_calls", True), "parallel_tool_calls")
  req.tools = parse_tools(body.get("tools", []), protocol)
  limit_key = "max_output_tokens" if protocol == "responses" else "max_tokens"
  if protocol == "chat" and "max_completion_tokens" in body:
    if "max_tokens" in body:
      raise APIError("Use only one token limit")
    limit_key = "max_completion_tokens"
  if protocol == "messages" and "max_tokens" not in body:
    raise APIError("max_tokens is required")
  req.max_tokens = body.get(limit_key, 4096)
  if type(req.max_tokens) is not int or not 1 <= req.max_tokens <= 128000:
    raise APIError("Token limit must be an integer in 1..128000")
  for key, low, high in (("temperature", 0, 2), ("top_p", 0, 1)):
    value = body.get(key, getattr(req, key))
    if type(value) not in (int, float) or not math.isfinite(value) or not low <= value <= high or (key == "top_p" and value == 0):
      raise APIError(f"Invalid {key}")
    setattr(req, key, float(value))
  choice = body.get("tool_choice", "auto")
  if protocol == "messages" and isinstance(choice, dict):
    fields(choice, {"type", "name", "disable_parallel_tool_use"}, "tool_choice")
    req.parallel = not boolean(choice.get("disable_parallel_tool_use", False), "disable_parallel_tool_use")
    req.choice = {"any": "required", "tool": "function"}.get(choice.get("type"), choice.get("type"))
    if req.choice == "function":
      req.forced = identifier(choice.get("name"), "tool choice name", True)
    elif "name" in choice:
      raise APIError("name is only valid for tool choice type tool")
  elif isinstance(choice, dict):
    if protocol == "chat":
      fields(choice, {"type", "function"}, "tool_choice")
      fn = fields(choice.get("function"), {"name"}, "tool_choice function")
    else:
      fn = fields(choice, {"type", "name"}, "tool_choice")
    if choice.get("type") != "function":
      raise APIError("Invalid tool_choice type")
    req.choice = "function"
    req.forced = identifier(fn.get("name"), "tool choice name", True)
  elif isinstance(choice, str):
    if protocol == "messages" and "tool_choice" in body:
      raise APIError("Messages tool_choice must be an object")
    req.choice = choice
  else:
    raise APIError("Invalid tool_choice")
  if req.choice not in {"auto", "none", "required", "function"}:
    raise APIError("Unsupported tool_choice")
  names = {tool.name for tool in req.tools}
  if (req.choice == "required" and not names) or (req.choice == "function" and req.forced not in names):
    raise APIError("tool_choice requires a declared tool")
  if protocol == "chat":
    if "n" in body and (type(body["n"]) is not int or body["n"] != 1):
      raise APIError("Only n=1 supported")
    if "stream_options" in body:
      options = fields(body["stream_options"], {"include_usage"}, "stream_options")
      req.include_usage = boolean(options.get("include_usage", False), "include_usage")
      if not req.stream:
        raise APIError("stream_options requires stream:true")
    req.system, req.turns = chat_turns(body.get("messages"))
  elif protocol == "responses":
    if "store" in body and body["store"] is not False:
      raise APIError("Only store:false supported; send full input history")
    req.system = text(body.get("instructions", ""), "instructions")
    req.turns = response_turns(body.get("input"))
  else:
    req.system = content(body.get("system", ""), "messages")
    req.turns = anthropic_turns(body.get("messages"))
  validate_history(req.turns)
  return req


def parse(protocol: str, body: Any, default_model: str = "swe-2-flash-medium") -> Request:
  try:
    return _parse(protocol, body, default_model)
  except (TypeError, ValueError, AttributeError, UnicodeError, RecursionError):
    raise APIError("Invalid nested request field type or value") from None


def usage(result: Result, protocol: str) -> dict[str, Any]:
  u = result.usage
  parts = (u["input_tokens"], u["cache_write_tokens"], u["cache_read_tokens"])
  prompt = sum(parts) if all(value is not None for value in parts) else None
  total = prompt + u["output_tokens"] if prompt is not None and u["output_tokens"] is not None else None
  if protocol == "chat":
    return {"prompt_tokens": prompt, "completion_tokens": u["output_tokens"], "total_tokens": total,
      "prompt_tokens_details": {"cached_tokens": u["cache_read_tokens"]}}
  data = {"input_tokens": u["input_tokens"], "output_tokens": u["output_tokens"]}
  if protocol == "responses":
    data.update({"input_tokens": prompt, "total_tokens": total, "input_tokens_details": {"cached_tokens": u["cache_read_tokens"]}})
  else:
    data.update({"cache_read_input_tokens": u["cache_read_tokens"], "cache_creation_input_tokens": u["cache_write_tokens"]})
  return data


def output(req: Request, result: Result) -> dict[str, Any]:
  stamp = int(time.time())
  key = uuid.uuid4().hex
  if req.protocol == "chat":
    message: dict[str, Any] = {"role": "assistant", "content": result.text or (None if result.calls else "")}
    if result.calls:
      message["tool_calls"] = [call.chat() for call in result.calls]
    return {"id": "chatcmpl_" + key, "object": "chat.completion", "created": stamp, "model": req.model,
      "choices": [{"index": 0, "message": message, "finish_reason": result.finish}], "usage": usage(result, "chat")}
  if req.protocol == "messages":
    blocks: list[dict[str, Any]] = []
    if result.text or not result.calls:
      blocks.append({"type": "text", "text": result.text})
    blocks.extend({"type": "tool_use", "id": call.id, "name": call.name, "input": json.loads(call.arguments)} for call in result.calls)
    stop = {"stop": "end_turn", "tool_calls": "tool_use", "length": "max_tokens", "content_filter": "refusal"}[result.finish]
    return {"id": "msg_" + key, "type": "message", "role": "assistant", "content": blocks, "model": req.model,
      "stop_reason": stop, "stop_sequence": None, "usage": usage(result, "messages")}
  items: list[dict[str, Any]] = []
  if result.text or not result.calls:
    items.append({"id": "msg_" + key, "type": "message", "status": "completed", "role": "assistant",
      "content": [{"type": "output_text", "text": result.text, "annotations": []}]})
  for call in result.calls:
    items.append({"id": "fc_" + uuid.uuid4().hex, "type": "function_call", "status": "completed",
      "call_id": call.id, "name": call.name, "arguments": call.arguments})
  incomplete = result.finish in {"length", "content_filter"}
  return {"id": "resp_" + key, "object": "response", "created_at": stamp, "model": req.model,
    "status": "incomplete" if incomplete else "completed", "error": None,
    "incomplete_details": {"reason": "max_output_tokens" if result.finish == "length" else "content_filter"} if incomplete else None,
    "output": items, "output_text": result.text, "usage": usage(result, "responses"), "store": False,
    "parallel_tool_calls": req.parallel}


def sse_event(data: Any, name: str = "") -> bytes:
  value = data if isinstance(data, str) else json.dumps(data, ensure_ascii=False, allow_nan=False, separators=(",", ":"))
  return ((f"event: {name}\n" if name else "") + f"data: {value}\n\n").encode("utf-8")


def sse(req: Request, result: Result, data: dict[str, Any]) -> Iterator[bytes]:
  if req.protocol == "chat":
    base = {key: data[key] for key in ("id", "created", "model")}
    base["object"] = "chat.completion.chunk"
    def chunk(delta: dict[str, Any], finish: str | None = None) -> bytes:
      return sse_event({**base, "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]})
    yield chunk({"role": "assistant", "content": ""})
    if result.text:
      yield chunk({"content": result.text})
    for index, call in enumerate(result.calls):
      yield chunk({"tool_calls": [{"index": index, **call.chat()}]})
    yield chunk({}, result.finish)
    if req.include_usage:
      yield sse_event({**base, "choices": [], "usage": data["usage"]})
    yield sse_event("[DONE]")
    return
  if req.protocol == "messages":
    start = {**data, "content": [], "stop_reason": None, "stop_sequence": None}
    yield sse_event({"type": "message_start", "message": start}, "message_start")
    for index, block in enumerate(data["content"]):
      empty = {**block, "text": ""} if block["type"] == "text" else {**block, "input": {}}
      yield sse_event({"type": "content_block_start", "index": index, "content_block": empty}, "content_block_start")
      delta = {"type": "text_delta", "text": block["text"]} if block["type"] == "text" else {"type": "input_json_delta", "partial_json": json.dumps(block["input"], ensure_ascii=False)}
      yield sse_event({"type": "content_block_delta", "index": index, "delta": delta}, "content_block_delta")
      yield sse_event({"type": "content_block_stop", "index": index}, "content_block_stop")
    yield sse_event({"type": "message_delta", "delta": {"stop_reason": data["stop_reason"], "stop_sequence": None}, "usage": data["usage"]}, "message_delta")
    yield sse_event({"type": "message_stop"}, "message_stop")
    return
  sequence = 0
  def event(name: str, **values: Any) -> bytes:
    nonlocal sequence
    payload = {"type": name, "sequence_number": sequence, **values}
    sequence += 1
    return sse_event(payload, name)
  initial = {**data, "status": "in_progress", "output": [], "output_text": "", "usage": None, "incomplete_details": None}
  yield event("response.created", response=initial)
  yield event("response.in_progress", response=initial)
  for index, item in enumerate(data["output"]):
    initial_item = {**item, "status": "in_progress"}
    initial_item["content" if item["type"] == "message" else "arguments"] = [] if item["type"] == "message" else ""
    yield event("response.output_item.added", output_index=index, item=initial_item)
    loc = {"output_index": index, "item_id": item["id"]}
    if item["type"] == "message":
      for content_index, part in enumerate(item["content"]):
        pos = {**loc, "content_index": content_index}
        yield event("response.content_part.added", **pos, part={**part, "text": ""})
        yield event("response.output_text.delta", **pos, delta=part["text"])
        yield event("response.output_text.done", **pos, text=part["text"])
        yield event("response.content_part.done", **pos, part=part)
    else:
      yield event("response.function_call_arguments.delta", **loc, delta=item["arguments"])
      yield event("response.function_call_arguments.done", **loc, arguments=item["arguments"])
    yield event("response.output_item.done", output_index=index, item=item)
  yield event("response." + data["status"], response=data)
