#!/usr/bin/env bash
# cache-push.sh — push this host's locally built packages to the cattivi-public
# Cachix cache (BOX-387, spec BOX-385).
#
# Usage: scripts/cache-push.sh [<host>]      (default: this machine's hostname)
#        just cache-push [<host>]
#
# Run by hand for now. It is meant to run at the tail of `just switch`, but
# that call lives in the global ~/.justfile (chezmoi, home/dot_justfile.tmpl)
# and is not wired yet (BOX-387). It never fails: every problem is a warning
# naming the cache, and the exit status is 0, so a switch will never fail
# because a cache is unreachable or a token is missing.
#
# What is pushed: the packages this repo builds from source through its own
# overlays, which no public cache holds — rebuilding them is the cost a cache
# exists to remove. Today that is:
#
#   immurok     lib/overlays/immurok.nix — a ~200-crate Rust workspace + C PAM module
#   linear-cli  lib/overlays/linear-cli.nix — upstream's flake, which has no cache
#   ncro        lib/overlays/ncro.nix — the binary-cache proxy, upstream's flake, no cache
#
# Add an attribute to PACKAGES when another overlay starts compiling. Binary
# repackagings (bws, rex-patched) are not worth a cache entry.
#
# Works on NixOS and nix-darwin hosts alike. A package is pushed only if its
# output is already in the local store — the script never builds anything, so
# a host that does not install a package skips it. Cachix itself skips paths
# the cache already holds, so a switch that changed nothing uploads nothing.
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
PACKAGES=(immurok linear-cli ncro)
TOKEN_FILE=/run/secrets/cachix-auth-token

host="${1:-$(hostname -s)}"
flake="$(cd "$(dirname "$0")/.." && pwd)"

warn() { echo "cache-push: warning: $* — $CACHE not updated" >&2; exit 0; }

command -v cachix >/dev/null || warn "cachix is not on PATH"

if [[ -z "${CACHIX_AUTH_TOKEN:-}" && -r "$TOKEN_FILE" ]]; then
  CACHIX_AUTH_TOKEN="$(<"$TOKEN_FILE")"
  export CACHIX_AUTH_TOKEN
fi

paths=()
for pkg in "${PACKAGES[@]}"; do
  # The host's own package set, NixOS or nix-darwin: a Mac's build of a package
  # is an aarch64-darwin one no other host can produce for it.
  out=""
  for kind in nixosConfigurations darwinConfigurations; do
    out="$(nix eval --raw "$flake#$kind.$host.pkgs.$pkg.outPath" 2>/dev/null)" && break
    out=""
  done
  [[ -n "$out" ]] || {
    echo "cache-push: $pkg does not evaluate for $host — skipped"
    continue
  }
  if nix path-info "$out" >/dev/null 2>&1; then
    paths+=("$out")
  else
    echo "cache-push: $pkg not built on this host — skipped"
  fi
done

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
