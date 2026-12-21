{
  description = "Lumquat NixOS Configuration - AI Server";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    # Determinate Nix — replaces stock nix-daemon with determinate-nixd
    determinate.url = "https://flakehub.com/f/DeterminateSystems/determinate/*";

    # Flake framework
    flake-parts.url = "github:hercules-ci/flake-parts";
    import-tree.url = "github:vic/import-tree";
    import-tree.flake = false;

    # Home Manager
    home-manager = {
      url = "github:nix-community/home-manager";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # macOS system configuration (Darwin hosts)
    nix-darwin = {
      url = "github:nix-darwin/nix-darwin/master";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Declarative Homebrew installation management (Darwin hosts) —
    # taps pinned via flake inputs so nix-homebrew can manage the
    # Homebrew installation itself, not just run `brew bundle`.
    nix-homebrew.url = "github:zhaofengli/nix-homebrew";
    homebrew-core = {
      url = "github:homebrew/homebrew-core";
      flake = false;
    };
    homebrew-cask = {
      url = "github:homebrew/homebrew-cask";
      flake = false;
    };

    # NixOS hardware quirks
    nixos-hardware.url = "github:nixos/nixos-hardware";

    # DankMaterialShell, which renamed itself to **Dux Shell** in 2.0 and moved
    # to its own org (`AvengeMedia/DankMaterialShell` -> `duxlabs-dev/dux-shell`).
    # The flake is still the source rather than nixpkgs' programs.dms-shell,
    # which trails the release cadence. The flake no longer ships quickshell —
    # 2.0 needs one built from source with features nixpkgs' 0.3.1 lacks, and
    # it brings its own (see flake.nix of dux-shell, `mkDmsShell`) rather than
    # using pkgs.quickshell. See docs/adr/0003 and docs/adr/0005.
    #
    # `master`, not `stable`, and NO `inputs.nixpkgs.follows` — both for the
    # binary cache. Upstream's CI pushes to nix-cache.duxlabs.dev
    # (modules/infra/nix/caches.nix), but only `master` builds stay cached:
    # a `stable` commit's dms-shell was already pruned when checked
    # (2026-12-07), and a follows changes every derivation hash, so either one
    # turns yuzu's switch into a local Qt/C++ build of dux-qt-base, dux-files
    # and the shell. The price of `master` is running a pre-release shell
    # (2.2-beta at the switch); `nix flake update dms` takes whatever master
    # is at that moment. The price of no follows is a second nixpkgs in
    # flake.lock, which dux-files below shares rather than adding a third.
    # A mismatch between that nixpkgs' Mesa/Qt and our /run/opengl-driver is
    # the failure to suspect if the shell ever breaks on GPU init after an
    # update. Bump with `nix flake update dms dux-files`, together.
    dms.url = "github:duxlabs-dev/dux-shell/master";

    # Dux Files (dfiles) — the 2.0 file manager and an xdg-desktop-portal
    # FileChooser backend. Not in nixpkgs at any version, so the flake is the
    # only source. Follows dms's nixpkgs, not ours: that keeps the two dux
    # flakes on one extra nixpkgs between them, and upstream's cache carries
    # dux-files built against dux-shell's nixpkgs (verified with a no-local-
    # build fetch, 2026-12-07). Its own dux-qt-base input follows along.
    dux-files = {
      url = "github:duxlabs-dev/dux-files";
      inputs.nixpkgs.follows = "dms/nixpkgs";
    };

    # Noctalia v5 — the shell of the umbriel session (see docs/adr/0010).
    # Three things here need explaining:
    #
    # * `cachix` rather than `main`. Noctalia is C++23; without its cache you
    #   compile the whole shell on every bump. The `cachix` branch tracks the
    #   newest commit CI has *already* cached, so a `nix flake update noctalia`
    #   can never land on a commit the substituter has not seen yet. (At the
    #   time of writing the two branches happen to be the same commit.)
    # * NO `inputs.nixpkgs.follows`. Noctalia's own docs say so explicitly: the
    #   follows changes the derivation hash and silently disables the cache,
    #   which is exactly the cost the branch pin exists to avoid. A second
    #   nixpkgs in the lockfile is the price; nothing else in this config
    #   consumes it.
    # * Why a flake at all when nixpkgs has `pkgs.noctalia`: nixpkgs is a minor
    #   behind and, more to the point, the flake's homeModules.default is the
    #   module that provides a declarative `programs.noctalia.settings`. See
    #   "Version position" in docs/adr/0004 before deciding to drop this input;
    #   it is deliberately NOT an overlay for the cache reason above.
    noctalia = {
      url = "github:noctalia-dev/noctalia/cachix";
    };

    # Umbriel — Noctalia's own wlroots compositor, and yuzu's second session
    # (docs/adr/0010). `cachix` branch and NO `inputs.nixpkgs.follows`, for
    # exactly the reasons given for noctalia above. nixpkgs also has
    # `pkgs.umbriel`; the flake keeps compositor and shell on one release
    # cadence, since each speaks protocols the other defines. Bump together:
    # `nix flake update umbriel noctalia`.
    umbriel.url = "github:noctalia-dev/umbriel/cachix";

    # Rex — the terminal multiplexer. Prebuilt binaries for x86_64-linux,
    # aarch64-linux and aarch64-darwin, with a NixOS module (runs the server
    # as a system service) and a home-manager module (installs the client for
    # one account). Reaches hosts via modules/features/rex.nix.
    #
    # `stable`, not `preview` or `snapshot`. These track different version lines:
    #
    #   snapshot  0.0.<unix-ts>-g<sha>   built from every change
    #   preview   1.0.x-preview.N        ahead of the app's releases
    #   stable    1.0.x                  what the app itself ships
    #
    # The Rex APP is on stable (1.0.1 when this moved off preview, 2026-12-07,
    # with preview already at 1.0.2-preview.1). A server ahead of the app is
    # the same skew risk as the snapshot incident below, from back when the
    # app was on the 0.1.0 preview line and stable did not exist yet: on
    # snapshot 0.0.1794251415-g6f8e4c the server spoke API revision 12 while
    # preview 0.1.0-preview.19 spoke 14, and the app's block
    # data channel failed its TLS handshake and retried forever — the control
    # channel negotiated down and worked, which made the server look healthy
    # while every terminal spun. The CLI masked it completely, because the
    # pinned CLI was revision 12 too.
    #
    # So keep this on the same channel as the app. If the app is ever older
    # than the server, a data-channel handshake failure like that is version
    # skew first, and configuration second.
    #
    # The channel URL always serves the newest release, but Nix records the
    # release's immutable URL in flake.lock, so a lock keeps working after
    # newer releases ship — bump with `nix flake update rex`.
    #
    # Upgrading does NOT require re-enrolling the server's tsnet node: its
    # identity lives in /var/lib/rex/tsnet/node/tailscaled.state, a systemd
    # StateDirectory that survives rebuilds, so the one-time auth key stays
    # spent.
    #
    # Neither module pulls a second nixpkgs into this flake's evaluation:
    # the flake declares no home-manager input (its modules only *set* options
    # home-manager defines, and get them from our own instance), and the NixOS
    # module takes `config`, `lib` and `pkgs` from the host being built. Its
    # `package` default still resolves the flake's own prebuilt derivation.
    rex.url = "https://pkgs.superlogical.com/rex/nix/stable.tar.gz";

    # Quadlet for NixOS — container workloads as systemd units generated by
    # podman's own generator at *build* time (docs/adr/0002, docs/adr/0007).
    # Pinned to a semver tag, not the moving `v1`: upstream is one maintainer,
    # so releases arrive only when we take them (bump the tag, then
    # `nix flake update quadlet-nix`). It has no nixpkgs input — the
    # module is pure Nix and takes `pkgs` from the host being built; only
    # flake-parts is shared.
    quadlet-nix = {
      url = "github:mirkolenz/quadlet-nix/v1.10.0";
      inputs.flake-parts.follows = "flake-parts";
    };

    # disko — declarative disk layouts (docs/adr/0008). A host's
    # hosts/<host>/disko.nix describes its disks as they are; the module only
    # generates fileSystems / swapDevices / boot.initrd.luks.devices from it.
    # It formats nothing unless the disko CLI or nixos-anywhere is run against
    # the host. A flake input because nixpkgs ships the CLI but not the module.
    # Pinned to a release tag like quadlet-nix: a tool that can format disks
    # changes only by a deliberate bump (edit the tag, then
    # `nix flake update disko`).
    disko = {
      url = "github:nix-community/disko/v1.13.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # Zed Delta — official Linux binary distribution packaged for Nix
    # (x86_64-linux and aarch64-linux only; macOS installs Delta outside Nix).
    # Shares our nixpkgs so Delta's runtime RPATH / LD_LIBRARY_PATH matches the
    # host graphics stack (/run/opengl-driver Mesa/LLVM/glibc). Bump with
    # `nix flake update delta`.
    delta = {
      url = "github:zed-industries/delta-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    # llm-agents.nix — numtide's daily-updated packages for AI coding agents.
    # The source of claude-code, opencode and pi (as `pi-coding-agent`) on
    # every host and in the dev shell, via lib/overlays/llm-agents.nix. These
    # tools ship several releases a week; this input decouples their cadence
    # from the nixpkgs pin, and one `just update-llm-agents` moves them all.
    #
    # NO `inputs.nixpkgs.follows`, for the same reason as noctalia: CI builds
    # every package against the flake's own pinned nixpkgs-unstable and pushes
    # it to cache.numtide.com (already in modules/infra/nix/caches.nix). A
    # follows changes every derivation hash and turns each bump into a local
    # build. The second nixpkgs in flake.lock is the price, and nothing else
    # consumes it.
    #
    # Replaced lukasl-dev/pi.nix. Its reason to exist — a wrapper redirecting
    # NPM_CONFIG_PREFIX out of the read-only store — is gone: pi now installs
    # user-scope extensions with `npm install --prefix ~/.pi/agent/npm`, never
    # into npm's global prefix. Note that llm-agents builds pi as a
    # Bun-compiled binary, so extensions load under Bun, not Node.
    llm-agents.url = "github:numtide/llm-agents.nix";

    # worktrunk (wt, the git-worktree CLI) — pinned to upstream's release tag; our
    # nixpkgs currently carries the same 0.83.0. The agent integrations the workflow needs (`wt config
    # plugins pi`, .codex, .opencode) only exist from 0.77.0, so the pin keeps
    # us clear of that floor regardless of what nixpkgs settles on.
    # Upstream publishes no `overlays` output, so lib/overlays/worktrunk.nix
    # wraps the package its own flake builds with crane under the nixpkgs
    # attribute name. That overlay reaches the dev shell on every host and
    # (Darwin only) the workstations' pkgs — lumquat's host closure never
    # carries worktrunk, matching the llm-agents dev-tool policy.
    #
    # TEMPORARY RELEASE PIN (BOX-145). Both changes the fork carried are now in
    # upstream's v0.78.0 — the Pi/oh-my-pi split (max-sixty/worktrunk#4135, the
    # split we proposed; upstream closed our #4133 by landing it) and the
    # `stdenv.hostPlatform.isDarwin` fix (#4132) — so the fork pin is gone and
    # this reads upstream's tag directly. The fork's `nix-pin` branch is retired;
    # nothing here should point at a fork branch again.
    #
    # Pinned to the tag, NOT `main`: `main` runs ahead of releases with
    # release-please and would re-inherit the unreleased-commit churn this pin
    # exists to avoid.
    #
    # Version claims in this block go stale the moment `just update-worktrunk`
    # runs — that recipe rewrites only the url below, never these comments.
    # It rewrites the url in lib/overlays/worktrunk.nix,
    # modules/features/cli-vcs-tools.nix and modules/infra/darwin-builder.nix
    # not at all, so bumping is a two-step job: run the recipe, then grep this
    # repo for the old tag and fix whatever prose still names it.
    worktrunk = {
      url = "github:max-sixty/worktrunk/v0.84.0";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    let
      import-tree = import inputs.import-tree;
    in
    flake-parts.lib.mkFlake { inherit inputs; } {
      imports = [
        # Auto-discover all feature modules
        (import-tree ./modules/features)

        # Infrastructure modules (explicit — not auto-discovered)
        ./modules/infra/nix
        ./modules/infra/module-containers.nix
        ./modules/infra/devshell.nix
        ./modules/infra/nixos-builder.nix
        ./modules/infra/darwin-builder.nix
        ./modules/infra/darwin-sudo-local.nix
      ];

      systems = [
        "x86_64-linux"
        "aarch64-darwin"
      ];
    };
}
