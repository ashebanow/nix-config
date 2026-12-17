# Contract test for my.immurokCask on the Macs (BOX-394). The reasoning is in
# the header of modules/features/immurok-cask.nix.
#
# Run: nix eval --impure --file lib/tests/immurok-cask-contract.nix --json
#
# The property that matters is that the cask and its sudo_local line move
# together: if the cask is ever installed or removed while nix-darwin's
# sudo_local lacks the line, the vendor's scripts write through the symlink
# into /nix/store. So this checks both Macs with the flag on, bergamot with the
# flag forced off, and that each guard assertion fires when its precondition
# is broken.
#
# `nix eval` exits 0 whatever the JSON says, so `assertions` is the gate: every
# broken assertion is thrown together. Each entry is `{ ok; msg }`.
let
  flake = builtins.getFlake (toString ../../.);
  lib = flake.inputs.nixpkgs.lib;

  # Must match the vendor's CONFIG_LINE byte for byte: its install script
  # skips sudo_local only when it finds an active pam_immurok line.
  pamLine = "auth sufficient /usr/local/lib/pam/pam_immurok.so";
  cask = "immurok/tap/immurok";

  inspect = c: {
    sudoLocal = c.environment.etc."pam.d/sudo_local";
    hasCask = lib.any (x: x.name == cask) c.homebrew.casks;
    trusted = builtins.elem "immurok/tap" c.nix-homebrew.trust.taps;
    failing = builtins.filter (m: lib.hasInfix "immurokCask" m) (
      map (a: a.message) (builtins.filter (a: !a.assertion) c.assertions)
    );
  };

  extend =
    host: extra: (flake.darwinConfigurations.${host}.extendModules { modules = [ extra ]; }).config;

  onAssertions =
    host:
    let
      s = inspect flake.darwinConfigurations.${host}.config;
    in
    [
      {
        ok = s.hasCask;
        msg = "${host}: flag on must declare the ${cask} cask";
      }
      {
        ok = s.trusted;
        msg = "${host}: flag on must trust immurok/tap";
      }
      {
        ok = s.sudoLocal.enable;
        msg = "${host}: nix-darwin must own /etc/pam.d/sudo_local";
      }
      {
        ok = lib.hasPrefix "${pamLine}\n" s.sudoLocal.text;
        msg = "${host}: sudo_local must start with the vendor's exact pam_immurok line";
      }
      {
        ok = s.failing == [ ];
        msg = "${host}: no immurokCask assertion may fail (${toString s.failing})";
      }
    ];

  off = inspect (extend "bergamot" ({ lib, ... }: { my.immurokCask = lib.mkForce false; }));
  noSudoLocal = inspect (
    extend "bergamot" ({ lib, ... }: { security.pam.services.sudo_local.enable = lib.mkForce false; })
  );
  noCleanup = inspect (
    extend "bergamot" ({ lib, ... }: { homebrew.onActivation.cleanup = lib.mkForce "none"; })
  );
  zapCleanup = inspect (
    extend "bergamot" ({ lib, ... }: { homebrew.onActivation.cleanup = lib.mkForce "zap"; })
  );

  # The whole arrangement rests on nix-darwin applying /etc before Homebrew
  # within one activation. Pin that: split the rendered activation script at
  # the etc step and require the homebrew step after it, not before.
  activation =
    let
      c = flake.darwinConfigurations.bergamot.config;
      # Store-path context must go before the text can be split on.
      text = name: builtins.unsafeDiscardStringContext c.system.activationScripts.${name}.text;
      parts = lib.splitString (text "etc") (text "script");
      homebrew = text "homebrew";
    in
    builtins.length parts == 2
    && !(lib.hasInfix homebrew (builtins.head parts))
    && lib.hasInfix homebrew (lib.last parts);

  assertions =
    onAssertions "bergamot"
    ++ onAssertions "miraclemax"
    ++ [
      {
        ok = !off.hasCask;
        msg = "flag off must drop the cask, so cleanup uninstalls it";
      }
      {
        ok = off.trusted;
        msg = "flag off must keep immurok/tap trusted, so cleanup can uninstall the cask";
      }
      {
        ok = !(lib.hasInfix "pam_immurok" off.sudoLocal.text);
        msg = "flag off must drop the pam_immurok line in the same switch";
      }
      {
        ok = activation;
        msg = "nix-darwin must run the etc activation step before homebrew";
      }
      {
        ok = builtins.length noSudoLocal.failing == 1;
        msg = "disabling sudo_local management must fail the build";
      }
      {
        ok = builtins.length noCleanup.failing == 1 && builtins.length zapCleanup.failing == 1;
        msg = "homebrew cleanup other than \"uninstall\" must fail the build";
      }
    ];
  failed = builtins.filter (a: !a.ok) assertions;
in
if failed == [ ] then
  {
    ok = true;
    checked = builtins.length assertions;
  }
else
  throw "immurok cask contract broken:\n${lib.concatMapStringsSep "\n" (a: "  - ${a.msg}") failed}"
