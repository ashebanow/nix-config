#!/usr/bin/env bash
# cache-ci.sh — build this repo's from-source packages for the current system
# and push them to the cattivi-public Cachix cache (BOX-387).
#
# Usage: scripts/cache-ci.sh
#
# Run by .github/workflows/cache.yml on every push to main, once on Linux and
# once on Apple Silicon macOS. Unlike scripts/cache-push.sh (the manual, never-
# failing fallback that pushes only what a host already has), this one builds,
# and any failure fails the job: CI is where a broken push should be seen.
#
# The package list and per-host package sets come from the flake
# (legacyPackages.<system>.cachePush, modules/infra/cache-packages.nix). A path
# the cache already holds is neither built nor pushed, so a push to main that
# changes no package costs one evaluation.
#
# Without CACHIX_AUTH_TOKEN it builds but does not push, which is how to try it
# locally; in CI (CI set) a missing token fails the job instead.
set -euo pipefail

CACHE=cattivi-public
flake="$(cd "$(dirname "$0")/.." && pwd)"
system="$(nix eval --impure --raw --expr builtins.currentSystem)"

# Hosts that share a derivation share its path, so each is built once. Plain
# arrays only: macOS runs this with bash 3.2.
# "<store path>\t<host>.<package>" lines, one per distinct path (listToAttrs
# keyed by path drops the duplicates). Captured first, not piped into the loop:
# a failed eval must fail the job, not read as "nothing to build".
entries="$(
  nix eval --raw "$flake#legacyPackages.$system.cachePush" --apply '
    hosts:
    let
      byOut = builtins.listToAttrs (builtins.concatLists (builtins.attrValues (builtins.mapAttrs
        (h: ps: builtins.attrValues (builtins.mapAttrs (n: p: { name = builtins.unsafeDiscardStringContext p.outPath; value = "${h}.${n}"; }) ps))
        hosts)));
    in
    builtins.concatStringsSep "\n" (builtins.attrValues (builtins.mapAttrs (out: attr: "${out}\t${attr}") byOut))'
)"

todo=()
while IFS=$'\t' read -r out attr; do
  if nix path-info --store "https://$CACHE.cachix.org" "$out" >/dev/null 2>&1; then
    echo "cache-ci: $(basename "$out") already in $CACHE"
  else
    todo+=("$flake#legacyPackages.$system.cachePush.$attr")
  fi
done <<<"$entries"

((${#todo[@]})) || { echo "cache-ci: nothing to build for $system"; exit 0; }

echo "cache-ci: building ${#todo[@]} package(s) for $system"
paths="$(nix build --no-link --print-out-paths "${todo[@]}")"
built=()
while read -r path; do built+=("$path"); done <<<"$paths"

if [[ -z "${CACHIX_AUTH_TOKEN:-}" ]]; then
  # In CI (GitHub sets CI=true) a missing token is a misconfiguration, not a
  # dry run: fail where it will be seen.
  if [[ -n "${CI:-}" ]]; then
    echo "cache-ci: CACHIX_AUTH_TOKEN is not set; add it as an Actions secret" >&2
    exit 1
  fi
  echo "cache-ci: no CACHIX_AUTH_TOKEN; built but not pushed:"
  printf '  %s\n' "${built[@]}"
  exit 0
fi

echo "cache-ci: pushing ${#built[@]} path(s) to $CACHE"
cachix push "$CACHE" "${built[@]}"
