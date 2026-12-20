# /etc/pam.d/sudo_local as a regular file on every Mac (BOX-394).
#
# nix-darwin normally installs sudo_local as a symlink into /nix/store. Any
# third-party installer that edits it with `cp tmp /etc/pam.d/sudo_local`
# follows that symlink and writes into the store. On bergamot the immurok
# cask did exactly that. The empty sudo_local was hard-linked (store
# optimisation) to every other empty store file, so one install rewrote
# ~2,800 of them, including nix-darwin's ssh_config.d snippet. A later
# `brew reinstall` damaged the store copy again, because Homebrew runs a
# cask's uninstall script on upgrade and reinstall too.
#
# So the *contents* stay declared through nix-darwin's own option,
# `security.pam.services.sudo_local.text` (Touch ID, Apple Watch and
# pam_reattach lines still land there), but the *delivery* changes. nix-darwin's
# symlink is turned off and a step appended to its `etc` activation writes the
# declared text to a temporary file in /etc/pam.d, then renames it over
# sudo_local:
#
#   * rename(2) replaces a symlink rather than following it, so even the
#     first switch, while the old store symlink is still there, never writes
#     into the store;
#   * vendor scripts now edit a regular file, which is harmless, and every
#     switch rewrites it back to the declared contents;
#   * it runs after nix-darwin's own `etc` step, which deletes the stale
#     symlink, and before the `homebrew` step, so features can rely on the
#     file being right before any cask is installed or removed (see
#     modules/features/immurok-cask.nix).
#
# A declared line whose module is an absolute path that does not exist yet is
# left out of the written file, with a warning (sudo-local-filter.sh). macOS's
# PAM refuses to start sudo at all when a module is missing, and on a Mac's
# first switch with my.immurokCask the cask's pam_immurok.so is installed only
# after this step, by the homebrew step, which itself runs sudo. The next
# switch writes the full declared text.
#
# This is the one place these hosts write a file outside a package list. It
# is on for every Mac, not gated on a feature. Otherwise turning a feature off
# would hand the file back to nix-darwin's symlink, and nix-darwin's /etc
# check aborts activation on an unexpected regular file.
#
# nix-darwin with sudo_local disabled also drops its own `include sudo_local`
# line from /etc/pam.d/sudo. That is fine: macOS 14 and later include
# sudo_local natively, and both Macs run far newer releases.
#
# Rolling back past this change: a generation from before it expects the
# nix-darwin symlink, and its /etc check aborts on the regular file ("Unexpected
# files in /etc"). Move the file aside first, then roll back:
#
#   sudo mv /etc/pam.d/sudo_local /etc/pam.d/sudo_local.before-nix-darwin
#
# `just rollback` (the user-scope justfile in the chezmoi dotfiles) does this
# for you, restores the file if the rollback fails, and warns when the
# generation it lands on has the store symlink back.
_: {
  my.modules.darwin.sudo-local =
    { lib, config, ... }:
    let
      cfg = config.security.pam.services.sudo_local;
      # Always end in a newline, so an installer appending a line cannot
      # glue it onto ours.
      text = lib.optionalString (cfg.text != "") (lib.removeSuffix "\n" cfg.text + "\n");
    in
    {
      security.pam.services.sudo_local.enable = false;

      system.activationScripts.etc.text = lib.mkAfter ''
        # /etc/pam.d/sudo_local as a regular file (modules/infra/darwin-sudo-local.nix).
        # Write a temp file beside it, then rename over it: rename replaces a
        # symlink instead of writing through it into /nix/store. Lines whose
        # module file is missing are dropped (sudo-local-filter.sh), because
        # one missing module makes PAM refuse every sudo.
        printf >&2 'writing /etc/pam.d/sudo_local...\n'
        sudoLocalTmp=$(/usr/bin/mktemp /etc/pam.d/.sudo_local.XXXXXX)
        if ! {
          printf '%s' ${lib.escapeShellArg text} | /bin/bash ${./sudo-local-filter.sh} > "$sudoLocalTmp" &&
          /usr/sbin/chown root:wheel "$sudoLocalTmp" &&
          /bin/chmod 444 "$sudoLocalTmp" &&
          /bin/mv -f "$sudoLocalTmp" /etc/pam.d/sudo_local
        }; then
          /bin/rm -f "$sudoLocalTmp"
          printf >&2 'error: could not write /etc/pam.d/sudo_local\n'
          exit 1
        fi
      '';

      assertions = [
        {
          assertion = !cfg.enable;
          message = ''
            security.pam.services.sudo_local.enable must stay false on the
            Macs: /etc/pam.d/sudo_local is written as a regular file by
            modules/infra/darwin-sudo-local.nix. A nix-darwin symlink there
            lets third-party installers write into /nix/store.
          '';
        }
      ];
    };
}
