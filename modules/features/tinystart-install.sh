#!/bin/bash
# Install TinyStart.app from a local zip, once (see tinystart.nix).
#
# Usage: tinystart-install.sh ZIP APPS_DIR OWNER
#
# Exit 0 and do nothing when the app is already present: from then on the
# app's own Sparkle updater owns it, and replacing it here would undo those
# updates. Exit 0 with a warning when the zip is missing, which is normal on
# a new Mac before Resilio has synced. Exit non-zero on a real failure.
set -euo pipefail

zip=$1
apps=$2
owner=$3
app=TinyStart.app
dest="$apps/$app"

if [ -e "$dest" ]; then
  exit 0
fi

if [ ! -f "$zip" ]; then
  printf >&2 'warning: TinyStart not installed: %s not found. Sync it and switch again.\n' "$zip"
  exit 0
fi

# Extract beside the destination so the final mv is a rename on the same
# volume, and a failed extraction never leaves a half-written app behind.
tmp=$(mktemp -d "$apps/.tinystart.XXXXXX")
trap 'rm -rf "$tmp"' EXIT

# ditto, not unzip: it keeps the extended attributes and resource forks a
# signed app bundle needs.
ditto -x -k "$zip" "$tmp"

if [ ! -d "$tmp/$app" ]; then
  printf >&2 'error: %s has no %s at its top level\n' "$zip" "$app"
  exit 1
fi

# Owned by the user, so Sparkle can replace it without an admin prompt.
chown -R "$owner:staff" "$tmp/$app"
mv "$tmp/$app" "$dest"
printf >&2 'installed %s from %s\n' "$dest" "$zip"
