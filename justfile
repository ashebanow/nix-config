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

import "~/.justfile"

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
# Scoped to worktrunk because it is the only input on a release tag: pi-nix
# tracks a branch by choice, and the rest follow nixpkgs.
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

# Refresh the claude-code pin to Anthropic's current release.
#
# claude-code does not come from a flake input — nixpkgs' recipe takes its
# release manifest as an overridable argument, and lib/overlays/claude-code.nix
# feeds it a verbatim copy of Anthropic's own manifest for one release. So the
# bump is not `nix flake update <input>`; it is re-fetching that one file.
#
# Reads the `latest` channel, NOT `stable`, and that is deliberate even though
# `stable` sounds safer. Claude Code compares the running version against
# `latest` (`claude doctor` → "Auto-update channel: latest"), and the two
# pointers are permanently several releases apart. Pinning `stable` makes the
# in-session update notice always true and therefore worthless; pinning
# `latest` makes it mean "run this recipe". Full argument in the overlay
# header — do not "harden" this to `stable` without reading it.
#
# The fetched body is validated before it replaces the pin. `curl -f` already
# rejects a 404, but a truncated body or an HTML error page served with a 200
# would otherwise be written straight into the manifest, and the breakage would
# surface much later as a confusing eval or hash-mismatch error. The version
# re-check also catches the channel pointer advancing between the two
# requests, which would leave a manifest whose version disagrees with the
# release directory it came from.
#
# Move the pi-nix input to pi.nix's current HEAD and re-lock.
#
# Targeted on purpose: `nix flake update` with no argument re-pins every input
# INCLUDING nixpkgs, which re-evaluates both host closures and every
# flake-provided tool (worktrunk, claude-code, linear-cli, devenv). That is not
# what "update pi" should mean. `nix flake update pi-nix` alone touches exactly
# one line of flake.lock, because pi.nix's own nixpkgs input is a `follows`
# edge into ours — the bump changes which pi pi.nix builds, not which nixpkgs
# anything evaluates against. Verified: one lock node moves, nothing else does.
#
# The bump is committed only after the result BUILDS. This is the whole reason
# this is a recipe and not a one-liner: pi.nix tracks upstream's default branch
# and has shipped transiently broken commits (1513dc0 took six callPackage
# args with no `patch`; a860296 takes `patch` and reads paths absent from its
# own GitHub tree). A `nix flake update && git commit` would land one of those
# in main. Here a failed build reverts flake.lock and pi keeps working.
#
# `--option builders ''` disables remote builders for the probe build, but a
# cache miss still rebuilds locally (pi.nix is not in our substituters, so a
# fresh pi.nix bump means a real compile). That is expected and is the point
# of doing it in a recipe: it happens once, visibly, not mid-session.
#
# Read pi.nix's VERSION.json rather than querying an upstream API: it is the
# exact file the build consumes, it needs no network or trust decision, and
# it avoids pi's own version check, which is unusable here (it is gated
# behind PI_OFFLINE, which this repo's dev shell sets to 1).
#
# Update the pi (coding agent) pin to pi.nix's current HEAD, if it builds
[group('nix')]
update-pi:
    #!/usr/bin/env bash
    set -euo pipefail
    lock="flake.lock"
    [[ -f "$lock" ]] || { echo "error: $lock is missing (run from the repo root)" >&2; exit 1; }

    pi_version_of() { # $1 = a flake ref (or nothing for the locked pi-nix)
      nix eval --raw --impure --expr \
        "(builtins.fromJSON (builtins.readFile ((builtins.getFlake \"$1\").inputs.pi-nix.outPath + \"/VERSION.json\"))).rev"
    }

    before_rev="$(jq -r '.nodes["pi-nix"].locked.rev' "$lock")"
    before_ver="$(pi_version_of "git+file://$PWD")"
    echo "pinned: ${before_ver} (pi-nix ${before_rev:0:7})"

    # Snapshot so a failed build can put the lock back exactly as it was.
    # `git checkout -- flake.lock` would also work, but it would discard an
    # unrelated uncommitted lock edit — this only undoes what we did.
    backup="$(mktemp)"
    trap 'rm -f "$backup"' EXIT
    cp "$lock" "$backup"

    nix flake update pi-nix

    after_rev="$(jq -r '.nodes["pi-nix"].locked.rev' "$lock")"
    if [[ "$after_rev" == "$before_rev" ]]; then
      echo "pi-nix already at upstream HEAD (${before_rev:0:7}); nothing to do"
      exit 0
    fi

    after_ver="$(pi_version_of "git+file://$PWD")"
    echo "upstream HEAD: ${after_ver} (pi-nix ${after_rev:0:7})"

    # Guard the one thing a targeted update must never do: move nixpkgs.
    # It cannot today (pi-nix follows our nixpkgs), but if someone ever drops
    # that `follows` this catches it before the lock is committed.
    nixpkgs_before="$(jq -r '.nodes["nixpkgs"].locked.rev' "$backup")"
    nixpkgs_after="$(jq -r '.nodes["nixpkgs"].locked.rev' "$lock")"
    if [[ "$nixpkgs_before" != "$nixpkgs_after" ]]; then
      echo "error: this bump also moved nixpkgs (${nixpkgs_before:0:7} -> ${nixpkgs_after:0:7})." >&2
      echo "       That is a repo-wide update, not a pi update. Dropping pi-nix's" >&2
      echo "       \`inputs.nixpkgs.follows\` is the likely cause; revert with:" >&2
      echo "       cp '$backup' $lock" >&2
      exit 1
    fi

    echo "building pi from the new pin (pi.nix is not on our substituters;"
    echo "expect a real compile, a few minutes)..."
    # The --expr must stay on ONE line. A newline after `; in` makes Nix parse
    # the continuation as a new top-level expression, which changes how the
    # nixpkgs fixpoint is forced and trips all-packages.nix's
    # AAAAAASomeThingsFailToEvaluate trap (a confusing "you should not evaluate
    # entire Nixpkgs" error for a perfectly good package reference).
    if ! nix build --no-link --print-out-paths --option builders '' --impure --expr \
      'let f = builtins.getFlake "git+file://'"$PWD"'"; in ((import f.inputs.nixpkgs { system = builtins.currentSystem; }).extend f.inputs.pi-nix.overlays.default).pi-coding-agent' 2>&1 | tail -5; then
      cp "$backup" "$lock"
      echo "error: ${after_ver} does not build against our nixpkgs pin." >&2
      echo "       flake.lock restored; pi stays at ${before_ver}." >&2
      echo "       pi.nix HEAD may be mid-breakage — retry later, or pin a" >&2
      echo "       known-good rev in flake.nix." >&2
      exit 1
    fi

    echo
    echo "pi: ${before_ver} -> ${after_ver}"
    echo "flake.lock: pi-nix ${before_rev:0:7} -> ${after_rev:0:7} (nixpkgs unchanged)"
    echo "next: \`nix develop\` to use it; \`git diff flake.lock\` to review"

# Re-fetch the claude-code manifest from Anthropic's latest channel
[group('nix')]
update-claude-code:
    #!/usr/bin/env bash
    set -euo pipefail
    base="https://downloads.claude.ai/claude-code-releases"
    manifest="lib/overlays/claude-code-manifest.json"
    [[ -f "$manifest" ]] || { echo "error: $manifest is missing (overlay removed or renamed?)" >&2; exit 1; }
    channel="$(curl -fsSL "$base/latest")"
    [[ "$channel" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || {
      echo "error: latest channel returned '$channel', which is not a version" >&2
      exit 1
    }
    current="$(jq -r '.version' "$manifest")"
    if [[ "$current" == "$channel" ]]; then
      echo "claude-code already on $channel"
      exit 0
    fi
    tmp="$(mktemp)"
    trap 'rm -f "$tmp"' EXIT
    curl -fsSL "$base/$channel/manifest.zst.json" --output "$tmp"
    # The two platform keys our hosts resolve to: aarch64-darwin (bergamot,
    # miraclemax) and x86_64-linux (yuzu). A manifest missing either one would
    # evaluate fine and then fail with a bare "attribute missing" at build.
    jq -e --arg v "$channel" '
      .version == $v
      and ([.platforms["darwin-arm64"], .platforms["linux-x64"]]
           | all(type == "object"
                 and (.binary | type == "string")
                 and (.checksum | test("^[0-9a-f]{64}$"))))
    ' "$tmp" >/dev/null || {
      echo "error: manifest for $channel is not the expected shape — inspect $base/$channel/manifest.zst.json" >&2
      exit 1
    }
    cp "$tmp" "$manifest"
    echo "claude-code: $current -> $channel"
    echo "review \`git diff $manifest\`, then \`just switch\`"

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
# Humans can omit it, but the recipe can't leave it empty: secretspec's agent
# detection also matches TERM_PROGRAM=WarpTerminal, so a hand-typed run from Warp
# is refused without a reason. The default marks the run as a manual operator
# check; agents must still pass their own.

# Verify every secret in the manifest resolves against BWS. All secrets live in
# the `production` profile (the `default`/`development` profiles are
# deliberately empty), so one check covers them, including each host's node key.
# Requires BWS_ACCESS_TOKEN in the environment.
[group('secrets')]
secrets-check reason="operator: manual manifest check":
    SECRETSPEC_REASON="{{reason}}" secretspec check -f secretspec.toml -P production --no-prompt

# Turn a bare NixOS install into a configured host. Run from a dev machine; the
# target needs nothing but stock NixOS (no just, no dotfiles, no checkout, no
# root SSH, no key yet). The password is typed once into ssh's own prompt.
# Usage: just provision <host> <address> [branch]
# See docs/runbooks/provision-new-host.md.
[group('secrets')]
provision host address branch="main":
    scripts/provision-host.sh --host {{host}} --address {{address}} --branch {{branch}}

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

# ===== MISC =====

# Build the zmx binary (standalone, from the zmx repo)
[group('misc')]
build-zmx:
    nix build ~/Development/nix/zmx#zmx

# Show available recipes
[group('misc')]
help:
    @just --list
