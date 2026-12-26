# Yuzu host configuration.
{
  lib,
  pkgs,
  ...
}:
{
  imports = [ ./capabilities.nix ];

  # Host identity
  my.hostName = "yuzu";

  # NixOS version this host was first installed with (for state migrations)
  system.stateVersion = "25.11";

  # Capability flags — enables feature modules via mkIf guards
  my.base = true;
  my.baseUsername = "ashebanow";
  my.baseUserFullName = "Andrew Shebanow";
  my.baseTimezone = "America/Los_Angeles";
  my.access = true;
  my.accessTailnetName = "yuzu";
  my.accessEnableSSH = true;
  my.accessEnableExitNode = false;
  my.accessEnableFallbackSSH = true;
  my.accessFallbackPort = 2222;
  my.zmx = true;
  # direnvis — the `direnv hook` line becomes `direnvis hook` (BOX-472).
  my.direnvis = true;

  # immurok IK-1 fingerprint key (spec BOX-385). my.immurokPam lets a finger
  # satisfy sudo and polkit, with the password as fallback; login and the
  # lock screen are untouched. Turn it on only once auth fingers are enrolled
  # on key G — docs/runbooks/immurok-pairing.md gives the order and why.
  my.immurok = true;
  my.immurokPam = true;

  # Rex (BOX-292). yuzu is the machine other devices attach to: the laptop and
  # the macs connect here over the tailnet, so it needs a persistent server,
  # not just a client. The server runs as `ashebanow` and publishes through
  # Rex's own tailnet node (tsnet) as https://yuzu-rex.<tailnet>.ts.net — no
  # Tailscale Serve, no host tailscaled involvement, no address to maintain.
  #
  # NixOS-scope rather than the home-manager service: a system service keeps
  # sessions alive across logout, where the home-manager equivalent is a user
  # unit that dies with the session.
  #
  # `my.rexClient` is NOT set here: it is a Home Manager flag, and Home Manager
  # evaluates its own config.my. It lives in capabilities.nix, like the CLI
  # flags above.
  my.rexServer = true;
  my.rexServerUser = "ashebanow";

  # Resilio Sync — mirrors the macs' "Synced Files" folder (Books, Documents,
  # Fonts, Music, Pictures, Scans, Videos, personal_wiki, Google Photos) and
  # symlinks each into $HOME, so the data dirs are the synced ones. The folder
  # key comes from BWS via the `resilio` secretspec scope, never from here.
  # See modules/features/resilio.nix.
  my.resilio = true;
  my.resilioUser = "ashebanow";
  my.resilioDeviceName = "yuzu";
  my.resilioDirectory = "/home/ashebanow/Synced Files";
  my.resilioHomeLinks = [
    "Books"
    "Documents"
    "Fonts"
    "Google Photos"
    "Music"
    "Pictures"
    "Scans"
    "Videos"
    "personal_wiki"
  ];

  # The shared folder itself is NOT declared here. Resilio will not bind its
  # Web UI while a folder is declared in the config file, and a config-declared
  # folder cannot be put into the connecting state (that is runtime state the
  # daemon overrides), so the folder -- its key, its path and its known_hosts --
  # is added once through the UI at http://127.0.0.1:8888. Peers to name there:
  # 10.40.60.74 (bergamot) and 10.40.60.97 (miracle_max), both on port 4444.

  # CUPS, for the networked colour LaserJet. Both the service and the queue are
  # declarative (see modules/features/printing.nix).
  my.printing = true;

  # HP Color LaserJet MFP M477fdw, reached over IPP Everywhere at its LAN
  # address. The address is pinned rather than the printer's NPIAF8010.local
  # mDNS name, which CUPS cannot resolve here — systemd-resolved is not set up
  # for mDNS resolution, so only the IP works (confirmed via avahi-browse).
  # When the printer's DHCP lease changes, update the URI here and rebuild.
  my.printers = [
    {
      name = "HP_Color_LaserJet_MFP_M477fdw";
      uri = "ipp://10.40.60.111/ipp/print";
      description = "HP Color LaserJet MFP M477fdw";
      location = "Office";
      isDefault = true;
    }
  ];

  # Desktop workstation: switches base.nix to desktop power/user defaults and
  # turns on the graphical session plumbing in modules/features/desktop.nix.
  # Which sessions exist and which one starts by default is capabilities.nix's
  # business, not this file's — see CONTEXT.md under "NixOS scope".
  my.desktop = true;

  # Boot loader. The EFI system partition is mounted at /boot (see
  # hardware-configuration.nix), so systemd-boot is the natural choice.
  boot.loader.systemd-boot.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.kernelPackages = pkgs.linuxPackages_latest;

  # Non-hardware defaults
  networking.useDHCP = lib.mkDefault true;

  # The Realtek USB ethernet dongle (enp1s0u2u3, r8152) links up but never gets
  # a DHCP lease. NetworkManager auto-generates an autoconnect profile for it
  # and retries activation every ~45s forever, which means NM never reaches
  # "startup complete" — so nm-online -s (NetworkManager-wait-online) times out
  # and any activation that restarts sysinit-reactivation.target fails. Keep NM
  # away from the interface entirely; it is not used for routing.
  networking.networkmanager.unmanaged = [ "interface-name:enp1s0u2u3" ];

  # CPU governor is set centrally in base.nix (schedutil).
  # Override here only if yuzu needs a different governor:
  nixpkgs.hostPlatform = lib.mkDefault "x86_64-linux";
}
