# immurok IK-1 fingerprint key — macOS client (BOX-385, BOX-394).
#
# One flag, my.immurokCask, owns two things that must move together:
#
#   1. the vendor's Homebrew cask (immurok/tap/immurok), which installs
#      /Applications/immurok.app, /usr/local/bin/imk and
#      /usr/local/lib/pam/pam_immurok.so; and
#   2. the cask's line in /etc/pam.d/sudo_local, declared here through
#      nix-darwin rather than left to the cask.
#
# Why the line is declared here
# ─────────────────────────────
# The vendor's install script adds the line to sudo_local and its uninstall
# script strips it. Homebrew runs the uninstall script on `brew uninstall` and
# also on every upgrade and reinstall. Declaring the line in Nix means the
# file has the right contents whatever those scripts do in between, because
# each switch rewrites it.
#
# sudo_local is a regular file on the Macs, not a store symlink
# (modules/infra/darwin-sudo-local.nix), so the vendor scripts edit it
# harmlessly. That module writes it before the homebrew activation step, so:
#
#   flag on   sudo_local gains the line, then Homebrew installs the cask;
#             its install script finds the line and leaves the file alone.
#   flag off  sudo_local loses the line, then Homebrew's cleanup uninstalls
#             the cask; its uninstall script finds no line there.
#
# /etc/pam.d/authorization is a regular file nix-darwin does not manage; the
# vendor scripts add and remove its line themselves.
#
# Notes
# ─────
#   * Uninstall by turning the flag off and switching.
#   * The vendor's uninstall deliberately keeps pam_immurok.so on disk, so a
#     leftover reference fails fast to the password rather than breaking
#     PAM. That is upstream's lockout guard, not ours.
_: {
  my.modules.darwin.immurok-cask =
    { lib, config, ... }:
    let
      pamLine = "auth sufficient /usr/local/lib/pam/pam_immurok.so";
      cleanup = config.homebrew.onActivation.cleanup;
    in
    {
      config = lib.mkIf config.my.immurokCask {
        # The tap's trust is NOT set here: it lives unconditionally in
        # darwin-builder.nix's nix-homebrew.trust.taps, so turning this
        # flag off cannot drop trust in the same switch whose Homebrew
        # cleanup still has to uninstall the cask from that tap.
        homebrew.casks = [ "immurok/tap/immurok" ];

        # Matches the vendor's CONFIG_LINE exactly; its install script
        # greps for an active pam_immurok line and skips when found.
        security.pam.services.sudo_local.text = lib.mkBefore pamLine;

        assertions = [
          {
            # "uninstall" only: it runs the cask's own uninstall stanza and
            # nothing else.
            assertion = config.homebrew.enable && cleanup == "uninstall";
            message = ''
              my.immurokCask relies on homebrew.onActivation.cleanup =
              "uninstall" to remove the cask when the flag is turned off
              (currently "${cleanup}"). Otherwise the cask stays installed
              after the flag is turned off.
            '';
          }
        ];
      };
    };
}
