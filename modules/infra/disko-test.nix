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
{ config, lib, ... }:
let
  byPartlabel = device: lib.hasPrefix "/dev/disk/by-partlabel/" device;
  mounts = lib.filter (fs: byPartlabel fs.device) (lib.attrValues config.fileSystems);
  swaps = lib.filter (s: byPartlabel s.device) config.swapDevices;
in
{
  # Checks appended to the install test, which on its own only waits for
  # local-fs.target — reached even when a `nofail` mount (calamansi's
  # /srv/media) failed. In the booted VM, each partlabel mount and swap must
  # sit on the very node its by-partlabel link resolves to.
  #
  # The final machine.crash() works around disko v1.13.0 against this
  # nixpkgs' test driver: disko registers the rebooted VM with
  # `driver.machines.append(...)`, but `driver.machines` is now a property
  # returning a fresh list, so the driver never releases that VM and the build
  # hangs until its one-hour global timeout. crash() makes qemu quit, so the
  # driver can exit. Drop it once disko registers the machine properly.
  config.disko.tests.extraChecks = lib.mkIf (config.disko.devices.disk != { }) (
    lib.mkAfter (
      # try/finally so a failing check still releases the VM and fails fast.
      "try:\n"
      + lib.concatMapStrings (fs: ''
        ${"    "}machine.succeed('test "$(readlink -f ${fs.device})" = "$(findmnt -no SOURCE --mountpoint ${fs.mountPoint})"')
      '') mounts
      + lib.concatMapStrings (s: ''
        ${"    "}machine.succeed('swapon --show=NAME --noheadings | grep -qx "$(readlink -f ${s.device})"')
      '') swaps
      + ''
        finally:
            machine.crash()
      ''
    )
  );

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
