let
  substituters = [
    "https://cache.flakehub.com"
    "https://nix-community.cachix.org"
    "https://cache.nixos.org/"
    "https://cache.numtide.com"
    "https://devenv.cachix.org"
    # duxlabs' CI cache for dux-shell (dms), dux-files and dux-qt-base. Only
    # hits while those inputs keep their own nixpkgs and dms tracks `master`;
    # see the dms input in flake.nix. Trusting this key means trusting
    # duxlabs' CI for what runs in yuzu's desktop session.
    "https://nix-cache.duxlabs.dev"
    # noctalia-dev's CI cache for umbriel, its portal and noctalia. Only hits
    # while those inputs keep their own nixpkgs and track the `cachix` branch;
    # see flake.nix. Trusting this key means trusting noctalia-dev's CI for
    # what runs in yuzu's umbriel session.
    "https://noctalia.cachix.org"
    # The cattivi homelab's public cache: this repo's own from-source overlay
    # builds (immurok, worktrunk), pushed by scripts/cache-push.sh at the tail
    # of `just switch` (BOX-387). The Darwin hosts already substitute from it
    # (modules/infra/darwin-builder.nix).
    "https://cattivi-public.cachix.org"
  ];
  keys = [
    "cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM="
    "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
    # Current cache.nixos.org signing key (rotated Jan 2020). The pre-2020
    # key was `hydra.nixos.org-1:CNHJZBh9K4tP3EKF6FkkgeVYsS3ohTl+oS0Qa8bezVs=`
    # and no longer matches any narinfo on the cache.
    "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY="
    "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g="
    "devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw="
    "dux-1:lrBykuzHKu9F6WsCbK83C9/uOrfqUY1kflRZtrUcMF0="
    "noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4="
    "cattivi-public.cachix.org-1:qQQ8FHPoEibPtL1FTZTmVbUL78KW2zCRk+LZPsRiwQ4="
  ];
in
{
  nix.settings = {
    inherit substituters;
    trusted-substituters = substituters;
    trusted-public-keys = keys;
  };
}
