# Adopt a host's disks into disko in place

How a running host's disks come under `hosts/<host>/disko.nix` without being
reformatted. The layout describes the disks exactly as they are, the generated
mounts replace the hand-written ones, and nothing on disk changes except GPT
partition names. The design is
[ADR 0008](../adr/0008-disks-declared-with-disko-adopted-in-place.md) and
BOX-403. calamansi (BOX-406) and lumquat (BOX-407) were adopted this way; their
tickets and PRs (#78–#81) are the worked examples.

Adoption is what makes a host reinstallable: once it is done,
[install-or-reinstall-a-server.md](install-or-reinstall-a-server.md) can
rebuild it from its layout. A host that is being installed from scratch skips
this runbook; it gets a `disko.nix` with no overrides from the start.

| Host | Disks in the layout | Encrypted | Adoption |
| --- | --- | --- | --- |
| calamansi | `system` (esp, root, swap), `media` (data) | no | done: BOX-413, BOX-414 |
| lumquat | `system` (esp, crypt); the Windows NVMe never | LUKS + TPM2 | done: BOX-415, BOX-416 |
| yuzu | `system` (esp, root, swap); the Windows NVMe never | no | planned: BOX-450 |

## The one idea

> Mounts follow GPT partition names, so the only live change is a rename.

disko mounts each partition by `/dev/disk/by-partlabel/disk-<disk>-<part>` and
ignores filesystem labels. Overriding a partition's `device` to its
`/dev/disk/by-uuid/…` path makes the layout produce today's mounts exactly.
That gives two steps, each its own PR:

- **Step A** adopts by UUID. The generated mounts are byte-identical; nothing
  on disk changes.
- **Step B** renames the partitions live (`sgdisk -c`, metadata only) and drops
  the overrides. It is not optional: a layout that pins today's UUIDs cannot
  reinstall the host, because a format makes new ones.

No UUID changes in either step, so every older generation still boots.

## Rules

- **Every PR that changes a host's disks merges only after it has been
  deployed from its branch to that host and rebooted cleanly.** `main` never
  holds a disk config that has not booted on its host.
- **Live renames, switches and reboots happen with the operator present.** On a
  LUKS host that means at its console, in case the unlock falls back to the
  passphrase. On a desktop, a reboot ends the session; schedule it.
- **Identify disks by serial, never by `nvmeXn1`.** NVMe numbering is not
  stable (calamansi's swapped across a reboot on 2026-12-07). Check the serial
  immediately before any command that writes to a disk.
- **A disk that must not be formatted never appears in `disko.nix`.** Any disk
  in the layout is one disko or nixos-anywhere may format. Windows drives
  (lumquat's Lexar, yuzu's Crucial P3) stay out, and the layout's header says
  so.
- **Build and run the gates on a Linux host** (the host itself, or calamansi).
  The Macs cannot build Linux derivations.

## Before you start

Read the disks on the host. These are read-only:

```sh
lsblk -o NAME,SIZE,TYPE,FSTYPE,PARTLABEL,UUID,MOUNTPOINTS,SERIAL,MODEL
ls -l /dev/disk/by-id | grep -v -e part -e eui
sudo sgdisk -p /dev/disk/by-id/<disk-by-id>
cat /proc/swaps
```

Write down, per disk: its by-id path (`nvme-<model>_<serial>`), its serial, and
whether it belongs in the layout. Per partition: number, start and size in
sectors, type code, filesystem, mountpoint, mount options (from the current
`fileSystems`), today's by-uuid path, today's partlabel and its disko name.

Disk attributes name the disk's **role** and partitions their **purpose**
(ADR 0008): `system` with `esp`, `root`, `swap` or `crypt`; a second disk by
what it holds, such as `media` with `data`. disko names each partition
`disk-<disk>-<part>`.

On a LUKS host, also record the mapper name (every generation since install
has unlocked to it, so keep it) and which PCRs the TPM2 token is bound to:

```sh
sudo cryptsetup luksDump /dev/disk/by-uuid/<luks-uuid> | sed -n '/^Tokens:/,/^Digests:/p'
```

A token bound to PCR 5 (which measures the GPT) would break the unattended
unlock at the rename. lumquat's is bound to PCR 0 only.

## Step A: adopt by UUID (PR 1)

1. **Branch**, e.g. `refactor/<host>-disko-step-a`.
2. **Write `hosts/<host>/disko.nix`.** Copy the header and structure from
   `hosts/calamansi/disko.nix` (plain partitions and swap) or
   `hosts/lumquat/disko.nix` (LUKS). The builder imports the file when it
   exists; there is no flag. In it:
   - each disk's `device` is its by-id path. disko reads it only when
     formatting.
   - partitions are listed so that a format recreates them in today's order:
     `priority = 1` on the ESP, fixed sizes before `size = "100%"`, which
     disko creates last. calamansi's root uses `end = "-<swap size>"` so swap
     stays at the end of the disk.
   - each partition carries `device = byUuid "<uuid>";`, with
     `let byUuid = uuid: "/dev/disk/by-uuid/${uuid}"; in`. The override reaches
     the filesystem, swap or LUKS content through disko's parent `device`
     default.
   - mount options are copied from the hand-written entries (`/boot` keeps
     `fmask=0077`/`dmask=0077`).
   - for LUKS: `name` is the existing mapper, `settings.crypttabExtraOpts`
     copies today's crypttab options (`tpm2-device=auto`), and
     `passwordFile = "/tmp/secret.key"` is read only by a format.
   - a geometry comment records the sectors you read, as the existing layouts
     do.
3. **Delete the hand-written disk entries in the same change.** Remove
   `fileSystems`, `swapDevices` and `boot.initrd.luks.devices` from
   `hardware-configuration.nix`, and any `fileSystems` from
   `configuration.nix`. disko sets these at normal priority, so a duplicate
   with a different device is an evaluation error, not an override. Keep
   everything else: kernel modules, CPU and GPU settings, kernel parameters,
   and host-specific workarounds. Anything that read a device path from a
   hand-written entry should read the generated one, as lumquat's
   `checkLuksTpm2` reads `config.boot.initrd.luks.devices.luks-root.device`.
   Give the file the standard header:

   ```nix
   # <host> hardware configuration — <machine>.
   # Maintained by hand; never regenerated by nixos-generate-config.
   # Disks, partitions, mounts, LUKS and swap live in disko.nix.
   ```

4. **Confirm the overrides took effect**, by evaluation, not assumption:

   ```sh
   nix eval --json .#nixosConfigurations.<host>.config.fileSystems \
     --apply 'builtins.mapAttrs (_: f: f.device)'
   nix eval --json .#nixosConfigurations.<host>.config.swapDevices \
     --apply 'map (s: s.device)'
   ```

   Every device should be a `/dev/disk/by-uuid/…` path (or `/dev/mapper/<name>`
   for a filesystem inside LUKS).

5. **Gate: byte-identical to `main`.** Run the [gate](#the-gate) against
   `main`. The only accepted difference is on `/`:

   ```diff
   -/dev/disk/by-uuid/<uuid> / ext4 x-initrd.mount 0 1
   +/dev/disk/by-uuid/<uuid> / ext4 x-initrd.mount,defaults 0 1
   ```

   disko's default mount options merge with the `x-initrd.mount` NixOS adds to
   `/`, and `[ ]` fails `fileSystems`' non-empty type. Every other host's
   toplevel drvPath must be unchanged. Paste the diff into the PR.

6. **Missing-drive warning.** `modules/infra/disko-device-check.nix` warns on
   every switch when a layout's by-id path is missing. Run the activation
   snippet as root and confirm it prints nothing; a typo in a by-id path shows
   up here.

   ```sh
   nix eval --raw .#nixosConfigurations.<host>.config.system.activationScripts.checkDiskoDevices \
     --apply 's: s.text or s' | sudo bash
   ```

7. **Build the full system**, then deploy from the branch with the operator
   present: check the branch out on the host (a worktree is fine), `just
   switch`, reboot. Run the [checks after each reboot](#after-each-reboot).
   On a LUKS host, the unlock must be unattended, as fast as before
   (`journalctl -b | grep 'Cryptography Setup'`, from `Starting` to
   `Finished`; lumquat's takes about 1 s). If it stops at the
   passphrase prompt, type the passphrase, roll back, and count the step as
   failed.

8. **Merge** (squash, `refactor:` title), then switch the host to `main`. It
   should be a no-op with the same toplevel.

`checks.x86_64-linux.disko-<host>` now exists, and fails by design until
step B: the VM's fresh disks have new UUIDs.

## Step B: rename and drop the overrides (PR 2)

1. **Back up each disk's partition table, and on LUKS hosts its header.**

   ```sh
   sudo mkdir -p /root/disko-adoption
   sudo sgdisk --backup=/root/disko-adoption/gpt-<serial>.bin /dev/disk/by-id/<disk-by-id>
   sudo cryptsetup luksHeaderBackup /dev/disk/by-uuid/<luks-uuid> \
     --header-backup-file /root/disko-adoption/luks-header-<luks-uuid>.img   # LUKS only
   sudo sha256sum /root/disko-adoption/*
   ```

   Copy the files to another server's `/root/disko-adoption/<host>/` (calamansi
   and lumquat hold each other's), and compare the `sha256sum` on both ends.
   The backup must leave the host before anything is renamed.

2. **Rename live, after checking the serial.** Partition numbers come from
   `sgdisk -p`; the names from your table.

   ```sh
   disk=/dev/disk/by-id/<disk-by-id>
   test "$(lsblk -dno SERIAL "$disk")" = <serial> || echo 'WRONG DISK: stop'
   sudo sgdisk -c 1:disk-system-esp -c 2:disk-system-root -c 3:disk-system-swap "$disk"
   ```

   `sgdisk` warns that the kernel still uses the old table, then succeeds. That
   is expected: only the name changed, and the deploy reboot refreshes the
   kernel's view.

3. **Refresh udev and verify.** The BOX-412 rehearsal proved this is enough
   without a reboot:

   ```sh
   sudo udevadm trigger --action=change --subsystem-match=block && sudo udevadm settle
   for p in <part>=<uuid> …; do   # e.g. disk-system-root=dd71e1c7-…
     test "$(readlink -f /dev/disk/by-partlabel/${p%%=*})" = "$(readlink -f /dev/disk/by-uuid/${p#*=})" \
       && echo "ok ${p%%=*}" || echo "MISMATCH ${p%%=*}"
   done
   ```

   Every partition must print `ok`. On a mismatch, restore the backup
   (`sgdisk --load-backup=… "$disk"`) and stop.

4. **Drop the overrides.** Delete every `device = byUuid …` line and the
   `byUuid` helper, and update the layout's header to say the partitions were
   renamed (see the existing layouts).

5. **Gate: only UUID → partlabel.** Run the [gate](#the-gate) against `main`.
   Every difference must be a `/dev/disk/by-uuid/…` path replaced by its
   `/dev/disk/by-partlabel/…` path, in fstab, initrd fstab, swap and the LUKS
   devices (crypttab). Every other host's toplevel drvPath must be unchanged.

6. **Install test.** It formats the layout onto VM disks, installs the host,
   boots it and checks that each partlabel mount, swap and LUKS container sits
   on its link's node (`modules/infra/disko-test.nix`):

   ```sh
   nix build -L .#checks.x86_64-linux.disko-<host>
   ```

   disko's test disks are 4 GiB. A layout with sizes that do not fit (a fixed
   swap, or root ending a fixed distance before the disk's end) scales them
   down under `config.my.diskoInstallTest`, as calamansi's `swapSize` does;
   nothing else may change under that flag. A LUKS layout strips
   `tpm2-device=auto` in `disko.tests` and types the passphrase by OCR, as
   lumquat's does. Paste the result line (host, disko version, nixpkgs
   revision) into the PR.

7. **Deploy from the branch**, reboot, and run the
   [checks after each reboot](#after-each-reboot). `findmnt` must now show
   by-partlabel sources. On a LUKS host, `journalctl -b` should show
   `Expecting device /dev/disk/by-partlabel/disk-system-crypt` and an
   unattended unlock.

8. **Merge**, then switch the host to `main`. Mark the host done in the table
   at the top of this runbook. If the host is a server, it can now be reinstalled from
   [install-or-reinstall-a-server.md](install-or-reinstall-a-server.md).

**Deploy step B only after the rename.** A host whose partitions still carry
their old names waits at boot on by-partlabel devices that do not exist.

## LUKS hosts

Everything above applies; these are the additions, gathered in one place.
lumquat is the worked example, and
[luks-unlock-strategy.md](../luks-unlock-strategy.md) covers the unlock itself.

- **Before you start:** record the mapper name and today's crypttab options,
  and check the TPM2 token's PCRs (`cryptsetup luksDump`). A token bound to
  PCR 5 would not survive the step B rename.
- **Layout:** the `crypt` partition's content is `type = "luks"`, with `name`
  set to the existing mapper, `settings.crypttabExtraOpts` copied from today's
  crypttab (`[ "tpm2-device=auto" ]`), and `passwordFile = "/tmp/secret.key"`,
  which only a format reads. The filesystem inside mounts from
  `/dev/mapper/<name>`.
- **Hardware file:** `boot.initrd.luks.devices` is deleted with the other disk
  entries; anything that named the LUKS device reads
  `config.boot.initrd.luks.devices.<name>.device` instead.
- **Gate:** the `luks` file in the [gate](#the-gate) is the initrd crypttab. In
  step A it must be identical; in step B only its `device` changes, to
  `/dev/disk/by-partlabel/disk-system-crypt`.
- **Backup (step B):** the LUKS header too, with `cryptsetup
  luksHeaderBackup`, copied off the host with the GPT backup.
- **After each reboot:** the unlock is unattended and as fast as before
  (`journalctl -b | grep 'Cryptography Setup'`, about 1 s on lumquat); after
  step B it reads `Expecting device /dev/disk/by-partlabel/disk-system-crypt`.
  Run `checkLuksTpm2` as for the missing-drive warning; it should print
  nothing.
- **Install test:** its VM has no TPM, so the layout strips `tpm2-device=auto`
  in `disko.tests` and types the passphrase by OCR.
- **Fallback:** if a boot stops at the passphrase prompt, type it at the
  console (`<host>-luks-passphrase` in BWS), roll back, and count the step as
  failed.

## Merge checklist (each PR)

- [ ] Full system builds on a Linux host
- [ ] The step's gate passes, and its diff is in the PR
- [ ] The missing-drive warning prints nothing (step A)
- [ ] The `disko-<host>` install test passes, its result line in the PR (step B)
- [ ] Deployed from the branch and rebooted, with the operator present
- [ ] Same mounts as before, compared by UUID; `systemctl --failed` empty
- [ ] LUKS hosts: unlocked unattended
- [ ] Merged (squash, `refactor:` title); the host switched to `main`

## The gate

Dumps everything a disk change can touch, for one host at one flake ref. Run
it once for `main` and once for the branch, then diff. Run it from the branch's
checkout:

```sh
gate() {  # gate <flake-ref> <host> <out-dir>
  local c="$1#nixosConfigurations.$2.config"
  mkdir -p "$3"
  nix eval --raw "$c.environment.etc.fstab.text" >"$3/fstab"
  cat "$(nix build --no-link --print-out-paths \
    "$c.boot.initrd.systemd.managerEnvironment.SYSTEMD_SYSROOT_FSTAB")" >"$3/initrd-fstab"
  nix eval --json "$c.swapDevices" --apply 'map (s: s.device)' >"$3/swap"
  nix eval --json "$c.boot.initrd.luks.devices" \
    --apply 'builtins.mapAttrs (_: l: { inherit (l) device crypttabExtraOpts; })' >"$3/luks"
}
out=$(mktemp -d)
gate "git+file://$PWD?ref=main" <host> "$out/main"
gate . <host> "$out/branch"
diff -ru "$out/main" "$out/branch"
for h in $(nix eval --json .#nixosConfigurations --apply builtins.attrNames | jq -r '.[]'); do
  # every host but <host>: the two drvPaths must match
  for r in "git+file://$PWD?ref=main" .; do
    nix eval --raw "$r#nixosConfigurations.$h.config.system.build.toplevel.drvPath"; echo
  done
done
```

`nix-diff` between the two toplevels explains any surprise: in step A it should
trace every change to `etc-fstab`, `initrd-fstab` and the `checkDiskoDevices`
activation snippet.

## After each reboot

```sh
findmnt -no SOURCE,TARGET,OPTIONS / /boot   # plus any other mount in the layout
swapon --show
systemctl --failed
journalctl -b -p warning | grep -i -e disko -e cryptsetup -e tpm2
```

- the same filesystems are mounted as before, compared by UUID
  (`lsblk -o NAME,UUID,MOUNTPOINTS`);
- swap is on the same partition;
- `systemctl --failed` is empty;
- after step B, every source is a `by-partlabel` path, or `/dev/mapper/<name>`
  over one.

## Rollback

- **A bad switch:** `sudo nixos-rebuild switch --rollback`, or the previous
  generation at the systemd-boot menu. Older generations still boot after a
  rename: they mount by UUID, and no UUID changed.
- **A bad rename:** `sudo sgdisk --load-backup=/root/disko-adoption/gpt-<serial>.bin
  /dev/disk/by-id/<disk-by-id>`, then `udevadm trigger` and `settle`.
- **A LUKS host that will not unlock unattended:** type the passphrase at the
  console (`<host>-luks-passphrase` in BWS), roll back, then see
  `docs/luks-unlock-strategy.md`.

## Done

- `findmnt` shows every layout mount by `by-partlabel`, and swap is on
  `disk-<disk>-swap`.
- `systemctl --failed` is empty after the final reboot.
- `disko-<host>` has passed.
- Both PRs are merged and the host runs `main`.
