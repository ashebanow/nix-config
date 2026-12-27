# Dev shell for developing *this* repo.
#
# Scope rule: this shell carries only what a project-specific shell should —
# Nix-language tooling for editing this flake, plus the packages whose overlays
# exist because nixpkgs is behind (pi, claude-code) or has no package
# (linear-cli, from its upstream flake).
#
# Everything genuinely project-agnostic now lives in Home Manager feature
# modules instead, because a dev shell made those tools reachable only from
# this directory: git, gh, ghgrab, github-cli, lazygit, worktrunk, linear-cli
# (modules/features/cli-vcs-tools.nix); claude-code and pi
# (modules/features/cli-ai-tools.nix); jq, dig, curl, fzf, ripgrep, fd, eza, bat
# (modules/features/cli-tools.nix + cli-productivity-tools.nix); bws and
# secretspec (modules/features/cli-security-tools.nix); uv, direnv, gcc, llvm,
# mcp-nixos (modules/features/cli-build-essentials.nix).
#
# Deliberately still project-local, and why:
#   * nil / nixd          — LSPs for the Nix language, useless in a repo with
#                           no .nix files, and each needs per-project nixd
#                           config to resolve the right nixpkgs.
#   * nixfmt / nixfmt-tree — the Nix formatter. Also the flake `formatter`
#                           output, so `nix fmt` works without them on PATH.
#   * home-manager        — used to build this flake's HM output, nothing else.
#   * nodejs              — a pinned Node version globally shadows a project's
#                           own node. pi shells out to the `npm` on PATH for
#                           extension installs, and cli-build-essentials.nix
#                           provides one globally, so this is belt-and-braces
#                           for a host with that flag off, not a general need.
#
{ inputs, ... }:
{
  perSystem =
    {
      pkgs,
      system,
      ...
    }:
    let
      # claude-code is unfree, so the shell's package set needs allowUnfree.
      # `perSystem`'s `pkgs` does not carry it, and the host-side feature module
      # satisfies the same requirement through nixpkgs.config.allowUnfree.
      unfreePkgs = import pkgs.path {
        inherit system;
        config.allowUnfree = true;
      };

      # pi and claude-code run ahead of nixpkgs, and linear-cli is not in it;
      # the overlays are shared with the host builders
      # (modules/infra/*-builder.nix) so the shell and the host cannot disagree
      # about which build a name means. Before, the shell built its own copies here and a stale shell
      # could silently shadow the pinned binaries the host installs.
      #
      # Extend `unfreePkgs` rather than `pkgs`, because that is where the
      # allowUnfree config lives — these overlays only define attributes, so
      # they compose onto either without loss.
      devPkgs = unfreePkgs.extend (
        pkgs.lib.composeManyExtensions [
          (import ../../lib/overlays/llm-agents.nix { inherit (inputs) llm-agents; })
          (import ../../lib/overlays/claude-code.nix)
          (import ../../lib/overlays/linear-cli.nix { inherit (inputs) linear-cli; })
          # Composed so `immurok` evaluates in this package set too (BOX-386);
          # not installed in the shell. Linux-only: on the Macs it evaluates
          # but is not buildable, and its PAM half is skipped.
          (import ../../lib/overlays/immurok.nix)
        ]
      );
    in
    {
      # Standard flake formatter output (`nix fmt`) using `nixfmt-tree`, which
      # wraps `treefmt` + `nixfmt` and walks git-tracked `*.nix` files rather than
      # passing `.` to `nixfmt` (avoiding both the directory-arg deprecation
      # warning and `./result` symlink traversal into root-owned store paths).
      formatter = pkgs.nixfmt-tree;

      devShells.default = pkgs.mkShell {
        name = "lumquat-dev";

        shellHook = ''
          # Marks the nix develop subshell for the dotfiles prompt marker
          # (bashrc.d/020-prompt.sh shows "(nix-dev)"). BOX-129 ride-along.
          export IS_NIX_DEVELOP=1

          # pi runs its package manager (npm install + git clone of every
          # entry in .pi/settings.json) on *every* launch, so a flaky network
          # or a broken upstream extension bricks startup. Default it to
          # offline — extensions in .pi/npm/ keep working. To (re)sync them,
          # e.g. on a fresh clone: `PI_OFFLINE= pi` once.
          #
          # It also suppresses pi's own version check, so `pi update`'s
          # SELF-update half fails with "Could not determine latest pi
          # version." — that message is this variable, not a network or
          # permissions problem. (In 1.5.0 the check is additionally gated on
          # PI_CODING_AGENT being set, so a bare shell shows the same message
          # even online.) `pi update` is not how pi moves here anyway: this
          # shell's pi comes from the llm-agents overlay below and lives in the
          # read-only store, so it updates with `just update-llm-agents` — which
          # bumps only the llm-agents input — never in place.
          #
          # Extensions are a separate path and do work offline: `pi update
          # --extensions` re-resolves .pi/npm/ from the local lockfile without
          # the release check. Use it (with PI_OFFLINE as-is) to bump
          # extension pins; `pi update --all` would drag in the blocked
          # self-update half and fail.
          export PI_OFFLINE="''${PI_OFFLINE:-1}"

          # Git signing key in a dev shell (BOX-472 follow-on). Every host
          # populates /run/secrets/git-signing-key at boot from the
          # `developer` scope (modules/features/secrets.nix), so the key is
          # already on disk here — nothing to fetch. A desktop loads it into
          # the gcr agent at login via git-ssh-signing-key.service; a headless
          # host has no such unit and no agent holding it, so a commit made
          # from a dev shell on a server would fail to sign without this.
          #
          # ssh-add is idempotent: it is a no-op when the agent already holds
          # the key (desktop, or a second dev shell), and it quietly skips
          # when there is no agent socket at all. A dev shell opened on a host
          # you are not committing from is normal, so it must not fail.
          if [[ -f /run/secrets/git-signing-key ]]; then
            if [[ -z "''${SSH_AUTH_SOCK:-}" && -S "/run/user/$UID/gcr/.ssh" ]]; then
              export SSH_AUTH_SOCK="/run/user/$UID/gcr/.ssh"
            fi
            if [[ -n "''${SSH_AUTH_SOCK:-}" ]]; then
              ssh-add -q /run/secrets/git-signing-key 2>/dev/null || true
            fi
          fi
        '';

        packages = with devPkgs; [
          github-cli
          jq
          # ssh-add, for the signing-key load in the shellHook above. Not
          # otherwise needed in the shell; the hosts get openssh from base.
          openssh
          # The servers have no `just` of their own; recipes such as
          # install-host run there as `nix develop -c just …`.
          just
          # Dev tools the hosts install too
          # (feature modules); they stay in the shell so a shell session works
          # on a host where the relevant feature flag is off. All but worktrunk
          # come from the overlays above.
          claude-code
          linear-cli
          pi-coding-agent
          worktrunk
          # Nix-language tooling — see the scope rule at the top of this file.
          home-manager
          nil
          nixd
          nixfmt
          nixfmt-tree
          # pi shells out to the `npm` on PATH for extension installs; keep one
          # in the shell so a host without cli-build-essentials can't hit
          # `spawn npm ENOENT`. Same major as cli-build-essentials.nix.
          nodejs_26

          # python3 is what `nix-config-utf8-guard` (a dotfiles script, run by
          # `just switch`/`build`/`test` before nh) shells out to. It is NOT in
          # the host profiles — lumquat is deliberately minimal, and yuzu's
          # Home Manager profile carries no interpreter — so before this the
          # guard exited with "python3: command not found" inside the very
          # devshell that runs the switch, i.e. it failed open in the situation
          # it exists to catch. The script also resolves a fallback interpreter
          # itself, but the devshell is where the recipe runs, so this is the
          # dependency's proper home rather than a workaround.
          python3
        ];
      };
    };
}
