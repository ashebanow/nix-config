# Umbriel — Noctalia's own wlroots compositor, offered at the login screen as a
# session beside niri and GNOME (docs/adr/0010). Its shell is always Noctalia
# (noctalia.nix); `my.desktopShell` is the niri session's switch and has no
# effect here.
#
# The compositor runs on upstream's packaged config. This module adds only what
# upstream cannot know: that Noctalia should start, which monitor this is, and
# which terminal is installed.
#
# `inputs` is closed over at file level because Home Manager's module args do
# not include it — see the note in niri.nix.
{ inputs, ... }: {
  my.modules.nixos.umbriel =
    {
      lib,
      config,
      ...
    }:
    {
      # Imported unconditionally then gated: a conditional import that reads
      # `config` recurses. The flake module replaces nixpkgs' own
      # programs/wayland/umbriel.nix, and wires the GDM session entry, the
      # systemd user units, dconf, polkit and xdg-desktop-portal-umbriel.
      imports = [ inputs.umbriel.nixosModules.default ];

      config = lib.mkIf (config.my.desktop && lib.elem "umbriel" config.my.desktopSessions) {
        programs.umbriel.enable = true;
      };
    };

  my.modules.home-manager.umbriel =
    {
      lib,
      config,
      pkgs,
      ...
    }:
    let
      umbriel = inputs.umbriel.packages.${pkgs.stdenv.hostPlatform.system}.default;
    in
    {
      imports = [ inputs.umbriel.homeModules.default ];

      # Gated on the session list alone: my.desktop is always false in Home
      # Manager scope (see niri.nix and CONTEXT.md).
      config = lib.mkIf (lib.elem "umbriel" config.my.desktopSessions) {
        programs.umbriel = {
          enable = true;
          # The NixOS half installs it; this half only writes the config.
          package = null;

          settings = {
            include = {
              # Upstream's default config, by store path rather than vendored, so
              # flake.lock answers "which defaults are we on". It has to be
              # included explicitly: a user config.toml *replaces* the packaged
              # one. This file is applied after its includes, and tables merge by
              # key, so anything set below wins.
              files = [ "${umbriel}/share/umbriel/config.toml" ];

              # Window-border and title-bar colours, written by Noctalia if its
              # Umbriel template is enabled in Settings → Templates. Noctalia
              # normally adds this line itself, but cannot edit a store symlink.
              # Spelled exactly as its hook would, so the hook finds nothing to
              # change. Missing until then, which `optional` allows.
              optional.files = [ "noctalia.toml" ];
            };

            # Autostart rather than Noctalia's systemd unit: upstream's documented
            # path, and it cannot leak into the niri or GNOME sessions.
            general.autostart = [ "noctalia" ];

            # Upstream binds kitty, which these hosts do not install.
            keybinds."Mod+Return" = {
              action = "spawn ghostty";
              repeat = false;
            };

            # The same monitor niri.nix describes, matched by "make model serial".
            # Check against `umbriel outputs` if the mode ever stops applying.
            output."Acer Technologies XB321HK #ASOGedHl6RTd" = {
              mode = "3840x2160";
              scale = 1.5;
            };
          };
        };
      };
    };
}
