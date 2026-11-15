#!/bin/sh
set -eu
ROOT=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
if [ "$ROOT" != "$HOME/devin-desktop" ]; then
  echo 'Place this project at ~/devin-desktop before installing the supplied user service.' >&2
  exit 1
fi
if [ ! -x "$ROOT/.venv/bin/python" ]; then
  echo 'Create .venv and install requirements.txt first.' >&2
  exit 1
fi
umask 077
mkdir -p "$HOME/.config/systemd/user" "$HOME/.devin-desktop"
chmod 700 "$HOME/.devin-desktop"
cp "$ROOT/deploy/devin-desktop.service" "$HOME/.config/systemd/user/devin-desktop.service"
systemctl --user daemon-reload
systemctl --user enable --now devin-desktop.service
