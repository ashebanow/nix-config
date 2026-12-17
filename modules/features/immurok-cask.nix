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
# nix-darwin owns /etc/pam.d/sudo_local as a symlink into /nix/store. The
# cask's install and uninstall scripts both rewrite that file with
# `cp tmp /etc/pam.d/sudo_local`, which follows the symlink and writes
# *into the store*. With store optimisation on, the empty sudo_local is
# hard-linked to every other empty file in the store, so on bergamot one
# install put the PAM line into ~2,800 store files at once (including
# nix-darwin's ssh_config.d snippet, which broke ssh).
#
# Both vendor scripts skip sudo_local when they have nothing to do: install
# writes only if no active pam_immurok line is present, and uninstall
# writes only if one is. Declaring the line here keeps them from ever
# writing to the store:
#
#   flag on   etc activation puts the line in sudo_local, then Homebrew
#             installs the cask; its install script finds the line and
#             leaves sudo_local alone. Upgrades behave the same way.
#   flag off  etc activation drops the line, then Homebrew's cleanup
#             uninstalls the cask; its uninstall script finds no line in
#             sudo_local and leaves it alone.
#
# This depends on nix-darwin running `etc` before `homebrew` in its
# activation script (modules/system/activation-scripts.nix), which it
# does. /etc/pam.d/authorization is a regular file, so the vendor scripts
# edit it in place safely.
#
# Rules that follow from this
# ───────────────────────────
#   * Uninstall by turning the flag off and switching. Never run
#     `brew uninstall` by hand while the flag is on: the uninstall script
#     would strip the declared line by writing into the store.
#   * If a switch that turned the flag off reports a Homebrew failure, the
#     cask may still be installed with no line declared, and a later
#     reinstall would write into the store. Finish the removal right away
#     with `brew uninstall --cask immurok` (safe: sudo_local has no line).
#   * The vendor's uninstall deliberately keeps pam_immurok.so on disk, so
#     a leftover reference fails fast to the password rather than breaking
#     PAM. That is upstream's lockout guard, not ours.
#
# Repair, if a vendor script ever writes into the store again: the damage
# lands on a deduplicated inode under /nix/store/.links. Restore its
# original contents (for the empty file, `sudo truncate -s 0` on it), then
# `nix store verify --all --no-trust` must report nothing modified.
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
            assertion = config.security.pam.services.sudo_local.enable;
            message = ''
              my.immurokCask declares the pam_immurok line through
              security.pam.services.sudo_local, which is disabled. Without
              it the vendor's scripts own /etc/pam.d/sudo_local and turning
              the flag off no longer removes the line before uninstalling.
            '';
          }
          {
            # "uninstall" only: it runs the cask's own uninstall stanza and
            # nothing else, which is the path the reasoning above covers.
            assertion = config.homebrew.enable && cleanup == "uninstall";
            message = ''
              my.immurokCask relies on homebrew.onActivation.cleanup =
              "uninstall" to remove the cask when the flag is turned off
              (currently "${cleanup}"). Otherwise the cask can stay
              installed with no declared line, and a later reinstall writes
              into /nix/store.
            '';
          }
        ];
      };
    };
}
