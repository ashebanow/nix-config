# Vicinae — the launcher that replaced Raycast. One module for both platforms,
# because it is the same application and the same `pkgs.vicinae` package on
# both. What differs is how much of it Home Manager can own:
#
#   NixOS   `programs.vicinae` fits: settings file, systemd user service, the
#           app-list refresh activation. It is configured by the Home Manager
#           module and the daemon runs as a user service.
#   Darwin  `programs.vicinae` **cannot be used at all** — its module asserts
#           `lib.platforms.linux` (a hard failure at switch time:
#           "The module programs.vicinae does not support your platform").
#           The *package* is aarch64-darwin-capable, so macOS gets
#           `pkgs.vicinae` in `home.packages` and nothing else: the .app bundle
#           is the launcher, started from its own login item, and the settings
#           file is left to the app (there is no Home Manager module to write
#           it, and the darwin hosts do not own their dotfile config anyway —
#           see modules/infra/darwin-builder.nix).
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
    let
      isLinux = pkgs.stdenv.hostPlatform.isLinux;

      # Both halves of the install gate. On NixOS the niri session really does
      # exist, so `desktopSessions` is the right test; on Darwin there is no
      # niri to look for, and the macOS hosts express "I want desktop apps" as
      # `guiProductivityApps`.
      enabled = config.my.guiProductivityApps || lib.elem "niri" config.my.desktopSessions;
    in
    {
      config = lib.mkIf enabled (
        lib.mkMerge [
          # macOS: the package only. The programs.vicinae Home Manager module
          # asserts lib.platforms.linux and aborts the switch, so it must not be
          # touched here at all — `programs.vicinae.enable = true` on Darwin is
          # the exact error this branch exists to avoid.
          {
            home.packages = lib.mkIf (!isLinux) [ pkgs.vicinae ];
          }

          # NixOS: the package, the settings file and the systemd user service.
          {
            programs.vicinae = lib.mkIf isLinux {
              enable = true;

              # Settings are declared here rather than left to the app's own
              # ~/.config/vicinae/settings.json: on every host this repo
              # manages, Home Manager owns the config file, and an app-written
              # one would be a file collision on the next switch.
              # `mutableSettings` is the escape hatch — it writes the same keys
              # to home-manager.json and overlays them through
              # VICINAE_OVERRIDES, leaving settings.json writable — and is
              # deliberately *off*: the few keys below are a stable baseline.
              settings = {
                # Escape closes the launcher rather than only clearing the
                # query.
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

              # Bound to niri's unit rather than graphical-session.target — the
              # same reasoning as the shell modules, since GNOME is installed on
              # yuzu as the emergency session and a launcher daemon there would
              # be a second, unused copy.
              systemd = {
                enable = true;
                autoStart = true;
                target = "niri.service";
              };
            };
          }

          # ── niri keybinds (NixOS desktop only) ───────────────────────────
          #
          # Both shells already bind a launcher to Mod+Space — Dux Shell
          # through its own dms/binds.kdl, Noctalia through the line in
          # noctalia.nix. Vicinae gets its own key rather than taking that one
          # over: the shell launcher is a different tool with different results
          # (Noctalia's panel, Dux Shell's spotlight), and both should be
          # reachable.
          #
          #   Mod+Space        the shell's own launcher, unchanged
          #   Mod+Shift+Space  Vicinae
          #
          # `vicinae toggle` talks to the running server over IPC, so a second
          # press hides the window again. Mod+Shift+Space is free in Dux Shell's
          # base binds and in Noctalia's list, and niri's default config binds
          # nothing to either.
          #
          # This is gated on the niri session, which is a NixOS-only concept:
          # the darwin hosts have no `wayland.windowManager` at all, so the
          # keybind cannot leak onto macOS.
          {
            wayland.windowManager.niri.extraConfig = lib.mkIf (
              lib.elem "niri" config.my.desktopSessions
            ) ''
              // ── Vicinae launcher (modules/features/vicinae.nix) ─────────
              binds {
                  Mod+Shift+Space { spawn-sh "vicinae toggle"; }
              }
            '';
          }
        ]
      );
    };
}
