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
  caches = (import ../../../lib/nix-caches.nix).nixos;
  inherit (import ../../../lib/nix-caches.nix) ncroPort;
in
{
  imports = [ inputs.ncro.nixosModules.default ];

  services.ncro = {
    enable = true;
    port = ncroPort;
    # pkgs.ncro (lib/overlays/ncro.nix): the build scripts/cache-push.sh pushes.
    package = pkgs.ncro;
    # The keys are set below, from the same list, together with the key of the
    # direct (FlakeHub) cache that ncro never sees.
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

  # The daemon substitutes through ncro, so starting builds before the proxy is
  # up would make the first lookups fail.
  systemd.services.nix-daemon = {
    wants = [ "ncro.service" ];
    after = [ "ncro.service" ];
  };
}
