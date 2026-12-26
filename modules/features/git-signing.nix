# Git commit signing — loads the operator's ssh signing key into an agent at
# login, on desktop hosts only.
#
# Why this exists: `~/.config/git/config` (dotfiles) sets commit.gpgsign = true,
# gpg.format = ssh and user.signingkey to the operator's ssh-ed25519 public key,
# with gpg.ssh.allowedSignersFile pointing at ~/.ssh/allowed_signers. Signing
# needs that private key in an ssh-agent, and nothing put it there: the dotfiles
# deliberately dropped the per-shell BWS key loader (~/.config/shell/secrets.sh,
# "Do not re-add a loader here"), and gcr-ssh-agent starts with zero identities.
# Every signed commit therefore died with `Couldn't find key in agent?`.
#
# Two delivery paths:
#
#   1. The GNOME keyring (gcr-ssh-agent), the desktop's own agent. Once the key
#      is in the keyring, its unlock at login hands the agent every stored key,
#      and no file or BWS round-trip is needed afterwards. That is the intended
#      steady state, and what the "Store git signing key in the keyring"
#      launcher below sets up (one unlock prompt, then it is permanent).
#   2. git-ssh-signing-key.service, a fallback below: pull the key from the
#      `developer` secretspec scope (host-secrets-populate writes it to
#      /run/secrets/git-signing-key, 0400, operator-owned) and `ssh-add` it into
#      whatever agent SSH_AUTH_SOCK names. It runs on every login and is a no-op
#      once the agent already holds the key, so with path 1 in place it costs
#      nothing — but it covers re-login after a keyring reset, a session whose
#      agent was not the keyring's, and a rotated key (restart
#      host-secrets-populate, then the next login picks it up).
#
# Desktop only (my.desktop): the key file is populated on every host now
# (modules/features/secrets.nix, `developer` scope), but this unit — which
# loads it into the session agent at login — only makes sense where a login
# session exists. A headless host has no gcr agent to load into; the dev
# shell loads the same file when a commit is actually being made
# (modules/infra/devshell.nix).
_: {
  my.modules.nixos.git-signing =
    {
      lib,
      config,
      pkgs,
      ...
    }:
    let
      # Same socket discovery as ~/.zshenv, for a session target that never
      # sourced a shell rc. An SSH_AUTH_SOCK that is already set is kept as-is;
      # the -S test makes this a no-op where gcr is absent.
      gcrSocket = "/run/user/$(id -u)/gcr/.ssh";
      loadScript = pkgs.writeShellScript "git-ssh-signing-key-load" ''
        set -euo pipefail
        export PATH="${
          lib.makeBinPath [
            pkgs.openssh
            pkgs.gnugrep
            pkgs.gawk
            pkgs.coreutils
          ]
        }:$PATH"
        key=/run/secrets/git-signing-key
        if [[ -z "''${SSH_AUTH_SOCK:-}" && -S ${gcrSocket} ]]; then
          export SSH_AUTH_SOCK=${gcrSocket}
        fi
        if [[ -z "''${SSH_AUTH_SOCK:-}" ]]; then
          echo "git-ssh-signing-key: no agent socket — nothing to load into"
          exit 0
        fi
        if [[ ! -f "$key" ]]; then
          # The root unit and the user manager start in parallel, so early in a
          # session the file may simply not be written yet (observed on the
          # first login after a deploy). Wait a little before declining, and
          # still decline rather than fail: a login must not depend on a
          # service that may never run on this host.
          for _ in $(seq 30); do
            [[ -f "$key" ]] && break
            sleep 1
          done
        fi
        if [[ ! -f "$key" ]]; then
          echo "git-ssh-signing-key: $key absent after a 30s wait — host-secrets-populate has not run, skipping"
          exit 0
        fi
        # Already loaded? Compare public halves. `ssh-add -l` exits 1 on an empty
        # agent and 2 when it cannot reach one; both mean "not loaded", and the
        # add below surfaces the real error if there is one.
        want=$(ssh-keygen -y -f "$key" 2>/dev/null | awk '{print $1, $2}') || {
          echo "git-ssh-signing-key: $key is not a usable private key — check the BWS item" >&2
          exit 0
        }
        if ssh-add -l 2>/dev/null | awk '{print $2, $3}' | grep -qxF "$want"; then
          echo "git-ssh-signing-key: signing key already in the agent"
          exit 0
        fi
        # A keyring-backed agent may refuse `ssh-add` and want its own store
        # instead; that is a normal outcome here, not a failure, so report it
        # with the fix and keep the login green.
        if ! ssh-add -q "$key" 2>/dev/null; then
          echo "git-ssh-signing-key: ssh-add refused the key — run the" \
            "'Store git signing key in the keyring' launcher once instead" >&2
          exit 0
        fi
        echo "git-ssh-signing-key: loaded the signing key into $SSH_AUTH_SOCK"
      '';
      # One-time-per-keyring helper: copy the key into the keyring so
      # gcr-ssh-agent loads it at every future login by itself. Runs from the
      # applications menu, so the unlock prompt appears where the user can see
      # it.
      storeScript = pkgs.writeShellApplication {
        name = "git-ssh-signing-store";
        runtimeInputs = [ pkgs.openssh ];
        text = ''
          key=/run/secrets/git-signing-key
          if [[ ! -f "$key" ]]; then
            echo "No $key yet — run 'just secrets-refresh' first." >&2
            exit 1
          fi
          # shellcheck disable=SC2155  # a literal path, not a subshell
          if [[ -z "''${SSH_AUTH_SOCK:-}" && -S ${gcrSocket} ]]; then
            export SSH_AUTH_SOCK=${gcrSocket}
          fi
          ssh-add -q "$key"
          echo "Stored the git signing key in the keyring (agent: ''${SSH_AUTH_SOCK:-unset})."
          echo "Future logins load it automatically."
          # A launcher window closes the moment this exits, taking the verdict
          # with it. Hold it only when somebody can read it: a non-tty run (from
          # a shell, or a check) returns immediately.
          if [[ -t 0 && -t 1 ]]; then
            echo
            read -r -p "Press Enter to close." _ || true
          fi
        '';
      };
      # The launcher cannot use the store path above: `ghostty -e <path>` runs an
      # *executable file*, and a writeShellApplication is a directory holding
      # bin/, so the terminal reported `Access Denied` and nothing ran. This one
      # is a single-file entry point that execs the real script.
      storeLauncher = pkgs.writeShellScript "git-ssh-signing-store-launcher" ''
        exec ${storeScript}/bin/git-ssh-signing-store "$@"
      '';
    in
    {
      config = lib.mkIf (config.my.desktop && (config.my.access || config.my.llm)) {
        # The fallback loader. Wants gcr so an agent exists, but does not require
        # it (a bare x11/wayland session may use another one). `after` on
        # graphical-session.target is best-effort ordering; a startup race only
        # costs the "absent, skipping" line, because the file is on tmpfs and
        # host-secrets-populate is a oneshot.
        systemd.user.services.git-ssh-signing-key = {
          description = "Load the git commit-signing key into the session ssh-agent";
          wantedBy = [ "default.target" ];
          wants = [ "gcr-ssh-agent.service" ];
          after = [
            "gcr-ssh-agent.service"
            "graphical-session.target"
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            ExecStart = loadScript;
          };
        };

        # The keyring store helper, as an applications-menu launcher. Needs a
        # terminal for the keyring unlock prompt, so it opens one.
        #
        # `terminal = true` (the freedesktop way) rather than `ghostty -e …`:
        # the terminal emulator is a *Home Manager* package (gui-terminals.nix),
        # and a host that does not install terminals would otherwise get a
        # launcher pointing at a binary that is not in /run/current-system/sw.
        # The desktop's default terminal comes from the session instead.
        environment.systemPackages = [
          (pkgs.makeDesktopItem {
            name = "git-ssh-signing-store";
            desktopName = "Store git signing key in the keyring";
            comment = "Copy the ssh commit-signing key into the GNOME keyring (prompts to unlock)";
            exec = storeLauncher;
            terminal = true;
            categories = [ "Utility" ];
          })
        ];
      };
    };
}
