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
#   <name>-secrets.service (system unit) creates the stack's podman secrets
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
# Secrets never enter the store, a unit file, a command line or a persistent
# disk. `<name>-secrets` runs `secretspec run -S <scope>` and, per variable,
# `podman secret create --driver shell` named `<name>-<VAR>`, value on stdin.
# The shell driver keeps the value in a file under a tmpfs RuntimeDirectory
# (`/run/<name>-secrets/data`, 0700, owned by the rootless user); podman's own
# database holds only the name and the driver's commands. Containers get each
# one as a quadlet `Secret=<name>-<VAR>,type=env,target=T`: the driver reads
# the value when the container starts and podman injects it without it
# appearing in `podman inspect` or podman's db (ADR 0007 has the full
# visibility table). The sidecar gets only its own auth key.
#
# Arguments (all named):
#   name           stack name; pod, unit and container names derive from it
#   scope          secretspec scope holding this stack's secrets
#   secretVars     every variable in that scope the stack needs (names only)
#   tsAuthKeyVar   which of them is the sidecar's auth key
#   tsHostname     tailnet hostname of the sidecar node
#   tsStateVolume  EXISTING named volume holding the tailnet identity
#   serveTarget    what `tailscale serve` proxies to (the app, on localhost)
#   app            { containerConfig, serviceConfig?, unitConfig?, secrets?,
#                  secretTargets? } passed to the app container. `secrets` is
#                  the subset of secretVars the app receives (never the
#                  sidecar's auth key); `secretTargets` { <VAR> = "<NAME>"; }
#                  renames a variable inside the container, for an app that
#                  reads a secret under another name (openwebui: VK_OPENWEBUI
#                  arrives as OPENAI_API_KEY).
#   podConfig      extra [Pod] keys (e.g. `Network=` — a pod member cannot set its own)
#   podUnitConfig  extra [Unit] keys for the pod unit
#   podServiceConfig  extra [Service] keys for the pod unit (e.g. a bounded
#                  ExecStartPre waiting for something the pod's Network= needs)
#   podRetry       true makes a failed pod start retry: no start-limit window,
#                  Restart=on-failure, RestartSec=10s. Off by default, so a
#                  stack's pod renders as quadlet generates it; for a pod
#                  whose start can fail while something it waits on is late.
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
  tsAcceptDns ? true,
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
  podman = config.virtualisation.podman.package;

  # One binding for the "keep retrying, never give up" start-limit setting that
  # the pod (opt-in) and both containers share.
  noStartLimit = {
    StartLimitIntervalSec = 0;
  };

  secretsUnit = "${name}-secrets";
  secretsDir = "/run/${secretsUnit}";
  # The shell driver's backing files: a subdirectory, because its `list` command
  # is `ls` of it and the readiness marker must not look like a secret.
  dataDir = "${secretsDir}/data";
  readyFile = "${secretsDir}/ready";

  appSecrets = app.secrets or [ ];
  secretTargets = app.secretTargets or { };
  # The one place secret names are derived (script and units both use it).
  secretName = var: "${name}-${var}";
  secretLine = var: target: "${secretName var},type=env,target=${target}";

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
  #
  # The driver commands use absolute store paths: they run later, from the user
  # manager's `podman` at container start, whose PATH is not ours, and podman
  # stores them with the secret. They are refreshed on every run of this unit
  # (remove, create), and the unit restarts whenever they change.
  #
  # `store` sets its own umask: podman runs it in its own context, so this
  # script's umask does not reach the file (it came out 0644 otherwise).
  # `delete` is `rm -f`, not plain `rm`: after a reboot the tmpfs files are gone
  # but podman still knows the secret, and a failing delete would make it
  # impossible to remove or replace.
  #
  # Values travel on stdin through a shell builtin, never in a command line.
  # Only the readiness marker, written last, releases the containers.
  createSecrets = pkgs.writeShellScript "${secretsUnit}-create" ''
    set -euo pipefail
    umask 077
    data=${dataDir}
    mkdir -p "$data"
    rm -f ${readyFile}
    coreutils=${pkgs.coreutils}/bin
    driver_opts="list=$coreutils/ls $data"
    driver_opts+=",lookup=$coreutils/cat $data/\$SECRET_ID"
    driver_opts+=",store=umask 077 && $coreutils/cat > $data/\$SECRET_ID"
    driver_opts+=",delete=$coreutils/rm -f $data/\$SECRET_ID"

    # create <secret name> <variable>
    #
    # Every variable must be set: podman refuses an empty secret, and a container
    # whose Secret= does not exist does not start. So the scope marks them all
    # `required = true`, and a missing one fails this unit, naming the variable.
    #
    # Remove then create, not `create --replace`: with the shell driver --replace
    # runs `delete` for a name that does not exist yet, with an empty SECRET_ID,
    # and a delete that succeeds there made podman 6.1.4 drop an existing secret.
    create() {
      local val="''${!2:?$2 is not set in secretspec scope ${scope}}"
      if ${podman}/bin/podman secret exists "$1"; then
        ${podman}/bin/podman secret rm "$1" > /dev/null
      fi
      printf '%s' "$val" | ${podman}/bin/podman secret create --driver shell --driver-opts "$driver_opts" "$1" - > /dev/null
    }

    ${lib.concatMapStrings (var: "create ${lib.escapeShellArg (secretName var)} ${var}\n") secretVars}
    touch ${readyFile}
  '';

  # Re-reading secrets must reach the containers: the driver is consulted only
  # when they start. So when this unit runs again while the stack is up (a
  # deploy, or a manual `systemctl restart`), bounce the pod. Otherwise start
  # the containers: one whose start was skipped waiting for the marker
  # (ExecCondition, below) is not retried by systemd, and this brings it back. `--no-block`,
  # so this unit does not wait on the containers' start. The user manager may
  # legitimately be unreachable; failure is ignored (`-` on ExecStartPost).
  bouncePod = pkgs.writeShellScript "${secretsUnit}-bounce-pod" ''
    if ${userSystemctl} is-active --quiet ${name}-ts.service; then
      exec ${userSystemctl} restart ${name}-pod.service
    fi
    exec ${userSystemctl} start --no-block ${name}-ts.service ${name}-app.service
  '';

  # Containers start with the user manager (linger), which can be before the
  # system unit above has created the secrets. Wait for the marker, bounded.
  # The wait is shorter than TimeoutStartSec so the reason is logged by this
  # script instead of systemd reporting a bare timeout.
  #
  # It runs as ExecCondition=, not ExecStartPre=: on timeout the start is
  # skipped, not failed, so `Restart=` does not retry it and the start job
  # completes. Retrying is what hung a switch on 2026-12-01:
  # switch-to-configuration starts changed user units before it starts system
  # units, so a container waiting on a secrets unit the switch had not started
  # yet was restarted forever, and the switch waited on it.
  # (RestartPreventExitStatus= does not help: it ignores ExecStartPre.) The
  # secrets unit starts the containers itself once the marker exists
  # (bouncePod).
  secretsWaitSeconds = 120;
  waitForSecrets = pkgs.writeShellScript "${secretsUnit}-wait" ''
    for _ in $(${pkgs.coreutils}/bin/seq ${toString secretsWaitSeconds}); do
      [ -e ${readyFile} ] && exit 0
      ${pkgs.coreutils}/bin/sleep 1
    done
    echo "ERROR: ${readyFile} not written within ${toString secretsWaitSeconds}s; ${secretsUnit}.service starts this container once it has run" >&2
    exit 1
  '';

  # The sidecar's start script lives in the store and is bind-mounted, so the
  # unit text carries its store path: editing the script restarts the unit.
  # The auth key is read from the environment by name; it is not in this text.
  #
  # The script is PID 1, and the kernel drops any signal PID 1 has no handler
  # for. Without the trap, a stop (`podman restart`, `podman stop`) waited out
  # podman's 10 s grace period and ended in SIGKILL. The trap hands the stop
  # to tailscaled and exits once it has shut down cleanly.
  tsStart = pkgs.writeText "${name}-ts-start.sh" ''
    tailscaled --tun=tailscale0 --state=/var/lib/tailscale/tailscaled.state &
    tsd=$!
    trap 'kill -TERM "$tsd"; wait "$tsd"; exit 0' TERM INT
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
    wait "$tsd"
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
      ExecCondition = [ "${waitForSecrets}" ];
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
        assertion = builtins.all (v: builtins.elem v secretVars) appSecrets;
        message = "quadlet stack ${name}: app.secrets must be a subset of secretVars";
      }
      {
        assertion = !(builtins.elem tsAuthKeyVar appSecrets);
        message = "quadlet stack ${name}: the sidecar auth key ${tsAuthKeyVar} must not reach the app";
      }
      {
        assertion = builtins.all (v: builtins.elem v appSecrets) (builtins.attrNames secretTargets);
        message = "quadlet stack ${name}: app.secretTargets keys must be in app.secrets";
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
            Secret = [ (secretLine tsAuthKeyVar tsAuthKeyVar) ];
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
            Secret = map (v: secretLine v (secretTargets.${v} or v)) appSecrets;
          };
        }
        (builtins.removeAttrs app [
          "secrets"
          "secretTargets"
        ])
      ];
    };

    # A *system* unit run as the rootless user, so the secrets and their backing
    # files are theirs. The BWS token is root-only, so it arrives as a credential,
    # which the system manager (root) reads before dropping to `User=`.
    systemd.services.${secretsUnit} = {
      description = "Resolve ${scope} secrets from BWS into podman secrets (tmpfs shell driver) for the ${name} stack";
      wantedBy = [ "multi-user.target" ];
      # The user's runtime directory (XDG_RUNTIME_DIR) is podman's runroot.
      wants = [
        "network-online.target"
        "user@${toString uid}.service"
      ];
      after = [
        "network-online.target"
        "user@${toString uid}.service"
      ];
      restartTriggers = [ "${../secretspec.toml}" ];
      # A switch restarts this unit in its start phase rather than stopping it
      # up front, and the runtime directory survives the restart. Together they
      # keep the marker and the backing files in place while the switch
      # restarts changed containers, which run before system units are started.
      # The directory is tmpfs, so a reboot still clears it.
      stopIfChanged = false;
      path = [
        pkgs.secretspec
        pkgs.bws
        pkgs.coreutils
      ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        # A boot-time BWS fetch can lose a race with DNS; the containers are
        # waiting on the marker, so retry rather than leave them waiting.
        Restart = "on-failure";
        RestartSec = "30s";
        User = user;
        Environment = [
          "SECRETSPEC_FILE=${cfg.secretspecManifest}"
          "SECRETSPEC_PROVIDER=bws-service"
          "XDG_RUNTIME_DIR=/run/user/${toString uid}"
        ];
        LoadCredential = [ "access_token:${cfg.bwsAccessTokenFile}" ];
        RuntimeDirectory = secretsUnit;
        RuntimeDirectoryMode = "0700";
        RuntimeDirectoryPreserve = true;
        ExecStart = "${pkgs.secretspec}/bin/secretspec run -P production -S ${scope} -- ${createSecrets}";
        ExecStartPost = "-${bouncePod}";
      };
    };
  };
}
