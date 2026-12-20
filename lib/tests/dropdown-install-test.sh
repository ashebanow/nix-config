#!/usr/bin/env bash
# Behaviour test for modules/features/dropdown-install.sh.
#
# Run: bash lib/tests/dropdown-install-test.sh
#
# Runs on Linux or macOS: curl, hdiutil, codesign, spctl, ditto and chown are
# replaced by fakes on PATH, so no network, root or real /Applications.
# The fake "DMG" is a directory tree copied to the mount point on attach.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/../../modules/features/dropdown-install.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
app="Drop Down.app"

mkdir -p "$work/bin"
# curl ... -o OUT URL: URL is a local directory standing in for the DMG;
# "missing" fails like a network error.
cat > "$work/bin/curl" <<'FAKE'
#!/usr/bin/env bash
out= ; url=
while [ $# -gt 0 ]; do
  case $1 in -o) out=$2; shift 2 ;; -*) shift ;; *) url=$1; shift ;; esac
done
[ -d "$url" ] || exit 22
mkdir -p "$out" && cp -R "$url/." "$out/"
FAKE
cat > "$work/bin/hdiutil" <<'FAKE'
#!/usr/bin/env bash
case $1 in
  attach) mnt= ; while [ $# -gt 1 ]; do [ "$1" = -mountpoint ] && mnt=$2; shift; done
          cp -R "$1/." "$mnt/"; echo "attach" >> "$LOG" ;;
  detach) echo "detach" >> "$LOG" ;;
esac
FAKE
# codesign/spctl fail when the bundle carries an UNSIGNED marker.
cat > "$work/bin/codesign" <<'FAKE'
#!/usr/bin/env bash
for a; do :; done; [ ! -e "$a/UNSIGNED" ]
FAKE
cat > "$work/bin/spctl" <<'FAKE'
#!/usr/bin/env bash
for a; do :; done; [ ! -e "$a/UNSIGNED" ]
FAKE
cat > "$work/bin/ditto" <<'FAKE'
#!/usr/bin/env bash
cp -R "$1" "$2"
FAKE
cat > "$work/bin/chown" <<'FAKE'
#!/usr/bin/env bash
echo "chown $*" >> "$LOG"
FAKE
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" LOG="$work/log"

make_dmg() { # make_dmg DIR APPNAME [UNSIGNED]
  mkdir -p "$1/$2/Contents"
  echo v1 > "$1/$2/Contents/Info.plist"
  if [ -n "${3:-}" ]; then touch "$1/$2/UNSIGNED"; fi
}
make_dmg "$work/good" "$app"
make_dmg "$work/wrong" "Other.app"
make_dmg "$work/unsigned" "$app" yes

fails=0
check() { # check DESC CONDITION...
  local desc=$1; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; fails=$((fails + 1)); fi
}
fresh() { rm -rf "$work/apps" "$LOG"; mkdir -p "$work/apps"; touch "$LOG"; }
leftovers() { [ -z "$(find "$work/apps" -maxdepth 1 -name '.dropdown.*')" ]; }
run() { # run URL -> sets rc, err
  if err=$(bash "$script" "$1" "$work/apps" "$app" alice 2>&1); then rc=0; else rc=$?; fi
}

# 1. Missing app: downloads, installs, chowns, detaches, cleans up.
fresh; run "$work/good"
check "exits 0"                     test "$rc" -eq 0
check "installs the app"            test -f "$work/apps/$app/Contents/Info.plist"
check "chowns it to the user"       grep -q "^chown -R alice:staff .*$app\$" "$LOG"
check "detaches the image"          grep -q '^detach$' "$LOG"
check "leaves no temp dir"          leftovers

# 2. App already present: untouched, nothing downloaded or mounted.
echo updated-by-app > "$work/apps/$app/Contents/Info.plist"
: > "$LOG"; run "$work/good"
check "keeps an installed app"      grep -q updated-by-app "$work/apps/$app/Contents/Info.plist"
check "does not mount when present" test ! -s "$LOG"

# 3. Download fails: warns, succeeds, installs nothing.
fresh; run "$work/missing"
check "failed download exits 0"     test "$rc" -eq 0
check "failed download warns"       grep -q 'could not download' <<<"$err"
check "failed download installs nothing" test ! -e "$work/apps/$app"
check "failed download leaves no temp dir" leftovers

# 4. Image without the app: fails, installs nothing, detaches, cleans up.
fresh; run "$work/wrong"
check "wrong image exits non-zero"  test "$rc" -ne 0
check "wrong image installs nothing" test ! -e "$work/apps/$app"
check "wrong image detaches"        grep -q '^detach$' "$LOG"
check "wrong image leaves no temp dir" leftovers

# 5. Signature check fails: refuses to install.
fresh; run "$work/unsigned"
check "unsigned exits non-zero"     test "$rc" -ne 0
check "unsigned installs nothing"   test ! -e "$work/apps/$app"
check "unsigned leaves no temp dir" leftovers

[ "$fails" -eq 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo "all checks passed"
