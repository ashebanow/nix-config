# linear-cli — the `linear` CLI for Linear.app, from upstream's own flake, plus
# our API-key shim. Replaces the Linear MCP server in every agent surface
# (BOX-176): an MCP tool manifest costs ~15K tokens of context per session,
# a CLI on PATH costs nothing until it is called.
#
# Why this exists: only for the shim. The package itself is the `linear-cli`
# flake input (github:schpet/linear-cli, `stable` branch), so there is no
# version or hash here and `nix flake update` moves it. nixpkgs has no package
# for the CLI; `pkgs.linear` is the desktop app, which is why this uses the
# flake's `packages` output and not its overlay (that one redefines `linear`).
#
# The shim: when LINEAR_API_KEY is not already set and
# /run/secrets/linear-api-key is readable, export the key for the child process
# only. That file is how lumquat delivers the key (secretspec `dev` scope,
# populated by host-secrets-populate into tmpfs — BOX-179, docs/adr/0001); on
# the Darwin workstations the key is already in the environment from chezmoi's
# secrets.sh, and the shim does nothing.
#
# Applied to every host's package set (modules/infra/*-builder.nix; installed
# by modules/features/cli-vcs-tools.nix) and to this repo's dev shell
# (modules/infra/devshell.nix).
{ linear-cli }:
final: _prev:
let
  unwrapped = linear-cli.packages.${final.stdenv.hostPlatform.system}.linear;
in
{
  linear-cli =
    final.runCommand "linear-cli-${unwrapped.version}"
      {
        inherit (unwrapped) version meta;
        passthru = { inherit unwrapped; };
      }
      ''
        mkdir -p "$out/bin"
        cat > "$out/bin/linear" <<'SHIM'
        #!${final.runtimeShell}
        # Environment always wins — see lib/overlays/linear-cli.nix.
        if [ -z "''${LINEAR_API_KEY:-}" ] && [ -r /run/secrets/linear-api-key ]; then
          LINEAR_API_KEY=$(cat /run/secrets/linear-api-key)
          export LINEAR_API_KEY
        fi
        exec ${unwrapped}/bin/linear "$@"
        SHIM
        chmod +x "$out/bin/linear"
      '';
}
