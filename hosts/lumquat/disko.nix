# lumquat disk layout — see docs/adr/0008.
#
# Describes the system disk exactly as it is; the NixOS module only generates
# fileSystems and boot.initrd.luks.devices from it. No real disk is formatted
# unless the disko CLI or nixos-anywhere is run against this host; the
# disko-lumquat flake check formats only virtual disks in a VM (and cannot
# pass until step B drops the by-uuid overrides below).
#
# Only the Samsung 9100 Pro. The second NVMe (Lexar NQ790, serial
# QHM541R002778P220Q) holds Windows and must NEVER appear in this file: a
# layout entry is a disk disko may format.
#
# The disk's `device` is its by-id path (model + serial), used only when
# formatting, so a format can only ever hit the drive it names.
#
# STEP A (BOX-415): each partition's `device` is overridden to today's by-uuid
# path (the ESP's vfat UUID, the LUKS header UUID), so fstab and crypttab are
# what the hand-written entries produced. Step B (BOX-416) renames the GPT
# partitions live to `disk-system-{esp,crypt}` and deletes every `byUuid`
# override; until then the layout cannot reinstall the host (a fresh format
# makes new UUIDs).
#
# Geometry (512-byte sectors, read 2026-12-08):
#   p1 ESP   start 4096     2097152 sectors (1 GiB)
#   p2 crypt start 2101248  3904927854 sectors (the rest)
# A format reproduces the ESP size; it would start at 1 MiB rather than 2 MiB
# (sgdisk's default alignment), and the LUKS partition takes the rest.
let
  byUuid = uuid: "/dev/disk/by-uuid/${uuid}";
in
{
  disko.devices.disk.system = {
    type = "disk";
    device = "/dev/disk/by-id/nvme-Samsung_SSD_9100_PRO_with_Heatsink_2TB_S7ZNNJ0YC00405V";
    content = {
      type = "gpt";
      partitions = {
        esp = {
          priority = 1;
          type = "EF00";
          size = "1G";
          device = byUuid "8A6E-4E07";
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
          };
        };
        crypt = {
          type = "8300";
          size = "100%";
          device = byUuid "2363ecb6-9c4e-4c6a-a948-1e5e24089470";
          content = {
            type = "luks";
            # The mapper name every generation since install has unlocked to.
            name = "luks-root";
            # Read only by a format (disko / nixos-anywhere
            # --disk-encryption-keys), never by the running system.
            passwordFile = "/tmp/secret.key";
            # Becomes boot.initrd.luks.devices.luks-root. TPM2 auto-unlock
            # with the passphrase keyslot as fallback; see
            # docs/luks-unlock-strategy.md.
            settings.crypttabExtraOpts = [ "tpm2-device=auto" ];
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/";
              # disko's default mountOptions `[ "defaults" ]` merge with the
              # `x-initrd.mount` NixOS adds to `/`, so fstab reads
              # `x-initrd.mount,defaults` where the hand-written entry gave
              # `x-initrd.mount` — the same accepted no-op difference as
              # calamansi's `/` (docs/adr/0008).
            };
          };
        };
      };
    };
  };
}
