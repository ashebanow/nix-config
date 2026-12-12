# Install or reinstall a server

How a server (calamansi, lumquat) is installed from this flake with
[nixos-anywhere](https://github.com/nix-community/nixos-anywhere): its disks are
formatted from `hosts/<host>/disko.nix`, the system is installed, and it boots
straight into its own configuration. One script does it,
`scripts/install-host.sh` (`just install-host`). The design is BOX-408, on the
disko map BOX-399; [ADR 0008](../adr/0008-disks-declared-with-disko-adopted-in-place.md)
covers the layouts.

A host that is already running on hand-written mounts must have its disks
adopted first ([adopt-disks-into-disko.md](adopt-disks-into-disko.md)): until
its partitions carry disko's names and its layout drops the by-uuid overrides,
its `disko-<host>` check fails and a reinstall cannot use the layout.

**A reinstall destroys every disk in the host's layout.** Read
[what it destroys](#what-a-reinstall-destroys) first; the script makes you
acknowledge that list before it touches anything.

## The one idea

> The BWS access token is the only secret a host cannot derive for itself.

The install carries it across (`--extra-files`), and everything else is
resolved from it at boot by `host-secrets-populate`: the tailnet node key, the
FlakeHub and Cachix tokens, the operator-tool secrets. lumquat also needs its
LUKS passphrase at install time, from secretspec (scope `install-lumquat`), to
format its root.

## Where it runs

From **calamansi** for lumquat, from **lumquat** for calamansi — never the
machine being installed (kexec would end the run half-way), and never the Mac:
the token and the passphrase stay on the servers. The script refuses both.
For a LUKS host it also reads the installing server's own BWS token (to reach
the passphrase), so podman needs passwordless sudo there too.

Run it inside `tmux`: a real install takes a while, and a dropped ssh session
stops it (the script cleans up, but the target may be half-installed).

It runs from a **clean checkout**: what it installs is exactly `HEAD`, and its
pre-flight builds that commit's `disko-<host>` check. Install from `main`.

Neither server has `just` on its PATH; the devshell does:

```sh
ssh podman@calamansi
tmux new -s install
hostname
cd ~/nix-config
git switch main
git pull --ff-only
git status --short
nix develop -c just install-host lumquat 10.40.0.87 --dry-run
```

The address is the target's **LAN** address (`docs/network.md`), not its
tailnet name: after kexec the target runs the nixos-anywhere installer, which
has no tailscale.

Always do a `--dry-run` first. It runs every pre-flight check and stages the
secrets, prints the nixos-anywhere command, and changes nothing on the target
beyond a throwaway ssh key it removes again on exit.

## Two entry points

### Reinstall (the host is up)

```sh
nix develop -c just install-host <host> <lan-address>
```

Runs as `podman` on the live host (passwordless sudo) and lets nixos-anywhere
kexec into its installer. The BWS token is copied from the old host into a 0700
staging directory on the installing server; nothing to paste.

### New hardware

1. At the machine's console, boot the NixOS installer USB and run `passwd` to
   give `root` a password.
2. If the host is new to this flake, add `hosts/<host>/` first — a
   `disko.nix` naming its disks by `/dev/disk/by-id/…` and a placeholder
   `hardware-configuration.nix` — and get its `disko-<host>` check green.
3. Then:

   ```sh
   nix develop -c just install-host <host> <lan-address> --new-hardware
   ```

   It asks for the installer's root password, then for a newly issued BWS
   access token (no echo). nixos-anywhere skips kexec (it is already in an
   installer) and writes a fresh `hosts/<host>/hardware-configuration.nix`:
   review that diff, then commit it.

## What the script does

1. **A throwaway ssh key**, authorised on the target. On a reinstall it is
   added over Tailscale SSH when the installing server is allowed in
   (calamansi → lumquat is). Otherwise (lumquat → calamansi is not allowed)
   the script prints one line, `echo '<key>' | ssh podman@<host> '…'`: paste
   **all of it** into a new terminal **on your Mac**, which is allowed in, then
   press Enter in the install session. It is the public half: nothing secret.
   nixos-anywhere uses it, and its kexec installer inherits it.
2. **Pre-flight.** It refuses to continue unless:
   - the target is the host it claims to be (and, on a reinstall, podman has
     passwordless sudo and a BWS token to carry over);
   - every disk in the layout exists there with the serial its by-id path
     names. Disks not in the layout are listed as untouched — on lumquat that
     is the Windows NVMe;
   - `checks.x86_64-linux.disko-<host>` builds green for `HEAD` (cached when it
     already has);
   - on LUKS hosts, the passphrase resolves through secretspec;
   - you type `destroy` under the host's destroy list, and then its name.
3. **Secrets.** The token is staged for `--extra-files` with no trailing newline
   and lands at `/var/lib/secrets/bws-access-token`, root-owned. The LUKS
   passphrase is resolved into memory (the run stops if it comes back empty)
   and goes to `--disk-encryption-keys` through process substitution, so it is
   never written to a file on the installing server.
4. **Tailnet nodes.** It stops and asks you to remove `<host>` and
   `<host>-rex` in the [Tailscale admin console](https://login.tailscale.com/admin/machines),
   so the reinstalled host enrols under its own name. Its node key must still
   be valid: `<HOST>_TAILSCALE_AUTH_KEY` in BWS is reusable today; if it has
   been swapped for one-time keys (see `secretspec.toml`), mint a fresh one
   first.
5. **Install.** `nixos-anywhere --copy-host-keys --extra-files …
   --disko-mode disko`. LUKS hosts run `--phases kexec,disko,install`, then the
   script enrols TPM2 from the installer
   (`systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0
   --unlock-key-file=/tmp/secret.key /dev/disk/by-partlabel/disk-system-crypt`)
   and reboots. (nixos-anywhere copies podman's `authorized_keys` to root's
   before kexec, so the throwaway key reaches the installer as root.)
6. **Post-install.** The ssh host key is unchanged; the host is online on the
   tailnet under its own name (`<host>`, not `<host>-1`); `systemctl --failed`
   is empty; on LUKS hosts `luksDump` shows the passphrase keyslot and the
   `systemd-tpm2` token. Each failure is reported as a PROBLEM and the run
   exits non-zero. When the installing server cannot ssh in over the tailnet
   (lumquat → calamansi), it prints the checks to run from your workstation
   instead. Check your own key separately:
   `ssh -o PreferredAuthentications=publickey podman@<host> true`.

**Unverified on this hardware**, until the first real reinstall: TPM2
enrolment from the kexec installer (BOX-404), and `--copy-host-keys` carrying
the host key across kexec. Both have a fallback: the passphrase at the console,
and a changed host key that the post-install check reports.

## What a reinstall destroys

The script prints the list for the host being installed (between its markers)
and makes you type `destroy`. Keep it current.

**calamansi** — both NVMe drives:

<!-- destroys:calamansi -->
- VictoriaMetrics data (metrics): restore from the weekly vmbackup on storage2 (`docs/runbooks/metrics-backup.md`).
- VictoriaLogs data (logs): the daily redacted archive on storage2 keeps closed days (`docs/runbooks/log-archive.md`); today's logs are lost.
- `/srv/media` on the HP NVMe: scratch, lost.
- Grafana, Alertmanager and vmalert state (silences, annotations): lost; dashboards and rules come back from the flake.
<!-- /destroys -->

**lumquat** — the Samsung 9100 Pro only; the Lexar (Windows) is not in the
layout and is never touched:

<!-- destroys:lumquat -->
- Model files: re-downloadable, but large; budget the download time before the host serves again.
- Container state (podman volumes, images): images re-pull; anything only in a volume is lost.
<!-- /destroys -->

`/srv/media` stays scratch on purpose (BOX-408): if the media work queue ever
keeps data there that matters, revisit this.

## At lumquat's console

Schedule a lumquat reinstall for when you are at its console. If TPM2
enrolment from the installer did not take, the first boot stops at the LUKS
passphrase prompt: type it (it is `lumquat-luks-passphrase` in BWS), then enrol
from the running system as in `docs/luks-unlock-strategy.md`.

## Gotchas carried over

From bringing up calamansi by hand (BOX-324), still true:

1. **No trailing newline on the BWS token.** `bws` rejects one, and the error
   blames a MAC mismatch. The script stages it with `printf '%s'`; anything
   that writes the token by hand must do the same.
2. **The console password is break-glass.** Our config sets
   `PasswordAuthentication = false` and `PermitRootLogin = "no"`, so after the
   install only keys get in over ssh. The console password is a separate
   credential; with `users.mutableUsers = true` it persists across switches,
   but a reinstall starts from none: set one at the console (`passwd podman`)
   after the first boot.
3. **`/etc/nixos/` is not an input.** The flake builds from `hosts/<host>/`;
   when a host fails to evaluate on something the installer clearly set, look
   there.
4. **`ssh host true` is not a credential probe.** An existing ControlMaster for
   the host answers it without authenticating. The script pins
   `ControlMaster=no` and its own known-hosts file for every connection.
5. **Never decide "is this the local host" from `$(hostname)` alone.** An
   installer is hostnamed `nixos`, and operators name a fresh box by address.
   The script compares names and addresses.

## If it goes wrong

- **Pre-flight fails:** nothing has changed on the target; fix what it names and
  rerun. The throwaway key is removed on exit.
- **nixos-anywhere fails before the disko phase:** the host still runs its old
  system after a reboot (kexec does not touch the disks).
- **It fails during or after disko:** the disks are reformatted. Rerun the
  script; on a reinstall the target may now be sitting in the installer, which
  means `--new-hardware` (root, password from `passwd` at its console).
- **The host does not join the tailnet:** at its console,
  `systemctl status host-secrets-populate tailscaled-autoconnect`. A bad token
  or a spent node key is the usual cause.
