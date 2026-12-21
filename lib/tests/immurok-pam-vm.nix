# Behaviour test for the immurok PAM arrangement (spec BOX-385, BOX-390/391):
# boots a VM with the real feature module (modules/features/immurok.nix) and
# drives real `sudo` and `pkexec` against it.
#
# Run: nix build .#checks.x86_64-linux.immurok-pam   (boots a VM; needs KVM)
#
# lib/tests/pam-contract.nix pins how yuzu's stacks are COMPOSED. This pins
# what they DO, which no rendered text can show:
#
#   - a finger (the daemon answering OK) satisfies sudo without a password,
#     and satisfies polkit-1 through polkit's socket-activated, sandboxed
#     agent helper — the one place the module runs under systemd hardening;
#   - a refusal, or no daemon at all, falls through to the password, which
#     still works and still rejects a wrong one — the lockout property;
#   - a socket directory an ordinary user could have planted is refused, so
#     a forged "OK" never authenticates — the trust boundary;
#   - sudo from an ssh-like session or a service such as Rex never asks for a
#     finger and goes straight to the password;
#   - with the real daemon running and no key in range, sudo still takes the
#     password promptly.
#
# The daemon is replaced by a fake that answers every AUTH with a fixed
# verdict, run as the `immurok` user on the real socket path. The VM has no
# Bluetooth radio, so a real finger is the one thing this cannot exercise: that
# stays a manual check in docs/runbooks/immurok-pairing.md.
{ pkgs, immurokModule }:
let
  password = "alice-pw";

  # Answers every request on /run/immurok/pam.sock with argv[1] (or, for
  # HANG, never answers) and appends the request line to argv[2], so the test
  # can see what the module sent.
  fakeDaemon = pkgs.writers.writePython3 "fake-immurok-daemon" { } ''
    import os
    import socket
    import sys

    verdict, log = sys.argv[1], sys.argv[2]
    path = "/run/immurok/pam.sock"
    if os.path.exists(path):
        os.unlink(path)
    s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    s.bind(path)
    os.chmod(path, 0o666)
    s.listen(8)
    held = []  # HANG: connections kept open and never answered
    while True:
        c, _ = s.accept()
        req = c.recv(256).decode(errors="replace")
        with open(log, "a") as f:
            f.write(req + "\n")
        if verdict == "HANG":
            held.append(c)
            continue
        c.sendall((verdict + "\n").encode())
        c.close()
  '';
in
pkgs.testers.runNixOSTest {
  name = "immurok-pam";

  nodes.machine =
    { lib, ... }:
    {
      imports = [
        ../my-options-module.nix
        immurokModule
      ];
      my = {
        hostName = "machine";
        immurok = true;
        immurokPam = true;
      };
      # yuzu gets polkit and the setuid pkexec from its desktop; this minimal
      # node must ask for both.
      security.polkit = {
        enable = true;
        enablePkexecWrapper = true;
      };
      # As base.nix does on every host: the module must turn this back on, or
      # sudo never asks and the wrong-password subtests below go green-for-red.
      security.sudo.wheelNeedsPassword = lib.mkDefault false;
      users.users.alice = {
        isNormalUser = true;
        extraGroups = [ "wheel" ];
        # A user manager without a graphical login: what desktop apps run under.
        linger = true;
        inherit password;
      };
    };

  testScript = ''
    LOG = "/run/immurok/requests.log"

    def fake(verdict):
        """Replace the daemon with one that answers every AUTH with `verdict`."""
        machine.succeed(
            "systemctl stop immurok-daemon fake-immurok 2>/dev/null || true",
            "rm -f /run/immurok/pam.sock " + LOG,
            "systemd-run --unit=fake-immurok -p User=immurok -p Group=immurok "
            f"${fakeDaemon} {verdict} {LOG}",
        )
        machine.wait_until_succeeds("test -S /run/immurok/pam.sock")

    def no_daemon():
        machine.succeed(
            "systemctl stop immurok-daemon fake-immurok 2>/dev/null || true",
            "rm -f /run/immurok/pam.sock",
        )

    def sudo_cmd(pw):
        # -k: never reuse a cached timestamp; -S: password from stdin. The
        # outer timeout turns a hang (the module waiting on nothing) into a
        # failure instead of a stuck test.
        return f"echo {pw} | timeout 20 /run/wrappers/bin/sudo -S -k true"

    def sudo(pw):
        # At the desk: under alice's user manager, like a local terminal.
        return ("su alice -c 'XDG_RUNTIME_DIR=/run/user/$(id -u) "
                f"systemd-run --user -q --wait --pipe bash -c \"{sudo_cmd(pw)}\"'")

    def sudo_service(pw):
        # In a system service with no login session, like a Rex terminal.
        return f"su alice -c '{sudo_cmd(pw)}'"

    def seatless(cmd):
        # In a login session without a seat, like ssh.
        return ("systemd-run -q --wait --pipe --uid=alice -p PAMName=login "
                f"/run/current-system/sw/bin/bash -c '{cmd}'")

    def pkexec():
        # pkexec starts its text agent only on a terminal, and polkitd only
        # talks to an agent inside a logind session: a PAMName unit gives it
        # both, and the shell parent is because pkexec refuses to be a child
        # of PID 1. No password is fed in.
        return ("timeout 30 systemd-run -q --wait --pty --uid=alice -p PAMName=login "
                "/run/current-system/sw/bin/bash -c "
                "'/run/wrappers/bin/pkexec /run/current-system/sw/bin/true; exit $?' </dev/null")

    machine.wait_for_unit("multi-user.target")
    machine.wait_until_succeeds("systemctl is-active user@$(id -u alice).service")

    with subtest("a finger satisfies sudo without the password"):
        fake("OK")
        machine.succeed(sudo("wrong-password"))
        # The daemon keys its per-service toggles and owner check on these.
        machine.succeed(f"grep -Fx 'AUTH:alice:sudo:hints' {LOG}")

    with subtest("remote sudo skips the finger and takes the password"):
        machine.succeed(seatless("cat /proc/self/cgroup") + " | grep -E '/session-[^/]+[.]scope'")
        fake("OK")
        for remote in (sudo_service, lambda pw: seatless(sudo_cmd(pw))):
            machine.fail(remote("wrong-password"))
            machine.succeed(remote("${password}"))
        machine.fail(f"test -e {LOG}")  # the daemon was never asked

    with subtest("a finger satisfies polkit-1 inside the sandboxed agent helper"):
        # Asserted on the PAM transaction, not on pkexec's exit: after PAM
        # succeeds, polkitd rejects the headless text agent's response ("No
        # session for cookie") with or without this module — nixpkgs' own
        # tests work around pkexec the same way (nixos/tests/input-remapper.nix).
        # What matters here is that pam_immurok, running under the helper's
        # systemd hardening (ProtectSystem=strict, PrivateNetwork, AF_UNIX
        # only), reaches the daemon and authenticates the polkit-1 stack.
        fake("OK")
        machine.execute(pkexec())
        machine.succeed(f"grep -Fx 'AUTH:alice:polkit-1:hints' {LOG}")
        machine.succeed(
            "journalctl -b -t polkit-agent-helper-1 --no-pager"
            " | grep -F 'pam_immurok(polkit-1:auth): Approved for user alice'"
        )
        machine.fail(
            "journalctl -b -t polkit-agent-helper-1 --no-pager"
            " | grep -F 'pam_authenticate failed'"
        )

    with subtest("polkit-1 stops waiting on an unanswered finger well inside 40s"):
        # The key in range and nobody touching it: the daemon holds the
        # request open. A GUI dialog has no keypress escape, so the module's
        # own timeout is the only thing that brings up the password field.
        # Upstream's 40s default would still be waiting when we look.
        fake("HANG")
        since = machine.succeed("date +%s").strip()
        machine.execute(pkexec().replace("timeout 30", "timeout 25"))
        machine.succeed(f"grep -Fx 'AUTH:alice:polkit-1:hints' {LOG}")
        machine.succeed(
            f"journalctl --since @{since} -t polkit-agent-helper-1 --no-pager"
            " | grep -F 'pam_unix(polkit-1:auth)'"
        )

    with subtest("a refused finger falls through to the password"):
        fake("DENY:FP_DENIED")
        machine.succeed(sudo("${password}"))
        machine.fail(sudo("wrong-password"))

    with subtest("no daemon: the password still works, and promptly"):
        no_daemon()
        machine.succeed(sudo("${password}"))
        machine.fail(sudo("wrong-password"))

    with subtest("a world-writable socket directory is not trusted"):
        fake("OK")
        machine.succeed("chmod 0777 /run/immurok")
        machine.fail(sudo("wrong-password"))
        machine.succeed(sudo("${password}"))
        machine.succeed("chmod 0755 /run/immurok")

    with subtest("a socket directory owned by an ordinary user is not trusted"):
        fake("OK")
        machine.succeed("chown alice /run/immurok")
        machine.fail(sudo("wrong-password"))
        machine.succeed("chown immurok /run/immurok")
        machine.succeed(sudo("wrong-password"))  # trusted again

    with subtest("the real daemon, no key in range: the password still works"):
        machine.succeed("systemctl stop fake-immurok", "rm -f /run/immurok/pam.sock")
        machine.succeed("systemctl start immurok-daemon")
        # Up and serving: a radio-less machine is "no key in range".
        machine.wait_until_succeeds("test -S /run/immurok/pam.sock", timeout=30)
        machine.succeed("systemctl is-active immurok-daemon")
        since = machine.succeed("date +%s").strip()
        machine.succeed(sudo("${password}"))
        machine.fail(sudo("wrong-password"))
        # The module reached the daemon and was refused, rather than falling
        # through for want of a socket (the case above).
        machine.fail(f"journalctl --since @{since} -t sudo --no-pager | grep -F 'Failed to connect'")
  '';
}
