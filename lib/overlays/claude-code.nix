# claude-code — numtide's llm-agents build, shimmed so that `claude update`
# explains itself instead of appearing to succeed.
#
# ## Where the binary comes from
#
# lib/overlays/llm-agents.nix provides `claude-code-unwrapped` from
# numtide/llm-agents.nix, which repackages Anthropic's latest-channel release
# daily (with the auto-updater disabled) and caches it at cache.numtide.com.
# That replaced a hand-maintained copy of Anthropic's release manifest fed to
# nixpkgs' recipe; the cadence argument is the same — the CLI ships several
# releases a week, and chasing it by moving the nixpkgs pin would rebuild every
# host closure to advance one tool.
#
# ## Why the shim
#
# `claude update` cannot replace a store path, but it does not fail either — it
# installs a *second*, native copy under ~/.local/share/claude/versions/ and
# repoints ~/.local/bin/claude at it. Upstream does print "Not replacing
# <path>: it was not created by the native installer ... so this update will
# not overwrite it", but that notice is easy to miss, and the result is two
# installs many releases apart, sharing ~/.claude state, with PATH order
# silently deciding which one runs. That is exactly how this config once ended
# up running 2.1.272 while ~/.local/bin/claude pointed at 2.1.296.
#
# So `claude` here is a shim over `claude-code-unwrapped` (the same
# shim-over-unwrapped shape lib/overlays/linear-cli.nix uses) that intercepts
# `update` / `upgrade`, points at the just recipe, and exits non-zero so no
# script mistakes it for a successful upgrade. Everything else is exec'd
# straight through, so there is one extra process and no behaviour change.
#
# `install` is deliberately NOT intercepted: it is the documented escape hatch
# ("claude install stable|latest|<version>"), it is never hit by accident, and
# leaving it alone means there is still a way to get a native build without
# editing Nix. It does recreate the two-install situation above, which is why
# the shim's message names it.
#
# ## Applied to
#
# Every host that installs claude-code, which is the three with
# `my.cliAiTools = true` — the Darwin workstations bergamot and miraclemax
# (modules/infra/darwin-builder.nix) and the NixOS desktop yuzu
# (modules/infra/nixos-builder.nix) — plus the dev shell. lumquat leaves
# cliAiTools off and never carries it.
#
# Needs lib/overlays/llm-agents.nix in the same overlay list: that is what
# defines `claude-code-unwrapped` (read through `final`, so order is free).
final: _prev:
let
  unwrapped = final.claude-code-unwrapped;
in
{
  claude-code =
    final.runCommand "claude-code-${unwrapped.version}"
      {
        inherit (unwrapped) version;
        meta = unwrapped.meta // {
          mainProgram = "claude";
        };
        passthru = { inherit unwrapped; };
      }
      ''
        mkdir -p "$out/bin"
        cat > "$out/bin/claude" <<'SHIM'
        #!${final.runtimeShell}
        if [ "$#" -gt 0 ]; then
          case "$1" in
            update | upgrade)
              echo "claude-code here is managed by Nix, so 'claude $1' cannot replace it:" >&2
              echo "the binary lives in the read-only store. Running it anyway would install a" >&2
              echo "second, native copy under ~/.local/share/claude/versions/ that this one" >&2
              echo "would then shadow on PATH." >&2
              echo >&2
              echo "To upgrade, in your nix-config checkout:" >&2
              echo >&2
              echo "    just update-llm-agents && just switch" >&2
              echo >&2
              echo "That bumps the llm-agents flake input (numtide's daily build) and" >&2
              echo "rebuilds." >&2
              echo >&2
              echo "If you really do want a separate native install, 'claude install' is not" >&2
              echo "intercepted — but it is what creates the two-install confusion above." >&2
              exit 1
              ;;
          esac
        fi
        exec ${unwrapped}/bin/claude "$@"
        SHIM
        chmod +x "$out/bin/claude"
      '';
}
