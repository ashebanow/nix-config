# immurok — the Linux client for the immurok IK-1 BLE fingerprint key, built
# from source (BOX-386, spec BOX-385). Provides `pkgs.immurok`, consumed by
# modules/features/immurok.nix.
#
# Provenance: github.com/immurok/app-linux-rs, tag v0.9.4 (2026-11-12) — the
# current Linux companion release, and the first whose CLI/TUI carries the
# dual-host "Hosts" panel (docs/dual-host-port.md upstream). Device firmware
# (1.7.0+ for dual-host) and the macOS app (1.6.x) are numbered independently
# of this; do not compare them. The design is on BOX-374 and BOX-379.
#
# What one derivation builds — two artifacts from two build systems:
#
#   * the Cargo workspace: immurok-daemon, immurok-cli (which carries the TUI,
#     including host-slot management under `H`) and imk (the agent wrapper);
#   * pam_immurok.so, a hand-written C module built by pam/Makefile, NOT a
#     cargo cdylib. Installed at $out/lib/security/pam_immurok.so — the
#     conventional PAM module directory; upstream's /usr/local/lib/pam is
#     never used, and the PAM rules reference the store path directly.
#
# Plus one runtime helper the research tickets missed: the daemon does all
# its BLE GATT I/O through `ble-notify-helper.py`, a Python dbus-fast
# subprocess it looks for next to its own binary. It is installed in $out/bin
# with a Nix Python that carries dbus-fast, so the daemon finds it by
# current_exe() and nothing is resolved through PATH.
#
# Deliberately NOT built:
#
#   * immurok-gui — GTK4/libadwaita plus upstream's Python/GTK/gobject-
#     introspection chain, all to duplicate what the TUI already does.
#   * immurok-session-agent — a per-login user unit whose only jobs are GTK
#     authorization dialogs (immurok-auth-dialog, also Python/GTK), desktop
#     notifications and ~/.ssh/config edits for the on-device SSH agent. sudo
#     and polkit prompt through the PAM conversation and need none of it; the
#     SSH agent is out of scope (BOX-384).
#
# Build inputs: pkg-config + dbus for bluer's libdbus binding (upstream's
# Debian/Fedora deps list libdbus-1-dev / dbus-devel), pam for the C module.
# No hardcoded /usr paths needed patching: /run/immurok, /var/lib/immurok and
# /var/log/immurok are compile-time constants the NixOS module provides.
#
# Platforms: Linux only — bluer (BlueZ over D-Bus) and the PAM module are both
# Linux-specific. The overlay is still composed into the dev shell's package
# set, which also evaluates on the Macs; there the attribute evaluates and is
# simply not buildable, and the PAM half is off. Note the Darwin set DOES have
# a `pam` (OpenPAM), so the guard is on Linux-PAM, not on "a PAM exists":
# pam_immurok.c includes <security/pam_ext.h>, which OpenPAM does not ship.
#
# Bumping (a documented chore; upstream moves fast, 0.9.1 → 0.9.4 in three
# weeks, and following `main` under a fingerprint PAM module is the wrong
# default): change `version`, set `hash` and `cargoHash` to lib.fakeHash, and
# build `.#nixosConfigurations.yuzu.pkgs.immurok` twice, copying each correct
# hash from the error. Then read upstream's CHANGELOG for changes to the PAM
# socket trust check (pam/socket_trust.h) or the daemon unit
# (packaging/immurok-daemon.service) — modules/features/immurok.nix mirrors
# both and must follow them.
final: _prev:
let
  inherit (final) lib stdenv;
  version = "0.9.4";

  # The interpreter the daemon's BLE helper runs under.
  helperPython = final.python3.withPackages (ps: [ ps.dbus-fast ]);

  # The PAM module needs Linux-PAM (pam_ext.h) — see the header.
  withPam = stdenv.hostPlatform.isLinux;
in
{
  immurok = final.rustPlatform.buildRustPackage {
    pname = "immurok";
    inherit version;

    src = final.fetchFromGitHub {
      owner = "immurok";
      repo = "app-linux-rs";
      tag = "v${version}";
      hash = "sha256-DyPXYTilZvw3XYPZTerdHP2q3uWNXGm2MAXv5BkotNg=";
    };

    cargoHash = "sha256-iohheKYsPlw+LuZVz+900Adbr22RM4/Yqtn6K2d3oSA=";

    # A keypress at the fingerprint prompt cancels it (BOX-390). Upstream
    # waits on /dev/tty without leaving canonical mode, so only Enter woke the
    # wait, and the keys typed meanwhile were echoed and then read by the
    # shell after sudo exited. The patch turns off canonical mode and echo for
    # the wait, then restores the terminal and discards typed-ahead input.
    # Drop it when bumping to a stable release with upstream's fix. The fix is
    # in v0.9.7-beta but not in v0.9.6, which was tagged after it; uptrail
    # counts betas as releases, so READY here can mean "in a beta only".
    # uptrail: github:immurok/app-linux-rs#43 until=released
    patches = [ ./immurok-pam-keypress-cancel.patch ];

    # Build only the three binaries we ship; the GUI and the session agent
    # are excluded (see the header). -p rather than --workspace --exclude, so
    # adding a crate upstream cannot silently widen the build.
    cargoBuildFlags = [
      "-p"
      "immurok-daemon"
      "-p"
      "immurok-cli"
    ];
    cargoTestFlags = [
      "-p"
      "immurok-common"
      "-p"
      "immurok-client"
      "-p"
      "immurok-daemon"
      "-p"
      "immurok-cli"
    ];

    nativeBuildInputs = [ final.pkg-config ];
    buildInputs = [ final.dbus ] ++ lib.optional withPam final.pam;

    # The C PAM module: upstream's own Makefile, then its own unit tests
    # (fp_policy, socket_trust, auth_reply).
    postBuild = lib.optionalString withPam ''
      make -C pam CC=$CC
    '';
    postCheck = lib.optionalString withPam ''
      make -C pam CC=$CC test
    '';

    # The daemon starts its BLE helper as `python3 <script>`, looking python3
    # up on PATH — so the helper's shebang (below) is never used, and the
    # systemd unit's PATH has no python3 at all. Every session then died
    # before the helper's READY: `immurok-cli status` showed "Starting up
    # (Bluetooth connected, session not ready yet)" forever (BOX-388). Point
    # it at the interpreter that has dbus-fast.
    postPatch = ''
      substituteInPlace crates/immurok-daemon/src/ble.rs \
        --replace-fail 'Command::new("python3")' 'Command::new("${helperPython.interpreter}")'

      # Reconnect within seconds after a host switch (BOX-459). Upstream
      # retries Device.Connect every 8s, doubling to 60s, which is tuned
      # for a key going out of range. On a dual-host key a switch back to
      # yuzu is routine, and the light stays dark for the whole retry wait,
      # so a second touch sends the key back to slot 2. Upstream's reason
      # for the slow schedule is Intel controllers wedging across
      # suspend-then-hibernate; the daemon already makes no connect
      # attempts while suspending, and yuzu does not hibernate. Revert these
      # two lines if Bluetooth stops coming back after resume.
      substituteInPlace crates/immurok-common/src/protocol.rs \
        --replace-fail 'BLE_ACTIVE_RECONNECT_INTERVAL_SECS: u64 = 8;' 'BLE_ACTIVE_RECONNECT_INTERVAL_SECS: u64 = 2;' \
        --replace-fail 'BLE_ACTIVE_RECONNECT_MAX_SECS: u64 = 60;' 'BLE_ACTIVE_RECONNECT_MAX_SECS: u64 = 5;'
    '';

    postInstall = ''
      install -Dm755 scripts/ble-notify-helper.py $out/bin/ble-notify-helper.py
      substituteInPlace $out/bin/ble-notify-helper.py \
        --replace-fail '#!/usr/bin/env python3' '#!${helperPython.interpreter}'

      install -Dm644 packaging/dbus/immurok.conf $out/share/dbus-1/system.d/immurok.conf
      install -Dm644 packaging/polkit/49-immurok.rules $out/share/polkit-1/rules.d/49-immurok.rules
      install -Dm644 README.md $out/share/doc/immurok/README.md
      install -Dm644 CHANGELOG.md $out/share/doc/immurok/CHANGELOG.md
    ''
    + lib.optionalString withPam ''
      install -Dm755 pam/pam_immurok.so $out/lib/security/pam_immurok.so
    '';

    # The package seam's acceptance checks (BOX-386), run against $out.
    doInstallCheck = true;
    installCheckPhase = ''
      runHook preInstallCheck

      $out/bin/immurok-cli --version | grep -F '${version}'
      test -x $out/bin/immurok-daemon
      test -x $out/bin/imk
      ! test -e $out/bin/immurok-gui
      ! test -e $out/bin/immurok-session-agent

      # With no daemon (there is none in the build sandbox) the client says
      # so plainly, and exits non-zero, rather than failing some other way.
      if status="$($out/bin/immurok-cli status 2>&1)"; then
        echo "immurok-cli status succeeded with no daemon: $status" >&2; exit 1
      fi
      grep -F 'Cannot connect to daemon' <<<"$status"

      # The helper's interpreter must actually import dbus_fast, and the
      # daemon must start the helper with it, not with whatever python3 is
      # on PATH (none, under systemd).
      ${helperPython.interpreter} -c 'import dbus_fast'
      head -1 $out/bin/ble-notify-helper.py | grep -F '${helperPython.interpreter}'
      grep -qaF '${helperPython.interpreter}' $out/bin/immurok-daemon
    ''
    + lib.optionalString withPam ''
      test -f $out/lib/security/pam_immurok.so
      $NM -D --defined-only $out/lib/security/pam_immurok.so | grep -w pam_sm_authenticate
    ''
    + ''
      runHook postInstallCheck
    '';

    meta = {
      description = "Linux client (daemon, CLI/TUI, PAM module) for the immurok IK-1 BLE fingerprint key";
      homepage = "https://github.com/immurok/app-linux-rs";
      changelog = "https://github.com/immurok/app-linux-rs/blob/v${version}/CHANGELOG.md";
      license = lib.licenses.asl20;
      mainProgram = "immurok-cli";
      platforms = lib.platforms.linux;
    };
  };
}
