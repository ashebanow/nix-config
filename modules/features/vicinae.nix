# Vicinae — the launcher that replaced Raycast. One module for both platforms,
# because it is the same application and the same Home Manager option set on
# Linux and Darwin. The daemon wiring differs by platform: on NixOS Home
# Manager's `programs.vicinae` runs it as a systemd user service, and on macOS
# the .app bundle owns its own startup (Home Manager's module has no launchd
# option — see the note at the foot of the config below).
#
# Where it is installed:
#
#   macOS (bergamot, miraclemax)  via `my.guiProductivityApps`, the same flag
#                                 that used to install Raycast
#   yuzu (NixOS desktop)          via `my.desktopSessions` containing "niri" —
#                                 the niri session is the only GUI session on
#                                 this fleet that is Nix-managed, and a host
#                                 without it is a server with no launcher
#
# It is *not* gated on `my.desktopShell`. The shell (Dux Shell, Noctalia) owns
# the bar and its own launcher, but Vicinae is an independent daemon that
# draws its own layer surface on demand. It gets its own keybind (below) rather
# than taking over `Mod+Space`, so the shell launcher and Vicinae are both
# reachable and the choice is always the keypress.
#
# Package: nixpkgs' `pkgs.vicinae` on both platforms (0.31.0 at the time of
# writing, built by Hydra so it is in cache.nixos.org). Upstream also publishes
# a flake which is a little ahead, but its cache is a private Cachix and a
# `follows`-less input would add a second nixpkgs to flake.lock for a launcher
# — the same trade ADR 0004 declined for Noctalia, without the compensation of
# a version gap worth having.
{
  my.modules.home-manager.vicinae =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    {
      config = lib.mkIf (
        config.my.guiProductivityApps || lib.elem "niri" config.my.desktopSessions
      ) {
        # The platform predicates are guarded behind `stdenv.hostPlatform`, not
        # `system`, so a Darwin host never evaluates `systemd.enable = true`
        # (Home Manager asserts `systemd.enable -> package != null` and would
        # otherwise build the Linux-only unit options there).
        programs.vicinae = {
          enable = true;

          # Settings are declared here rather than left to the app's own
          # ~/.config/vicinae/settings.json: on every host this repo manages,
          # Home Manager owns the config file, and an app-written one would be
          # a file collision on the next switch. `mutableSettings` is the escape
          # hatch — it writes the same keys to home-manager.json and overlays
          # them through VICINAE_OVERRIDES, leaving settings.json writable — and
          # is deliberately *off*: the few keys below are a stable baseline, and
          # the rest of the settings the GUI edits are reachable without
          # declaring them here.
          settings = {
            # Escape closes the launcher rather than only clearing the query.
            close_on_focus_loss = true;
            pop_to_root_on_close = true;

            theme = {
              dark = {
                name = "vicinae-dark";
                icon_theme = "default";
              };
              light = {
                name = "vicinae-light";
                icon_theme = "default";
              };
            };
          };

          # NixOS: a systemd user service, bound to niri's unit rather than
          # graphical-session.target — the same reasoning as the shell modules,
          # since GNOME is installed on yuzu as the emergency session and a
          # launcher daemon there would be a second, unused copy.
          systemd = {
            enable = pkgs.stdenv.hostPlatform.isLinux;
            autoStart = true;
            target = "niri.service";
          };
        };

        # macOS has no daemon wiring here. Home Manager's `programs.vicinae`
        # (unlike upstream's flake module) knows only the systemd user service;
        # the .app bundle carries its own login item, and the darwin hosts must
        # not use programs.*.enable anyway (see modules/infra/darwin-builder.nix).
        # So on macOS this module installs the package and the settings file,
        # and the agent is started from the app on first launch.

        # ── niri keybinds (NixOS desktop only) ─────────────────────────────
        #
        # Both shells already bind a launcher to Mod+Space — Dux Shell through
        # its own dms/binds.kdl, Noctalia through the line in noctalia.nix.
        # Vicinae gets its own key rather than taking that one over: the shell
        # launcher is a different tool with different results (Noctalia's
        # panel, Dux Shell's spotlight), and the user asked to be able to reach
        # either, not to have one replaced.
        #
        #   Mod+Space        the shell's own launcher, unchanged
        #   Mod+Shift+Space  Vicinae
        #
        # `vicinae toggle` talks to the running server over IPC, so a second
        # press hides the window again — the same gesture the shell launchers
        # have. The deeplink form (`vicinae vicinae://toggle`) is documented as
        # the preferred spelling for a keybind because it skips the CLI's own
        # dispatch; both hit the same handler.
        #
        # Mod+Shift+Space is free in Dux Shell's base binds (Mod+Space is
        # spotlight, Mod+Shift+... carries its own entries) and in Noctalia's
        # list, and niri's default config binds nothing to either.
        wayland.windowManager.niri.extraConfig = lib.mkIf (
          lib.elem "niri" config.my.desktopSessions
        ) ''
          // ── Vicinae launcher (modules/features/vicinae.nix) ─────────────
          binds {
              Mod+Shift+Space { spawn-sh "vicinae toggle"; }
          }
        '';
      };
    };
}
