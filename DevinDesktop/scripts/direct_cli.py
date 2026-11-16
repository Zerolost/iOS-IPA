#!/usr/bin/env python3
from __future__ import annotations
import argparse
import json
import os
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))
from server.direct import DirectClient
from server.protocols import parse
from server.types import APIError


def main() -> int:
  parser = argparse.ArgumentParser(description="Send one Direct Connect request without the web UI or local server")
  parser.add_argument("prompt", nargs="?", default="Reply with OK")
  parser.add_argument("--model", default="swe-2-flash-medium")
  parser.add_argument("--system", default="")
  parser.add_argument("--base", default="https://server.codeium.com")
  parser.add_argument("--timeout", type=float, default=120)
  parser.add_argument("--idle-timeout", type=float, default=20)
  parser.add_argument("--client-os", choices=("linux", "mac", "windows", "ios"), default="linux")
  parser.add_argument("--token-env", default="DEVIN_CLI_TOKEN")
  parser.add_argument("--token", default="")
  parser.add_argument("--usage", action="store_true")
  args = parser.parse_args()
  token: str = args.token or os.environ.get(args.token_env, "")
  if not token:
    print(f"Provide a CLI token via --token or {args.token_env}", file=sys.stderr)
    return 2
  body: dict[str, object] = {"model": args.model, "messages": [{"role": "user", "content": args.prompt}]}
  if args.system:
    body["messages"] = [{"role": "system", "content": args.system}, *body["messages"]]  # type: ignore[list-item]
  req = parse("chat", body)
  client = DirectClient(args.base, timeout=args.timeout, client_os=args.client_os, idle_timeout=args.idle_timeout)
  try:
    result = client.complete(req, token)
  except APIError as exc:
    print(json.dumps(exc.payload(), ensure_ascii=False))
    return 1
  print(result.text)
  if args.usage:
    print(json.dumps(result.usage, ensure_ascii=False), file=sys.stderr)
  return 0


if __name__ == "__main__":
  raise SystemExit(main())
