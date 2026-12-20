# Contract test for my.immurokCask and the regular-file sudo_local on the Macs
# (BOX-394). The reasoning is in the headers of
# modules/features/immurok-cask.nix and modules/infra/darwin-sudo-local.nix.
#
# Run: nix eval --impure --file lib/tests/immurok-cask-contract.nix --json
#
# Two properties matter:
#
#   1. No vendor script can write into /nix/store: /etc/pam.d/sudo_local is
#      never a nix-darwin symlink, and the step that writes it renames a temp
#      file over it rather than copying onto it.
#   2. The cask and its sudo_local line move together, with sudo_local written
#      before the homebrew activation step, so a single switch adds or removes
#      both in a safe order.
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
  marker = "# /etc/pam.d/sudo_local as a regular file";

  inspect =
    c:
    let
      # Store-path context must go before the text can be split on.
      script = name: builtins.unsafeDiscardStringContext c.system.activationScripts.${name}.text;
      parts = lib.splitString (script "etc") (script "script");
    in
    {
      sudoLocal = c.security.pam.services.sudo_local;
      symlinked = c.environment.etc ? "pam.d/sudo_local" && c.environment.etc."pam.d/sudo_local".enable;
      etcStep = script "etc";
      # etc's text appears exactly once, with homebrew only after it.
      etcBeforeHomebrew =
        builtins.length parts == 2
        && !(lib.hasInfix (script "homebrew") (builtins.head parts))
        && lib.hasInfix (script "homebrew") (lib.last parts);
      hasCask = lib.any (x: x.name == cask) c.homebrew.casks;
      trusted = builtins.elem "immurok/tap" c.nix-homebrew.trust.taps;
      failing = map (a: a.message) (builtins.filter (a: !a.assertion) c.assertions);
    };

  extend =
    host: extra: (flake.darwinConfigurations.${host}.extendModules { modules = [ extra ]; }).config;

  # The write step: our marker comes after nix-darwin's stale-link removal
  # (the `rm "$etcFile"` loop), it writes the declared text, and it lands
  # the file by rename, never by copying onto the path.
  writeStep =
    who: s:
    let
      after = lib.last (lib.splitString marker s.etcStep);
    in
    [
      {
        ok = !s.symlinked && !s.sudoLocal.enable;
        msg = "${who}: sudo_local must not be a nix-darwin store symlink";
      }
      {
        ok =
          lib.hasInfix marker s.etcStep
          && lib.hasInfix ''rm "$etcFile"'' (lib.head (lib.splitString marker s.etcStep));
        msg = "${who}: the sudo_local write must follow nix-darwin's stale-link removal";
      }
      {
        ok = s.etcBeforeHomebrew;
        msg = "${who}: the etc step (with the sudo_local write) must run before homebrew";
      }
      {
        ok =
          lib.hasInfix (lib.escapeShellArg (
            lib.optionalString (s.sudoLocal.text != "") (lib.removeSuffix "\n" s.sudoLocal.text + "\n")
          )) after
          && lib.hasInfix "/bin/mv -f \"$sudoLocalTmp\" /etc/pam.d/sudo_local" after
          && !(lib.hasInfix "cp " after);
        msg = "${who}: sudo_local must be written from the declared text by rename, not cp";
      }
      {
        ok = lib.hasInfix "sudo-local-filter.sh" after;
        msg = "${who}: sudo_local must drop lines whose module is missing (sudo-local-filter.sh)";
      }
    ];

  onAssertions =
    host:
    let
      s = inspect flake.darwinConfigurations.${host}.config;
    in
    writeStep host s
    ++ [
      {
        ok = s.hasCask;
        msg = "${host}: flag on must declare the ${cask} cask";
      }
      {
        ok = s.trusted;
        msg = "${host}: immurok/tap must be trusted";
      }
      {
        ok = lib.hasPrefix "${pamLine}\n" s.sudoLocal.text;
        msg = "${host}: sudo_local must start with the vendor's exact pam_immurok line";
      }
      {
        ok = s.failing == [ ];
        msg = "${host}: no assertion may fail (${toString s.failing})";
      }
    ];

  off = inspect (extend "bergamot" ({ lib, ... }: { my.immurokCask = lib.mkForce false; }));
  symlinkBack = inspect (
    extend "bergamot" ({ lib, ... }: { security.pam.services.sudo_local.enable = lib.mkForce true; })
  );
  cleanupFails =
    value:
    let
      s = inspect (
        extend "bergamot" ({ lib, ... }: { homebrew.onActivation.cleanup = lib.mkForce value; })
      );
    in
    builtins.length (builtins.filter (lib.hasInfix "immurokCask") s.failing) == 1;

  assertions =
    onAssertions "bergamot"
    ++ onAssertions "miraclemax"
    # Flag off: the file is still ours (a regular file), just without the line.
    ++ writeStep "flag off" off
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
        ok = builtins.length (builtins.filter (lib.hasInfix "darwin-sudo-local") symlinkBack.failing) == 1;
        msg = "re-enabling nix-darwin's sudo_local symlink must fail the build";
      }
      {
        ok = cleanupFails "none" && cleanupFails "zap";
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
