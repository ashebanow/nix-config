# Contract test for yuzu's immurok PAM arrangement (BOX-391, spec BOX-385; the
# design is on BOX-378 and in the header of modules/features/immurok.nix).
#
# Run: nix eval --impure --file lib/tests/pam-contract.nix --json
#
# A plain eval, in the style of quadlet-stack-contract.nix: the properties that
# matter live in the rendered /etc/pam.d text, which is a pure function of the
# configuration. It asserts what a reader of that text would conclude —
# pam_immurok.so is present in sudo and polkit-1 and comes before the password
# rule (pam_unix.so); it is absent from the services deliberately left alone;
# and with my.immurokPam off it is absent everywhere. It says nothing about how
# the module produces that.
#
# yuzu is evaluated twice, with the PAM flag forced on and forced off, so the
# test pins the module whatever yuzu's own setting is today. What it cannot see
# is a finger satisfying a real `sudo`: that is a manual check, recorded in
# docs/runbooks/immurok-pairing.md.
#
# `nix eval` exits 0 whatever the JSON says, so `assertions` is the gate: every
# broken assertion is thrown together, and each entry is `{ ok; msg }`.
let
  flake = builtins.getFlake (toString ../../.);
  base = flake.nixosConfigurations.yuzu;
  lib = base.pkgs.lib;

  withPam =
    enabled:
    (base.extendModules {
      modules = [
        {
          my.immurok = lib.mkForce true;
          my.immurokPam = lib.mkForce enabled;
        }
      ];
    }).config;

  pamOn = withPam true;
  pamOff = withPam false;

  module = "pam_immurok.so";

  # The rendered stack of a service — the exact text NixOS writes to
  # /etc/pam.d/<svc> (the /etc entry itself only carries a store-path
  # `source`) — or null if the host declares no such service.
  pamText = cfg: svc: cfg.security.pam.services.${svc}.text or null;

  authLines =
    text: builtins.filter (l: builtins.match "auth[[:space:]].*" l != null) (lib.splitString "\n" text);

  # Index of the first auth line mentioning `needle`, or null.
  indexOf =
    needle: ls:
    let
      hits = builtins.filter (i: lib.hasInfix needle (builtins.elemAt ls i)) (
        lib.range 0 (builtins.length ls - 1)
      );
    in
    if hits == [ ] then null else builtins.head hits;

  mentions = cfg: svc: lib.hasInfix module (toString (pamText cfg svc));

  check = ok: msg: { inherit ok msg; };

  # The two services that accept a finger.
  edited = [
    "sudo"
    "polkit-1"
  ];

  # Left alone on purpose (see the module header for why each one).
  untouched = [
    "login"
    "gdm-password"
    "dankshell"
  ];

  editedChecks =
    svc:
    let
      text = pamText pamOn svc;
      ls = if text == null then [ ] else authLines text;
      iImmurok = indexOf module ls;
      iUnix = indexOf "pam_unix.so" ls;
      iDeny = indexOf "pam_deny.so" ls;
      line = if iImmurok == null then "" else builtins.elemAt ls iImmurok;
    in
    [
      (check (text != null) "${svc}: no rendered /etc/pam.d/${svc}")
      (check (iImmurok != null) "${svc}: ${module} is not in the auth stack with my.immurokPam on")
      (check (iUnix != null) "${svc}: the password rule (pam_unix.so) is missing from the auth stack")
      (check (
        iImmurok != null && iUnix != null && iImmurok < iUnix
      ) "${svc}: ${module} must come before pam_unix.so, or the finger is never asked")
      (check (
        builtins.match "auth[[:space:]]+sufficient[[:space:]].*" line != null
      ) "${svc}: ${module} must be `sufficient`, so a miss falls through to the password")
      (check (
        iDeny != null && iDeny == builtins.length ls - 1
      ) "${svc}: pam_deny.so must still end the auth stack, so a finger miss plus a wrong password fails")
    ];

  untouchedChecks = svc: [
    (check (!(mentions pamOn svc)) "${svc}: must not reference ${module} (deliberately untouched)")
  ];

  # sudo's local-only gate skips exactly one rule, so it must sit directly
  # before the finger rule: anywhere else it would skip the password instead.
  gateChecks =
    let
      ls = authLines (pamText pamOn "sudo");
      iGate = indexOf "immurok-sudo-is-local" ls;
      iImmurok = indexOf module ls;
    in
    [
      (check (
        iGate != null && iImmurok != null && iGate + 1 == iImmurok
      ) "sudo: the local-only gate must come directly before ${module}")
      (check (
        iGate != null && lib.hasInfix "[success=ignore default=1]" (builtins.elemAt ls iGate)
      ) "sudo: the local-only gate must skip one rule on failure and grant nothing on success")
    ];

  # With the flag off, no rendered PAM service anywhere mentions the module.
  offChecks =
    let
      services = builtins.attrNames pamOff.security.pam.services;
      leaking = builtins.filter (svc: mentions pamOff svc) services;
    in
    [
      (check (services != [ ]) "flag off: found no rendered PAM services to inspect")
      (check (leaking == [ ]) "flag off: ${module} still appears in ${toString leaking}")
    ];

  assertions =
    lib.concatMap editedChecks edited
    ++ lib.concatMap untouchedChecks untouched
    ++ gateChecks
    ++ offChecks;
  failed = builtins.filter (a: !a.ok) assertions;
in
if failed == [ ] then
  {
    ok = true;
    checked = builtins.length assertions;
  }
else
  throw "immurok PAM contract broken:\n${lib.concatMapStringsSep "\n" (a: "  - ${a.msg}") failed}"
