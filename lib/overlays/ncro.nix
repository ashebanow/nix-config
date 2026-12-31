# ncro — the local binary-cache proxy every host substitutes through
# (lib/nix-caches.nix), from upstream's own flake.
#
# Why this exists: not usable from nixpkgs. nixpkgs has no package, and
# upstream publishes no binary cache, so without our own cache each host would
# compile the Rust proxy itself. Exposing it as `pkgs.ncro` puts it on the
# cattivi-public push list (modules/infra/cache-packages.nix) like our other
# from-source builds, and the cache modules
# (modules/infra/nix/caches.nix, modules/infra/darwin-builder.nix) run this
# same package, so what is pushed is what is substituted.
#
# There is no version or hash here: the `ncro` flake input pins a release tag
# in flake.nix, and bumping that tag moves this.
{ ncro }:
final: _prev: {
  ncro = ncro.packages.${final.stdenv.hostPlatform.system}.default;
}
