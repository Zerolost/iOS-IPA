import json
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

from typing import Any


class Fixture(ThreadingHTTPServer):
  def __init__(self, port: int = 0) -> None:
    self.models: list[str] = []
    self.requests: list[dict[str, Any]] = []
    super().__init__(("127.0.0.1", port), Handler)


class Handler(BaseHTTPRequestHandler):
  server: Fixture
  protocol_version: str = "HTTP/1.1"

  def log_message(self, format: str, *args: Any) -> None:
    pass

  def do_GET(self) -> None:
    if self.path != "/__requests":
      self.send_error(404)
      return
    payload: bytes = json.dumps(self.server.requests, ensure_ascii=False).encode()
    self.send_response(200)
    self.send_header("Content-Type", "application/json")
    self.send_header("Content-Length", str(len(payload)))
    self.end_headers()
    self.wfile.write(payload)

  def do_POST(self) -> None:
    body: dict[str, Any] = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
    if self.path != "/v1/chat/completions" or body.get("stream") is not True:
      self.send_error(400)
      return
    model: str = body["model"]
    self.server.models.append(model)
    self.server.requests.append(body)
    sys.stderr.write(f"fixture model {model}\\n")
    sys.stderr.flush()
    if model == "json":
      payload = b'{"choices":[{"message":{"content":"buffered"}}]}'
      self.send_response(200)
      self.send_header("Content-Type", "application/json")
      self.send_header("Content-Length", str(len(payload)))
      self.end_headers()
      self.wfile.write(payload)
      return
    self.send_response(200)
    self.send_header("Content-Type", "text/event-stream; charset=utf-8")
    self.send_header("Connection", "close")
    self.end_headers()
    try:
      if model in ("group-structured", "group-structured-invalid"):
        system: str = "\n".join(str(message.get("content", "")) for message in body.get("messages", []) if message.get("role") == "system")
        if model == "group-structured-invalid":
          text: str = '{"category":"unsafe","reason":"invalid"}'
        elif "最终响应必须是一个符合下列契约的 JSON 对象" in system:
          text = '{"category":"bug","reason":"缺少输入校验"}'
        else:
          text = "分类 bug；建议补充输入校验。"
        event: dict[str, Any] = {"choices": [{"delta": {"content": text}, "finish_reason": "stop"}]}
        self.wfile.write(("data: " + json.dumps(event, ensure_ascii=False) + "\n\ndata: [DONE]\n\n").encode())
        self.wfile.flush()
        return
      if model.startswith("group"):
        events = []
        for message in body.get("messages", []):
          try:
            event = json.loads(message.get("content", ""))
            if "messageId" in event and not event.get("isBot", False):
              events.append(event)
          except (ValueError, TypeError):
            pass
        target = events[-1]["messageId"] if events else 1
        text = json.dumps({"action": "reply", "message_id": target}) + '\n' + f'本轮看到{len(events)}条；流'
        self.wfile.write(('data: ' + json.dumps({"choices": [{"delta": {"content": text}}]}, ensure_ascii=False) + '\n\n').encode())
        self.wfile.flush()
        time.sleep(5 if model == "group-slow" else 1.1)
        self.wfile.write(('data: ' + json.dumps({"choices": [{"delta": {"content": "式完成"}, "finish_reason": "stop"}]}, ensure_ascii=False) + '\n\ndata: [DONE]\n\n').encode())
        self.wfile.flush()
        return
      if model == "error":
        self.wfile.write(b'data: {"error":{"message":"fixture provider failure"}}\n\n')
        self.wfile.flush()
        return
      first = ('data: ' + json.dumps({"model": model, "choices": [{"delta": {"content": "你好"}}]}, ensure_ascii=False) + '\r\n\r\n').encode()
      self.wfile.write(first[:17])
      self.wfile.flush()
      time.sleep(0.05)
      self.wfile.write(first[17:])
      self.wfile.flush()
      if model == "no-done":
        return
      time.sleep(1.1 if model != "cancel" else 5)
      self.wfile.write(b'data: {"choices":[{"delta":{"content":"world"}}]}\n\n')
      self.wfile.flush()
      self.wfile.write(b'data: {"choices":[{"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":12,"completion_tokens":3}}\n\n')
      self.wfile.flush()
      if model != "finish-only":
        self.wfile.write(b'data: [DONE]\n\n')
        self.wfile.flush()
    except (BrokenPipeError, ConnectionResetError):
      pass
    finally:
      self.close_connection = True

if __name__ == "__main__":
  with Fixture(int(sys.argv[1]) if len(sys.argv) > 1 else 0) as server:
    print(f"http://127.0.0.1:{server.server_port}/v1", flush=True)
    server.serve_forever()
