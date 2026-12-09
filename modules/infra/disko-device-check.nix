# Activation-time check: warn when a disk named in the host's disko layout
# (hosts/<host>/disko.nix, docs/adr/0008) is not present.
#
# Each disk's `device` is a by-id path (model + serial), which disko uses only
# when formatting, so a replaced or moved drive breaks nothing at boot — the
# mounts go by partlabel (or by-uuid during adoption). It would break the next
# `disko` or nixos-anywhere run against the host, which is the moment a stale
# layout is least welcome. Warn on every switch instead, like checkLuksTpm2 in
# hosts/lumquat/hardware-configuration.nix.
#
# Imported for every NixOS host by modules/infra/nixos-builder.nix; defines
# nothing on a host without a layout.
{
  config,
  lib,
  ...
}:
let
  disks = config.disko.devices.disk;
in
{
  config = lib.mkIf (disks != { }) {
    system.activationScripts.checkDiskoDevices = ''
      ${lib.concatStrings (
        lib.mapAttrsToList (name: disk: ''
          if [ ! -e ${lib.escapeShellArg disk.device} ]; then
            echo >&2
            echo >&2 "  ⚠  WARNING: disko disk '${name}' not found: "${lib.escapeShellArg disk.device}
            echo >&2 "  The drive was replaced or moved. Mounts are unaffected, but"
            echo >&2 "  formatting with disko or nixos-anywhere would fail or miss it."
            echo >&2 "  Update hosts/${config.networking.hostName}/disko.nix to the drive's by-id path."
            echo >&2
          fi
        '') disks
      )}
    '';
  };
}
