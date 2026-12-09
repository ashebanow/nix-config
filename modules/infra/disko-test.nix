# The flag a host's disko layout reads to scale itself down for its
# `disko-<host>` flake check (docs/adr/0008, BOX-405).
#
# That check is disko's `system.build.installTest`: it formats the layout onto
# virtual disks, installs the host's own system, boots it and waits for
# local-fs.target. disko fixes those disks at 4 GiB each, so a layout sized
# for real drives (calamansi's root ends ~9 GiB before the end of a 2 TB disk)
# cannot fit. The check proves the layout's structure — partition names and
# types, filesystems, mounts, LUKS, that it boots — not its sizes.
#
# Imported for every NixOS host by modules/infra/nixos-builder.nix, which sets
# the flag only on the configuration it builds the check from. A layout must
# not change anything but sizes under it.
{ lib, ... }:
{
  options.my.diskoInstallTest = lib.mkOption {
    type = lib.types.bool;
    default = false;
    internal = true;
    description = ''
      True only in the configuration evaluated for this host's disko-<host>
      flake check, whose virtual disks are 4 GiB. Layouts use it to shrink
      partitions that would not otherwise fit; nothing else may read it.
    '';
  };
}
