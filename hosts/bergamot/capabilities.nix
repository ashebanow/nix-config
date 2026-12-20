# Bergamot capability flags — split out from configuration.nix because
# this needs to be imported into BOTH the top-level darwin module list
# AND home-manager.users.<user>.imports (see darwin-builder.nix). The
# topical CLI/GUI modules gate their home.packages contributions with
# lib.mkIf config.my.<flag>, and that config.my is the Home Manager
# submodule's own separate options instance — it does not inherit
# values set only at the darwin/system scope. configuration.nix itself
# can't be imported into the HM submodule because it also sets
# darwin-only options (homebrew.*, system.stateVersion) that Home
# Manager's module system doesn't know about and would error on.
_: {
  # Capability flags — enable topical CLI package modules.
  my.cliSystemTools = true;
  my.cliProductivityTools = true;
  my.cliVcsTools = true;
  my.cliSecurityTools = true;
  my.cliNetworkTools = true;
  my.cliContainerTools = true;
  my.cliMacOnlyTools = true;
  my.cliAiTools = true;
  my.cliBuildEssentials = true;
  my.cliTools = true;

  # immurok IK-1 fingerprint key (BOX-385): the cask plus its sudo_local
  # line, owned together. Turn off here to uninstall — never by hand.
  # See modules/features/immurok-cask.nix.
  my.immurokCask = true;

  # TinyStart launcher, unpacked from its zip in Synced Files when missing.
  # See modules/features/tinystart.nix.
  my.tinyStart = true;

  # Drop Down menu bar manager, downloaded from the vendor when missing.
  # See modules/features/dropdown.nix.
  my.dropDown = true;

  # No my.rexClient (BOX-340): the Rex app provides both the server and the
  # CLI on macOS, so a Nix-installed copy is redundant — and the Home Manager
  # fragment ignores the flag on Darwin anyway. See modules/features/rex.nix.

  # Capability flags — enable topical GUI app modules. Priority order
  # for macOS apps is nix > Homebrew cask > Mac App Store; these used
  # to be casks (see homebrew.casks in configuration.nix for what's
  # left because it has no real nixpkgs darwin package). All enabled
  # here too, even though some weren't on bergamot's original cask
  # list — reconciling the two machines' environments was the point
  # of this migration.
  my.guiTerminals = true;
  my.guiCommunication = true;
  my.guiCoreApps = true;
  my.guiDevApps = true;
  my.guiMediaApps = true;
  my.guiFonts = true;
}
