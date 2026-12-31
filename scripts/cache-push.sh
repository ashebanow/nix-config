#!/usr/bin/env bash
# cache-push.sh — push this host's locally built packages to the cattivi-public
# Cachix cache (BOX-387, spec BOX-385).
#
# Usage: scripts/cache-push.sh [<host>]      (default: this machine's hostname)
#        just cache-push [<host>]
#
# The manual fallback. CI pushes these packages on every push to main
# (.github/workflows/cache.yml, scripts/cache-ci.sh); run this when a host has
# built one CI has not, such as from an unmerged branch. It never fails: every
# problem is a warning naming the cache, and the exit status is 0.
#
# What is pushed: the host's packages in the flake's cache list
# (legacyPackages.<system>.cachePush.<host>, modules/infra/cache-packages.nix,
# which says what is on it and why).
#
# Works on NixOS and nix-darwin hosts alike. A package is pushed only if its
# output is already in the local store — the script never builds anything, so
# a host that does not install a package skips it. Cachix itself skips paths
# the cache already holds, so a run that changed nothing uploads nothing.
#
# Token, first found wins:
#   1. CACHIX_AUTH_TOKEN in the environment.
#   2. /run/secrets/cachix-auth-token: the NixOS hosts, written by
#      host-secrets-populate from the `dev` secretspec scope (operator-readable,
#      like linear-api-key — the operator-tool pattern, docs/adr/0001).
#   3. cachix's own config (~/.config/cachix/cachix.dhall, from
#      `cachix authtoken`): the Macs, which have no /run/secrets. cachix reads it
#      itself; this script never opens it.
# With none of them the push fails, and that failure is the warning. Signing is
# server-side; no local signing key is used.
set -uo pipefail

CACHE=cattivi-public
TOKEN_FILE=/run/secrets/cachix-auth-token

host="${1:-$(hostname -s)}"
flake="$(cd "$(dirname "$0")/.." && pwd)"

warn() { echo "cache-push: warning: $* — $CACHE not updated" >&2; exit 0; }

command -v cachix >/dev/null || warn "cachix is not on PATH"

if [[ -z "${CACHIX_AUTH_TOKEN:-}" && -r "$TOKEN_FILE" ]]; then
  CACHIX_AUTH_TOKEN="$(<"$TOKEN_FILE")"
  export CACHIX_AUTH_TOKEN
fi

system="$(nix eval --impure --raw --expr builtins.currentSystem)"
# "<package>\t<store path>" lines, printed by nix itself (no jq on the NixOS hosts).
entries="$(nix eval --raw "$flake#legacyPackages.$system.cachePush.$host" \
  --apply 'ps: builtins.concatStringsSep "\n" (builtins.attrValues (builtins.mapAttrs (n: p: "${n}\t${p.outPath}") ps))' 2>/dev/null)" ||
  warn "$host has no package set in legacyPackages.$system.cachePush"

paths=()
while IFS=$'\t' read -r pkg out; do
  [[ -n "$pkg" ]] || continue
  if nix path-info "$out" >/dev/null 2>&1; then
    paths+=("$out")
  else
    echo "cache-push: $pkg not built on this host — skipped"
  fi
done <<<"$entries"

((${#paths[@]})) || { echo "cache-push: nothing to push"; exit 0; }

echo "cache-push: pushing ${#paths[@]} path(s) to $CACHE"
# cachix prints a Haskell backtrace on failure; keep it out of the switch's
# output and point at it instead.
log="$(mktemp -t cache-push.XXXXXX.log)"
if cachix push "$CACHE" "${paths[@]}" 2>"$log"; then
  rm -f "$log"
else
  [[ -n "${CACHIX_AUTH_TOKEN:-}" ]] ||
    echo "cache-push: no CACHIX_AUTH_TOKEN or $TOKEN_FILE; on a Mac, run \`cachix authtoken\` once" >&2
  warn "cachix push failed (details: $log)"
fi
