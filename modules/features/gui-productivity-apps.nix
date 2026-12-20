# Productivity/utility GUI apps — Home Manager package list.
#
# This module is Darwin-only: every package that has lived here is macOS-only,
# so the flag is also gated on the platform — enabling it on a Linux host is a
# no-op instead of a build failure. Add Linux productivity/utility GUI apps in
# a Linux-capable module (the launcher that replaced Raycast, Vicinae, is not
# here for exactly that reason — see modules/features/vicinae.nix, which is
# one module for both platforms).
_: {
  my.modules.home-manager.gui-productivity-apps =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    {
      config = lib.mkIf (config.my.guiProductivityApps && pkgs.stdenv.hostPlatform.isDarwin) {
        home.packages = with pkgs; [
          # raycast was here. Removed: reliability problems, replaced by Vicinae
          # (modules/features/vicinae.nix) on macOS and on the NixOS desktop.
          # The remaining entries are the macOS-only utilities the flag covers;
          # add new ones below.
        ];
      };
    };
}
