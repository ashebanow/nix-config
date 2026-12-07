# waitForDns — a script that blocks until every given hostname resolves, for at
# most `timeout` seconds, then exits 0 either way.
#
# Why: a `switch` that changes the network stack (dhcpcd, resolvconf, nscd,
# tailscaled — any nixpkgs bump does) restarts it in the same window as the
# units that call Bitwarden. Those calls then fail on "Temporary failure in name
# resolution", and although `Restart=on-failure` brings the unit back a moment
# later, switch-to-configuration has already recorded the failed restart and
# exits 4. Waiting for DNS *inside* the start job keeps the job pending until
# the network is back, so the switch sees a success.
#
# It never fails on timeout: if DNS is still down after `timeout` seconds the
# caller runs anyway and fails with its own, more specific error.
#
# Resolves through `getent`, i.e. the host's NSS (nscd included), which is the
# same path bws's resolver takes.
{
  pkgs,
  hosts,
  timeout ? 60,
}:
pkgs.writeShellScript "wait-for-dns" ''
  deadline=$(( $(${pkgs.coreutils}/bin/date +%s) + ${toString timeout} ))
  for host in ${pkgs.lib.escapeShellArgs hosts}; do
    until ${pkgs.getent}/bin/getent hosts "$host" >/dev/null; do
      if [ "$(${pkgs.coreutils}/bin/date +%s)" -ge "$deadline" ]; then
        echo "wait-for-dns: $host still does not resolve after ${toString timeout}s; continuing" >&2
        exit 0
      fi
      ${pkgs.coreutils}/bin/sleep 1
    done
  done
''
