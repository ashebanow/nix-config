#!/bin/bash
# Install Drop Down from its vendor DMG, once (see dropdown.nix).
#
# Usage: dropdown-install.sh URL APPS_DIR APP OWNER
#
# Exit 0 and do nothing when APP is already in APPS_DIR: from then on the
# app's own updater owns it, and replacing it here would undo its updates.
# Exit 0 with a warning when the download fails, so an offline switch still
# succeeds and the next one retries. Exit non-zero on a real failure.
set -euo pipefail

url=$1
apps=$2
app=$3
owner=$4
dest="$apps/$app"

if [ -e "$dest" ]; then
  exit 0
fi

# Work beside the destination so the final mv is a rename on the same
# volume, and a failed install never leaves a half-written app behind.
tmp=$(mktemp -d "$apps/.dropdown.XXXXXX")
mnt="$tmp/mnt"
cleanup() {
  if [ -d "$mnt" ]; then hdiutil detach -quiet -force "$mnt" || true; fi
  rm -rf "$tmp"
}
trap cleanup EXIT

if ! curl -fsSL --retry 3 -o "$tmp/image.dmg" "$url"; then
  printf >&2 'warning: Drop Down not installed: could not download %s. Switch again later.\n' "$url"
  exit 0
fi

mkdir "$mnt"
hdiutil attach -quiet -nobrowse -noautoopen -readonly -mountpoint "$mnt" "$tmp/image.dmg"

if [ ! -d "$mnt/$app" ]; then
  printf >&2 'error: %s has no %s at its top level\n' "$url" "$app"
  exit 1
fi

# The download is not pinned by hash (the app updates itself, so a hash
# would only go stale), so trust comes from Apple: a valid signature and a
# Gatekeeper pass, which needs the vendor's notarisation.
codesign --verify --deep --strict "$mnt/$app"
spctl --assess --type execute "$mnt/$app"

# ditto keeps the extended attributes and resource forks a signed bundle needs.
ditto "$mnt/$app" "$tmp/$app"
# Owned by the user, so the updater can replace it without an admin prompt.
chown -R "$owner:staff" "$tmp/$app"
mv "$tmp/$app" "$dest"
printf >&2 'installed %s from %s\n' "$dest" "$url"
