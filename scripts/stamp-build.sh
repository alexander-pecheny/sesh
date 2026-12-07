#!/usr/bin/env bash
# Stamps the built app with the commit it came from: CFBundleVersion is the commit count, unless
# the build sets CURRENT_PROJECT_VERSION itself, and SeshCommit is the commit. `devicectl device
# info apps` shows the first, and App Store Connect needs it to rise with every upload.
set -euo pipefail

plist="$TARGET_BUILD_DIR/$INFOPLIST_PATH"
build=${CURRENT_PROJECT_VERSION:-$(git -C "$SRCROOT" rev-list --count HEAD)}
commit=$(git -C "$SRCROOT" rev-parse --short=12 HEAD)
git -C "$SRCROOT" diff --quiet HEAD -- || commit="$commit-dirty"
for key in CFBundleVersion:$build SeshCommit:$commit; do
    [ "$(/usr/libexec/PlistBuddy -c "Print :${key%%:*}" "$plist" 2>/dev/null)" = "${key#*:}" ] && continue
    /usr/libexec/PlistBuddy -c "Delete :${key%%:*}" "$plist" 2>/dev/null || true
    /usr/libexec/PlistBuddy -c "Add :${key%%:*} string ${key#*:}" "$plist"
done
