# How disko adopts existing disks in place (BOX-400)

> Status: superseded by `docs/adr/0008-disks-declared-with-disko-adopted-in-place.md` and `docs/runbooks/install-or-reinstall-a-server.md`. Kept for the reasoning behind them.

Research for map BOX-399. Read-only: nothing here was run against calamansi or lumquat, and no relabel or format command was executed anywhere.

## Method and caveats

- Version: nixpkgs ships disko 1.13.0 (`mcp__nixos__nix info disko` returned 1.13.0). The GitHub releases API lists v1.13.0 (2026-01-20) as the newest release, then v1.12.0 (2025-05-30), so the latest release is the version nixpkgs ships. Master may differ from the tag. Every source citation below is to the `v1.13.0` tag.
- Source files were read through a page-fetching tool that summarises, so line numbers are approximate (counted from the first `{` of the module). Quoted snippets are short and exact. Re-check with a local checkout before relying on a line number.
- Where a claim is inferred rather than stated by a primary source, it is marked **(inference)**.
- disko docs (`docs/reference.md`) do not document existing-disk adoption, `disko.enableConfig`, labels or per-type options; they defer to `lib/types` and `example/`. So the behaviour below is from source.

Sources (all at tag v1.13.0 unless noted):

- `lib/types/gpt.nix`, `lib/types/filesystem.nix`, `lib/types/swap.nix`, `lib/types/luks.nix`, `module.nix`: https://github.com/nix-community/disko/tree/v1.13.0
- `docs/reference.md`, `example/luks-lvm.nix`: same tree
- nixpkgs `nixos/modules/tasks/filesystems.nix`, `nixos/modules/system/boot/luksroot.nix` (nixos-unstable)
- util-linux `sfdisk(8)`, `swaplabel(8)` (man7.org); gptfdisk `sgdisk(8)` (rodsbooks.com); e2fsprogs `tune2fs(8)`; dosfstools `fatlabel(8)`; cryptsetup `cryptsetup-config(8)`

## Answers

### 1. Device paths

disko generates **`/dev/disk/by-partlabel/<label>`** for every GPT partition, and nothing else by default.

- `gpt.nix`, partition `device` option (~L81-103), default: `"/dev/disk/by-partlabel/${diskoLib.hexEscapeUdevSymlink partition.config.label}"`. Branches before it: `by-partuuid/<uuid>` if the partition sets `uuid`, and `by-id/md-name-any:...` if the parent is mdadm.
- `gpt.nix`, partition `label` option (~L141-159), default: `"${config._parent.type}-${config._parent.name}-${partition.config.name}"`, i.e. `disk-<disk attr name>-<partition attr name>`. If longer than 36 characters it is replaced by the first 36 characters of its sha256 hash.
- `filesystem.nix` `device` (~L20) and `swap.nix` `device` default to the parent's device argument, so a filesystem or swap directly in a partition uses that partition's by-partlabel path. The `_config` output is `fileSystems.${config.mountpoint} = { device = config.device; fsType = config.format; options = config.mountOptions; }` (~L86-94) and `swapDevices` gets `device = config.device` (~L115-135).
- `luks.nix`: the LUKS container's `device` defaults to the parent partition path; the content inside it uses `device = "/dev/mapper/${config.name}"`.
- Filesystem labels (ext4, vfat) and swap labels are **not used** by disko's generated config. `filesystem.nix` has no `label` option and the mkfs script never adds `-L`; a label only appears if you put `-L x` in `extraArgs`. `swap.nix` also has no label option.

Overriding:

- Rename: the partition `label` option sets the partlabel and (via the default) the path. The partition attr name (`name` option, default = attr name) and the disk attr name feed the default.
- Bypass partlabels entirely: the partition `device` option is a plain `str` with no `readOnly`/`internal`, so `device = "/dev/disk/by-uuid/..."` or `/dev/disk/by-partuuid/...` on a partition replaces the generated path. The `device` options of `luks` and (by the same pattern) `filesystem` are also not read-only. **(inference for filesystem and swap: the pattern is the same but only `luks.nix` was inspected for readOnly; test with `nix eval` before relying on it.)** `disko` still would write `label` to the GPT only when its script runs.

### 2. Relabeling

Key finding: disko only needs **GPT partition names** to match. ext4/vfat/swap/LUKS labels are irrelevant to the generated config, so those live relabels are optional.

| Tool | What it changes | Safe on mounted/in-use device? | Source |
|---|---|---|---|
| `sgdisk -c N:name /dev/X` | GPT entry name only (primary and backup table); partition data and geometry untouched | Filesystem is untouched, so mounted partitions keep working. The kernel may refuse the re-read because the disk is busy, so the by-partlabel symlink may not appear until udev is told. Run `udevadm trigger --action=change --subsystem-match=block` or `partx -u /dev/X`; reboot is the fallback. **(inference: the sgdisk man page does not discuss kernel re-read; its only mounted-partition warning is FreeBSD.)** | sgdisk(8) `-c` text: "Linux ignores the partition name" |
| `sfdisk --part-label /dev/X N name` | same GPT name | sfdisk(8): "uses BLKRRPART ... to make sure that the device is not used by system or other tools" and `--no-reread` skips the in-use check. Without `--no-reread` it may refuse on a disk with mounted partitions **(inference)**. Prefer `sgdisk -c` for the live case. | man7.org sfdisk(8) |
| `e2label` / `tune2fs -L` | ext4 label, superblock | Yes. tune2fs(8) says mounted filesystems that support online label manipulation are handled (ext4 does). Max 16 chars. | tune2fs.8.in `-L` |
| `fatlabel DEV NAME` | FAT volume label | The man page has no mounted-fs warning and no safe-online statement. Max 11 bytes. Writes the block device directly, so do it with `/boot` unmounted if you do it at all **(inference)**. Not needed by disko. | fatlabel(8) |
| `swaplabel -L name DEV` | swap area label | Yes. swaplabel(8): "allows changing the label or UUID on an actively used swap device". Max 16 chars. | man7.org swaplabel(8) |
| `cryptsetup config --label x DEV` | LUKS2 header label | LUKS2 only (cryptsetup-config(8): "supported only for LUKS2"). The page does not say whether the device may be active. It stores to the header; it does not take keyslot or token arguments, so keyslots and the TPM2 token are untouched **(inference)**. Not needed by disko. | cryptsetup-config.8.adoc |

None needs a reboot by documented behaviour; the only in-practice wrinkle is getting udev to recreate `/dev/disk/by-partlabel/*` after a GPT rename on a busy disk.

### 3. Does the switch format anything?

No. `module.nix` defines no `systemd.services`, `system.activationScripts` or boot hooks. It maps `cfg.devices._config` to `fileSystems`, `boot` and `swapDevices` (~L287-292, `lib.mkIf cfg.enableConfig`) and exposes scripts under `system.build` (`diskoScript`, `diskoNoDeps`, `formatScript`/`mountScript` via `_scripts`, `installTest`, `vmWithDisko`). Partitioning and formatting happen only if someone runs those scripts (the `disko` CLI or nixos-anywhere). `disko.enableConfig` (default `true`) gates all three output keys; set it `false` to import disko with zero effect on the host config.

Even if the script is run against an existing layout, it is conservative: `gpt.nix` only runs `sgdisk --clear` when `blkid` finds no signature (~L285-287) and falls back to updating type and name when the partition already exists (~L318-321); `filesystem.nix` skips `mkfs` when `blkid` shows `TYPE=` (~L56); `luks.nix` only runs `luksFormat` if the device is not already LUKS. The docs only say "create ... if they don't exist yet" (`docs/reference.md`). Do not take this as a supported adopt feature: running the script on a live disk also touches names (the gpt fallback path writes the label) and was not tested.

### 4. LUKS mapping for lumquat

Current hand-written config:

```nix
boot.initrd.luks.devices.luks-root = {
  device = "/dev/disk/by-uuid/2363ecb6-...";
  crypttabExtraOpts = [ "tpm2-device=auto" ];
};
fileSystems."/" = { device = "/dev/mapper/luks-root"; fsType = "ext4"; };
```

disko equivalent: a `luks` content with `name = "luks-root"` inside the p2 partition, with `content = { type = "filesystem"; format = "ext4"; mountpoint = "/"; }` inside.

- Mapper name: `luks.nix` `name` becomes both `/dev/mapper/<name>` and the key `boot.initrd.luks.devices.<name>`. With `name = "luks-root"` the inner filesystem device is `/dev/mapper/luks-root`, identical to today.
- TPM2 option: `luks.nix` `_config` is `boot.initrd.luks.devices.${name} = { inherit (config) device; } // config.settings;` where `settings` is `attrsOf anything` merged straight into the NixOS option. So `settings.crypttabExtraOpts = [ "tpm2-device=auto" ];` is the right place. `extraOpenArgs`/`extraFormatArgs` are only passed to the `cryptsetup open`/`luksFormat` commands in disko's scripts and never reach the initrd. `allowDiscards` and `bypassWorkqueues` also go in `settings` (they are read from it).
- `luks.nix` emits no crypttab or `fileSystems` entry itself; NixOS builds the crypttab from `boot.initrd.luks.devices` (`luksroot.nix`, `stage1Crypttab`, line `"${n} ${v.device} ${keyFile or -} ${opts}"` with `crypttabExtraOpts` first, `device` used verbatim).
- Header impact: the NixOS config only names the device; keyslots and the systemd-tpm2 token are in the LUKS header and are unchanged by building or activating. Only disko's `_create` could touch the header, and it skips `luksFormat` on an existing LUKS device. The `additionalKeyFiles` option would run `luksAddKey` if the script ran, so leave it unset.
- The LUKS `device` is the p2 partition path: by-partlabel by default. The existing hand-written value is by-uuid (the LUKS header UUID). Either set the partition `device`/luks `device` to that by-uuid path for a no-op, or rename the partition (below).
- Keep the activation check `checkLuksTpm2` in `hardware-configuration.nix` pointing at the same device; it is independent of disko.

### 5. Conflicts with hand-written entries

disko writes plain definitions, not `mkDefault` (`filesystem.nix` `_config`: "does not use mkDefault"; `swap.nix`: none; `module.nix` uses `lib.mkIf cfg.enableConfig ... or {}` only).

- `fileSystems` is an `attrsOf (submodule)`, so two definitions of the same mountpoint merge field by field. `device` is `nullOr str`/`str`, which merges only when the strings are equal; different strings fail with "option ... is defined multiple times". So hand-written `fileSystems."/boot".device = "/dev/disk/by-uuid/..."` collides with disko's `by-partlabel` path. Lumquat's `/` happens to be identical (`/dev/mapper/luks-root`, ext4) and would merge cleanly. `options` lists concatenate (no error, but you could get duplicates).
- `swapDevices` is a list; hand-written and disko entries concatenate, giving two swap entries for the same partition.
- `boot.initrd.luks.devices.<name>` is an attrset of submodules; `device` conflicts the same way as fileSystems if the string differs.
- Recommendation: delete the hand-written `fileSystems`, `swapDevices` and `boot.initrd.luks.devices` from `hardware-configuration.nix` once disko describes the disks (keep one source of truth). `mkForce` is possible but hides drift. Carry across non-default options: calamansi `/boot` has `fmask=0077`/`dmask=0077`, so the disko filesystem needs `mountOptions = [ "fmask=0077" "dmask=0077" ]`. disko's default `mountOptions` is `["defaults"]` **(from memory, not re-read this session; check `filesystem.nix`)**.
- Note the matching rule: `gpt.nix`'s `device` default depends only on the generated label, so the disk attribute name and partition names in the disko config determine the path. Two disks need distinct disk attr names to avoid collisions.

### 6. Equivalence check

Build the same host with and without the disko change and diff what the booted system reads:

- `/etc/fstab` text, including swap: `nix eval --raw .#nixosConfigurations.<host>.config.environment.etc.fstab.text` (`filesystems.nix` ~L530; swap lines appended ~L545-550 as `realDevice none swap <opts>`).
- Initrd fstab (boot-needed filesystems only): store file `initrdFstab`, exposed as `config.boot.initrd.systemd.managerEnvironment.SYSTEMD_SYSROOT_FSTAB` (~L357-360, 575-578). Evaluate with `nix eval --raw ...SYSTEMD_SYSROOT_FSTAB` and `cat` the path after building.
- Initrd crypttab (lumquat): `config.boot.initrd.systemd.contents."/etc/crypttab".source` (`luksroot.nix` ~L375); `cat` the store path, or evaluate `config.boot.initrd.luks.devices` as JSON.
- Raw structures: `config.fileSystems`, `config.swapDevices`, `config.boot.initrd.luks.devices` via `nix eval --json`.
- Whole-system: build `config.system.build.toplevel` for both and `diff -r` or `nix-diff` the results; `result/etc/fstab` is a symlink into the etc tree, and the initrd is `config.system.build.initialRamdisk`.

Because disko emits by-partlabel and the hosts use by-uuid today, the fstab diff will not be empty unless you override `device` to the existing by-uuid paths. Two-step plan: (a) override to by-uuid and confirm the diff is empty (proves the disko description is structurally equivalent); (b) switch to partlabels after relabeling, and verify on the host that each by-partlabel symlink resolves to the same node that the by-uuid symlink does (`readlink -f`).

## Live relabel commands per host

Only the GPT partition names are required by disko. Device nodes and disk attr names below are placeholders: confirm with `lsblk -o NAME,PARTLABEL,LABEL,UUID,MOUNTPOINTS` first. The names assume disk attr names `system` / `media` / `main` and partition attr names `ESP`, `root`, `swap`, `data`, `luks`; pick whichever names the disko config will use, because the label is derived from them.

calamansi (system disk `nvme?n1`, media disk `nvme?n1`):

```
sgdisk -c 1:disk-system-ESP  /dev/nvmeXn1   # p1 vfat /boot   - metadata only, safe mounted (inference on re-read)
sgdisk -c 2:disk-system-root /dev/nvmeXn1   # p2 ext4 /       - same
sgdisk -c 3:disk-system-swap /dev/nvmeXn1   # p3 swap         - same
sgdisk -c 1:disk-media-data  /dev/nvmeYn1   # p1 ext4 media   - same
udevadm trigger --action=change --subsystem-match=block && udevadm settle   # refresh by-partlabel symlinks
```

lumquat (`nvme0n1`):

```
sgdisk -c 1:disk-main-ESP  /dev/nvme0n1   # p1 vfat /boot
sgdisk -c 2:disk-main-luks /dev/nvme0n1   # p2 LUKS2 container
udevadm trigger --action=change --subsystem-match=block && udevadm settle
```

Optional filesystem-level labels (disko ignores them):

- `e2label /dev/... root` (calamansi `/`, lumquat inner `/dev/mapper/luks-root` already `root`): safe mounted.
- `swaplabel -L swap /dev/...` (calamansi p3): safe on active swap.
- `fatlabel /dev/... ESP`: not documented as safe mounted; skip or do from a rescue environment.
- `cryptsetup config /dev/nvme0n1p2 --label luks-root`: LUKS2 header only, not needed.
- Existing `media` ext4 label on the media disk stays as is.

Before running any of these, take a copy of the GPT: `sgdisk --backup=gpt-<disk>.bin /dev/X` (reversible with `--load-backup`). The lumquat LUKS header should also be backed up (`cryptsetup luksHeaderBackup`) as a standing precaution, though nothing above rewrites it.

## Surprises

- No relabeling is strictly needed: partition `device`/`label` overrides let disko describe the current by-uuid layout as it is. Relabeling is only a choice to get disko defaults.
- Fs labels are irrelevant to disko; it never reads them.
- `luks` `settings` (not `extraOpenArgs`) carries `crypttabExtraOpts`.
- Hand-written `fileSystems` with a different `device` string hard-conflicts (no `mkDefault`), so the hand-written entries must go in the same change.

## Open items that need a real test, not documents

- Does `sgdisk -c` on a disk with mounted partitions print a kernel re-read warning, and does the by-partlabel symlink appear after `udevadm trigger`? Try on a loop device with a mounted partition.
- Do filesystem and swap content `device` overrides work exactly as for luks and gpt? Check with `nix eval` on a throwaway config.
- Does the default `mountOptions` list merge cleanly with the existing options? Diff the fstab.
