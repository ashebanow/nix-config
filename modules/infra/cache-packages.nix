# The packages this repo pushes to cattivi-public, the cattivi homelab's public
# binary cache (BOX-387): the ones it builds from source through its own
# overlays, which no other cache holds. Rebuilding them is the cost a cache
# exists to remove.
#
#   immurok     lib/overlays/immurok.nix — a ~200-crate Rust workspace + C PAM module
#   linear-cli  lib/overlays/linear-cli.nix — upstream's flake, which has no cache
#   ncro        lib/overlays/ncro.nix — the binary-cache proxy, upstream's flake, no cache
#
# Add a name when another overlay starts compiling. Binary repackagings (bws,
# rex-patched) are not worth a cache entry.
#
# Exposed as legacyPackages.<system>.cachePush.<host>.<package>, taken from
# each host's own package set rather than built separately: a host's nixpkgs
# config can change a derivation, and what is pushed must be exactly what that
# host installs. A host whose package set lacks a name (immurok is not an
# overlay on the Macs) leaves it out. Hosts that share a derivation share its
# store path, so it is built and pushed once.
#
# Read by .github/workflows/cache.yml (via scripts/cache-ci.sh), which builds
# and pushes on every push to main, and by scripts/cache-push.sh, the manual
# fallback.
{ config, lib, ... }:
let
  names = [
    "immurok"
    "linear-cli"
    "ncro"
  ];

  hosts = config.flake.nixosConfigurations // config.flake.darwinConfigurations;

  cachedFor = host: lib.genAttrs (builtins.filter (n: host.pkgs ? ${n}) names) (n: host.pkgs.${n});
in
{
  perSystem =
    { system, ... }:
    {
      legacyPackages.cachePush = lib.mapAttrs (_: cachedFor) (
        lib.filterAttrs (_: host: host.pkgs.stdenv.hostPlatform.system == system) hosts
      );
    };
}
