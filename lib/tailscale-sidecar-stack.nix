# A Tailscale-sidecar container stack on Quadlet (docs/adr/0007).
#
# Shared by the three stacks that publish an app on the tailnet through their
# own sidecar node — memory (BOX-362), bifrost (BOX-363), openwebui (BOX-364).
# It returns `{ uid; userSystemctl; config; }`: `config` is a NixOS config
# fragment the calling feature module merges into its own
# `config = mkIf ... (mkMerge [ ... ])`, `uid` is the user manager's uid, and
# `userSystemctl` is a script that runs `systemctl --user` against that user
# manager from any system unit (as root or as the owner).
#
# What a stack is:
#
#   <name>.pod            owns the network namespace (the infra container)
#   <name>-ts.container   tailscaled + `tailscale serve`, in the pod
#   <name>-app.container  the app, in the pod
#   <name>-secrets.service (system, root-managed) writes the secrets env file
#
# The pod is the point. The incident this replaces (BOX-361): `podman restart`
# of the sidecar gave it a new netns and left the app in the old one, so the
# serve proxy talked to an empty localhost for 17 hours. With a pod the netns
# belongs to the infra container, which neither app container's restart touches,
# so `systemctl restart <name>-ts` and a bare `podman restart <name>-ts` both
# keep the app and the sidecar in one namespace.
#
# Rootless: units belong to the baseUsername's systemd *user* manager (`uid`),
# which quadlet-nix generates the units for. The user must have a pinned uid
# (see hosts/lumquat/configuration.nix) and linger (base.nix).
#
# Secrets never enter the store, a unit file or a persistent disk: `<name>-secrets` runs
# `secretspec run -S <scope>` and writes the scope's variables to a 0400 file in
# a tmpfs RuntimeDirectory owned by the rootless user. The containers read it
# as a systemd `EnvironmentFile` and receive each variable by *name* only
# (`Environment=NAME`), which podman fills from the service environment.
#
# Arguments (all named):
#   name           stack name; pod, unit and container names derive from it
#   scope          secretspec scope holding this stack's secrets
#   secretVars     every variable in that scope the stack needs (names only)
#   tsAuthKeyVar   which of them is the sidecar's auth key
#   tsHostname     tailnet hostname of the sidecar node
#   tsStateVolume  EXISTING named volume holding the tailnet identity
#   serveTarget    what `tailscale serve` proxies to (the app, on localhost)
#   app            { containerConfig, serviceConfig?, unitConfig?, secretEnv? }
#                  passed to the app container; `secretEnv` is the subset of
#                  secretVars the app receives
#   secretAliases  { <NAME> = "<VAR>"; } extra env file entries: NAME gets VAR's
#                  value, for an app that reads a secret under another name
#                  (openwebui: OPENAI_API_KEY from VK_OPENWEBUI). NAME may then
#                  appear in app.secretEnv. Optional.
#   podConfig      extra [Pod] keys (e.g. `Network=` — a pod member cannot set its own)
#   podUnitConfig  extra [Unit] keys for the pod unit
#   podServiceConfig  extra [Service] keys for the pod unit (e.g. a bounded
#                  ExecStartPre waiting for something the pod's Network= needs)
#   podRetry       true makes a failed pod start retry: no start-limit window,
#                  Restart=on-failure, RestartSec=10s. Off by default, so a
#                  stack's pod renders as quadlet generates it; for a pod
#                  whose start can fail while something it waits on is late.
#   optionalVars   subset of secretVars that may be unset in the scope
#                  (`required = false` in secretspec.toml); written as empty
#                  strings, as compose's `${VAR}` substitution did
#   tsAcceptDns    false passes `--accept-dns=false` (keep podman's resolver, so
#                  the stack can resolve names on an extra bridge); default true
#   builds         { <name> = <[Build] keys>; } image builds for the stack, owned
#                  by the same uid
{
  lib,
  pkgs,
  config,
}:
{
  name,
  scope,
  secretVars,
  tsAuthKeyVar,
  tsHostname,
  tsStateVolume,
  serveTarget,
  app,
  podConfig ? { },
  podUnitConfig ? { },
  podServiceConfig ? { },
  podRetry ? false,
  optionalVars ? [ ],
  tsAcceptDns ? true,
  secretAliases ? { },
  # Image builds the stack needs: { <name> = <buildConfig>; }. They are owned by
  # the same uid as the stack, so the uid is looked up once, here.
  builds ? { },
}:
let
  # The sidecar every stack runs, one pin to bump. A tag, never :latest: the
  # stacks were on :latest, which made a restart a silent upgrade; this is the
  # version they were running when they migrated.
  tailscaleImage = "docker.io/tailscale/tailscale:v1.98.4";

  cfg = config.my;
  user = cfg.baseUsername;
  uid = config.users.users.${user}.uid;
  quadlet = config.virtualisation.quadlet;
  podUnit = quadlet.pods.${name};

  # One binding for the "keep retrying, never give up" start-limit setting that
  # the pod (opt-in) and both containers share.
  noStartLimit = {
    StartLimitIntervalSec = 0;
  };

  secretsUnit = "${name}-secrets";
  envDir = "/run/${secretsUnit}";
  envFile = "${envDir}/env";

  # `systemctl --user` for the stack owner, from a system unit. As root it goes
  # through runuser; as the owner it only needs XDG_RUNTIME_DIR (no polkit).
  userSystemctl = pkgs.writeShellScript "${name}-user-systemctl" ''
    export XDG_RUNTIME_DIR="/run/user/${toString uid}"
    if [ "$(${pkgs.coreutils}/bin/id -u)" = ${toString uid} ]; then
      exec ${pkgs.systemd}/bin/systemctl --user "$@"
    fi
    exec ${pkgs.util-linux}/bin/runuser -u ${user} -- \
      ${pkgs.coreutils}/bin/env XDG_RUNTIME_DIR="$XDG_RUNTIME_DIR" \
      ${pkgs.systemd}/bin/systemctl --user "$@"
  '';

  # Runs under `secretspec run`, so the scope's variables are in its environment.
  # Atomic rename: the containers wait for the file to exist and be non-empty,
  # so it must never be visible half-written. Values are written as double-quoted
  # systemd EnvironmentFile entries; a newline cannot be represented, so it is
  # refused rather than silently truncated.
  writeEnv = pkgs.writeShellScript "${secretsUnit}-write" ''
    set -euo pipefail
    umask 077
    tmp="$(mktemp "$RUNTIME_DIRECTORY/env.XXXXXX")"
    for var in ${lib.escapeShellArgs secretVars}; do
      if [[ " ${lib.escapeShellArgs optionalVars} " == *" $var "* ]]; then
        val="''${!var-}"
      else
        val="''${!var:?$var is not set in secretspec scope ${scope}}"
      fi
      case "$val" in *$'\n'*) echo "$var contains a newline" >&2; exit 1 ;; esac
      val="''${val//\\/\\\\}"
      val="''${val//\"/\\\"}"
      printf '%s="%s"\n' "$var" "$val" >> "$tmp"
    done
    ${lib.concatStrings (
      lib.mapAttrsToList (alias: source: ''
        val="''${${source}}"
        val="''${val//\\/\\\\}"
        val="''${val//\"/\\\"}"
        printf '%s="%s"\n' ${lib.escapeShellArg alias} "$val" >> "$tmp"
      '') secretAliases
    )}
    mv "$tmp" "$RUNTIME_DIRECTORY/env"
  '';

  # Re-reading secrets must reach the containers: they read the file only when
  # they start. So when this unit runs again while the stack is up (a deploy, or
  # a manual `systemctl restart`), bounce the pod. At boot the sidecar is not
  # active yet — the containers are still waiting for the file — so nothing is
  # restarted. The user manager may legitimately be unreachable; failure is
  # ignored (`-` on ExecStartPost).
  bouncePod = pkgs.writeShellScript "${secretsUnit}-bounce-pod" ''
    if ${userSystemctl} is-active --quiet ${name}-ts.service; then
      exec ${userSystemctl} restart ${name}-pod.service
    fi
  '';

  # Containers start with the user manager (linger), which can be before the
  # system unit above has written the file. Wait for it, bounded, rather than
  # let `Restart=` burn through the start-limit before the secrets exist. The
  # wait is shorter than TimeoutStartSec so the reason is logged by this script
  # instead of systemd reporting a bare timeout.
  secretsWaitSeconds = 120;
  waitForSecrets = pkgs.writeShellScript "${secretsUnit}-wait" ''
    for _ in $(${pkgs.coreutils}/bin/seq ${toString secretsWaitSeconds}); do
      [ -s ${envFile} ] && exit 0
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "ERROR: ${envFile} not written within ${toString secretsWaitSeconds}s; check ${secretsUnit}.service" >&2
    exit 1
  '';

  # The sidecar's start script lives in the store and is bind-mounted, so the
  # unit text carries its store path: editing the script restarts the unit.
  # The auth key is read from the environment by name; it is not in this text.
  tsStart = pkgs.writeText "${name}-ts-start.sh" ''
    tailscaled --tun=tailscale0 --state=/var/lib/tailscale/tailscaled.state &
    sleep 2
    tailscale up --auth-key="$${tsAuthKeyVar}" --hostname=${tsHostname} ${
      if tsAcceptDns then "--accept-dns" else "--accept-dns=false"
    } || {
      echo 'ERROR: tailscale up failed (check ${tsAuthKeyVar})' >&2
      exit 1
    }
    sleep 2
    tailscale serve reset 2>/dev/null || true
    tailscale serve --bg ${serveTarget}
    wait
  '';

  # Shared by both containers. `Restart=always`, not quadlet-nix's default
  # `on-failure`: a bare `podman restart` stops the container with a clean exit,
  # which on-failure ignores and leaves the container unmanaged.
  #
  # No start-limit window: a stack whose secrets are late or unreachable keeps
  # retrying (about every two minutes) and recovers by itself when they arrive,
  # instead of landing in `failed` after three attempts. Crash loops are still
  # alerted on (ContainerCrashLooping).
  commonContainer = {
    unitConfig = noStartLimit;
    serviceConfig = {
      EnvironmentFile = "-${envFile}";
      ExecStartPre = [ "${waitForSecrets}" ];
      Restart = "always";
      TimeoutStartSec = secretsWaitSeconds + 180;
    };
  };
in
{
  # `uid` and `userSystemctl` are for callers that need to address the same
  # user manager; `config` is the fragment to merge.
  inherit uid userSystemctl;
  config = {
    assertions = [
      {
        assertion = uid != null;
        message = "quadlet stack ${name}: users.users.${user}.uid must be pinned (rootless quadlet units are addressed by uid)";
      }
      {
        assertion = builtins.elem tsAuthKeyVar secretVars;
        message = "quadlet stack ${name}: tsAuthKeyVar ${tsAuthKeyVar} must be one of secretVars";
      }
      {
        assertion = builtins.all (v: builtins.elem v (secretVars ++ builtins.attrNames secretAliases)) (
          app.secretEnv or [ ]
        );
        message = "quadlet stack ${name}: app.secretEnv must be a subset of secretVars (and secretAliases)";
      }
      {
        assertion = builtins.all (v: builtins.elem v secretVars) (builtins.attrValues secretAliases);
        message = "quadlet stack ${name}: every secretAliases source must be one of secretVars";
      }
      {
        assertion = builtins.all (v: builtins.elem v secretVars) optionalVars;
        message = "quadlet stack ${name}: optionalVars must be a subset of secretVars";
      }
    ];

    virtualisation.quadlet = {
      enable = true;

      pods.${name} = {
        inherit uid;
        podConfig = {
          PodName = name;
        }
        // podConfig;
        unitConfig = lib.optionalAttrs podRetry noStartLimit // podUnitConfig;
        serviceConfig =
          lib.optionalAttrs podRetry {
            Restart = "on-failure";
            RestartSec = "10s";
          }
          // podServiceConfig;
      };

      builds = lib.mapAttrs (_: buildConfig: { inherit uid buildConfig; }) builds;

      containers."${name}-ts" = lib.mkMerge [
        commonContainer
        {
          inherit uid;
          containerConfig = {
            Image = tailscaleImage;
            ContainerName = "${name}-ts";
            Pod = podUnit.ref;
            Volume = [
              "${tsStateVolume}:/var/lib/tailscale"
              "${tsStart}:/ts-start.sh:ro"
            ];
            AddCapability = [
              "NET_ADMIN"
              "NET_RAW"
            ];
            AddDevice = "/dev/net/tun";
            Environment = [ tsAuthKeyVar ];
            Exec = "/bin/sh /ts-start.sh";
          };
        }
      ];

      containers."${name}-app" = lib.mkMerge [
        commonContainer
        {
          inherit uid;
          # Ordered after the sidecar so it is up first; deliberately not
          # `Requires=`, which would restart the app whenever the sidecar restarts.
          unitConfig = {
            After = [ "${name}-ts.service" ];
            Wants = [ "${name}-ts.service" ];
          };
          containerConfig = {
            ContainerName = "${name}-app";
            Pod = podUnit.ref;
            Environment = app.secretEnv or [ ];
          };
        }
        (builtins.removeAttrs app [ "secretEnv" ])
      ];
    };

    # A *system* unit run as the rootless user, so the file is theirs and 0400. The
    # BWS token is root-only, so it arrives as a credential, which the system
    # manager (root) reads before dropping to `User=`, exactly as the compose units
    # did.
    systemd.services.${secretsUnit} = {
      description = "Resolve ${scope} secrets from BWS into a tmpfs env file for the ${name} stack";
      wantedBy = [ "multi-user.target" ];
      wants = [ "network-online.target" ];
      after = [ "network-online.target" ];
      restartTriggers = [ "${../secretspec.toml}" ];
      path = [
        pkgs.secretspec
        pkgs.bws
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # A boot-time BWS fetch can lose a race with DNS; the containers are
        # waiting on this file, so retry rather than leave them waiting.
        Restart = "on-failure";
        RestartSec = "30s";
        User = user;
        Environment = [
          "SECRETSPEC_FILE=${cfg.secretspecManifest}"
          "SECRETSPEC_PROVIDER=bws-service"
        ];
        LoadCredential = [ "access_token:${cfg.bwsAccessTokenFile}" ];
        RuntimeDirectory = secretsUnit;
        RuntimeDirectoryMode = "0700";
        ExecStart = "${pkgs.secretspec}/bin/secretspec run -P production -S ${scope} -- ${writeEnv}";
        ExecStartPost = "-${bouncePod}";
      };
    };
  };
}
