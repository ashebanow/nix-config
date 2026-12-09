# lumquat disk layout — see docs/adr/0008.
#
# Describes the system disk exactly as it is; the NixOS module only generates
# fileSystems and boot.initrd.luks.devices from it. No real disk is formatted
# unless the disko CLI or nixos-anywhere is run against this host; the
# disko-lumquat flake check formats only virtual disks in a VM.
#
# Only the Samsung 9100 Pro. The second NVMe (Lexar NQ790, serial
# QHM541R002778P220Q) holds Windows and must NEVER appear in this file: a
# layout entry is a disk disko may format.
#
# The disk's `device` is its by-id path (model + serial), used only when
# formatting, so a format can only ever hit the drive it names.
#
# The ESP mounts, and the LUKS container unlocks, by disko's GPT partition
# names (`/dev/disk/by-partlabel/disk-system-{esp,crypt}`), which the live
# partitions were renamed to in BOX-416; step A (BOX-415) had adopted them by
# UUID first. Only partition names survive a reformat, so this is what lets
# nixos-anywhere reinstall the host from this file.
#
# Geometry (512-byte sectors, read 2026-12-08):
#   p1 ESP   start 4096     2097152 sectors (1 GiB)
#   p2 crypt start 2101248  3904927854 sectors (the rest)
# A format reproduces the ESP size; it would start at 1 MiB rather than 2 MiB
# (sgdisk's default alignment), and the LUKS partition takes the rest.
{ lib, ... }:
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
          content = {
            type = "filesystem";
            format = "vfat";
            mountpoint = "/boot";
          };
        };
        crypt = {
          type = "8300";
          size = "100%";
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

  # The disko-lumquat install test (modules/infra/disko-test.nix). Its VM has
  # no TPM, so the installed system drops the tpm2-device option and falls
  # back to the passphrase prompt — the same path as typing it at lumquat's
  # console. The test types `secretsecret`, which disko's test writes to
  # /tmp/secret.key before formatting; the prompt is read by OCR, the way
  # disko's own luks-interactive-login test does it.
  disko.tests = {
    extraConfig.boot.initrd.luks.devices.luks-root.crypttabExtraOpts = lib.mkForce [ ];
    enableOCR = true;
    bootCommands = ''
      machine.wait_for_text("[Pp]assphrase for")
      machine.send_chars("secretsecret\n")
    '';
  };
}
