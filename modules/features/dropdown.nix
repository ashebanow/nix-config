# Drop Down menu bar manager (getdropdown.app) — macOS only.
#
# Drop Down is a free download (Pro is an in-app purchase) that updates
# itself. Neither usual route fits:
#
#   * a nix package: the store is read-only, so the app could never update
#     itself, and every release would need a new hash by hand;
#   * a Homebrew cask: none exists upstream (checked 2026-12).
#
# So, like TinyStart (tinystart.nix), each switch makes sure the app exists:
# if /Applications has no copy, the vendor DMG at my.dropDownDmgUrl is
# downloaded, checked with codesign and Gatekeeper, and copied in, owned by
# the primary user. After that the app's own updater owns its version, so
# an old URL is fine; only a URL that stops working needs bumping.
#
# Notes
# ─────
#   * A failed download only warns, so an offline switch still succeeds and
#     the next switch retries.
#   * Turning the flag off does not uninstall the app. Delete it by hand.
#   * The Pro licence, Accessibility permission, hidden icons and hotkey are
#     per-Mac, set up by hand.
_: {
  my.modules.darwin.dropdown =
    { lib, config, ... }:
    let
      app = "Drop Down.app";
    in
    {
      config = lib.mkIf config.my.dropDown {
        system.activationScripts.postActivation.text = lib.mkAfter ''
          # Drop Down (modules/features/dropdown.nix). Never fails the switch.
          PATH=/usr/bin:/bin:/usr/sbin /bin/bash ${./dropdown-install.sh} \
            ${lib.escapeShellArg config.my.dropDownDmgUrl} /Applications \
            ${lib.escapeShellArg app} \
            ${lib.escapeShellArg config.system.primaryUser} \
            || printf >&2 'warning: Drop Down install failed, see above\n'
        '';
      };
    };
}
