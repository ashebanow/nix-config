#!/usr/bin/env bash
# Behaviour test for modules/features/tinystart-install.sh.
#
# Run: bash lib/tests/tinystart-install-test.sh
#
# Runs on Linux or macOS: `ditto` and `chown` are replaced by fakes on PATH,
# so no root and no real /Applications are needed.
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
script="$here/../../modules/features/tinystart-install.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Fakes: ditto -x -k ZIP DIR -> python's zipfile; chown -> record the call.
mkdir -p "$work/bin"
cat > "$work/bin/ditto" <<'FAKE'
#!/usr/bin/env bash
[ "$1 $2" = "-x -k" ] || { echo "fake ditto: unexpected args $*" >&2; exit 2; }
python3 -c 'import sys, zipfile; zipfile.ZipFile(sys.argv[1]).extractall(sys.argv[2])' "$3" "$4"
FAKE
cat > "$work/bin/chown" <<'FAKE'
#!/usr/bin/env bash
echo "$*" >> "$CHOWN_LOG"
FAKE
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" CHOWN_LOG="$work/chown.log"

# A zip shaped like the real one: TinyStart.app at the top level.
make_zip() { # make_zip ZIP TOPDIR
  local src="$work/src.$RANDOM"
  mkdir -p "$src/$2/Contents"
  echo v1 > "$src/$2/Contents/Info.plist"
  python3 - "$1" "$src" <<'PY'
import os, sys, zipfile
out, root = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(out, "w") as z:
    for d, _, fs in os.walk(root):
        for f in fs:
            p = os.path.join(d, f)
            z.write(p, os.path.relpath(p, root))
PY
}
make_zip "$work/good.zip" TinyStart.app
make_zip "$work/wrong.zip" Other.app

fails=0
check() { # check DESC CONDITION...
  local desc=$1; shift
  if "$@"; then echo "ok   $desc"; else echo "FAIL $desc"; fails=$((fails + 1)); fi
}
fresh() { rm -rf "$work/apps" "$CHOWN_LOG"; mkdir -p "$work/apps"; }
leftovers() { [ -z "$(find "$work/apps" -maxdepth 1 -name '.tinystart.*')" ]; }

# 1. Missing app + zip present: installs, owned by the user, no temp dir left.
fresh
bash "$script" "$work/good.zip" "$work/apps" alice 2>/dev/null
check "installs the app"            test -f "$work/apps/TinyStart.app/Contents/Info.plist"
check "chowns it to the user"       grep -q '^-R alice:staff .*TinyStart.app$' "$CHOWN_LOG"
check "leaves no temp dir"          leftovers

# 2. App already present: untouched, even if the zip differs (Sparkle owns it).
echo updated-by-sparkle > "$work/apps/TinyStart.app/Contents/Info.plist"
rm -f "$CHOWN_LOG"
bash "$script" "$work/good.zip" "$work/apps" alice 2>/dev/null
check "keeps an installed app"      grep -q updated-by-sparkle "$work/apps/TinyStart.app/Contents/Info.plist"
check "no chown when present"       test ! -e "$CHOWN_LOG"

# 3. Zip missing: warns, succeeds, installs nothing.
fresh
if err=$(bash "$script" "$work/missing.zip" "$work/apps" alice 2>&1); then rc=0; else rc=$?; fi
check "missing zip exits 0"         test "$rc" -eq 0
check "missing zip warns"           grep -q 'not found' <<<"$err"
check "missing zip installs nothing" test ! -e "$work/apps/TinyStart.app"

# 4. Zip without TinyStart.app: fails, installs nothing, cleans up.
fresh
if bash "$script" "$work/wrong.zip" "$work/apps" alice 2>/dev/null; then rc=0; else rc=$?; fi
check "wrong zip exits non-zero"    test "$rc" -ne 0
check "wrong zip installs nothing"  test ! -e "$work/apps/TinyStart.app"
check "wrong zip leaves no temp dir" leftovers

[ "$fails" -eq 0 ] || { echo "$fails check(s) failed"; exit 1; }
echo "all checks passed"
