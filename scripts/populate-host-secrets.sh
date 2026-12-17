#!/usr/bin/env bash
# Populates the file-backed secrets under /run/secrets (tmpfs) from the scope
# secretspec has injected into this process's environment.
#
# Invoked twice by host-secrets-populate.service, once per scope, so each
# subprocess sees only its own secrets:
#
#   secretspec run -P production -S host-<host> -- \
#     populate-host-secrets.sh host <HOST>_TAILSCALE_AUTH_KEY <HOST>_REX_TS_AUTHKEY
#     /run/secrets/tailscale-auth-key  -> services.tailscale.authKeyFile   (0600 root)
#     /run/secrets/rex-tailscale-auth-key -> services.rex.tailscale.authKeyFile (0600 root)
#     /run/secrets/flakehub-token      -> determinate-nixd auth login --token-file (0600 root)
#
#   secretspec run -P production -S dev  -- populate-host-secrets.sh dev <operator-user> [<desktop>]
#     /run/secrets/linear-api-key      -> the `linear` CLI wrapper           (0400 <operator-user>)
#     /run/secrets/vk-pi               -> `pi` gateway wrapper (attribution.sh) (0400 <operator-user>)
#     /run/secrets/vk-gate             -> `just reliability-gate`             (0400 <operator-user>)
#     /run/secrets/bifrost-admin-password -> `just reliability-gate` /api/logs (0400 <operator-user>)
#     /run/secrets/git-signing-key     -> `git-ssh-signing-key` (agent load)  (0400 <operator-user>)
#     /run/secrets/cachix-auth-token   -> scripts/cache-push.sh (`just switch`) (0400 <operator-user>)
#
# ... and, only when <desktop> is literally "true" (my.desktop), one more
# invocation with the desktop scope:
#
#   secretspec run -P production -S desktop -- populate-host-secrets.sh desktop <operator-user>
#     /run/secrets/git-signing-key     -> `git-ssh-signing-key` (agent load)  (0400 <operator-user>)
#
# The signing key is split out because a headless host must not hold it
# (CONTEXT.md, "personal secret"): the key signs commits, so it lives only on
# hosts that develop. That is the whole reason for the separate scope.
#
# The tailscale keys are per node, so their variable names are passed in by the
# caller rather than hardcoded: one for the host's own node, one for the Rex
# tsnet node that copies <HOST>_TAILSCALE_AUTH_KEY's shape.
#
# `host` secrets are root-only and mandatory: tailscale and determinate-nixd
# demand a file interface, and a host without them is misconfigured, so an
# absent value aborts. `dev` secrets are operator-tool secrets (docs/adr/0001):
# user-readable, and optional — an absent value skips the file with a notice
# rather than failing the unit, because no service depends on them.
# Container secrets are not delivered here: each stack's `<stack>-secrets`
# unit creates podman secrets (shell driver on tmpfs; docs/adr/0007). Any other
# secret goes straight into a process environment via `secretspec run`.
set -euo pipefail

fail() {
  echo "populate-host-secrets: $*" >&2
  exit 1
}

# write <env-var> <path>
write() {
  local var="$1" path="$2"
  [[ -n "${!var:-}" ]] || fail "$var is empty/absent — aborting without a partial set"
  umask 077
  printf '%s\n' "${!var}" > "$path"
  chmod 0600 "$path"
  echo "wrote $path"
}

# write_user <env-var> <path> <owner>: like write, but readable only by
# <owner> (0400) and tolerant of an absent value. Written to a temp file and
# renamed so a reader never sees a partial key.
write_user() {
  local var="$1" path="$2" owner="$3"
  if [[ -z "${!var:-}" ]]; then
    echo "$var is empty/absent — skipping $path (optional dev secret)"
    rm -f "$path"
    return 0
  fi
  umask 077
  local tmp="$path.tmp"
  printf '%s\n' "${!var}" > "$tmp"
  chown "$owner:root" "$tmp"
  chmod 0400 "$tmp"
  mv -f "$tmp" "$path"
  echo "wrote $path (owner $owner)"
}

# write_key <env-var> <path> <owner>: like write_user, but normalizes the value
# for a consumer that parses it as a key file (ssh, age, ...). BWS items are
# entered by hand, so they routinely arrive without a trailing newline — and
# OpenSSH rejects such a key outright with "invalid format" — and occasionally
# with CRLF line endings. Strip carriage returns and always terminate with a
# single newline. Optional, like the other user-readable secrets.
write_key() {
  local var="$1" path="$2" owner="$3"
  if [[ -z "${!var:-}" ]]; then
    echo "$var is empty/absent — skipping $path (optional dev secret)"
    rm -f "$path"
    return 0
  fi
  umask 077
  local tmp="$path.tmp"
  printf '%s\n' "${!var}" | tr -d '\r' > "$tmp"
  chown "$owner:root" "$tmp"
  chmod 0400 "$tmp"
  mv -f "$tmp" "$path"
  echo "wrote $path (owner $owner)"
}

case "${1:-host}" in
  host)
    [[ -n "${2:-}" ]] || fail "host mode needs the node's tailscale variable name as its second argument"
    write "$2" /run/secrets/tailscale-auth-key
    write FLAKEHUB_TOKEN /run/secrets/flakehub-token

    # Rex's tsnet node key. Optional: a host that does not run a Rex tailnet
    # node has no value, and that must not fail the unit — but if the host DOES
    # run one and the value is missing, the service fails to enroll, so say so
    # loudly here rather than leaving a puzzling rex.service failure.
    if [[ -n "${3:-}" ]]; then
      if [[ -n "${!3:-}" ]]; then
        write "$3" /run/secrets/rex-tailscale-auth-key
      else
        echo "$3 is empty/absent — skipping /run/secrets/rex-tailscale-auth-key (host runs no Rex tailnet node)"
        rm -f /run/secrets/rex-tailscale-auth-key
      fi
    fi
    ;;
  dev)
    [[ -n "${2:-}" ]] || fail "dev mode needs the operator user as its second argument"
    write_user LINEAR_API_KEY /run/secrets/linear-api-key "$2"
    write_user VK_PI /run/secrets/vk-pi "$2"
    write_user VK_GATE /run/secrets/vk-gate "$2"
    write_user BIFROST_ADMIN_PASSWORD /run/secrets/bifrost-admin-password "$2"
    write_user CACHIX_AUTH_TOKEN /run/secrets/cachix-auth-token "$2"
    # Desktop hosts additionally resolve the `desktop` scope in a third
    # invocation (see below), which is where the signing key actually lands.
    # Nothing from it is read here, so there is no key left over for a host
    # whose config just turned my.desktop off -- that third invocation is
    # skipped and this removes the file.
    if [[ "${3:-}" != true ]]; then
      rm -f /run/secrets/git-signing-key
    fi
    ;;
  desktop)
    [[ -n "${2:-}" ]] || fail "desktop mode needs the operator user as its second argument"
    # write_key, not write_user: OpenSSH rejects a key file without a trailing
    # newline (BWS items are pasted by hand) and chokes on CRLF.
    write_key GIT_SIGNING_SSH_KEY /run/secrets/git-signing-key "$2"
    ;;
  *)
    fail "unknown mode '$1' (expected: host <HOST>_TAILSCALE_AUTH_KEY [<HOST>_REX_TS_AUTHKEY] | dev <operator-user> [<desktop>] | desktop <operator-user>)"
    ;;
esac
