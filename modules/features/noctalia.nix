# Noctalia v5 — the shell of the umbriel session. It comes with that session
# rather than being selected: listing "umbriel" in `my.desktopSessions` turns it
# on, and umbriel.nix starts it (docs/adr/0010).
#
# Noctalia v5 is *not* the v4 Quickshell shell. It is a C++23 native Wayland
# client that draws its own layer surfaces and implements its own feature set,
# which changes what this module has to install:
#
#   screenshots, clipboard history, notifications, OSD, wallpaper, colour
#   generation (Material Color Utilities, vendored) and the lock screen are all
#   built in. The upstream runtime dependency tracker
#   (src/system/dependency_service.cpp) lists exactly one external tool:
#   `ddcutil`.
#
# So the dependency story here is the opposite of DankMaterialShell's: there is
# no grim/slurp/satty/wl-clipboard/playerctl/matugen to add, and adding them
# would be cargo-culting the v4 setup. What Noctalia does need is *services* —
# NetworkManager, BlueTooth, UPower, a power profile daemon, PipeWire — which is
# exactly what `recommendedServices.enable` turns on.
#
# Caution: do NOT reach for `pkgs.noctalia-shell`. That attribute is the legacy
# v4 Quickshell shell; the v5 package is `pkgs.noctalia`.
{ inputs, ... }: {
  my.modules.nixos.noctalia =
    {
      lib,
      config,
      pkgs,
      ...
    }:
    {
      # Imported unconditionally then gated with mkIf, for the same reason as the
      # DMS module: a conditional import that reads `config` recurses, because
      # `imports` is collected before `config` settles.
      #
      # This flake module `disabledModules` nixpkgs' own programs/wayland/
      # noctalia.nix, so importing BOTH would collide. We import only the flake
      # module, which is the one whose `package` default is the flake's own build
      # (and whose derivations are the ones the Noctalia cache serves).
      imports = [ inputs.noctalia.nixosModules.default ];

      config = lib.mkIf (config.my.desktop && lib.elem "umbriel" config.my.desktopSessions) {
        programs.noctalia = {
          enable = true;

          # NetworkManager, Bluetooth, UPower and power-profiles-daemon, all
          # mkDefault so a host can still override any of them. This is the module
          # half of Noctalia's dependency story: its network/bluetooth/battery
          # widgets talk to these daemons over D-Bus and show nothing without
          # them. networking.networkmanager is already on for every desktop
          # (desktop.nix), the rest are Noctalia's.
          recommendedServices.enable = true;
        };

        # The flake's NixOS module does NOT set xdg.sounds.enable (the nixpkgs one
        # does). Noctalia plays freedesktop sound effects for its own events, and
        # without this the theme referenced by xdg.sounds is absent, so the
        # feature is silently inert.
        xdg.sounds.enable = true;

        # ── Optional runtime tools ────────────────────────────────────────
        # A deliberately short list. Each entry is here because Noctalia calls the
        # binary, not because shells generally want it:
        #
        #   ddcutil   external-monitor brightness over DDC/CI. The only entry in
        #             Noctalia's upstream dependency tracker. Opt-in on the
        #             Noctalia side ([brightness] enable_ddcutil = true) and needs
        #             hardware.i2c.enable plus the user in the `i2c` group. yuzu's
        #             panel is a desktop monitor reached over DisplayPort, so this
        #             is the tool that can dim it; the internal/backlight path is
        #             plain sysfs and needs nothing.
        #   xdg-utils the launcher and notification actions open URLs through
        #             `xdg-open`, which Noctalia probes with commandExists.
        #   libnotify `notify-send`, for scripts and the shell's own hooks.
        #
        # Noctalia's own wrapper already appends `git` (for plugins that clone from
        # a source) and `gsettings-desktop-schemas` to PATH and XDG_DATA_DIRS, so
        # those need not be repeated here.
        #
        # Deliberately NOT installed: grim, slurp, satty, wl-clipboard, cliphist,
        # matugen, playerctl, pamixer, swaybg, mako, dunst, swaync, fuzzel, wofi.
        # Those are the DMS/v4 dependency set; Noctalia implements those features
        # itself over wlr-screencopy, MPRIS and its own notification server.
        environment.systemPackages = with pkgs; [
          ddcutil
          xdg-utils
          libnotify
        ];

        hardware.i2c.enable = true;
        users.users.${config.my.baseUsername}.extraGroups = [ "i2c" ];
      };
    };

  my.modules.home-manager.noctalia =
    {
      lib,
      config,
      ...
    }:
    {
      imports = [ inputs.noctalia.homeModules.default ];

      # Gated on the session list alone: my.desktop is always false in Home
      # Manager scope (see niri.nix and CONTEXT.md).
      config = lib.mkIf (lib.elem "umbriel" config.my.desktopSessions) {
        # No `settings`, on purpose: with none, the module writes no config.toml
        # and Noctalia runs on its own defaults plus whatever its Settings window
        # saves to ~/.local/state/noctalia/settings.toml. No `systemd.enable`
        # either — umbriel's autostart launches it.
        programs.noctalia.enable = true;
      };
    };
}
