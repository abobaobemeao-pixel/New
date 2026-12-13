#!/bin/bash
set -euo pipefail
umask 077
cd "$(dirname "$0")"
echo "CampusStream USB Sync — one-time setup"
echo "This installs pymobiledevice3 in a private virtual environment and a per-user LaunchAgent."
echo "It does not install an iPhone or iPad app, modify signing, or require sudo."
echo "Enable USB sync on the Mac and mobile device; connect only the intended unlocked iPhone or iPad.
echo "Repeat setup for each device. Previously authorized devices can be retained.""
read -r -p "Continue? [y/N] " answer
[[ "$answer" == y || "$answer" == Y ]] || exit 0
PY=""
for candidate in /opt/homebrew/bin/python3 /usr/local/bin/python3 /usr/bin/python3; do
  if [[ -x "$candidate" ]] && "$candidate" -c 'import sys; assert sys.version_info >= (3,11)' 2>/dev/null; then PY="$candidate"; break; fi
done
if [[ -z "$PY" ]]; then
  echo "Install Python 3.11 or newer from python.org (or Homebrew), then run setup again."
  read -r -p "Press Return to close." _ || true
  exit 1
fi
DIR="$HOME/Library/Application Support/CampusStream/USBHelper"
mkdir -p "$DIR"
chmod 700 "$DIR"
"$PY" -m venv "$DIR/venv"
"$DIR/venv/bin/python" -m pip install 'pymobiledevice3==11.73.1'
cp campus_usb.py "$DIR/campus_usb.py"
if "$DIR/venv/bin/python" "$DIR/campus_usb.py" --setup; then
  echo "Setup completed."
else
  echo "Setup did not complete. Check Finder trust and app settings, then rerun."
  read -r -p "Press Return to close." _ || true
  exit 1
fi
read -r -p "Press Return to close." _ || true
