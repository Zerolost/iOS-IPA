#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
cd "$ROOT"
PYTHON_BIN=${PYTHON_BIN:-python3}
if [ "${1:-}" = "--venv" ]; then
  shift
  if [ ! -x .venv/bin/python ]; then
    "$PYTHON_BIN" -m venv .venv
  fi
  PYTHON_BIN="$ROOT/.venv/bin/python"
elif [ -x .venv/bin/python ]; then
  PYTHON_BIN="$ROOT/.venv/bin/python"
fi
umask 077
exec "$PYTHON_BIN" -m server "$@"
