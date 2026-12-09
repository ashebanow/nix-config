# calamansi disk layout — see docs/adr/0008.
#
# Describes both NVMe drives exactly as they are; the NixOS module only
# generates fileSystems and swapDevices from it. No real disk is formatted
# unless the disko CLI or nixos-anywhere is run against this host; the
# disko-calamansi flake check formats only virtual disks in a VM.
#
# Each disk's `device` is its by-id path (model + serial), used only when
# formatting: NVMe numbering is not stable on this machine (nvme0n1/nvme1n1
# swapped across a reboot on 2026-12-07), so a format can only ever hit the
# drive it names.
#
# Mounts go by disko's GPT partition names (`/dev/disk/by-partlabel/disk-<disk>-<part>`),
# which the live partitions were renamed to in BOX-414; step A (BOX-413) had
# adopted them by UUID first. Only partition names survive a reformat, so this
# is what lets nixos-anywhere reinstall the host from this file.
#
# Geometry (512-byte sectors, read 2026-12-08):
#   system  p1 ESP  start 4096     2097152 sectors (1 GiB)
#           p2 root start 2101248  3980241096 sectors (the rest)
#           p3 swap start 3982342344  18454944 sectors (9227472 KiB)
#   media   p1 data start 2048     1000212480 sectors (to the aligned end)
# A format reproduces the partitions, not the exact sectors. The ESP (1 GiB)
# and media data are exact. The ESP would start at 1 MiB rather than 2 MiB
# (sgdisk's default alignment), and root's end is aligned down to 1 MiB, so
# root shifts and swap (the remainder) comes out within a couple of MiB of
# today's 9227472 KiB. Nothing reads these sizes outside a format.
{ config, ... }:
let
  # Today's swap partition size; root ends this far before the disk's end.
  # The disko-calamansi flake check formats 4 GiB virtual disks, so it gets a
  # swap small enough to leave root some room (modules/infra/disko-test.nix).
  swapSize = if config.my.diskoInstallTest then "512M" else "9227472K";
in
{
  disko.devices.disk = {
    system = {
      type = "disk";
      device = "/dev/disk/by-id/nvme-Predator_SSD_GM7000_2TB_PSBG54010303597";
      content = {
        type = "gpt";
        partitions = {
          esp = {
            priority = 1;
            type = "EF00";
            size = "1G";
            content = {
              type = "filesystem";
              format = "vfat";
              mountpoint = "/boot";
              mountOptions = [
                "fmask=0077"
                "dmask=0077"
              ];
            };
          };
          root = {
            priority = 2;
            type = "8300";
            # Everything but the swap partition at the end of the disk.
            end = "-${swapSize}";
            content = {
              type = "filesystem";
              format = "ext4";
              mountpoint = "/";
              # disko's default mountOptions `[ "defaults" ]` merge with the
              # `x-initrd.mount` NixOS adds to `/`, so fstab reads
              # `x-initrd.mount,defaults` where the hand-written entry gave
              # `x-initrd.mount`. Accepted as the one expected difference in
              # the step A gate: `defaults` is what `/` was mounted with
              # anyway, and `[ ]` is rejected by fileSystems' non-empty type.
            };
          };
          swap = {
            # 100% → created last (priority 9001), so it is p3.
            size = "100%";
            content.type = "swap";
          };
        };
      };
    };

    # Working storage for audio/video processing (format conversion,
    # thumbnailing): reads, writes and throws away large files. Scratch, not a
    # system disk: `nofail` with a short device timeout so a dead drive costs
    # this mount and not the boot. `noatime` because transcoding reads every
    # file it touches. TRIM comes from the weekly fstrim timer (NixOS
    # default), not the `discard` mount option. Its ownership rule stays in
    # configuration.nix.
    media = {
      type = "disk";
      device = "/dev/disk/by-id/nvme-HP_SSD_FX900_Pro_512GB_HBSE34084700072";
      content = {
        type = "gpt";
        partitions.data = {
          type = "8300";
          size = "100%";
          content = {
            type = "filesystem";
            format = "ext4";
            mountpoint = "/srv/media";
            mountOptions = [
              "nofail"
              "noatime"
              "x-systemd.device-timeout=10s"
            ];
          };
        };
      };
    };
  };
}
