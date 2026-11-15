#!/bin/bash
# Licensed under GPL-3.0-only with an additional term under section 7(b); see LICENSE and NOTICE.md.
# Installs the app that build-macos.sh made into /Applications (INSTALL_DIR to change it).
# The installed app is updated in place, never moved aside: a Dock icon or alias follows a moved app, so moving the old
# copy away would leave the Dock opening it. The previous app is copied to BACKUP_DIR first and removed from Launch
# Services, so nothing opens it by mistake. A running copy is quit (it saves its drafts) and reopened afterwards.
set -euo pipefail
cd "$(dirname "$0")/.."
NAME="Cloud Notes for Samsung Notes.app"
NEW="dist/$NAME"
TARGET="${INSTALL_DIR:-/Applications}/$NAME"
BACKUP_DIR="${BACKUP_DIR:-dist/previous-install-$(date +%Y%m%d-%H%M%S)}"
LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

[ -d "$NEW" ] || { echo "No build at $NEW. Run bash scripts/build-macos.sh first." >&2; exit 1; }
codesign --verify --deep --strict "$NEW"

reopen=0
pid=$(pgrep -f "^$TARGET/Contents/MacOS/SamsungCloudNotes$" || true)
if [ -n "$pid" ]; then
  reopen=1
  # Ask that one process to quit, as Quit in its menu does; other copies with the same bundle ID are left alone.
  osascript -l JavaScript -e "ObjC.import('AppKit'); \$.NSRunningApplication.runningApplicationWithProcessIdentifier($pid).terminate" >/dev/null
  for _ in $(seq 1 40); do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  if kill -0 "$pid" 2>/dev/null; then echo "The app did not quit; quit it and run this again." >&2; exit 1; fi
fi

if [ -d "$TARGET" ]; then
  mkdir -p "$BACKUP_DIR"
  ditto "$TARGET" "$BACKUP_DIR/$NAME"
  # Fails quietly when Launch Services had not seen the copy yet.
  "$LSREGISTER" -u "$BACKUP_DIR/$NAME" >/dev/null 2>&1 || true
  # Replace what is inside the bundle; the bundle folder itself stays, so the Dock keeps pointing at it.
  rm -rf "$TARGET/Contents"
  ditto "$NEW/Contents" "$TARGET/Contents"
else
  ditto "$NEW" "$TARGET"
fi
codesign --verify --deep --strict "$TARGET"
"$LSREGISTER" -f "$TARGET"
echo "Installed $(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$TARGET/Contents/Info.plist") at $TARGET."
[ -d "$BACKUP_DIR/$NAME" ] && echo "The previous app is in $BACKUP_DIR."
if [ "$reopen" = 1 ]; then open "$TARGET"; fi
