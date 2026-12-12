# Disks are declared with disko, adopted in place

Status: accepted (2026-12-08, BOX-402; map BOX-399)

The servers' disks were declared by hand: `fileSystems`, `swapDevices` and `boot.initrd.luks.devices`
by UUID in `hardware-configuration.nix`, matching whatever the installer had made. Nothing in the
repo could recreate a layout, so rebuilding a host from bare metal meant redoing it by hand. We
move calamansi and lumquat to [disko](https://github.com/nix-community/disko) for that
repeatability, but **adopt the existing disks in place**: each layout describes the disks exactly as
they are, and the switch reformats nothing. A layout change (btrfs, impermanence, encrypting
calamansi) would force a reinstall, so it is a separate effort.

## Decisions

**No capability flag.** `modules/infra/nixos-builder.nix` imports `disko.nixosModules.disko` for
every NixOS host. It does nothing until `disko.devices` is set, the same arrangement as quadlet-nix.
The builder imports `hosts/<host>/disko.nix` when that file exists, the way it already discovers
`capabilities.nix`. A `my.disko` flag would add nothing: imports cannot depend on config, so a flag
could only gate `disko.devices`, and a layout is per-host data, not a reusable feature.

**Pinned to a release tag**, `github:nix-community/disko/v1.13.0` with `nixpkgs.follows`, like
quadlet-nix and worktrunk. A tool that can format disks changes only by a deliberate bump. It is a
flake input because nixpkgs ships disko's CLI but not its NixOS module.

**Disks by role, partitions by purpose.** disko names each GPT partition `disk-<disk>-<part>`:
calamansi has `disk-system-{esp,root,swap}` and `disk-media-data`, and lumquat has
`disk-system-{esp,crypt}`, with its LUKS mapper still `luks-root`. Each disk's `device` is its
`/dev/disk/by-id/nvme-<model>_<serial>` path, which disko uses only when formatting. NVMe numbering
is not stable: calamansi's two drives swapped `nvme0n1` and `nvme1n1` across a reboot on 2026-12-07.
A by-id path means a format can only ever hit the drive it names.

**`disko.nix` owns every disk; `hardware-configuration.nix` owns everything else.** The same change
that adds a host's layout deletes its hand-written `fileSystems`, `swapDevices` and LUKS devices.
disko sets these options at normal priority, so a duplicate entry with a different device is an
evaluation error, not an override. Kernel modules, CPU and GPU settings and kernel parameters stay.
Both hardware files carry the same header: maintained by hand, never regenerated, disks in
`disko.nix`. calamansi's `/srv/media` mount and its options move into the layout; what the operator
account does with the mount (the tmpfiles ownership rule) stays in `configuration.nix`.

## Consequences

Repeatability means `nixos-anywhere --flake .#<host>` can rebuild a host, and each layout is proven
by disko's install test on calamansi, not by wiping a real machine. That test cannot exercise TPM2,
so lumquat's TPM2 unlock is only proven on hardware.

**Each host switches in two steps (BOX-403).** Step A adopts the disks with `device` overrides that
point at today's `by-uuid` paths, so the generated fstab, initrd fstab and crypttab are byte-identical
to the hand-written ones, with one accepted exception: disko's default `defaults` mount option is
added to each host's `/`, beside the `x-initrd.mount` NixOS gives it (a no-op; `[ ]` fails
`fileSystems`' non-empty type). Step B renames the GPT partitions live (`sgdisk -c`, metadata only), then
drops the overrides. Step B is not optional: a layout that pins today's UUIDs cannot reinstall a
host, because a fresh format makes new UUIDs. A GPT rename changes no UUID, so every older generation
still boots after it.

Every PR that changes a host's disks merges only after it has been deployed from its branch to that
host and rebooted cleanly, so `main` never holds a disk config that has not booted on its host.

The procedure is in [docs/runbooks/adopt-disks-into-disko.md](../runbooks/adopt-disks-into-disko.md)
(BOX-451).
