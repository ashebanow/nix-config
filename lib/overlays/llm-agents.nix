# llm-agents — AI coding agents from numtide/llm-agents.nix, under the
# attribute names the rest of this config already uses.
#
# Why this exists: these CLIs ship several releases a week, and a nixpkgs bump
# is a weekly-at-best event that drags every other package with it. llm-agents
# rebuilds them daily and pushes them to cache.numtide.com, so pulling them
# from its `packages` output keeps them current without moving our nixpkgs pin
# and without compiling anything locally.
#
# `packages`, not `overlays.shared-nixpkgs`: the shared overlay rebuilds each
# tool against OUR nixpkgs, which misses the cache unless the two pins happen
# to match. The packages here are built against llm-agents' own nixpkgs, which
# is exactly what its CI cached.
#
# Provides:
#   * claude-code-unwrapped — consumed by lib/overlays/claude-code.nix, which
#     wraps it in the `claude update` shim and provides `claude-code`.
#   * opencode
#   * pi-coding-agent — llm-agents names it `pi`; the nixpkgs name is kept so
#     cli-ai-tools.nix and the dev shell are unchanged. Its build is a
#     Bun-compiled binary, so extensions load under Bun rather than a Node
#     runtime; pi shells out to whatever `npm` is on PATH to install them
#     (modules/features/cli-build-essentials.nix provides one globally).
#
# Applied to:
#   * every NixOS host's package set (modules/infra/nixos-builder.nix)
#   * every Darwin workstation's package set (modules/infra/darwin-builder.nix)
#   * this repo's dev shell package set (modules/infra/devshell.nix)
#
# Bumping: `just update-llm-agents`, which moves every tool here at once.
# `claude update` and `pi update` cannot help — the binaries live in the
# read-only store.
#
# NOT self-terminating: this is about cadence, not about a gap nixpkgs will
# close.
{ llm-agents }:
final: _prev:
let
  pkgs = llm-agents.packages.${final.stdenv.hostPlatform.system};
in
{
  claude-code-unwrapped = pkgs.claude-code;
  inherit (pkgs) opencode;
  pi-coding-agent = pkgs.pi;
}
