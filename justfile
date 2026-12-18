#!/usr/bin/env just --justfile

# Maintenance recipes for the nix-config flake.
#
# The machine-agnostic nix recipes — clean, dry-run, switch, test,
# build-hm, nix-flake-check, nix-mas-sync — are imported from the global
# justfile
# that chezmoi installs as ~/.justfile (source: home/dot_justfile.tmpl in
# the dotfiles repo). That file dispatches on the host kind (nix-darwin
# vs NixOS) using the current hostname, so the same `just switch` works
# from anywhere on any machine, and both sets of recipes show up in
# `just --list` here.
#
# Everything below the import is scoped to this repo: flake inspection /
# formatting (show, update, fmt), and lumquat-targeted operations that
# you run from a dev machine or from a checkout (vm, secrets).
# These live here rather than in ~/.justfile because they make no sense
# on non-lumquat machines.

# Optional (`import?`): the servers have no ~/.justfile, and recipes such as
# install-host must still run there.
import? "~/.justfile"

# ===== FLAKE =====

[group('nix')]
show:
    nix flake show

[group('nix')]
update:
    nix flake update

# Move the worktrunk input to upstream's newest *tagged release* and re-lock.
#
# Tags only, deliberately: `nix flake update worktrunk` on its own would
# re-resolve whatever ref flake.nix names, and naming `main` there would pin an
# arbitrary unreleased commit (release-please, dependabot, and in-flight
# features all land on it). So this bumps the ref itself: find the highest
# semver tag upstream publishes, rewrite the URL in flake.nix if it moved, then
# lock. `sort -V` is what orders 0.9 before 0.10; `--refs` drops the `^{}`
# peeled duplicates.
#
# The ref is rewritten in place rather than passed as `--override-input` so the
# committed flake.nix stays the source of truth for which version is pinned —
# an override would bump the lock while leaving flake.nix claiming the old tag.
#
# Scoped to worktrunk because it is the only input on a release tag:
# llm-agents tracks a branch by choice, and the rest follow nixpkgs.
#
# Move the worktrunk input to upstream's newest tagged release, then re-lock
[group('nix')]
update-worktrunk:
    #!/usr/bin/env bash
    set -euo pipefail
    latest="$(git ls-remote --tags --refs https://github.com/max-sixty/worktrunk.git \
      | awk -F'refs/tags/' '{print $2}' \
      | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
      | sort -V | tail -1)"
    [[ -n "$latest" ]] || { echo "error: no semver tags found upstream" >&2; exit 1; }
    current="$(sed -n 's|.*url = "github:max-sixty/worktrunk/\([^"]*\)".*|\1|p' flake.nix)"
    # Without this guard an empty `current` makes the sed below a no-op that still
    # exits 0, so the recipe reports success after `nix flake lock` has dropped
    # the worktrunk input entirely — a silent desync of flake.nix and flake.lock.
    [[ -n "$current" ]] || {
      echo "error: no worktrunk url line found in flake.nix (input removed or renamed?)" >&2
      exit 1
    }
    if [[ "$current" == "$latest" ]]; then
      echo "worktrunk already on $latest"
      exit 0
    fi
    echo "worktrunk: $current -> $latest"
    # Anchor the rewrite to the `url = "..."` line, the same shape `current`
    # reads. A bare substring match would also hit prose comments citing an
    # older release, silently editing documentation.
    sed -i.bak "s|^\\( *url = \"github:max-sixty/worktrunk/\\)$current\\(\"\\)|\\1$latest\\2|" flake.nix
    rm -f flake.nix.bak
    nix flake lock
    echo "now on $latest — review \`git diff flake.nix flake.lock\`"

# Move the llm-agents input (claude-code, opencode, pi) to numtide's HEAD.
#
# Targeted on purpose: `nix flake update` with no argument re-pins every input
# INCLUDING nixpkgs, which re-evaluates every host closure. That is not what
# "update the agents" should mean. `nix flake update llm-agents` moves only
# llm-agents and its own inputs — it deliberately does not follow our nixpkgs
# (see flake.nix), so its nixpkgs node moves with it and ours does not. The
# guard below checks exactly that before reporting success.
#
# No probe build, unlike the old pi.nix recipe: llm-agents' HEAD is what its
# CI has already built and pushed to cache.numtide.com, so a bump is a
# substitution, not a compile. `just switch` will tell you if that ever stops
# being true.
#
# Update claude-code, opencode and pi to numtide's latest llm-agents builds
[group('nix')]
update-llm-agents:
    #!/usr/bin/env bash
    set -euo pipefail
    lock="flake.lock"
    [[ -f "$lock" ]] || { echo "error: $lock is missing (run from the repo root)" >&2; exit 1; }

    versions() { # one "name version" line per tool, from the locked input
      nix eval --raw --impure --expr \
        'let p = (builtins.getFlake "git+file://'"$PWD"'").inputs.llm-agents.packages.${builtins.currentSystem}; in builtins.concatStringsSep "\n" (map (n: "${n} ${p.${n}.version}") [ "claude-code" "opencode" "pi" ])'
    }

    before_rev="$(jq -r '.nodes["llm-agents"].locked.rev' "$lock")"
    before="$(versions)"

    # Snapshot so a guard failure can put the lock back exactly as it was,
    # without discarding an unrelated uncommitted lock edit.
    backup="$(mktemp)"
    trap 'rm -f "$backup"' EXIT
    cp "$lock" "$backup"

    nix flake update llm-agents

    after_rev="$(jq -r '.nodes["llm-agents"].locked.rev' "$lock")"
    if [[ "$after_rev" == "$before_rev" ]]; then
      echo "llm-agents already at upstream HEAD (${before_rev:0:7}); nothing to do"
      exit 0
    fi

    nixpkgs_before="$(jq -r '.nodes["nixpkgs"].locked.rev' "$backup")"
    nixpkgs_after="$(jq -r '.nodes["nixpkgs"].locked.rev' "$lock")"
    if [[ "$nixpkgs_before" != "$nixpkgs_after" ]]; then
      cp "$backup" "$lock"
      echo "error: this bump also moved our nixpkgs (${nixpkgs_before:0:7} -> ${nixpkgs_after:0:7})," >&2
      echo "       which should be impossible without a follows edge. flake.lock restored." >&2
      exit 1
    fi

    echo "llm-agents: ${before_rev:0:7} -> ${after_rev:0:7} (our nixpkgs unchanged)"
    join -a1 -a2 <(sort <<<"$before") <(sort <<<"$(versions)") \
      | awk '{ printf "  %-12s %s -> %s%s\n", $1, $2, $3, ($2 == $3 ? "  (unchanged)" : "") }'
    echo "next: \`git diff flake.lock\` to review, then \`just switch\`"

# Format all Nix files
[group('nix')]
fmt:
    nix develop .# -c treefmt

# Run the lumquat configuration in a VM (build first, then boot it) —
# only NixOS config in this flake, so no need to derive the hostname.
[group('nix')]
vm:
    #!/usr/bin/env bash
    set -euo pipefail
    nix build .#nixosConfigurations.lumquat.config.system.build.vm
    ./result/bin/run-lumquat-vm

# ===== SECRETS (BWS + secretspec) =====

# One-time bootstrap: install the BWS access token on a host as a root-only
# file. The token is from the "chezmoi" machine account in the BW Secrets
# Manager Homelab project (see SECRET_SYNC.md). Never committed anywhere.
# Usage: just bootstrap-bws [HOST]   (default: lumquat)
# Works from a dev machine (SSH to root@HOST) or on the host itself (local
# sudo, which may or may not be passwordless).
#
# Two failure modes this recipe guards against, both found on calamansi's bare
# install (2026-11-26):
#
#   1. sudo needing a password. A freshly installed NixOS host has
#      security.sudo.wheelNeedsPassword at its default (true) because our
#      repo is not on it yet; base.nix is what turns it off. The old local
#      branch assumed passwordless sudo and would fail.
#   2. The token being eaten by the password prompt. The install pipes the
#      token into `sudo sh -c ...`, so sudo's stdin is the token itself. If
#      sudo decides to prompt, it can consume the token as the *password* —
#      which both fails confusingly and pushes a real secret through PAM.
#
#   (The `#` in the sentence above confused just's help extraction, so this
#   note is kept plain.) The fix: prime sudo's timestamp with a prompt that has
#   the terminal's own stdin, before any token is in flight.
#
# Install the BWS access token on a host (one-time, root-only file).
[group('secrets')]
bootstrap-bws HOST="lumquat":
    #!/usr/bin/env bash
    set -euo pipefail
    read -rsp "BWS access token (chezmoi machine account): " token; echo
    # Tolerate a paste with surrounding whitespace or quotes: bws includes
    # quotes in the token and then fails with "Cipher MAC doesn't match".
    token="${token#"${token%%[![:space:]]*}"}" # trim leading whitespace
    token="${token%"${token##*[![:space:]]}"}" # trim trailing whitespace
    token="${token#\"}"
    token="${token%\"}"
    [[ -n "$token" ]] || { echo "error: empty token" >&2; exit 1; }
    # BWS access tokens are `0.<uuid>.<client_secret>:<base64-key>`:
    #   - the client secret is base64url ([A-Za-z0-9_-]);
    #   - the encryption key after the ':' is *standard* base64, so it can
    #     contain '+', '/' and '=' padding. (The old check rejected every real
    #     token because it allowed neither ':' nor those characters.)
    # Validate before writing so a wrong paste fails here, not at boot.
    [[ "$token" =~ ^0\.[A-Za-z0-9-]+\.[A-Za-z0-9_-]+:[A-Za-z0-9+/=]+$ ]] || {
        echo "error: that does not look like a BWS access token (expected 0.<uuid>.<client_secret>:<base64-key>)" >&2
        # BWS prints an access token exactly once and never shows it again, so
        # there is nothing to retrieve from the Secrets Manager console — the
        # copy to paste lives in the personal Bitwarden vault.
        echo "       BWS shows a token only once at creation; paste the saved copy from the" >&2
        echo "       personal Bitwarden vault: item 'BWS Chezmoi Access Token'" >&2
        exit 1
    }
    # Are we running ON the target host?
    #
    # This used to compare $(hostname) against {{HOST}} alone, which broke two
    # ordinary cases:
    #
    #   * passing an IP. A bare NixOS install is hostnamed `nixos`, so
    #     `just bootstrap-bws 10.40.0.61` on that box compared "nixos" to
    #     "10.40.0.61", decided it was remote, and tried `ssh root@...` — which
    #     our config forbids (base.nix sets PermitRootLogin = "no").
    #   * a name that does not resolve from the host itself (no DNS/hosts entry
    #     yet), which is the normal state before the config lands.
    #
    # So consider the local IP set too. If any argument matches one of our own
    # addresses, we are local — that is exactly what "is this host me?" means.
    local_addrs() {
        { ip -o addr show 2>/dev/null | awk '{print $4}' | cut -d/ -f1
          hostname -I 2>/dev/null | tr ' ' '\n'
        } | grep -v '^$' | sort -u
    }
    is_local_host() {
        local want="$1"
        [[ "$want" == "$(hostname)" || "$want" == "$(hostname -s)" ]] && return 0
        local_addrs | grep -qx -- "$want" && return 0
        return 1
    }

    if is_local_host '{{HOST}}'; then
        # Running ON the target host — install locally with sudo. Never SSH
        # back to ourselves: root SSH is disabled and podman's key isn't in
        # root's authorizedKeys (only the dev machine's key is).
        echo "Installing locally on $(hostname) ..."

        # Prime sudo BEFORE the token is in play. `sudo -v` prompts for a
        # password with the terminal as its stdin, which is what we want; the
        # install below then runs off the cached timestamp. Redirecting stdin
        # from /dev/tty keeps the prompt off the pipe even in odd callers.
        if ! sudo -n true 2>/dev/null; then
            echo "sudo needs a password on this host (expected before our config lands)." >&2
            sudo -v < /dev/tty || {
                echo "error: could not obtain sudo" >&2
                exit 1
            }
        fi

        sudo install -d -m 0700 /var/lib/secrets
        # Note the redirect: sudo re-prompts only if the timestamp expired, and
        # `sudo -v` above already covered that. Even so, send the token through
        # a heredoc into an already-privileged shell rather than into sudo's
        # stdin, so a surprise prompt can never read it.
        sudo -n sh -c 'umask 077 && cat > /var/lib/secrets/bws-access-token' <<< "$token"
        # The heredoc adds a newline; bws rejects a trailing newline. Strip it
        # with a privileged, stdin-safe rewrite.
        sudo -n truncate -s -1 /var/lib/secrets/bws-access-token
        sudo -n chmod 0600 /var/lib/secrets/bws-access-token
        sudo -n chown root:root /var/lib/secrets/bws-access-token
    else
        # Running on a dev machine — pipe the token over SSH to root@HOST.
        #
        # This path requires root SSH, which our own config disables
        # (base.nix: PermitRootLogin = "no"). It therefore only works on a host
        # that has not been switched to our config yet AND still permits root
        # login — a narrow window. Say so plainly instead of dropping the user
        # into a bare `root@host` password prompt they cannot satisfy.
        echo "Installing on {{HOST}} over SSH as root ..." >&2
        if ! ssh -o BatchMode=yes -o ConnectTimeout=8 "root@{{HOST}}" true 2>/dev/null; then
            echo "error: cannot reach root@{{HOST}} without a prompt." >&2
            echo "       Our config forbids root SSH (PermitRootLogin = no), and a" >&2
            echo "       bare install has no key for root. Run this recipe ON the host" >&2
            echo "       instead, as the operator user — it then installs locally with" >&2
            echo "       sudo and never contacts root:" >&2
            echo "         ssh podman@{{HOST}}   # then, in that shell:" >&2
            echo "         just bootstrap-bws $(hostname -s)" >&2
            exit 1
        fi
        printf '%s' "$token" | ssh "root@{{HOST}}" 'install -d -m 0700 /var/lib/secrets && umask 077 && cat > /var/lib/secrets/bws-access-token'
    fi
    echo "Bootstrap token installed at {{HOST}}:/var/lib/secrets/bws-access-token"

# Note: secretspec's `require_reason` policy (secretspec.toml [project], left at
# its default of "agents") makes it refuse to resolve secrets when it detects an
# AI agent unless a reason is supplied. The reason is the audit trail, so agents
# must pass a real ticket id and purpose, not a placeholder. Just's recipe
# arguments bind positionally, so the reason is the first (and only) argument:
#
#     just secrets-check "BOX-184: verify new declaration"
#
# Humans can omit it, but the recipe can't leave it empty: secretspec refuses
# an empty reason whenever its agent detection fires. The default marks the run
# as a manual operator check; agents must still pass their own.

# Verify every secret in the manifest resolves against BWS. All secrets live in
# the `production` profile (the `default`/`development` profiles are
# deliberately empty), so one check covers them, including each host's node key.
# Requires BWS_ACCESS_TOKEN in the environment.
[group('secrets')]
secrets-check reason="operator: manual manifest check":
    SECRETSPEC_REASON="{{reason}}" secretspec check -f secretspec.toml -P production --no-prompt

# Install or reinstall a server with nixos-anywhere: formats every disk in the
# host's disko layout. Run on calamansi (lumquat for calamansi) from a clean
# checkout, via the devshell: `nix develop -c just install-host lumquat
# 10.40.0.87 --dry-run`. Flags: --new-hardware, --dry-run.
# See docs/runbooks/install-or-reinstall-a-server.md.
[group('secrets')]
install-host host address *flags:
    scripts/install-host.sh {{host}} {{address}} {{flags}}

# Re-resolve BWS -> the file-backed secrets in /run/secrets, then re-login the
# things that cache those values at boot:
#
#   host-secrets-populate  rewrites /run/secrets/{tailscale-auth-key,
#                          rex-tailscale-auth-key,flakehub-token,linear-api-key,
#                          vk-pi,vk-gate,bifrost-admin-password} and, on a
#                          desktop, git-signing-key
#   flakehub-nixd-auth     hands the fresh flakehub-token to determinate-nixd
#   git-ssh-signing-key    (user unit) re-loads the signing key into the agent
#
# This is the fix when a value was rotated in BWS but the host is still using
# the stale copy (e.g. `just switch` failing on cache.flakehub.com auth).
#
# Both units only run at boot, or when their restartTriggers (nixd / secretspec
# manifest) change, so a mid-session token rotation never lands on its own.
# Restarting host-secrets-populate is the supported path — do NOT run
# scripts/populate-host-secrets.sh as the operator user: it writes root-owned
# files in /run/secrets and fails with "Permission denied".
#
# Needs passwordless sudo (restart only). No BWS_ACCESS_TOKEN is needed: the
# unit reads the access token itself from /var/lib/secrets/bws-access-token.
[group('secrets')]
secrets-refresh:
    #!/usr/bin/env bash
    set -euo pipefail
    host="$(hostname -s)"
    echo "Refreshing file-backed secrets from BWS on $host ..."
    sudo systemctl restart host-secrets-populate
    # flakehub-nixd-auth is only enabled where determinate is; skip cleanly
    # on hosts that do not have it rather than failing the recipe.
    if systemctl list-unit-files flakehub-nixd-auth.service >/dev/null 2>&1 \
      && [[ "$(systemctl show -p LoadState --value flakehub-nixd-auth.service)" != "not-found" ]]; then
        sudo systemctl restart flakehub-nixd-auth
    else
        echo "flakehub-nixd-auth not present on $host — skipping"
    fi
    # A rotated signing key reaches a live session agent only through the user
    # unit. Best-effort: over SSH there may be no user manager at all, and a
    # secret refresh must not fail because a login session is not running.
    if systemd-run --user --quiet true 2>/dev/null; then
        systemctl --user restart git-ssh-signing-key.service 2>/dev/null || true
    fi
    echo
    echo "Re-verified:"
    systemctl show -p ActiveState -p Result --value host-secrets-populate | paste -sd' '
    systemctl show -p ActiveState -p Result --value flakehub-nixd-auth 2>/dev/null | paste -sd' ' || true

# ===== LLM GATEWAY =====

# Run the bifrost reliability gate — the size/duration conditions that made
# LiteLLM unusable, plus tool-calling round trips. Pass a base URL to gate a
# different deployment (default: the served gateway hostname).
# The gate's key is VK_GATE from the environment, else /run/secrets/vk-gate
# (written by host-secrets-populate on NixOS hosts), so no BWS token is needed.
[group('llm')]
reliability-gate base_url="https://ai.fluffy-walleye.ts.net":
    python3 scripts/bifrost-reliability-gate.py {{base_url}}

# ===== TOOL PINS =====

# Rewrites `version` and both per-system hashes in lib/overlays/linear-cli.nix
# from the release assets, then re-vendors the agent skill in the dotfiles
# repo from the same tag so binary and skill never drift apart (BOX-176).
# Re-running with the current tag is a no-op. Follow up with a devshell
# `nix build` and commit BOTH repos.
# Bump the linear CLI to an upstream release tag, e.g. `just linear-bump v2.7.0`
[group('tools')]
linear-bump tag:
    #!/usr/bin/env bash
    set -euo pipefail
    tag="{{tag}}"; ver="${tag#v}"
    overlay="lib/overlays/linear-cli.nix"
    base="https://github.com/schpet/linear-cli/releases/download/v${ver}"
    grep -q 'version = "' "$overlay" || { echo "no version line in $overlay" >&2; exit 1; }

    echo "linear-bump: v${ver}"
    tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
    awk -v ver="$ver" '/^  version = "/ { sub(/"[^"]*"/, "\"" ver "\"") } { print }' "$overlay" > "$tmp" && mv "$tmp" "$overlay"

    # One hash per target; the hash line directly follows its target line.
    for target in $(awk -F'"' '/^ +target = "/ { print $2 }' "$overlay"); do
      hash="$(nix store prefetch-file --json --name "linear-${target}.tar.xz" "${base}/linear-${target}.tar.xz" | sed -E 's/.*"hash":"([^"]+)".*/\1/')"
      [[ "$hash" == sha256-* ]] || { echo "prefetch of ${target} returned no hash" >&2; exit 1; }
      echo "  ${target}: ${hash}"
      tmp="$(mktemp)"
      awk -v t="$target" -v h="$hash" '
        $0 ~ "^ +target = \"" t "\"" { armed = 1 }
        armed && /hash = "/ { sub(/"[^"]*"/, "\"" h "\""); armed = 0 }
        { print }' "$overlay" > "$tmp" && mv "$tmp" "$overlay"
    done

    # The vendored skill lives in the dotfiles repo and is pinned to the same tag.
    dotfiles="$(chezmoi execute-template '{{{{ .chezmoi.workingTree }}' 2>/dev/null || echo "$HOME/.local/share/chezmoi")"
    if [[ -f "$dotfiles/justfile" ]]; then
      just -f "$dotfiles/justfile" linear-vendor-skill "v${ver}"
    else
      echo "dotfiles repo not found at $dotfiles — run there: just linear-vendor-skill v${ver}" >&2
    fi

    echo
    echo "Next: nix build the devshell, then commit nix-config ($overlay) and dotfiles (home/dot_agents/skills/linear-cli)."
    git --no-pager diff --stat -- "$overlay"

# Rewrites `version` and both per-system hashes in lib/overlays/bws.nix for a
# bitwarden/sdk-sm `bws-vX.Y.Z` release. Hashes come from upstream's published
# checksums file, not from whatever the download happens to be.
#
# Usage: just bws-bump 2.2.0
[group('nix')]
bws-bump version:
    #!/usr/bin/env bash
    set -euo pipefail
    ver="{{version}}"; ver="${ver#v}"
    overlay="lib/overlays/bws.nix"
    sums="$(curl -fsSL "https://github.com/bitwarden/sdk-sm/releases/download/bws-v${ver}/bws-sha256-checksums-${ver}.txt")" \
      || { echo "no bws-v${ver} release (or no checksums file)" >&2; exit 1; }
    grep -q '^  version = "' "$overlay" || { echo "no version line in $overlay" >&2; exit 1; }

    echo "bws-bump: ${ver}"
    tmp="$(mktemp)"; trap 'rm -f "$tmp"' EXIT
    awk -v ver="$ver" '/^  version = "/ { sub(/"[^"]*"/, "\"" ver "\"") } { print }' "$overlay" > "$tmp" && cp "$tmp" "$overlay"

    # One hash per target; the hash line directly follows its target line.
    for target in $(awk -F'"' '/^ +target = "/ { print $2 }' "$overlay"); do
      hex="$(awk -v f="bws-${target}-${ver}.zip" '$2 == f { print $1 }' <<< "$sums")"
      [[ -n "$hex" ]] || { echo "no checksum for bws-${target}-${ver}.zip" >&2; exit 1; }
      hash="$(nix hash convert --hash-algo sha256 --to sri "$hex")"
      echo "  ${target}: ${hash}"
      awk -v t="$target" -v h="$hash" '
        $0 ~ "^ +target = \"" t "\"" { armed = 1 }
        armed && /hash = "/ { sub(/"[^"]*"/, "\"" h "\""); armed = 0 }
        { print }' "$overlay" > "$tmp" && cp "$tmp" "$overlay"
    done

    echo
    echo "Next: build a host that uses it (nix build .#darwinConfigurations.<host>.system), then commit $overlay."
    git --no-pager diff --stat -- "$overlay"

# ===== DOTFILES =====

# Deploy the chezmoi dotfiles on this machine, whichever way it applies them:
#
#   - Home Manager applies them (hosts with chezmoiActivation): pull the
#     dotfiles repo, then restart home-manager-<user>.service. `nh os switch`
#     alone does neither: it never pulls, and it restarts the unit only when
#     the Home Manager generation changes (modules/infra/hm-infra.nix). The
#     restart reuses the unit's BWS credential; `chezmoi apply --force`
#     overwrites hand edits.
#   - Applied by hand (the Macs and NixOS desktops, token from the login
#     keyring): `chezmoi update`, which pulls and applies.
#   - No chezmoi source: refuse.

# Pull the dotfiles and apply them on this machine
[group('dotfiles')]
dotfiles:
    #!/usr/bin/env bash
    set -euo pipefail
    src="$HOME/.local/share/chezmoi"
    [[ -d "$src/.git" ]] || { echo "$(hostname): no chezmoi source at $src; this machine has no chezmoi dotfiles" >&2; exit 1; }
    unit="home-manager-$USER.service"
    gen=""
    if command -v systemctl >/dev/null; then
      gen=$(systemctl show -p ExecStart --value "$unit" 2>/dev/null \
        | grep -o '/nix/store/[^ ]*-home-manager-generation' | head -1) || true
    fi
    if [[ -n "$gen" ]] && grep -q chezmoiApply "$gen/activate"; then
      echo "$unit applies chezmoi: pulling, then restarting it"
      git -C "$src" pull --ff-only
      since=$(date '+%F %T')
      sudo systemctl restart "$unit"
      journalctl -u "$unit" -S "$since" --no-pager -o cat
    else
      chezmoi update
    fi

# ===== CACHE =====

# Manual for now: `just switch` does not call it yet — that call belongs in
# the global ~/.justfile (chezmoi, home/dot_justfile.tmpl), the unfinished
# half of BOX-387. Warns and exits 0 on any failure, so it will be safe there.
# See scripts/cache-push.sh.
#
# Push this host's from-source builds (immurok, worktrunk) to cattivi-public
[group('nix')]
cache-push host="":
    {{justfile_directory()}}/scripts/cache-push.sh {{host}}

# ===== MISC =====

# Build the zmx binary (standalone, from the zmx repo)
[group('misc')]
build-zmx:
    nix build ~/Development/nix/zmx#zmx

# Show available recipes
[group('misc')]
help:
    @just --list
