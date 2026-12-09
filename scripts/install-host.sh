#!/usr/bin/env bash
# install-host.sh — install or reinstall a server with nixos-anywhere.
#
# Usage:
#   scripts/install-host.sh <host> <lan-address> [--new-hardware] [--dry-run]
#   just install-host <host> <lan-address> [flags]
#
# The runbook is docs/runbooks/install-or-reinstall-a-server.md; the design is
# BOX-408 (on the disko map BOX-399) and ADR 0008. It runs from calamansi, or
# from lumquat when the target is calamansi — never from the Mac, so no secret
# ever reaches it — and from a clean checkout: what gets installed is exactly
# HEAD, the commit whose disko-<host> check the pre-flight builds.
#
# <lan-address> is the target's LAN address, not its tailnet name: after kexec
# the target runs the nixos-anywhere installer, which has no tailscale, so
# everything from there on goes over the LAN.
#
#   --new-hardware  the target is booted from the NixOS installer USB with a
#                   root password set (`passwd`). The BWS token is pasted at a
#                   prompt, and nixos-anywhere regenerates the host's
#                   hardware-configuration.nix (review it, then commit it).
#                   Default: a reinstall of the live host, as podman (sudo).
#   --dry-run       every pre-flight check and the secret staging, then print
#                   the nixos-anywhere command instead of running it. Changes
#                   nothing on the target beyond a temporary ssh key that is
#                   removed again on exit.
#
# In order:
#
#   1. A throwaway ssh key for this run, authorised on the target: over
#      Tailscale SSH when the installing host is allowed in, otherwise by the
#      operator from their workstation (the key's public half, not a secret).
#      nixos-anywhere uses it (`-i`), and the kexec installer inherits it.
#   2. Pre-flight, refusing to continue unless: the target is the host it
#      claims to be; every disk in the layout exists there with its serial;
#      the disko-<host> check builds green for HEAD; the LUKS passphrase (LUKS
#      hosts) resolves; the operator acknowledges what the reinstall destroys
#      and types the host name.
#   3. Secrets through secretspec, never raw bws: the BWS token is staged in a
#      0700 directory for --extra-files (copied from the old host, or pasted);
#      a LUKS passphrase goes in through process substitution, so it never
#      lands in a file here.
#   4. nixos-anywhere with --copy-host-keys and --extra-files. LUKS hosts stop
#      before the reboot, enrol TPM2 from the installer, then reboot.
#   5. Post-install checks: same host key, on the tailnet under its own name,
#      `systemctl --failed` empty, and the TPM2 token plus passphrase keyslot
#      on LUKS hosts.
#
# The staging directory (token, throwaway key) is removed on every exit path,
# and the throwaway key is taken off the target again unless the install
# reformatted it.
set -euo pipefail

die() { echo "install-host: $*" >&2; exit 1; }
say() { printf '\n==> %s\n' "$*"; }
info() { printf '    %s\n' "$*"; }

usage() {
  sed -n '2,/^set -euo/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
  exit "${1:-0}"
}

host=""
address=""
new_hardware=false
dry_run=false
while [[ $# -gt 0 ]]; do
  case "$1" in
    --new-hardware) new_hardware=true; shift ;;
    --dry-run) dry_run=true; shift ;;
    -h | --help) usage 0 ;;
    -*) die "unknown flag: $1 (try --help)" ;;
    *)
      if [[ -z "$host" ]]; then host=$1
      elif [[ -z "$address" ]]; then address=$1
      else die "unexpected argument: $1"
      fi
      shift ;;
  esac
done
[[ -n "$host" && -n "$address" ]] || usage 1
# It ends up in an attribute path, a sed pattern and a variable name.
[[ "$host" =~ ^[a-z][a-z0-9-]*$ ]] || die "not a host name: $host"

# ── Where this runs ──────────────────────────────────────────────────────────

[[ "$(uname -s)" == Linux ]] || die "run this on a NixOS server (calamansi, or lumquat for calamansi), not $(uname -s)"
repo=$(git -C "$(dirname "$0")" rev-parse --show-toplevel)
cd "$repo"
[[ -z "$(git status --porcelain)" ]] || die "the checkout has uncommitted changes; install from a clean commit"
rev=$(git rev-parse HEAD)

# Never the machine running this: kexec would end the install half-way. Compare
# names and addresses, not just $(hostname) — an address is how the operator
# names a machine with no DNS entry (old runbook, gotcha 3).
local_names=" $(hostname) $(cat /etc/hostname 2>/dev/null || true) "
local_addrs=" $(ip -o addr show | awk '{split($4, a, "/"); printf "%s ", a[1]}') "
[[ "$local_names" != *" $host "* ]] || die "$host is the machine running this script; run it from another server"
[[ "$local_addrs" != *" $address "* ]] || die "$address is an address of this machine; run it from another server"

# Tools, pinned to this flake's nixpkgs so every run uses the same versions.
tool() { nix build --no-link --print-out-paths --inputs-from "$repo" "nixpkgs#$1" | sed -n 1p; }
nixos_anywhere="$(tool 'nixos-anywhere^out')/bin/nixos-anywhere"
jq="$(tool 'jq^bin')/bin/jq"
sshpass="$(tool 'sshpass^out')/bin/sshpass"

# ── What the flake says about the host ───────────────────────────────────────

say "reading $host from the flake at ${rev:0:12}"
facts=$(nix eval --json ".#nixosConfigurations.$host.config" --apply 'c: {
  hostName = c.networking.hostName;
  disks = builtins.mapAttrs (_: d: d.device) c.disko.devices.disk;
  luks = builtins.mapAttrs (_: l: l.device) c.boot.initrd.luks.devices;
}') || die "no nixosConfigurations.$host in this flake"
[[ "$("$jq" -r .hostName <<<"$facts")" == "$host" ]] || die "$host's networking.hostName is not $host"
mapfile -t disks < <("$jq" -r '.disks | to_entries[] | "\(.key)=\(.value)"' <<<"$facts")
mapfile -t luks < <("$jq" -r '.luks | to_entries[] | "\(.key)=\(.value)"' <<<"$facts")
((${#disks[@]} > 0)) || die "$host has no disko layout (hosts/$host/disko.nix)"
((${#luks[@]} <= 1)) || die "$host has more than one LUKS device; this script enrols TPM2 on one"
luks_device=""
luks_var=""
if ((${#luks[@]} == 1)); then
  luks_device=${luks[0]#*=}
  luks_var="${host^^}_LUKS_PASSPHRASE"
  luks_var=${luks_var//-/_}
fi
for d in "${disks[@]}"; do info "disk ${d%%=*}: ${d#*=}"; done
[[ -z "$luks_device" ]] || info "LUKS: $luks_device (passphrase: $luks_var, scope install-$host)"

# ── Staging and cleanup ──────────────────────────────────────────────────────

stage=""
key_tag="install-host-$host-$(date +%Y%m%d%H%M%S)"
key_offered=false
key_on_target=false
installed=false
target_user=podman
$new_hardware && target_user=root

cleanup() {
  local status=$?
  # A second Ctrl-C must not skip the rm below: the stage holds the private key.
  trap '' INT TERM HUP
  if $key_on_target && ! $installed; then
    # Take the throwaway key off the target again. Best effort: if the target
    # is gone (mid-kexec), the key lives only in a RAM-backed installer.
    if lan "sed -i '/ $key_tag\$/d' ~/.ssh/authorized_keys" 2>/dev/null; then
      info "throwaway key removed from $target_user@$address"
    else
      info "WARNING: could not remove the throwaway key ($key_tag) from $target_user@$address."
      info "If $host still runs its old system, from your Mac:"
      info "  ssh podman@$host \"sed -i '/ $key_tag\\\$/d' ~/.ssh/authorized_keys\""
    fi
  elif $key_offered && ! $key_on_target; then
    info "if you ran the key line on your Mac, take it off again from there:"
    info "  ssh podman@$host \"sed -i '/ $key_tag\\\$/d' ~/.ssh/authorized_keys\""
  fi
  [[ -z "$stage" ]] || rm -rf "$stage"
  exit "$status"
}
trap cleanup EXIT
# HUP: the ssh session to the installing server dropped (run it in tmux).
trap 'exit 130' INT TERM HUP
stage=$(mktemp -d "${TMPDIR:-/tmp}/install-host.XXXXXX")
chmod 0700 "$stage"
key="$stage/id_ed25519"

# One known_hosts file per run: the target's key is learned on first contact
# here and pinned for the rest of the run; nothing in ~/.ssh is touched.
# `-n`: ssh never reads this script's stdin, which carries the operator's answers.
# ed25519 only, so the post-install check compares like with like.
lan_opts=(-n -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10
  -o ControlMaster=no -o ControlPath=none -o HostKeyAlgorithms=ssh-ed25519
  -o "UserKnownHostsFile=$stage/known_hosts" -o StrictHostKeyChecking=accept-new)
# shellcheck disable=SC2029 # the commands are built here on purpose
lan() { ssh "${lan_opts[@]}" "$target_user@$address" "$@"; }

# ── 1. A throwaway key, authorised on the target ─────────────────────────────

say "authorising a throwaway ssh key on $target_user@$address"
ssh-keygen -q -t ed25519 -N "" -C "$key_tag" -f "$key"
pub=$(cat "$key.pub")
add_key="mkdir -p -m 700 ~/.ssh && touch ~/.ssh/authorized_keys && chmod 600 ~/.ssh/authorized_keys && echo '$pub' >> ~/.ssh/authorized_keys"

if $new_hardware; then
  # The installer USB: root with the password set at its console.
  read -rsp "root password set on the installer at $address: " SSHPASS; echo
  export SSHPASS
  "$sshpass" -e ssh -n -o ConnectTimeout=10 -o HostKeyAlgorithms=ssh-ed25519 -o ControlMaster=no -o ControlPath=none \
    -o "UserKnownHostsFile=$stage/known_hosts" -o StrictHostKeyChecking=accept-new \
    -o PubkeyAuthentication=no -o PreferredAuthentications=password \
    "root@$address" "$add_key" || die "could not log in to root@$address with that password"
  unset SSHPASS
elif ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none \
  -o "UserKnownHostsFile=$stage/tailnet_known_hosts" -o StrictHostKeyChecking=accept-new \
  "podman@$host" "$add_key" 2>/dev/null; then
  info "added over Tailscale SSH (podman@$host)"
else
  # The append lives only inside the quoted remote command, so running part
  # of this line by mistake cannot add the key to the Mac's own
  # authorized_keys (which the first dry run did).
  remote_add="umask 077; mkdir -p ~/.ssh; cat >> ~/.ssh/authorized_keys"
  info "Tailscale SSH from $(hostname) to $host is not allowed, but yours is."
  info "Open a NEW terminal on your Mac (not this $(hostname) session) and paste"
  info "the whole line below, from 'echo' to the end. It only adds the PUBLIC"
  info "half of a throwaway key to $host. Leave this session waiting."
  echo
  echo "echo '$pub' | ssh podman@$host '$remote_add'"
  echo
  key_offered=true
  while :; do
    read -rp "    back here: press Enter once it has run on your Mac (Ctrl-C to stop): " _
    lan true 2>/dev/null && break
    info "the key does not work yet: was the whole line run, on the Mac?"
  done
fi
key_on_target=true
lan true || die "the throwaway key does not work over the LAN at $target_user@$address"
fingerprint=$(ssh-keygen -lf "$stage/known_hosts" | awk 'NR == 1 {print $2}')
info "LAN ssh works; host key $fingerprint"

# ── 2. Pre-flight ────────────────────────────────────────────────────────────

say "pre-flight"
target_hostname=$(lan hostname)
if $new_hardware; then
  info "target hostname: $target_hostname (the installer)"
  lan test -e /etc/NIXOS || die "$address is not running NixOS; boot the installer USB"
else
  [[ "$target_hostname" == "$host" ]] || die "$address is '$target_hostname', not $host"
  info "target is $host"
  lan sudo -n true || die "podman has no passwordless sudo on $host"
  lan sudo -n test -s /var/lib/secrets/bws-access-token || die "$host has no BWS token to carry over"
fi

for d in "${disks[@]}"; do
  name=${d%%=*} byid=${d#*=}
  serial=${byid##*_}
  node=$(lan readlink -e "$byid") || die "disk '$name': $byid does not exist on the target"
  got=$(lan lsblk -dno SERIAL "$node" | tr -d ' ')
  [[ "$got" == "$serial" ]] || die "disk '$name': $node has serial '$got', layout says '$serial'"
  info "disk '$name': $byid -> $node, serial $serial"
done
# Every other disk is left alone; say so, so a surprise is visible here.
# Raw output (-r) keeps an empty serial as an empty field.
lan lsblk -dnr -o NAME,SERIAL,SIZE,MODEL -e 7,11 | while read -r dev s size model; do
  in_layout=false
  for d in "${disks[@]}"; do [[ -n "$s" && "$d" == *"_$s" ]] && in_layout=true; done
  $in_layout || info "not in the layout, untouched: $dev ${s:-(no serial)} $size $(printf '%b' "$model")"
done

info "building checks.x86_64-linux.disko-$host for ${rev:0:12} (cached if already green)"
check=$(nix build --no-link --print-out-paths ".#checks.x86_64-linux.disko-$host") \
  || die "disko-$host is not green for ${rev:0:12}"
info "disko-$host green: $check"

# secretspec against the install-<host> scope, authenticated with this
# machine's own BWS token (also on --new-hardware, where the target's token is
# a fresh one pasted later). Needs passwordless sudo here.
secretspec_install() {
  local bws_token
  bws_token=$(sudo -n cat /var/lib/secrets/bws-access-token) \
    || die "cannot read this machine's BWS token (needs passwordless sudo)"
  BWS_ACCESS_TOKEN=$bws_token SECRETSPEC_PROVIDER=bws \
    SECRETSPEC_REASON="install-host: $host LUKS passphrase" \
    secretspec "$1" -f secretspec.toml -P production -S "install-$host" "${@:2}"
}
if [[ -n "$luks_var" ]]; then
  secretspec_install check --no-prompt >/dev/null \
    || die "$luks_var does not resolve through secretspec (scope install-$host)"
  info "$luks_var resolves"
fi

say "what reinstalling $host destroys"
runbook=docs/runbooks/install-or-reinstall-a-server.md
destroys=$(sed -n "/<!-- destroys:$host -->/,/<!-- \/destroys -->/p" "$runbook" | sed '1d;$d')
[[ -n "$destroys" ]] || die "$runbook has no destroys:$host list; add one before installing $host"
printf '%s\n' "$destroys" | sed 's/^/    /'
echo
read -rp "    type 'destroy' to acknowledge: " ack
[[ "$ack" == destroy ]] || die "not acknowledged"
read -rp "    type the host name to install ($host): " typed
[[ "$typed" == "$host" ]] || die "host name not confirmed"

# ── 3. Secrets ───────────────────────────────────────────────────────────────

say "staging the BWS token"
extra="$stage/extra"
install -d -m 0755 "$extra" "$extra/var" "$extra/var/lib"
install -d -m 0700 "$extra/var/lib/secrets"
token_file="$extra/var/lib/secrets/bws-access-token"
if $new_hardware; then
  read -rsp "new BWS access token for $host: " token; echo
else
  token=$(lan sudo -n cat /var/lib/secrets/bws-access-token)
fi
# bws rejects a trailing newline (and blames a MAC mismatch); $(…) and read
# both drop it, and printf '%s' adds none.
[[ "$token" =~ ^0\.[A-Za-z0-9-]+\.[A-Za-z0-9_-]+:[A-Za-z0-9+/=]+$ ]] \
  || die "that is not a BWS access token (expected 0.<uuid>.<secret>:<base64>)"
(umask 077 && printf '%s' "$token" > "$token_file")
unset token
info "staged locally: $(stat -c '%a %s bytes' "$token_file"); the install copies it to the target, root-owned"

# ── 4. Install ───────────────────────────────────────────────────────────────

args=(--flake "$repo#$host" --target-host "$target_user@$address" -i "$key"
  --extra-files "$extra" --copy-host-keys --disko-mode disko)
$new_hardware && args+=(--generate-hardware-config nixos-generate-config "$repo/hosts/$host/hardware-configuration.nix")
[[ -z "$luks_var" ]] || args+=(--phases "kexec,disko,install")

if $dry_run; then
  say "dry run: would now run (from $repo)"
  printf '    %q' "$nixos_anywhere"
  printf ' %q' "${args[@]}"
  [[ -z "$luks_var" ]] || printf ' --disk-encryption-keys /tmp/secret.key <(secretspec run … -S install-%s … printf %%s "$%s")' "$host" "$luks_var"
  echo
  [[ -z "$luks_var" ]] || info "then: systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0 --unlock-key-file=/tmp/secret.key $luks_device; reboot"
  say "dry run complete; nothing was installed"
  exit 0
fi

if [[ -n "$luks_var" ]]; then
  # Resolved into memory and checked here: a failure inside the process
  # substitution below would go unnoticed, and disko would format with an
  # empty key.
  passphrase=$(secretspec_install run -- sh -c "printf %s \"\$$luks_var\"") \
    || die "could not resolve $luks_var"
  [[ -n "$passphrase" ]] || die "$luks_var resolved empty"
fi

say "before the install: remove $host and $host-rex in the Tailscale admin console"
info "so the reinstalled host enrols under its own name. Its tailnet address goes"
info "now; this run only needs the LAN."
read -rp "    type 'removed' when done: " removed
[[ "$removed" == removed ]] || die "tailnet nodes not removed"

say "nixos-anywhere: $host at $address"
if [[ -n "$luks_var" ]]; then
  "$nixos_anywhere" "${args[@]}" --disk-encryption-keys /tmp/secret.key <(printf '%s' "$passphrase")
  unset passphrase
else
  "$nixos_anywhere" "${args[@]}"
fi
# From here the target's disks are reformatted: the throwaway key went with them.
installed=true

if [[ -n "$luks_var" ]]; then
  # Unverified on this hardware (BOX-404): the installer is expected to see the
  # TPM, and PCR 0 (firmware) reads the same there as in the installed system.
  # nixos-anywhere copies the target user's authorized_keys to root's before
  # kexec and itself runs as root@ from then on, so the throwaway key works.
  say "enrolling TPM2 for $luks_device from the installer"
  kexec_ssh() {
    ssh -n -i "$key" -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 \
      -o ControlMaster=no -o ControlPath=none -o HostKeyAlgorithms=ssh-ed25519 \
      -o "UserKnownHostsFile=$stage/kexec_known_hosts" -o StrictHostKeyChecking=accept-new \
      "root@$address" "$@"
  }
  if kexec_ssh systemd-cryptenroll --tpm2-device=auto --tpm2-pcrs=0 \
    --unlock-key-file=/tmp/secret.key "$luks_device"; then
    info "TPM2 enrolled; the first boot should unlock unattended"
  else
    info "WARNING: TPM2 enrolment failed. The first boot will ask for the"
    info "passphrase at $host's console; enrol afterwards (docs/luks-unlock-strategy.md)."
  fi
  kexec_ssh reboot || true
fi

# ── 5. Post-install ──────────────────────────────────────────────────────────
#
# Every check that fails is counted, and the run exits non-zero if any did.

problems=0
problem() { info "PROBLEM: $*"; problems=$((problems + 1)); }
keyscan() { ssh-keyscan -T 5 -t ed25519 "$address" 2>/dev/null | ssh-keygen -lf - 2>/dev/null | awk 'NR == 1 {print $2}'; }

# Let the installer go down first, so the scan below sees the installed system.
for _ in $(seq 24); do [[ -n "$(keyscan || true)" ]] || break; sleep 5; done
say "waiting for $host to come back (up to 15 minutes)"
now=""
for _ in $(seq 90); do
  sleep 10
  now=$(keyscan) || true
  [[ -z "$now" ]] || break
done
[[ -n "$now" ]] || die "$address did not come back on ssh"
if [[ "$now" == "$fingerprint" ]]; then
  info "host key unchanged: $now"
else
  problem "host key changed ($fingerprint -> $now); --copy-host-keys did not carry it"
fi

say "waiting for $host on the tailnet under its own name (up to 10 minutes)"
command -v tailscale >/dev/null || die "no tailscale on this machine to check with"
online=false
for _ in $(seq 60); do
  # Its own name, not lumquat-1: the old node would have taken the name.
  # shellcheck disable=SC2016 # $h is jq's variable
  if tailscale status --json | "$jq" -e --arg h "$host" \
    '.Peer[] | select((.DNSName | startswith($h + ".")) and .Online)' >/dev/null; then
    online=true
    break
  fi
  sleep 10
done
if $online; then
  info "$host is online on the tailnet"
else
  problem "$host is not on the tailnet as $host; on its console: systemctl status host-secrets-populate tailscaled-autoconnect"
fi

# Exits non-zero unless no unit failed and, on LUKS hosts, both the passphrase
# keyslot and the TPM2 token are there.
# shellcheck disable=SC2016 # expanded on the target
checks='n=$(systemctl --failed --no-legend | wc -l); echo "failed units: $n"; systemctl --failed --no-legend; test "$n" -eq 0'
[[ -z "$luks_device" ]] || checks+="; d=\$(sudo cryptsetup luksDump $luks_device); echo \"\$d\" | grep -E '^  [0-9]+: (luks2|systemd-tpm2)'; echo \"\$d\" | grep -qE '^  [0-9]+: luks2' && echo \"\$d\" | grep -q systemd-tpm2"
unchecked=false
rc=255
if $online; then
  ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o ControlMaster=no -o ControlPath=none \
    -o "UserKnownHostsFile=$stage/tailnet_known_hosts" -o StrictHostKeyChecking=accept-new \
    "podman@$host" "$checks" && rc=0 || rc=$?
fi
case $rc in
  0) info "no failed units${luks_device:+; passphrase keyslot and TPM2 token present}" ;;
  255)
    unchecked=true
    info "cannot ssh to $host from here; check from your workstation:"
    printf '    ssh podman@%s %q\n' "$host" "$checks" ;;
  *) problem "the checks on $host failed (output above)" ;;
esac
info "and that your own key works: ssh -o PreferredAuthentications=publickey podman@$host true"

if ((problems > 0)); then
  say "$host installed from ${rev:0:12}, with $problems problem(s) above"
  exit 1
fi
if $unchecked; then
  say "$host installed from ${rev:0:12}; finish the checks above from your workstation"
else
  say "done: $host installed from ${rev:0:12}, all checks passed"
fi
