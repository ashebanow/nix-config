# calamansi disk layout — see docs/adr/0008.
#
# Describes both NVMe drives exactly as they are; the NixOS module only
# generates fileSystems and swapDevices from it. Nothing here is formatted
# unless the disko CLI or nixos-anywhere is run against this host.
#
# Each disk's `device` is its by-id path (model + serial), used only when
# formatting: NVMe numbering is not stable on this machine (nvme0n1/nvme1n1
# swapped across a reboot on 2026-12-07), so a format can only ever hit the
# drive it names.
#
# STEP A (BOX-413): every partition's `device` is overridden to today's
# by-uuid path, so the mounts are byte-identical to the hand-written ones they
# replace. The overrides reach the filesystem/swap content through disko's
# parent `device` default. Step B (BOX-414) renames the GPT partitions live to
# disko's `disk-<disk>-<part>` names and deletes every `byUuid` override;
# until then the layout cannot reinstall the host (a fresh format makes new
# UUIDs).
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
let
  byUuid = uuid: "/dev/disk/by-uuid/${uuid}";
  # Today's swap partition size; root ends this far before the disk's end.
  swapSize = "9227472K";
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
            device = byUuid "1618-901C";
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
            device = byUuid "0855a02b-787f-44bb-8864-a79e45945daa";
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
            device = byUuid "5f373b17-1e51-4853-98df-b93c79c07212";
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
          device = byUuid "9e50eff7-1600-4e38-871b-bef9e6302292";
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
