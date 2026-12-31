# The binary caches every host substitutes from. This is the one list: the
# NixOS hosts (modules/infra/nix/caches.nix) and the Darwin hosts
# (modules/infra/darwin-builder.nix) both read it.
#
# Hosts do not query these caches themselves. Each runs ncro
# (github:manic-systems/ncro), a local proxy on `ncroPort` that sends every
# narinfo request to all of the caches at once and answers with the first hit.
# Nix itself works through its substituters one at a time, so without the proxy
# a path missing from the first caches cost one round trip per cache. ncro
# passes the upstream narinfo through unchanged, so Nix still checks each path's
# signature against `trusted-public-keys`: the proxy can route requests, but it
# cannot make Nix accept a path that no listed key signed.
#
# Fields:
#   url      the cache. Its order in this list sets ncro's tie-break priority.
#   key      its signing key, for trusted-public-keys.
#   darwin   also used by the Darwin hosts. Their Determinate nix.conf already
#            carries FlakeHub, and the dux/noctalia caches serve only yuzu's
#            desktop session.
#   direct   Nix queries this cache itself instead of going through ncro.
#            Only FlakeHub: it needs a login that determinate-nixd keeps
#            internally (modules/infra/nix/flakehub.nix), and ncro cannot use
#            that login.
let
  caches = [
    {
      url = "https://cache.flakehub.com";
      key = "cache.flakehub.com-3:hJuILl5sVK4iKm86JzgdXW12Y2Hwd5G07qKtHTOcDCM=";
      darwin = false;
      direct = true;
    }
    # The cattivi homelab's public cache: this repo's own from-source overlay
    # builds (immurok), pushed by scripts/cache-push.sh at the tail of
    # `just switch` (BOX-387).
    {
      url = "https://cattivi-public.cachix.org";
      key = "cattivi-public.cachix.org-1:qQQ8FHPoEibPtL1FTZTmVbUL78KW2zCRk+LZPsRiwQ4=";
    }
    {
      url = "https://nix-community.cachix.org";
      key = "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs=";
    }
    # Current cache.nixos.org signing key (rotated Jan 2020). The pre-2020 key
    # was `hydra.nixos.org-1:CNHJZBh9K4tP3EKF6FkkgeVYsS3ohTl+oS0Qa8bezVs=` and no
    # longer matches any narinfo on the cache.
    {
      url = "https://cache.nixos.org";
      key = "cache.nixos.org-1:6NCHdD59X431o0gWypbMrAURkbJ16ZPMQFGspcDShjY=";
    }
    {
      url = "https://cache.numtide.com";
      key = "niks3.numtide.com-1:DTx8wZduET09hRmMtKdQDxNNthLQETkc/yaX7M4qK0g=";
    }
    {
      url = "https://devenv.cachix.org";
      key = "devenv.cachix.org-1:w1cLUi8dv3hnoSPGAuibQv+f9TZLr6cv/Hm9XgU50cw=";
    }
    # duxlabs' CI cache for dux-shell (dms), dux-files and dux-qt-base. Only
    # hits while those inputs keep their own nixpkgs and dms tracks `master`;
    # see the dms input in flake.nix. Trusting this key means trusting
    # duxlabs' CI for what runs in yuzu's desktop session.
    {
      url = "https://nix-cache.duxlabs.dev";
      key = "dux-1:lrBykuzHKu9F6WsCbK83C9/uOrfqUY1kflRZtrUcMF0=";
      darwin = false;
    }
    # noctalia-dev's CI cache for umbriel, its portal and noctalia. Only hits
    # while those inputs keep their own nixpkgs and track the `cachix` branch;
    # see flake.nix. Trusting this key means trusting noctalia-dev's CI for
    # what runs in yuzu's umbriel session.
    {
      url = "https://noctalia.cachix.org";
      key = "noctalia.cachix.org-1:pCOR47nnMEo5thcxNDtzWpOxNFQsBRglJzxWPp3dkU4=";
      darwin = false;
    }
  ];

  withDefaults = map (
    c:
    {
      darwin = true;
      direct = false;
    }
    // c
  ) caches;

  # Loopback only. 8080, ncro's default, is taken on lumquat by the llama-server
  # containers (modules/features/llm.nix).
  ncroPort = 37515;
  ncroUrl = "http://127.0.0.1:${toString ncroPort}";

  # The nix.conf settings and ncro config for one platform's set of caches.
  forCaches =
    selected:
    let
      proxied = builtins.filter (c: !c.direct) selected;
      direct = builtins.filter (c: c.direct) selected;
    in
    {
      # ncro's [[upstreams]]. Lower priority wins a near-tie (within 10%
      # latency), so list order still breaks ties between equally fast caches.
      upstreams = builtins.genList (
        i:
        let
          c = builtins.elemAt proxied i;
        in
        {
          inherit (c) url;
          priority = (i + 1) * 10;
          public_key = c.key;
        }
      ) (builtins.length proxied);

      # Every substituter goes through ncro, apart from the direct caches. The
      # upstream README asks for ncro to be the only substituter: each extra one
      # is another serial lookup on every miss.
      substituters = [ ncroUrl ] ++ map (c: c.url) direct;

      # The upstream URLs stay trusted, so a trusted user can still bypass the
      # proxy if it is down:
      #   nix build --option substituters "https://cache.nixos.org …"
      trusted-substituters = [ ncroUrl ] ++ map (c: c.url) selected;

      trusted-public-keys = map (c: c.key) selected;
    };
in
{
  inherit ncroPort ncroUrl;
  nixos = forCaches withDefaults;
  darwin = forCaches (builtins.filter (c: c.darwin) withDefaults);
}
