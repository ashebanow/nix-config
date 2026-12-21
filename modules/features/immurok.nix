# immurok — the IK-1 BLE fingerprint key on NixOS (spec BOX-385).
#
# Two capability flags, two blast radii:
#
#   my.immurok     The client: pkgs.immurok (lib/overlays/immurok.nix), the
#                  daemon as a system service under its own `immurok` user,
#                  and Bluetooth. Authentication is untouched (BOX-388).
#
#   my.immurokPam  A finger satisfies `sudo` and `polkit-1`, falling back to
#                  the password (BOX-390). Asserts my.immurok, so a PAM stack
#                  can never reference a module no host installs.
#
# NixOS scope only: everything here is a system user, unit, directory or PAM
# stack, so there is no Home Manager half and the flags are set in the host's
# configuration.nix, not capabilities.nix.
#
# ## The daemon (mirrors upstream's packaging/immurok-daemon.service)
#
# A SYSTEM service under the dedicated `immurok` user, not a user unit — that
# is upstream's design, and it is what stops a logged-in process from stopping
# the daemon, replacing its binary, reading the pairing key or rebinding its
# PAM socket. The unit owns three directories:
#
#   /run/immurok      0755  pam.sock. THE HARD SIDE CONDITION: pam_immurok.so
#                           lstat()s it and returns PAM_AUTH_ERR unless it is a
#                           real directory owned by the immurok uid and not
#                           group/other-writable (pam/socket_trust.h). It is the
#                           trust boundary between the PAM module and the
#                           daemon. Do not change the mode or owner.
#   /var/lib/immurok  0700  pairing.json and key caches.
#   /var/log/immurok  0750  logs.
#
# All three paths are compile-time constants upstream, so they are not options.
# BlueZ access comes from upstream's D-Bus policy (share/dbus-1/system.d,
# registered through services.dbus.packages), not from the `bluetooth` group —
# upstream's choice, kept. The polkit rule lets the daemon lock/unlock the
# active session (logind gates that behind polkit for a non-session user).
#
# Debug logging: the unit reads IMMUROK_DAEMON_ARGS from /etc/immurok/daemon.env
# if it exists, as upstream's does. `--debug` logs every BLE frame in hex,
# which includes key material, so it is never set here; create the file by
# hand for a debugging session and delete it after.
#
# ## Bluetooth
#
# hardware.bluetooth.enable is set HERE, deliberately. On yuzu it was on only
# as a by-product of GNOME's desktop-manager module — GNOME stays installed as
# the emergency session (my.desktopSessions, docs/adr/0003) although niri is
# the session in use, and DankMaterialShell gives a Bluetooth UI but never
# enables the service. Dropping GNOME would have silently taken the radio with
# it. The fingerprint reader needs the radio, so its module says so.
#
# ## PAM (my.immurokPam)
#
# Two services accept a finger; nothing else does (BOX-378):
#
#   sudo       auth sufficient pam_immurok.so, before `unix`
#   polkit-1   the same — GUI admin dialogs and password-manager unlock
#
# Composed from the rule records NixOS generates, never `text`: the inserted
# rule's order is `unix.order - 10`, relative to the password rule, because
# nixpkgs warns the built-in orders "are subject to change" and a constant
# could silently land after `unix` on a bump — making the finger a no-op, or
# worse. `sufficient`: a match completes auth; a miss, timeout or keypress
# cancel falls through to `unix` (the password prompt), and `deny` still ends
# a failed stack. Rendered: immurok → unix → deny.
#
# Deliberately untouched, so their silence is not read as an omission:
#
#   gdm-password  upstream's module returns PAM_IGNORE for it by design;
#                 unlocking happens out of band (the daemon's loginctl call).
#   dankshell     the shell's own lock stack, which DMS writes and resolves
#                 itself; declaring security.pam.services.dankshell would
#                 replace a working stack (docs/adr/0005).
#   login         already carries an early password rule and the GNOME keyring
#                 rule; a bad hook there makes the machine unloggable.
#
# sudo itself must ask. base.nix makes wheel passwordless (mkDefault), and a
# NOPASSWD sudoers rule means sudo never runs the auth stack, so the finger
# rule would sit there unused: that was yuzu until BOX-385's step 5 caught it.
# So my.immurokPam sets wheelNeedsPassword, and an assertion refuses a host
# that forces it back off.
#
# sudo asks for a finger only at the desk. A finger prompt is useless to someone
# working from another machine, and it makes them wait 40s (or press a key) for
# the password. So a gate rule (pam_exec) runs just before the finger rule and
# skips it unless sudo was started locally. "Local" is decided from sudo's
# cgroup and must be proven, because the remote ways in do not look alike:
#
#   desktop apps, local terminals   user@<uid>.service            finger
#   console login                   session scope with a seat     finger
#   ssh, Tailscale SSH              session scope without a seat  password
#   Rex terminals                   rex.service, no session       password
#
# A Rex terminal gets the password even when used at the desk: the same
# terminal can be attached from anywhere, and its cgroup does not say from
# where. Rex itself knows which client owns it; asking it is BOX-463, for when
# the Rex Linux client is used on yuzu.
# The gate is a convenience, not a security boundary: if it fails for any
# reason, the password is asked for.
#
# polkit-1 has no gate: its stack runs in polkit's agent helper, a system
# service whose cgroup says nothing about who asked.
#
# So every failure mode is "sudo / admin prompts stop working", never "cannot
# log in". Recovery: a root shell or SSH session, `nixos-rebuild switch
# --rollback`. Two checks pin it: the assertions below (a password rule
# survives in each edited stack) and lib/tests/pam-contract.nix (rendered
# text: presence, order, absence elsewhere, absence when the flag is off).
#
# Not built or run: the GTK settings app and the per-login session agent
# (dialogs, notifications, ~/.ssh/config) — see lib/overlays/immurok.nix.
# The CLI's `immurok-cli pam ...` subcommand edits /etc/pam.d directly; on
# NixOS those files are generated, so never use it — the flags above are the
# only way PAM changes here.
#
# ## Tests
#
#   lib/tests/pam-contract.nix  yuzu's real stacks: composition and order
#                               (nix eval, runs anywhere).
#   checks.x86_64-linux.immurok-pam
#                               this module in a VM: real sudo and pkexec
#                               against a fake daemon — finger, fallback,
#                               trust boundary (lib/tests/immurok-pam-vm.nix).
{ config, ... }:
{
  perSystem =
    {
      pkgs,
      system,
      lib,
      ...
    }:
    {
      # Boots a VM, like the disko checks: x86_64-linux only.
      checks = lib.optionalAttrs (system == "x86_64-linux") {
        immurok-pam = import ../../lib/tests/immurok-pam-vm.nix {
          pkgs = pkgs.extend (import ../../lib/overlays/immurok.nix);
          immurokModule = config.my.modules.nixos.immurok;
        };
      };
    };

  my.modules.nixos.immurok =
    {
      lib,
      config,
      pkgs,
      ...
    }:
    let
      cfg = config.my;
      pkg = pkgs.immurok;

      # The two services that accept a finger. Everything else is left alone
      # (see the header).
      pamServices = builtins.attrNames pamArgs;

      # Module arguments per service. The module waits for a finger until the
      # daemon answers or `timeout=` seconds pass (upstream default 40), and
      # only on a terminal can a keypress or Ctrl+C cut that short.
      #
      #   sudo      a terminal, so the escape exists: upstream's 40s stands.
      #   polkit-1  never a terminal — the stack runs in polkit's agent helper,
      #             a system service, whichever agent (DMS's dialog, pkexec's
      #             or systemctl's text agent) is asking. DMS's dialog shows
      #             its password field at once, but the password is only
      #             asked for once the module returns: a typed password plus
      #             Enter still waits out the window. So the window is a
      #             trade-off. 20s was tried on yuzu (2026-12-19) and the
      #             password wait felt worse than a tight touch window, so
      #             it is back to 10s. It also sets how long a dismissed dialog
      #             keeps the daemon busy: the helper waits on after the
      #             dialog closes, and a new pkexec inside that window gets
      #             BUSY and goes straight to the password.
      #
      # A key out of range costs nothing either way: the daemon answers
      # NOT_CONNECTED at once.
      pamArgs = {
        sudo = [ ];
        "polkit-1" = [ "timeout=10" ];
      };

      # Succeeds only if the calling sudo was started at the desk (see the
      # header). pam_exec runs it in sudo's own cgroup with an empty
      # environment, so: absolute paths and bash builtins only.
      localGate = pkgs.writeShellScript "immurok-sudo-is-local" ''
        IFS= read -r cgroup < /proc/self/cgroup || exit 1
        case "$cgroup" in
          0::/user.slice/user-*.slice/user@*.service/*) exit 0 ;;
          0::/user.slice/user-*.slice/session-*.scope*) ;;
          *) exit 1 ;;
        esac
        session="''${cgroup#*/session-}"
        session="''${session%%.scope*}"
        while IFS= read -r line; do
          case "$line" in SEAT=?*) exit 0 ;; esac
        done < "/run/systemd/sessions/$session"
        exit 1
      '';

      authRules = svc: config.security.pam.services.${svc}.rules.auth;
    in
    {
      config = lib.mkMerge [
        (lib.mkIf cfg.immurok {
          environment.systemPackages = [ pkg ];

          # See the header: the reader needs the radio, so this module says so
          # instead of inheriting it from GNOME.
          hardware.bluetooth.enable = true;

          users.users.immurok = {
            isSystemUser = true;
            group = "immurok";
            description = "immurok fingerprint daemon";
          };
          users.groups.immurok = { };

          # BlueZ access for the immurok user (upstream's dbus/immurok.conf).
          services.dbus.packages = [ pkg ];

          # Upstream's polkit/49-immurok.rules, inline: let the daemon lock and
          # unlock the active session. Both map to lock-sessions.
          security.polkit.extraConfig = ''
            // immurok (modules/features/immurok.nix): the daemon locks and
            // unlocks the active graphical session as the immurok user.
            polkit.addRule(function(action, subject) {
              if (subject.user == "immurok" &&
                  action.id == "org.freedesktop.login1.lock-sessions") {
                return polkit.Result.YES;
              }
            });
          '';

          # Upstream's tmpfiles entry: /run/immurok exists before the daemon
          # starts, so nothing ever sees the trust-boundary path missing.
          systemd.tmpfiles.rules = [ "d /run/immurok 0755 immurok immurok -" ];

          systemd.services.immurok-daemon = {
            description = "immurok BLE fingerprint authentication daemon";
            after = [
              "bluetooth.target"
              "dbus.service"
            ];
            wants = [ "bluetooth.target" ];
            wantedBy = [ "multi-user.target" ];

            serviceConfig = {
              Type = "simple";
              # Empty unless daemon.env sets it (EnvironmentFile wins over
              # Environment), so systemd does not warn about an unset variable
              # on every start.
              Environment = "IMMUROK_DAEMON_ARGS=";
              EnvironmentFile = "-/etc/immurok/daemon.env";
              ExecStart = "${pkg}/bin/immurok-daemon $IMMUROK_DAEMON_ARGS";
              User = "immurok";
              Group = "immurok";

              # The trust boundary — see the header. Mode and owner are what
              # pam_immurok.so checks.
              RuntimeDirectory = "immurok";
              RuntimeDirectoryMode = "0755";
              RuntimeDirectoryPreserve = "yes";
              StateDirectory = "immurok";
              StateDirectoryMode = "0700";
              LogsDirectory = "immurok";
              LogsDirectoryMode = "0750";

              Restart = "on-failure";
              RestartSec = 5;

              # Upstream's hardening, verbatim.
              NoNewPrivileges = true;
              ProtectHome = true;
              ProtectSystem = "strict";
              PrivateTmp = true;
              ProtectControlGroups = true;
              ProtectKernelModules = true;
              ProtectKernelTunables = true;
              RestrictNamespaces = true;
              RestrictRealtime = true;
              RestrictSUIDSGID = true;
              LockPersonality = true;
              RestrictAddressFamilies = [
                "AF_UNIX"
                "AF_NETLINK"
              ];
            };
          };
        })

        (lib.mkIf cfg.immurokPam {
          security.sudo.wheelNeedsPassword = true;
          security.pam.services = lib.mapAttrs (svc: args: {
            rules.auth.immurok = {
              order = (authRules svc).unix.order - 10;
              control = "sufficient";
              modulePath = "${pkg}/lib/security/pam_immurok.so";
              inherit args;
            };
          }) pamArgs;
        })

        (lib.mkIf cfg.immurokPam {
          # `default=1` skips exactly one rule, so this must stay directly
          # before the finger rule (pinned by lib/tests/pam-contract.nix).
          security.pam.services.sudo.rules.auth.immurok-local = {
            order = (authRules "sudo").immurok.order - 1;
            control = "[success=ignore default=1]";
            modulePath = "${config.security.pam.package}/lib/security/pam_exec.so";
            args = [
              "quiet"
              "${localGate}"
            ];
          };
        })

        {
          assertions = [
            {
              assertion = cfg.immurokPam -> cfg.immurok;
              message = "my.immurokPam needs my.immurok: the PAM rule would reference pam_immurok.so with no daemon behind its socket.";
            }
            {
              assertion = cfg.immurokPam -> config.security.sudo.wheelNeedsPassword;
              message = "my.immurokPam: security.sudo.wheelNeedsPassword is false, so sudo never runs its auth stack and neither the finger nor the password is ever asked for.";
            }
          ]
          ++ lib.optionals cfg.immurokPam (
            lib.concatMap (svc: [
              {
                assertion = (authRules svc).unix.enable;
                message = "my.immurokPam: the password rule (pam_unix) is missing from security.pam.services.${svc}'s auth stack, so a key out of range would lock ${svc} out.";
              }
              {
                assertion = (authRules svc).deny.enable;
                message = "my.immurokPam: pam_deny is missing from security.pam.services.${svc}'s auth stack, so a failed stack would not terminate.";
              }
            ]) pamServices
          );
        }
      ];
    };
}
