# Binary caches for the NixOS hosts, routed through a local ncro proxy. The
# cache list and the reason for the proxy are in lib/nix-caches.nix.
#
# `inputs` comes from specialArgs (modules/infra/nixos-builder.nix), which is
# why it can appear in `imports`.
{
  lib,
  pkgs,
  inputs,
  ...
}:
let
  nixCaches = import ../../../lib/nix-caches.nix;
  caches = nixCaches.nixos;
in
{
  imports = [ inputs.ncro.nixosModules.default ];

  services.ncro = {
    enable = true;
    # systemd holds the listening socket from early boot, so the nix daemon's
    # first lookup cannot race ncro's start-up; ncro starts on that first
    # connection (Type=notify).
    socketActivation = true;
    port = nixCaches.ncroPort;
    # pkgs.ncro (lib/overlays/ncro.nix): the build scripts/cache-push.sh pushes.
    package = pkgs.ncro;
    # The keys are set below, from the same list.
    addUpstreamPublicKeys = false;
    settings = {
      inherit (caches) upstreams;
      # At the default `info` level ncro logs every narinfo lookup.
      logging.level = "warn";
    };
  };

  nix.settings = {
    # mkForce: the NixOS nix module appends https://cache.nixos.org/ to
    # `substituters` by default, which would put a direct, serial lookup back
    # after ncro on every miss.
    substituters = lib.mkForce caches.substituters;
    inherit (caches) trusted-substituters trusted-public-keys;
  };
}
