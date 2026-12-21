# Yuzu capability flags — split out from configuration.nix because this needs
# to be imported into BOTH the NixOS/system module list AND
# home-manager.users.<user>.imports (see modules/infra/nixos-builder.nix). The
# topical CLI/GUI modules gate their home.packages contributions with
# lib.mkIf config.my.<flag>, and that config.my is the Home Manager
# submodule's own separate options instance — it does not inherit values set
# only at the NixOS/system scope. configuration.nix itself can't be imported
# into the HM submodule because it also sets system.stateVersion, a NixOS
# option Home Manager's module system doesn't know about and would error on.
_: {
  # Capability flags — enable topical CLI package modules.
  my.cliSystemTools = true;
  my.cliProductivityTools = true;
  my.cliVcsTools = true;
  my.cliSecurityTools = true;
  my.cliNetworkTools = true;
  my.cliContainerTools = true;
  my.cliAiTools = true;
  my.cliBuildEssentials = true;
  my.cliTools = true;

  # Rex client (BOX-292), plus the shared server's client-side half. The server
  # itself is my.rexServer in configuration.nix — NixOS scope, because
  # tailnet:// listeners and surviving logout are both NixOS-module features.
  # This flag adds ~/.terminfo/xterm-rex and the ssh guard, which the system
  # package alone does not.
  my.rexClient = true;

  # Capability flags — enable topical GUI app modules. Apps come from nix on
  # yuzu (no Homebrew, no Mac App Store). The mac-only flag
  # (cliMacOnlyTools) is deliberately off: every package in that module is
  # macOS-only.
  my.guiTerminals = true;
  my.guiCommunication = true;
  my.guiCoreApps = true;
  my.guiDevApps = true;
  my.guiMediaApps = true;
  my.guiFonts = true;

  # Gaming — Steam, GOG through Heroic, and Battle.net + Diablo IV through
  # umu-launcher and Proton-GE. One flag covers all three; they share the same
  # host prerequisites (32-bit Vulkan, gamemode, gamescope). See
  # modules/features/gaming.nix and docs/gaming.md.
  #
  # Everything is on this host's single disk: no second Steam library root and
  # no separate Heroic install path, by choice. Steam and GOG need nothing
  # further after `my.gaming = true` — just launch Steam or Heroic.
  #
  # The Battle.net prefix is named for the host and is what the lines below
  # configure. It lives at ~/.local/share/battlenet-umu/prefixes/yuzu. One
  # prefix is the normal case. Add a second on demand (e.g. `probe`) to test a
  # Proton release without risking this one; whether a pre-installed `spare` is
  # worth ~25 GB of disk purely as recovery is a judgement call — see
  # docs/gaming.md, "What a second prefix is actually for". Install with
  # `battlenet-umu-install-yuzu`.
  my.gaming = true;
  my.gamingWinePrefixes = [ "yuzu" ];

  # Desktop session model. It lives here rather than in configuration.nix
  # because the niri and umbriel sessions are configured by Home Manager
  # modules, and Home Manager evaluates its own `config.my` (see the file header
  # and CONTEXT.md). umbriel brings Noctalia as its shell (docs/adr/0010).
  # niri is the default session; GNOME stays installed and selectable as the
  # emergency session (docs/adr/0003).
  my.desktopSessions = [
    "niri"
    "umbriel"
    "gnome"
  ];
  my.desktopDefaultSession = "niri";

  # Where the weather widget thinks it is. Set here — not derived from
  # my.baseTimezone — because baseTimezone is NixOS-scope only (it is set in
  # configuration.nix) and Home Manager evaluates its own config.my, so deriving
  # from it here silently yields the option's America/New_York default.
  my.desktopShellLocation = {
    city = "San Jose";
    timezone = "America/Los_Angeles";
    latitude = 37.3382;
    longitude = -121.8863;
  };

  # The shell drawn on top of niri. One master switch, and each shell's module
  # enables itself when it matches — see lib/my-options-module.nix and
  # docs/adr/0004. Values: "dank" (Dux Shell, formerly
  # DankMaterialShell) or null for a bare niri session. It does not affect the
  # umbriel session, whose shell is always Noctalia.
  my.desktopShell = "dank";
}
