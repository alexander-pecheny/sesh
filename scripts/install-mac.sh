#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
id=me.pecheny.sesh.mac
app=build/mac/Build/Products/Release/Sesh.app
if ! git merge-base --is-ancestor HEAD main; then
  echo "HEAD is not on main. Merge it into main before installing." >&2
  exit 1
fi
if ! git diff --quiet HEAD; then
  echo "There are uncommitted changes. Commit and merge them into main before installing." >&2
  exit 1
fi
running() { [ "$(osascript -e "application id \"$id\" is running")" = true ]; }

uv run scripts/grammars.py
xcodegen generate --quiet
xcodebuild -project Sesh.xcodeproj -scheme SeshMac -configuration Release \
  -destination 'platform=macOS,arch=arm64' -derivedDataPath build/mac build | grep -E "error:|BUILD"
was_running=false
if running; then
  was_running=true
  osascript -e "tell application id \"$id\" to quit"
  for _ in $(seq 50); do running || break; sleep 0.2; done
  if running; then echo "Sesh did not quit" >&2; exit 1; fi
fi
# ditto would keep files the new build dropped, such as a stale pin.
rsync -a --delete "$app/" /Applications/Sesh.app/
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f /Applications/Sesh.app
# Started as the Dock would, so it never takes an Agent's CLAUDE_CONFIG_DIR from this shell.
if $was_running; then env -i HOME="$HOME" USER="$USER" /usr/bin/open /Applications/Sesh.app; fi
