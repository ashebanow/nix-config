# TinyStart launcher (tinystart.app) — macOS only.
#
# TinyStart is sold as a zip behind a Ko-fi paywall and keeps itself up to
# date with Sparkle. That rules out the usual routes:
#
#   * a nix package: the store is read-only, so Sparkle could never update
#     it, and every release would need a new hash by hand;
#   * a Homebrew cask: there is no public download URL, so it would need a
#     tap of our own that only points at a local file.
#
# Instead, each switch makes sure the app exists: if /Applications has no
# TinyStart.app and the zip (my.tinyStartZip, synced by Resilio rather than
# committed anywhere) is present, it is unpacked there, owned by the primary
# user. Once installed, the app is left alone and Sparkle owns its version,
# so an old zip is fine.
#
# Notes
# ─────
#   * A missing zip only warns: a new Mac can switch before Resilio syncs,
#     then pick the app up on the next switch.
#   * Turning the flag off does not uninstall the app. Delete it by hand.
#   * Accessibility permission and the hotkey are per-Mac, set up by hand.
_: {
  my.modules.darwin.tinystart =
    { lib, config, ... }:
    {
      config = lib.mkIf config.my.tinyStart {
        system.activationScripts.postActivation.text = lib.mkAfter ''
          # TinyStart (modules/features/tinystart.nix). Never fails the switch.
          PATH=/usr/bin:/bin:/usr/sbin /bin/bash ${./tinystart-install.sh} \
            ${lib.escapeShellArg config.my.tinyStartZip} /Applications \
            ${lib.escapeShellArg config.system.primaryUser} \
            || printf >&2 'warning: TinyStart install failed, see above\n'
        '';
      };
    };
}
