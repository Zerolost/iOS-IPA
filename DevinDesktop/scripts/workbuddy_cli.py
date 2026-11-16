#!/usr/bin/env python3
from __future__ import annotations
import argparse
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from server.types import APIError
from server.workbuddy import WorkBuddyProxy


def main() -> int:
  parser = argparse.ArgumentParser(description="Send one WorkBuddy chat request without the web UI or local server")
  parser.add_argument("prompt", nargs="?", default="Reply with OK")
  parser.add_argument("--model", default="default")
  parser.add_argument("--system", default="")
  parser.add_argument("--base", default="https://copilot.tencent.com")
  parser.add_argument("--timeout", type=float, default=120)
  parser.add_argument("--idle-timeout", type=float, default=20)
  parser.add_argument("--token-env", default="WORKBUDDY_TOKEN")
  parser.add_argument("--refresh-env", default="WORKBUDDY_REFRESH_TOKEN")
  parser.add_argument("--token", default="")
  parser.add_argument("--stream", action="store_true")
  args = parser.parse_args()
  token: str = args.token or os.environ.get(args.token_env, "")
  if not token:
    print(f"Provide a WorkBuddy token via --token or {args.token_env}", file=sys.stderr)
    return 2
  messages: list[dict[str, str]] = []
  if args.system:
    messages.append({"role": "system", "content": args.system})
  messages.append({"role": "user", "content": args.prompt})
  body: dict[str, object] = {"model": args.model, "messages": messages, "stream": bool(args.stream)}
  proxy = WorkBuddyProxy(base=args.base, token=token, refresh_token=os.environ.get(args.refresh_env, ""),
    timeout=args.timeout, idle_timeout=args.idle_timeout)
  try:
    if args.stream:
      response, connection = proxy.stream(body)
      try:
        while True:
          line = response.readline()
          if not line:
            break
          sys.stdout.buffer.write(line)
          sys.stdout.buffer.flush()
          if line.strip() == b"data: [DONE]":
            break
      finally:
        connection.close()
      return 0
    data = proxy.complete(body)
    print(data.decode("utf-8", "replace"))
  except APIError as exc:
    print(json.dumps(exc.payload(), ensure_ascii=False))
    return 1
  return 0


if __name__ == "__main__":
  raise SystemExit(main())
