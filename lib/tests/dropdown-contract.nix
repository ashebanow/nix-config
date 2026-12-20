# Contract test for my.dropDown (modules/features/dropdown.nix).
#
# Run: nix eval --impure --file lib/tests/dropdown-contract.nix --json
# The installer's behaviour is tested separately by dropdown-install-test.sh.
#
# `nix eval` exits 0 whatever the JSON says, so `assertions` is the gate: every
# broken check is thrown together. Each entry is `{ ok; msg }`.
let
  flake = builtins.getFlake (toString ../../.);
  lib = flake.inputs.nixpkgs.lib;

  post = c: builtins.unsafeDiscardStringContext c.system.activationScripts.postActivation.text;
  extend =
    host: extra: (flake.darwinConfigurations.${host}.extendModules { modules = [ extra ]; }).config;

  onAssertions =
    host:
    let
      c = flake.darwinConfigurations.${host}.config;
      s = post c;
    in
    [
      {
        ok = lib.hasInfix "dropdown-install.sh" s;
        msg = "${host}: postActivation must run the Drop Down installer";
      }
      {
        ok = lib.hasInfix "${lib.escapeShellArg c.my.dropDownDmgUrl} /Applications" s;
        msg = "${host}: the installer must get the DMG URL and /Applications";
      }
      {
        ok = lib.hasPrefix "https://" c.my.dropDownDmgUrl;
        msg = "${host}: the DMG must be fetched over https";
      }
      {
        ok = lib.hasInfix "|| printf" s;
        msg = "${host}: an installer failure must not fail the switch";
      }
    ];

  off = post (extend "bergamot" ({ lib, ... }: { my.dropDown = lib.mkForce false; }));

  assertions =
    onAssertions "bergamot"
    ++ onAssertions "miraclemax"
    ++ [
      {
        ok = !(lib.hasInfix "dropdown-install.sh" off);
        msg = "flag off must not run the installer";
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
  throw "dropdown contract broken:\n${lib.concatMapStringsSep "\n" (a: "  - ${a.msg}") failed}"
