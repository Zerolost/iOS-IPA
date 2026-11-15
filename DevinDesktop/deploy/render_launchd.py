from __future__ import annotations

import os
import plistlib
from pathlib import Path
from typing import Any


def substitute(value: Any, root: Path, home: Path) -> Any:
  if isinstance(value, str):
    return value.replace("__ROOT__", str(root)).replace("__HOME__", str(home))
  if isinstance(value, list):
    return [substitute(item, root, home) for item in value]
  if isinstance(value, dict):
    return {key: substitute(item, root, home) for key, item in value.items()}
  return value


def main() -> None:
  root = Path(__file__).resolve().parent.parent
  home = Path.home()
  template = plistlib.loads((root / "deploy" / "devin-desktop.plist").read_bytes())
  target = home / "Library" / "LaunchAgents" / "local.devin.desktop.plist"
  target.parent.mkdir(parents=True, exist_ok=True)
  data = home / ".devin-desktop"
  data.mkdir(mode=0o700, exist_ok=True)
  data.chmod(0o700)
  target.write_bytes(plistlib.dumps(substitute(template, root, home)))
  target.chmod(0o600)
  print(target)


if __name__ == "__main__":
  main()
