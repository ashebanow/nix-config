# bws — the Bitwarden Secrets Manager CLI, from upstream's release binaries
# instead of nixpkgs' source build.
#
# Why this exists: nixpkgs' `bws` is unfree (Bitwarden SDK License), and Hydra
# does not build unfree packages, so cache.nixos.org never has it. Every host
# compiled it from source — a ~500-crate Rust build — and nearly every nixpkgs
# bump changes its derivation (toolchain, openssl, stdenv), so each bump cost
# one full build per host. Every host carries bws: the *-secrets units, the
# chezmoi activation, secretspec and the operator shell all call it.
#
# Upstream (bitwarden/sdk-sm, tags `bws-vX.Y.Z`) publishes per-platform zips
# holding one `bws` binary. The Linux asset is the *musl* build: statically
# linked, so it runs as shipped with no patchelf (unlike linear-cli's glibc
# binary). A nixpkgs bump still changes this derivation (unzip, stdenv), but
# rebuilding it is an unzip, not a compile.
#
# The attribute stays `bws`, replacing nixpkgs' — same program, same version
# line, and every consumer already says `pkgs.bws`. meta (including the unfree
# license) is inherited from nixpkgs' package, so allowUnfree still governs it.
#
# Applied to every NixOS host (modules/infra/nixos-builder.nix) and every
# Darwin workstation (modules/infra/darwin-builder.nix). Not the dev shell: it
# does not ship bws (modules/features/cli-security-tools.nix does, per host).
#
# Bumping: `just bws-bump X.Y.Z` rewrites `version` and both hashes below from
# upstream's checksums file. The recipe finds each hash line by the
# `target = "..."` line above it, so keep that shape. Drop this overlay if
# nixpkgs ever stops marking bws unfree.
final: prev:
let
  version = "2.1.0";

  # Release asset per system; hashes are the SRI form of the zip's entry in
  # upstream's bws-sha256-checksums-<version>.txt.
  assets = {
    x86_64-linux = {
      target = "x86_64-unknown-linux-musl";
      hash = "sha256-9Z7hUOQrghKNQ3CH6brJIAU8a/3cuWDSDOk4blrJu6Y=";
    };
    aarch64-darwin = {
      target = "aarch64-apple-darwin";
      hash = "sha256-nLHBxuYWTYOy4zmIO6ArTLs3GIzppISxzoJJRDFj4GY=";
    };
  };

  inherit (final.stdenv.hostPlatform) system;
  asset =
    assets.${system}
      or (throw "bws: no upstream release binary is pinned for ${system}; add it to lib/overlays/bws.nix");
in
{
  bws = final.stdenvNoCC.mkDerivation {
    pname = "bws";
    inherit version;

    src = final.fetchurl {
      url = "https://github.com/bitwarden/sdk-sm/releases/download/bws-v${version}/bws-${asset.target}-${version}.zip";
      inherit (asset) hash;
    };

    nativeBuildInputs = [
      final.unzip
      final.installShellFiles
    ];

    # The zip has no top-level directory, and `sourceRoot = "."` would send
    # stdenv's `chmod -R` into Nix's read-only build metadata (the BOX-339
    # failure lib/overlays/rex.nix works around). Unzip by hand instead.
    dontUnpack = true;
    dontConfigure = true;
    dontBuild = true;
    dontStrip = true; # upstream ships it stripped

    installPhase = ''
      runHook preInstall
      unzip -q "$src" bws
      install -Dm755 bws $out/bin/bws
      runHook postInstall
    '';

    # Same completions nixpkgs' package installs.
    postInstall = final.lib.optionalString (final.stdenv.buildPlatform.canExecute final.stdenv.hostPlatform) ''
      for shell in bash fish zsh; do
        installShellCompletion --cmd bws --"$shell" <($out/bin/bws completions "$shell")
      done
    '';

    meta = prev.bws.meta // {
      platforms = builtins.attrNames assets;
      sourceProvenance = [ final.lib.sourceTypes.binaryNativeCode ];
    };
  };
}
