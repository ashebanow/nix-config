# disko + nixos-anywhere reinstall path, and proving a layout without hardware

> Status: superseded by `docs/adr/0008-disks-declared-with-disko-adopted-in-place.md` and `docs/runbooks/install-or-reinstall-a-server.md`. Kept for the reasoning behind them.

Research for BOX-401 (child of the BOX-399 map). Read-only: nothing was run on calamansi or lumquat, and neither nixos-anywhere nor disko was executed anywhere.

## Sources and versions

Everything below was read from source tarballs fetched 2026-12-08. The tarballs carry no commit SHA, so versions are given by `version.nix` / `default.nix` content.

| Source | What was read | Version |
| --- | --- | --- |
| nix-community/disko `v1.13.0` tag | `lib/`, `module.nix`, `docs/`, `example/`, `tests/` | 1.13.0 (`version.nix`, `released = true`), the version nixpkgs ships |
| nix-community/disko `master` | same, for diffs | `version.nix` says 1.13.0, `released = false` (so post-1.13.0 commits) |
| nix-community/nixos-anywhere `main` | `src/nixos-anywhere.sh`, `docs/` | `src/default.nix` says 1.14.0. nixpkgs ships 1.13.0, which I did **not** read separately. Behaviour below is `main`'s; a flag could differ in 1.13.0. |
| nix-community/nixos-facter and nixos-facter-modules `main` | docs, `modules/nixos/*.nix` | nixpkgs ships nixos-facter 0.4.4 |
| systemd man page (`systemd-cryptenroll`) | option semantics | systemd 262 page |
| nixpkgs via the nixos MCP tool (unstable) | package versions, options | disko 1.13.0, nixos-anywhere 1.13.0, nixos-facter 0.4.4 |

URLs: https://github.com/nix-community/disko, https://github.com/nix-community/nixos-anywhere, https://github.com/nix-community/nixos-facter, https://github.com/nix-community/nixos-facter-modules, https://www.freedesktop.org/software/systemd/man/latest/systemd-cryptenroll.html.

## Short answers

1. **VM test.** Two mechanisms exist at 1.13.0. `config.system.build.installTest` is a NixOS VM test that formats virtual disks from your layout with disko, installs your real toplevel, reboots, and checks it boots (`module.nix`, `lib/tests.nix`). `nixos-anywhere --vm-test` is just a wrapper that builds that attribute. `config.system.build.vmWithDisko` is a separate interactive VM. Both need KVM to be practical, and calamansi's nix default `system-features` already includes `kvm` and `nixos-test`. For LUKS, the test supplies a dummy `/tmp/secret.key` containing `secretsecret`, so the layout should use `passwordFile = "/tmp/secret.key"`. TPM2 cannot be simulated by `installTest` (it hand-builds its qemu command line with no TPM); drop the TPM crypttab option for the test. `vmWithDisko` imports nixpkgs' `qemu-vm.nix`, which has `virtualisation.tpm.enable` (swtpm), so a TPM there is plausible but unverified.
2. **Flake input.** Yes, add disko as an input with `inputs.nixpkgs.follows = "nixpkgs"`. nixpkgs ships only the `disko` CLI package, not the NixOS module: no `disko.*` options exist in nixpkgs. The module (and so `installTest`, `diskoScript`) comes from the flake. nixos-anywhere does not need to be an input; run it with `nix run` or `pkgs.nixos-anywhere`.
3. **`--extra-files`.** Yes. Stage a directory tree `var/lib/secrets/bws-access-token` (0600) under a temp dir and pass it; permissions are preserved, ownership becomes root. The repo already declares `/var/lib/secrets` as `0700 root root` via tmpfiles. Pitfalls below.
4. **LUKS passphrase and TPM.** Upload the passphrase with `--disk-encryption-keys /tmp/secret.key <local file or process substitution>`; disko reads it via `passwordFile`. disko and nixos-anywhere have no TPM2 support at all (no mention of "tpm" in either repo), so enrollment is a manual `systemd-cryptenroll` step afterwards. The first boot after install will stop at a passphrase prompt on a headless box, unless enrollment is done from inside the kexec installer before reboot (an untested idea, see 4c).
5. **Hardware config.** With `--generate-hardware-config` omitted (the default), nixos-anywhere leaves `hardware-configuration.nix` alone. Once disko owns the disks, the hand-written `fileSystems` and `boot.initrd.luks.devices` must be deleted from the hardware file (disko generates both). Everything else in lumquat's file is hardware tuning that neither `nixos-generate-config` nor facter would produce.

## 1. The VM test

### 1a. What exists

At disko v1.13.0, `module.nix` exposes these under `config.system.build`:

- `installTest` (module.nix, `lib.mapAttrs throwIfNoDisksDetected { ... installTest = diskoLib.testLib.makeDiskoTest {...}}`). It passes the whole host config through `makeDiskoTest` with `testMode = "direct"`.
- `vmWithDisko` (`lib/interactive-vm.nix`, `module.nix` `vmVariantWithDisko`), documented in `docs/interactive-vm.md`.
- `diskoImages` (builds `.raw`/`.qcow2` images inside the nix sandbox) and `diskoImagesScript` (`docs/disko-images.md`).

What `installTest` does, from `lib/tests.nix` `makeDiskoTest`: boots a test VM with empty virtio disks, writes `echo -n 'secretsecret' > /tmp/secret.key` and `additionalSecret.key`, runs the disko format/mount scripts (also checking idempotency and destroy-and-recreate), installs your real system toplevel with `nixos-install`-style steps (`nix-env --set`, `switch-to-configuration boot`), shuts down, starts a second machine on the same disks, runs `bootCommands`, and waits for `local-fs.target`. `docs/testing.md` describes the same flow: "builds a VM with all disks ... connected as virtual devices, run disko to format them, reboot, verify the VM boots properly".

`nixos-anywhere --vm-test` (`src/nixos-anywhere.sh`, `runVmTest`) is literally `nix build "${flake}#${flakeAttr}.system.build.installTest"`. It refuses to combine with `--extra-files`, `--disk-encryption-keys`, `--build-on-remote`, `--store-paths`, and `--generate-hardware-config`. Quickstart step 7 says to skip it if the flake imports a not-yet-generated hardware file.

`vmWithDisko` is different: it builds `diskoImages` in the nix sandbox (an image build VM), then boots a qcow2-backed copy under `qemu-vm.nix` (`lib/interactive-vm.nix`). Config for it lives under `virtualisation.vmVariantWithDisko`. Disk sizes come from `disko.devices.disk.<name>.imageSize`, memory from `disko.memSize`.

### 1b. Can it run on calamansi

x86_64-linux with KVM: yes in principle. `lib/tests.nix` builds the qemu command from nixpkgs' `qemu-common` (comment shows `-machine accel=kvm:tcg -cpu max`), so it falls back to TCG without KVM but is then very slow. NixOS tests need the `nixos-test` and `kvm` system features; the nixpkgs default for `nix.settings.system-features` is `[ "nixos-test" "benchmark" "big-parallel" "kvm" "gccarch-<arch>" ]` (nixos MCP, option lookup). A grep of this repo found no override of `system-features`, so the default applies (calamansi's hardware file loads `kvm-intel`). disko's own `docs/testing.md` says each test uses at most 4 GiB RAM.

Cost caveat (inference from `lib/tests.nix`): `installTest` uses `extendModules` on the host, so it builds and installs the full host toplevel into the VM. For lumquat that is the whole config. Run it on calamansi as per the existing "verify on calamansi, not lumquat" practice.

### 1c. LUKS in the VM

- `passwordFile` is read at format time. In `lib/types/luks.nix` the key arg is `<(set +x; echo -n "$(cat ${config.passwordFile})"; set -x)`, so trailing newlines in the file are stripped for formatting. With neither `passwordFile` nor `settings.keyFile` set, `askPassword` defaults true and format prompts interactively, which a VM test cannot answer.
- `installTest` only creates `/tmp/secret.key` (content `secretsecret`) and `/tmp/additionalSecret.key`. Every shipped LUKS example uses those paths (`example/luks-lvm.nix`: `passwordFile = "/tmp/secret.key"`). So set `passwordFile = "/tmp/secret.key"` in the real layout too; it is also the path convention nixos-anywhere's secrets doc uses for `--disk-encryption-keys`. Then the same layout is exercised by the test unchanged. (Inference: a different passwordFile path would not exist in the test VM.)
- Booting after format: the test's second machine must unlock. `tests/luks-interactive-login.nix` shows the pattern: `enableOCR = true` and `bootCommands = ''machine.wait_for_text("[Pp]assphrase for"); machine.send_chars("secretsecret\n")''`. In `module.nix` these are exposed as `disko.tests.bootCommands` and `disko.tests.enableOCR`. `lib/tests.nix` carries a `FIXME` that the scripted-initrd trick of writing `/tmp/secret.key` in `preDeviceCommands` has no systemd-initrd equivalent, so with the systemd initrd (which this repo uses unconditionally, per the comment in `hosts/lumquat/hardware-configuration.nix`) an interactive prompt is the route.
- `diskoImages` (and so `vmWithDisko`) in the nix sandbox has **no** way to inject the LUKS secret. `docs/disko-images.md`: "we also don't have a secure way to embed secrets this way". Only `diskoImagesScript --pre-format-files <src> <dst>` can place a key before format, and it needs root and runs outside the sandbox. I did not find a documented way to feed a LUKS `passwordFile` to `vmWithDisko`, so treat `vmWithDisko` for a LUKS layout as needing a spike. `installTest` is the straightforward proof.

### 1d. TPM2

Neither disko nor nixos-anywhere contains the string "tpm" (grepped all three trees). disko's LUKS type only knows FIDO2 enrollment (`enrollFido2`, `extraFido2EnrollArgs`; luks.nix). `installTest` builds its own qemu command line in `create_test_machine` (`lib/tests.nix`) with no TPM device, so a TPM cannot be added there without patching disko.

What to do for the test: the `crypttabExtraOpts = [ "tpm2-device=auto" ]` currently in `hosts/lumquat/hardware-configuration.nix` should be removed for the test via `disko.tests.extraConfig` (a NixOS module applied to the test system; mkForce the luks device `crypttabExtraOpts` to `[ ]`). I believe `tpm2-device=auto` falls back to the passphrase when no TPM token exists, in which case it would be harmless, but I did not verify this against systemd source; dropping it is the safer test configuration.

`vmWithDisko` imports `modulesPath + /virtualisation/qemu-vm.nix`, and nixpkgs has `virtualisation.tpm.enable` ("Whether to enable a TPM device in the virtual machine with a driver, using swtpm", nixos MCP). So `virtualisation.vmVariantWithDisko.virtualisation.tpm.enable = true` should give an interactive VM with a TPM, which would allow rehearsing `systemd-cryptenroll`. Unverified; also hits the passwordFile issue above.

Conclusion: the VM test proves the layout formats, mounts, installs and boots with a passphrase. It does not prove TPM2 unlock; that is only provable on the real machine.

## 2. Flake input vs nixpkgs

- `pkgs.disko` in nixpkgs is version 1.13.0 and is the CLI. The nixos MCP finds no `disko.devices` option in nixpkgs. The `disko.devices` / `disko.tests.*` options and `system.build.{diskoScript,installTest,vmWithDisko}` come from `module.nix`, exported by the disko flake as `nixosModules.disko` (`flake.nix`: `nixosModules.disko = ./module.nix`). So a layout that uses `disko.devices` needs the flake input to evaluate at all.
- disko's own docs recommend `inputs.disko.url = "github:nix-community/disko/latest"; inputs.disko.inputs.nixpkgs.follows = "nixpkgs";` (`docs/HowTo.md`, `docs/disko-images.md`). The `latest` ref tracks releases, not master.
- Why `follows` is low-risk here: disko's `flake.nix` takes `nixpkgs` and builds its test helpers from `nixpkgs + /nixos/tests/make-test-python.nix` for flake outputs, while `module.nix` uses `modulesPath` (the consuming system's nixpkgs) for the same helpers, so under `follows` the module and the host agree. This repo's `flake.nix` already follows nixpkgs for most inputs and documents the exceptions that deliberately do not (dms, noctalia, llm-agents). disko has no prebuilt-binary-cache reason to avoid `follows`. (Inference; the cache question is not documented by disko.)
- Pin note: nixpkgs' CLI is 1.13.0 and master's `version.nix` still says 1.13.0 (unreleased commits ahead). Using `/latest` gives the released module; it should match nixpkgs' CLI until the next release.
- nixos-anywhere: documented usage is `nix run github:nix-community/nixos-anywhere -- ...` (quickstart); nixpkgs also ships 1.13.0. It reads the flake's `nixosConfigurations.<host>.config.system.build.diskoScript` and `.toplevel` (`diskoAttr="${diskoMode}Script"`). So it needs no input, but the target flake needs the disko module.
- nixos-facter: the modules are in nixpkgs (`hardware.facter.enable`, `hardware.facter.reportPath`, `hardware.facter.detected.*` per nixos MCP), and nixos-facter 0.4.4 is a package. No `nixos-facter-modules` input required. (The facter docs still show the input; those docs predate the nixpkgs move. Sources differ here; nixpkgs options are what the MCP tool reports.)

## 3. Secrets at install time (`--extra-files`)

Source: `docs/howtos/extra-files.md`, and `nixosInstall()` in `src/nixos-anywhere.sh`.

Mechanism: `tar -C "$extraFiles" -cpf- . | runSsh "tar -C /mnt -xf- --no-same-owner"`, then `chmod 755 /mnt`, then optional `chown -R` per `--chown`. This happens **before** `nixos-install`, onto the freshly-mounted target at `/mnt`. So yes: a tree containing `var/lib/secrets/bws-access-token` lands at `/var/lib/secrets/bws-access-token` in the new system, and `host-secrets-populate` can find it on first boot.

Recipe:

```sh
stage=$(mktemp -d)
install -d -m 0700 "$stage/var/lib/secrets"
printf '%s' "$BWS_TOKEN" > "$stage/var/lib/secrets/bws-access-token"
chmod 0600 "$stage/var/lib/secrets/bws-access-token"
nixos-anywhere --extra-files "$stage" ...   # then rm -rf "$stage"
```

Pitfalls:

- **Ownership is root, always.** `--no-same-owner`. Fine for this file (needs root:root). The docs say "Permissions will be copied, but ownership on the target will be root".
- **Permissions are preserved** from the staging tree (`-p`). Create the directory 0700 and the file 0600 in staging. Intermediate directory modes also come from staging; `var` and `var/lib` would be created with whatever modes the staging dirs have (default `mktemp -d` subdirs via `install -d` are 0755 when `-m` is omitted for parents; `install -d -m 0700 a/b/c` applies the mode only to the last component, inference). The repo's `modules/features/secrets.nix` line 61 declares `d /var/lib/secrets 0700 root root -` in tmpfiles, so the directory mode is also enforced at boot (the file's own mode is not).
- **No trailing newline**: nixos-anywhere copies bytes unmodified; the newline is entirely on the staging side. Use `printf '%s'`, never `echo`. This matches `SECRET_SYNC.md` and `scripts/provision-host.sh`.
- **No symlinks** in the staging tree (docs: tar archives them as symlinks rather than following).
- **Token on the operator's disk.** The staging dir holds the token in plaintext; create it under a 0700 `mktemp -d` and remove it on exit (the nixos-anywhere docs' own examples use `trap cleanup EXIT`, `docs/howtos/secrets.md`). On macOS, local `tar` is bsdtar; whether it adds AppleDouble files or xattrs to the stream is untested (inference only). Run nixos-anywhere from a Linux host (calamansi) to avoid the question.
- `--extra-files` is rejected with `--vm-test`, so the test path cannot cover this step.
- Host SSH keys are a separate flag (`--copy-host-keys`); keep tailnet/ssh identity in mind if the machine's host key changing matters (the docs warn the server's public SSH key will change).

## 4. LUKS on reinstall

### 4a. Supplying the passphrase

`--disk-encryption-keys <remote_path> <local_path>` (repeatable): "copy the contents of the file or pipe in local_path to remote_path in the installer environment, after kexec but before installation" (help text, `docs/reference.md`). Implementation (`runDisko`): `ssh ... "umask 077; mkdir -p dirname; cat > $path" < local_path`. The doc example uses `<(pass ...)` process substitution, so the passphrase need not touch the operator's disk:

```sh
nixos-anywhere --flake .#lumquat \
  --disk-encryption-keys /tmp/secret.key <(bws secret get ... | jq -rj .value) \
  root@lumquat
```

It lands in the installer's `/tmp` (RAM, post-kexec) with 0600, and disko's `passwordFile = "/tmp/secret.key"` reads it. It is not copied into the installed system, and `nixos-anywhere` does not persist it. The passphrase is only in keyslot 0 of the new LUKS header.

### 4b. Recovery after the install

The first boot after reinstall has only the passphrase keyslot. `boot.initrd.luks.devices.<name>` is generated by disko (`luks.nix` `_config`: `device` plus `// config.settings`), so any `crypttabExtraOpts = [ "tpm2-device=auto" ]` must be put in the layout's `settings`. With no token enrolled the initrd cannot unlock the disk unattended (the repo's own `docs/luks-unlock-strategy.md` already notes enrollment is manual per machine).

TPM2 enrollment afterwards, per the existing doc and the systemd man page (systemd 262):

```sh
sudo systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=0 <luks-device>
```

- The man page says enrolling requires an existing credential ("a passphrase, a recovery key, a FIDO2 token, or a TPM2 key") and the unlock default is "read from stdin"; `--unlock-key-file=PATH` provides a file instead. Combined with `--wipe-slot=tpm2`, "the newly added slot is always excluded from the wiping".
- The man page does not state that enrollment keeps the passphrase slot. The repo's doc claims it does. This is consistent with how `--wipe-slot` is described but I did not find it stated directly, so verify with `cryptsetup luksDump` after the first real run.
- The man page says the unspecified-PCR default is "no PCRs at all", so keep `--tpm2-pcrs=0` explicit as the repo does.

### 4c. Headless first-boot problem (surprise)

Lumquat is headless, and nothing in initrd gives network access (the repo comments "future Tang"). After a nixos-anywhere reinstall, the first boot needs a human at a console (or IP-KVM) to type the passphrase, then enrollment, then the next reboot is unattended.

Untested idea to avoid it: nixos-anywhere has `--phases kexec,disko,install,reboot` (documented in `--help`), so run `--phases kexec,disko,install`, `ssh` into the installer, run `systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0 --unlock-key-file=/tmp/secret.key <partition>` against the freshly-formatted partition, and then reboot. Reasoning: PCR 0 measures firmware, and kexec does not re-run firmware, so the PCR 0 value in the installer should equal the value at the next boot. Risks: whether the installer environment's `systemd-cryptenroll` can talk to the AMD fTPM, whether PCR 0 really matches after a real reboot, and that a mismatch means a console prompt anyway. The passphrase fallback keeps this safe to try. Needs a real-hardware experiment; I could not verify from docs.

Also note: kexec into the nixos-anywhere installer on Strix Halo is untested here; if kexec misbehaves, booting a stock NixOS installer USB makes `isInstaller` true and nixos-anywhere skips kexec (`docs/howtos/no-os.md`, `src/nixos-anywhere.sh` `runKexec`). Requirement: at least 1.5 GB RAM (`docs/requirements.md`), trivially met.

## 5. Hardware configuration

### 5a. What nixos-anywhere does

- Default `hardwareConfigBackend` is none: it builds the flake as-is and does not touch the hardware file. For a re-install of the same machine you do not have to generate anything.
- `--generate-hardware-config nixos-generate-config <path>` runs `nixos-generate-config --show-hardware-config --no-filesystems` on the target and writes `<path>` (`generateHardwareConfig`, `src/nixos-anywhere.sh`). `--no-filesystems` is what lets disko own `fileSystems`.
- `--generate-hardware-config nixos-facter <path>` runs `nixos-facter` on the target (from nixpkgs if absent) and writes a JSON report; point `hardware.facter.reportPath` at it (`docs/quickstart.md` 8.1). It runs `git add --intent-to-add` on the generated file when in a repo, so the flake can see it.
- Both are mutually exclusive with `--vm-test`.
- In `main()`, the early local build of the disko script and toplevel is skipped when a hardware-config backend is set (`buildOn == local && backend == none` guard), so the build is deferred until after the file is generated on the target. I read that guard but did not trace the later code path.

### 5b. What facter does and does not cover

From `nixos-facter-modules` docs (`getting-started/nixos-configuration.md`): it configures `nixpkgs.hostPlatform`, VM/bare-metal kernel modules, CPU microcode, initrd kernel modules for storage/USB/firewire controllers and disks, and Intel WiFi modules; its stated goal is to "replace much if not all" of nixos-hardware and nixos-generate-config. A grep of its modules finds no handling of `kernelParams`, `fileSystems`, bootloader choice, or TPM. nixpkgs' option list also includes `hardware.facter.detected.graphics.amd.enable`, `...boot.initrd.networking.kernelModules`, and `...dhcp`.

### 5c. Lumquat's hand-maintained file

Reading `hosts/lumquat/hardware-configuration.nix`:

| Section | After disko owns the disks |
| --- | --- |
| `fileSystems."/"` (`/dev/mapper/luks-root`, ext4) and `/boot` (vfat by UUID) | **Delete.** disko generates them (`module.nix`, `fileSystems = cfg.devices._config.fileSystems`). Keeping both causes duplicate definitions. |
| `boot.initrd.luks.devices.luks-root` (by-uuid, `crypttabExtraOpts`) | **Delete and move into the disko layout's `settings`.** disko emits `boot.initrd.luks.devices.<name>` itself. The by-uuid path will change on reformat anyway (new LUKS UUID). Keep the name consistent (`luks-root` vs layout `name`) for docs. |
| `system.activationScripts.checkLuksTpm2` (hardcoded by-uuid) | **Must be rewritten.** The UUID `2363ecb6-...` will not exist after reformat; point it at the new device (by-partlabel path from the layout), or the warning silently never fires. Also appears in `docs/luks-unlock-strategy.md` (enrollment commands). |
| `boot.initrd.availableKernelModules` incl. `amdgpu`, `r8169`, `thunderbolt`...; `boot.initrd.kernelModules = [ "amdgpu" ]`; `kvm-amd` | **Keep.** Facter would detect storage and likely graphics/network modules, but `r8169` for future Tang and amdgpu-in-initrd are chosen for reasons beyond detection (inference: not asserted by facter docs). |
| `boot.kernelParams` (`amd_iommu=off`, `ttm.pages_limit`, `amdgpu.vis_vramlimit`) | **Keep.** Neither tool produces kernel parameters (confirmed for facter by grep; `nixos-generate-config` does not either, to my knowledge). |
| `boot.loader.systemd-boot`, `efi.efiSysMountPoint = "/boot"` | **Keep**, and the disko ESP must mount at `/boot` to match. |
| `hardware.cpu.amd.updateMicrocode`, `hardware.graphics`, `nixpkgs.hostPlatform` | Keep (facter would also set platform/microcode; both are `mkDefault`). |
| `swapDevices = [ ]` | Keep, or move to the layout if you want swap. |

Calamansi's file (`hosts/calamansi/hardware-configuration.nix`) is stock `nixos-generate-config` output: UUID-based `/` and `/boot` and a swap partition, no LUKS. Under disko the three UUID blocks are deleted and replaced by the layout; the initrd module list can stay.

Recommendation for the reinstall: do not use `--generate-hardware-config` for either host. Both machines' hardware is already captured; the only change is removing filesystem/LUKS stanzas. Facter adoption is a separate, optional decision: it would shrink the module lists but cannot carry the Strix Halo kernel parameters.

## Open items needing a real-hardware or build experiment

1. `installTest` of a LUKS+ext4 or similar layout on calamansi: wall-clock time and whether the `bootCommands` OCR step works with the systemd initrd prompt (the luks-interactive-login test suggests yes; it is a nixpkgs-version-dependent regex).
2. Whether `tpm2-device=auto` in `crypttabExtraOpts` without a token falls through to the passphrase prompt (affects whether the test config needs the override).
3. Enrolling TPM2 from the kexec installer before first reboot (see 4c); confirm PCR 0 stability.
4. `vmWithDisko` plus LUKS and swtpm: undocumented.
5. nixos-anywhere 1.13.0 (nixpkgs) vs `main` 1.14.0: re-check `--phases`, `--vm-test`, and `--generate-hardware-config` against the version actually pinned.
