# Darwin builder — collects deferred modules (populated via import-tree)
# and builds flake.darwinConfigurations for each Mac host.
#
# Scope rule: these hosts use nix-darwin + Home Manager ONLY for
# declarative package/app lists (environment.systemPackages,
# home.packages, homebrew.{taps,brews,casks,masApps}). They must never
# use programs.*.enable, system.defaults.*, environment.etc, or HM's
# home.file/xdg.configFile — chezmoi owns all actual dotfiles/config
# files. determinateNix.enable = true keeps nix-darwin from touching
# /etc/nix/nix.conf, which chezmoi's run_onchange hook already manages.
#
# ── The determinate-nixd binary is NOT managed by this flake ──────────
#
# The `determinate` flake input supplies only the *nix-darwin module* — the
# option schema and the files under /etc. The daemon that actually runs is a
# standalone native binary at /usr/local/bin/determinate-nixd, installed and
# upgraded by Determinate's own installer, not by `darwin-rebuild`. That was
# not obvious and had already drifted:
#
#   running daemon at /usr/local/bin              3.24.3
#   `determinate` flake input                      3.24.1
#   /nix/var/determinate/pkg-install.json         3.21.2
#
# Three versions in play, and the live one was ahead of the pin, so nothing
# in this repo was holding it back. Bumping the flake input does **not**
# upgrade the daemon, and upgrading the daemon does not show up in a diff.
#
# Consequences worth knowing:
#   * `determinate-nixd version` reports what is actually running.
#   * The daemon is upgraded by hand (§ `determinate-nixd upgrade`, or by
#     re-running Determinate's installer), so it can silently outpace the
#     module that configures it — and a module written for an older schema
#     can then write settings the running daemon ignores.
#   * After any daemon upgrade the NLB setting below is re-applied on
#     restart, but restart the daemon deliberately rather than assuming a
#     switch did it. See the launchctl note at the setting itself.
#
# If the two ever need to be kept in lockstep, the flake input and the
# installer must be bumped together; there is no mechanism here that does it.
{
  inputs,
  config,
  lib,
  ...
}:
let
  inherit (inputs)
    nix-darwin
    home-manager
    nix-homebrew
    homebrew-core
    homebrew-cask
    determinate
    ;
  system = "aarch64-darwin";

  deferredDarwinModules = builtins.attrValues config.my.modules.darwin;
  deferredHmModules = builtins.attrValues config.my.modules.home-manager;

  # linear-cli (BOX-176): not in nixpkgs, so it comes from upstream's flake; the
  # overlay adds our API-key shim. Installed by cli-vcs-tools.nix.
  linearCliOverlay = import ../../lib/overlays/linear-cli.nix { inherit (inputs) linear-cli; };

  # bws: nixpkgs' build is unfree, so it is never cached and compiled locally
  # on every nixpkgs bump; this takes upstream's release binary instead.
  bwsOverlay = import ../../lib/overlays/bws.nix;

  # claude-code, opencode and pi-coding-agent: nixpkgs trails these CLIs'
  # several-releases-a-week cadence, so they come from numtide's daily
  # llm-agents builds (cache.numtide.com). Installed by
  # modules/features/cli-ai-tools.nix via home.packages.
  llmAgentsOverlay = import ../../lib/overlays/llm-agents.nix { inherit (inputs) llm-agents; };

  # claude-code: shims `claude update` over llm-agents' build so it explains
  # the Nix workflow rather than quietly installing a second native copy under
  # ~/.local. See the overlay header.
  claudeCodeOverlay = import ../../lib/overlays/claude-code.nix;

  # ncro, the binary-cache proxy below, from upstream's flake, as `pkgs.ncro`
  # so scripts/cache-push.sh can push it. See the overlay header.
  ncroOverlay = import ../../lib/overlays/ncro.nix { inherit (inputs) ncro; };

  # Binary caches for the darwin hosts, routed through a local ncro proxy:
  # the same list as the NixOS hosts (lib/nix-caches.nix), minus FlakeHub,
  # which Determinate Nix's own nix.conf already carries, and the caches that
  # only serve yuzu's desktop session.
  caches = import ../../lib/nix-caches.nix;
  darwinCaches = caches.darwin;

  # One nix-homebrew + determinate + home-manager block per host, keyed
  # by the mac username that owns the Homebrew prefix and home directory.
  mkDarwinHost =
    hostName:
    let
      username = "ashebanow";
    in
    nix-darwin.lib.darwinSystem {
      inherit system;
      specialArgs = { inherit inputs; };
      modules = [
        ../../lib/my-options-module.nix
        determinate.darwinModules.default
        inputs.ncro.darwinModules.default
        (
          { pkgs, ... }:
          {
            # The local proxy that determinateNix.customSettings below sends every
            # substituter lookup to. It runs as the launchd daemon `ncro`, user
            # _ncro, and logs to /var/lib/ncro/ncro.log, which nothing rotates:
            # hence `warn`, since the default `info` logs each lookup.
            services.ncro = {
              enable = true;
              port = caches.ncroPort;
              # Only acts when nix-darwin manages nix.conf, which it does not
              # here; the keys go into customSettings below instead.
              addUpstreamPublicKeys = false;
              # pkgs.ncro (ncroOverlay): the build scripts/cache-push.sh pushes.
              package = pkgs.ncro;
              settings = {
                server.listen = "127.0.0.1:${toString caches.ncroPort}";
                inherit (darwinCaches) upstreams;
                logging.level = "warn";
              };
            };
          }
        )
        {
          # Determinate Nixd owns /etc/nix/nix.conf outright (it
          # regenerates it and already `!include`s nix.custom.conf).
          # This module makes nix-darwin manage /etc/nix/nix.custom.conf
          # from determinateNix.customSettings and force-disables
          # nix-darwin's own nix module — so on these hosts the
          # flake's nix.settings (modules/infra/nix/) do NOT apply;
          # customSettings is the only daemon config channel.
          #
          # trusted-users: the compiled-in default is root only, and
          # macOS admin users are in the `admin` group (no `wheel` by
          # default). Without this, ashebanow can't add substituters
          # via --option, import unsigned paths, etc. Restores what
          # the pre-migration chezmoi /etc/nix/nix.custom.conf used to
          # provide.
          determinateNix = {
            enable = true;
            customSettings = {
              trusted-users = [
                "ashebanow"
                "root"
                "@wheel"
                "@admin"
              ];
              inherit (darwinCaches) substituters;
              "trusted-substituters" = darwinCaches.trusted-substituters;
              "trusted-public-keys" = darwinCaches.trusted-public-keys;
            };

            # ── No cross-building for Linux (BOX-343) ──────────────────
            #
            # Determinate Nix's Native Linux Builder (NLB) is on by default
            # on macOS and advertises aarch64-linux and x86_64-linux as
            # buildable systems. Every `nix build` of a NixOS host from this
            # workstation therefore cross-built it inside that VM, and the
            # resulting x86_64-linux store paths landed on this Mac's
            # case-insensitive /nix volume.
            #
            # That is the origin of the whole terminfo bug class: ncurses 6.6
            # ships mixed-case directories (A-Z beside a-z) with relative
            # symlinks pointing at the lowercase names, so Nix's case-hack
            # renames the directories but not the links inside them. The
            # result is ~350 dangling symlinks, which broke the initrd build
            # (BOX-341) and the buildEnv merge for lumquat (BOX-342). Both are
            # symptoms; the cross-build is the cause.
            #
            # Linux hosts are now built ON the Linux hosts — over SSH, or by
            # `nixos-rebuild --target-host` — where the store is case-sensitive
            # and the problem cannot occur. That is also upstream's own advice
            # (NixOS/nix#10746: make the store case-sensitive rather than ask
            # every derivation to handle the case hack).
            #
            # `determinateNixd.builder.state` is the supported switch, NOT
            # `external-builders`: that setting is in the module's
            # `disallowedOptions` because determinate-nixd owns it, and editing
            # it by hand is undone on the next upgrade. This writes
            # /etc/determinate/config.json, which nix-darwin already manages.
            #
            # It sits directly under `determinateNix`, not inside
            # `customSettings`: `customSettings` becomes /etc/nix/nix.custom.conf
            # (nix.conf options), while the NLB is a determinate-nixd setting and
            # lives in config.json. Setting it in the wrong scope silently does
            # nothing, which is how this was first written.
            #
            # A switch is NOT enough to apply it. `darwin-rebuild switch` writes
            # the file, but determinate-nixd reads it only at start-up, so the
            # running daemon keeps advertising x86_64-linux and keeps
            # cross-building. Restart it once:
            #
            #   sudo launchctl kickstart -k system/systems.determinate.nix-daemon
            #
            # Verify with `nix config show | grep external-builders` — it must
            # print `external-builders = []`. Checking the file instead passes
            # while the machine is still broken.
            determinateNixd.builder.state = "disabled";
          };
        }
        {
          # Dev-workstation-only package overrides — see linearCliOverlay,
          # bwsOverlay, llmAgentsOverlay and claudeCodeOverlay above for why
          # these are here (the NixOS builder applies the same set).
          nixpkgs.overlays = [
            linearCliOverlay
            bwsOverlay
            llmAgentsOverlay
            claudeCodeOverlay
            ncroOverlay
          ];
        }
        nix-homebrew.darwinModules.nix-homebrew
        {
          # PHASE 1 (current): migrating an existing imperative Homebrew
          # install. nix-homebrew's own README gives two different
          # recipes for "new installation" (declarative taps +
          # mutableTaps = false) vs "existing installation"
          # (autoMigrate = true alone) — combining both in one
          # activation makes the migration step and the declarative-tap
          # symlinking step fight over the same Library/Taps directory
          # ("An existing .../Library/Taps is in the way"). Once a
          # `darwin-rebuild switch` completes cleanly with just
          # autoMigrate, PHASE 2 is to re-add taps/mutableTaps below
          # (see git history) and switch again.
          nix-homebrew = {
            enable = true;
            enableRosetta = true;
            autoMigrate = true;
            user = username;
            # Third-party taps need explicit trust before Homebrew will
            # load formulae from them (docs.brew.sh/Tap-Trust). Declared
            # here instead of running `brew trust` by hand so it doesn't
            # silently drift out of sync with homebrew.brews below.
            # vjeantet/tap: alerter (in homebrew.brews on both hosts).
            # immurok/tap: the my.immurokCask cask. Trusted unconditionally,
            # not inside that feature, so turning the flag off cannot drop
            # trust before Homebrew cleanup uninstalls the cask.
            trust.taps = [
              # "arto-app/tap"
              "immurok/tap"
              "vjeantet/tap"
            ];
          };
        }
        home-manager.darwinModules.home-manager
        {
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.users.${username} = {
            imports = [
              {
                home.username = username;
                home.homeDirectory = "/Users/${username}";
                home.stateVersion = "26.05";

                # Home Manager >= 25.11 defaults targets.darwin.copyApps on
                # (linkApps is the old, mutually-exclusive alternative).
                # It rsyncs every .app from home.packages into a real
                # directory, which is what makes them Spotlight-indexable —
                # symlinks are not. (mac-app-util used to provide that via
                # trampolines in ~/Applications/Home Manager Apps; it was
                # removed because copyApps now does the same job, and its
                # hardcoded source dir never matched this one.)
                #
                # The directory is a subdirectory of ~/Applications on
                # purpose: copyApps rsyncs with --delete, so pointing it at
                # "Applications" itself would wipe the non-Nix apps living
                # there (games, Chrome Apps, etc.).
                targets.darwin.copyApps.directory = "Applications/HomeManagerApps";
              }
              ../../lib/my-options-module.nix

              # config.my.* is a separate options instance inside this
              # submodule — it does NOT inherit values set only at the
              # darwin/system scope by hosts/${hostName}/configuration.nix.
              # capabilities.nix carries just the my.cliXxx/guiXxx flags
              # so both scopes agree; configuration.nix itself can't be
              # imported here since it also sets darwin-only options
              # (homebrew.*, system.stateVersion) HM doesn't know about.
              ../../hosts/${hostName}/capabilities.nix
            ]
            ++ deferredHmModules;
          };
        }
        {
          system.primaryUser = username;
          # nix-darwin needs to know about the system user account so
          # the integrated Home Manager module (useGlobalPkgs/
          # useUserPackages) can derive home.homeDirectory — without
          # this it resolves to null and conflicts with the value set
          # above.
          users.users.${username} = {
            name = username;
            home = "/Users/${username}";
          };
        }
        ../../hosts/${hostName}/configuration.nix
      ]
      ++ deferredDarwinModules;
    };
in
{
  flake = {
    darwinConfigurations = {
      bergamot = mkDarwinHost "bergamot";
      miraclemax = mkDarwinHost "miraclemax";
    };
  };
}
