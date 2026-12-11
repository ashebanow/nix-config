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
# which quadlet-nix generates the units for. That account is a *role* account,
# so its uid is pinned in its host file (lumquat and calamansi both pin 1001;
# see the rule in hosts/lumquat/configuration.nix) and it has linger (base.nix).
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
#   network        name a dedicated bridge of this stack's own (BOX-440). The
#                  helper creates it (a system unit, as `podman-network-<name>`
#                  in llm.nix), sets the pod's `Network=`, and makes the pod
#                  wait for it. Without it the pod keeps podman's rootless
#                  default, `pasta` — which *copies* the host's interface and IP
#                  into the pod's netns instead of creating a veth, tying the
#                  pod's uplink to the host's physical link. A host flap then
#                  empties the netns (the 2026-12-11 memory outage, BOX-439).
#                  A bridge gives the pod its own veth, independent of the
#                  host's link state, and its own address instead of sharing
#                  the host's.
#
#                  Deliberately does NOT imply `tsAcceptDns = false`: unlike
#                  bifrost, which must keep podman's resolver for `aardvark`,
#                  a stack on its own bridge can still keep MagicDNS, because
#                  nothing on that bridge needs resolving by name.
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
#   probe          { path; status; } the end-to-end probe (BOX-365): a GET of
#                  https://<tsHostname>.<tailnet><path> must answer `status`.
#                  Required, so a new stack has to say what "reachable" means.
#                  Pick a status only the app produces: the failure this exists
#                  for is serve answering 502 for a backend it cannot reach.
#
# Observability (BOX-365). Every stack also gets, from this one definition:
#
#   quadlet-stack-probe-<name>   a textfile check on this host that runs the
#                                probe every minute through the tailnet, so it
#                                enters through the sidecar's `tailscale serve`
#                                exactly as a client does
#   my.observability.rules.<name>  a generated rule file (container state of
#                                infra/ts/app, probe failure, probe staleness),
#                                appended after the feature's own rule files
#
# The units are in the podman *user* manager, which node_exporter's systemd
# collector cannot see (ADR 0007), so container state comes from the podman
# exporter and reachability from the probe. Runbook:
# docs/runbooks/quadlet-stacks.md.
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
  network ? null,
  podUnitConfig ? { },
  podServiceConfig ? { },
  podRetry ? false,
  tsAcceptDns ? true,
  probe,
  # Image builds the stack needs: { <name> = <buildConfig>; }. They are owned by
  # the same uid as the stack, so the uid is looked up once, here.
  builds ? { },
}:
let
  # The sidecar every stack runs, one pin to bump. A tag, never :latest: the
  # stacks were on :latest, which made a restart a silent upgrade. Started at
  # the v1.98.4 they ran when they migrated; bumped deliberately since.
  tailscaleImage = "docker.io/tailscale/tailscale:v1.106.4";

  cfg = config.my;
  obs = import ./observability.nix { inherit lib; };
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

  # ── Dedicated bridge (BOX-440) ───────────────────────────────────
  #
  # Same shape as `podman-network-llm-internal` (modules/features/llm.nix): a
  # oneshot *system* unit, running as the stack owner, that creates the network.
  # It has to be a system unit rather than a quadlet `.network`: the pod is a
  # user-manager unit and a system unit cannot order against one, so the pod
  # waits for existence instead (see waitForNetwork below).
  #
  # The `exists ||` guard makes re-running free, and `restartTriggers` on the
  # podman package is deliberate: the network was created by the runtime the
  # switch may have just replaced.
  networkUnit = lib.optionalAttrs (network != null) {
    "podman-network-${network}" = {
      description = "Create the ${network} podman network";
      after = [
        "network-online.target"
        "linger-users.service"
      ];
      wants = [ "network-online.target" ];
      wantedBy = [ "multi-user.target" ];
      restartTriggers = [ podman ];
      # `podman` is `config.virtualisation.podman.package`, not `pkgs.podman`:
      # the NixOS podman module wraps podman with /run/wrappers/bin in PATH so
      # rootless podman finds the setuid newuidmap/newgidmap helpers.
      path = [ podman ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = "yes";
        User = user;
        Environment = [ "HOME=/home/${user}" ];
      };
      script = ''
        export XDG_RUNTIME_DIR="/run/user/${toString uid}"
        podman network exists ${network} ||
          podman network create ${network}
      '';
    };
  };

  # The pod cannot order against the system unit that makes its bridge, so it
  # waits (bounded) instead, and the log says why it gave up.
  #
  # It also *creates* the network when missing, rather than only waiting. The
  # system unit is `WantedBy=multi-user.target`, which only starts it at boot:
  # on the first `switch` that adds a network, multi-user.target is already
  # active, so nothing pulls the unit in and a wait-only pre-start spins for its
  # full timeout with both pods stuck in `start-pre` (observed on the first
  # BOX-440 deploy). Creating it here is safe because the guard is idempotent
  # and this runs as the same user the system unit does; the system unit stays
  # as the thing that repairs the network on a podman package bump.
  waitForNetwork = lib.optionalString (network != null) (
    pkgs.writeShellScript "${name}-wait-for-${network}" ''
      for _ in $(${pkgs.coreutils}/bin/seq 120); do
        ${podman}/bin/podman network exists ${network} && exit 0
        ${podman}/bin/podman network create ${network} >/dev/null 2>&1 || true
        ${pkgs.coreutils}/bin/sleep 1
      done
      echo "ERROR: podman network ${network} not present after 120s; check podman-network-${network}.service" >&2
      exit 1
    ''
  );
  # The hosts `bws` talks to: the token exchange, then the secrets API.
  bwsDnsWait = import ./wait-for-dns.nix {
    inherit pkgs;
    hosts = [
      "identity.bitwarden.com"
      "vault.bitwarden.com"
    ];
  };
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

  # ── Observability (BOX-365) ─────────────────────────────────────────
  #
  # Both halves are generated here because this is the one place that knows a
  # stack's container names and its tailnet URL; three hand-copied rule files
  # (the BOX-362/363/364 stopgaps) had already drifted in what they covered.

  # The series' `instance`: the agent relabels every job to the host's name.
  instance = cfg.hostName;

  # Every container the pod needs. The infra container is podman's own,
  # named `<pod>-infra`; it holds the netns, so if it is gone the pod is
  # gone, and it is the one container no unit of ours restarts.
  containers = map (c: "${name}-${c}") [
    "infra"
    "ts"
    "app"
  ];

  probeName = "quadlet-stack-probe-${name}";
  probeUrl = "https://${tsHostname}.${cfg.observabilityTailnetDomain}${probe.path}";

  # The probe, run on this host through the tailnet. From lumquat that is not a
  # shortcut: the host's own tailscaled carries the request to the sidecar node
  # (a different tailnet node, DERP-relayed when they cannot hole-punch), whose
  # `tailscale serve` proxies it to the app inside the pod. So it fails exactly
  # when a client would: serve up but the app in another netns (the
  # 2026-11-30 outage, a 502), the sidecar off the tailnet (no answer), or the
  # app down (502). It also fails when the *host's* tailscale is down; the
  # alert text says to check that first.
  #
  # curl prints `%{http_code} %{time_total}` even when the request fails, with
  # 000 for "no HTTP response", so one call yields both numbers. Exit status is
  # ignored on purpose: the result is the metric, and a failed probe must not
  # also fail the unit (SystemdUnitFailed would then double every alert). An
  # unparsable value becomes 0 rather than an invalid exposition line.
  probeCheck = {
    inherit user;
    interval = "1m";
    script = obs.textfileScript probeName ''
      url=${lib.escapeShellArg probeUrl}
      expected=${toString probe.status}
      out=$(${pkgs.curl}/bin/curl --silent --output /dev/null --connect-timeout 5 --max-time 10 \
        --write-out '%{http_code} %{time_total}' "$url" 2>/dev/null) || true
      status="" seconds=""
      read -r status seconds <<< "$out" || true
      case "$status" in "" | *[!0-9]*) status=0 ;; esac
      case "$seconds" in "" | *[!0-9.]*) seconds=0 ;; esac
      status=$((10#$status))
      success=0
      if [ "$status" = "$expected" ]; then success=1; fi
      {
        echo '# HELP quadlet_stack_probe_success 1 when the stack URL answered with its expected status through the sidecar.'
        echo '# TYPE quadlet_stack_probe_success gauge'
        echo 'quadlet_stack_probe_success{stack="${name}",url="${probeUrl}"}' "$success"
        echo '# HELP quadlet_stack_probe_duration_seconds Time the probe request took, including a timeout.'
        echo '# TYPE quadlet_stack_probe_duration_seconds gauge'
        echo 'quadlet_stack_probe_duration_seconds{stack="${name}",url="${probeUrl}"}' "$seconds"
        echo '# HELP quadlet_stack_probe_http_status HTTP status the probe got (0 = no response).'
        echo '# TYPE quadlet_stack_probe_http_status gauge'
        echo 'quadlet_stack_probe_http_status{stack="${name}",url="${probeUrl}"}' "$status"
        echo '# HELP quadlet_stack_probe_last_run_timestamp_seconds Unix time the probe last ran, whatever its result.'
        echo '# TYPE quadlet_stack_probe_last_run_timestamp_seconds gauge'
        echo 'quadlet_stack_probe_last_run_timestamp_seconds{stack="${name}",url="${probeUrl}"}' "$(date +%s)"
      } | emit_textfile
    '';
  };

  # ── Uplink check (BOX-439) ──────────────────────────────────────────
  #
  # The 2026-12-11 outage: the pod's netns lost its uplink (`eno1` for a
  # `pasta` pod, a veth for a bridge one) when the host's link flapped, and
  # because the infra container kept running podman never put it back. The
  # netns was left with only `lo` and `tailscale0`, so tailscaled correctly
  # paused itself — and every BOX-365 alert stayed quiet, because all three
  # containers were `active (running)` the whole time. The break is one layer
  # below what those alerts observe.
  #
  # Nothing written for that layer existed, and restarting `<stack>-ts` cannot
  # repair it (the namespace is the pod's, not the sidecar's): it just moves
  # the failure to "cannot resolve DNS". Only a pod restart recreates the
  # netns. So this check asks the one question those alerts cannot — does the
  # pod's namespace still have a route off the machine? — and reports it as
  # `<prefix>_uplink` so an alert can fire on it directly.
  #
  # `podman exec <stack>-ts ip -o addr` rather than `nsenter`: the sidecar
  # image has `ip`, and `podman exec` works as the owning user, so this needs
  # no root and no `unreadableAs` escape hatch. The sidecar shares the pod's
  # netns, so its interfaces are the pod's. Reported for the *sidecar* rather
  # than the infra container because the sidecar is the one with `ip`.
  #
  # "Has an uplink" means an interface that is not loopback, not tailscale0 and
  # carries an address. Both pod network modes satisfy it (pasta copies
  # `eno1`; bridge gives `eth0`), and the broken state — only `lo` and
  # `tailscale0` — does not.
  uplinkName = "quadlet-stack-uplink-${name}";
  uplinkCheck = {
    inherit user;
    interval = "1m";
    # `podman exec` is how the check reaches the pod's netns unprivileged.
    path = [ pkgs.podman ];
    script = obs.textfileScript uplinkName ''
      # A container that is not running cannot report interfaces; that is
      # QuadletStackContainerNotRunning's job, so report "no result" here
      # rather than a second, misleading 0.
      if out=$(podman exec ${name}-ts ip -o addr 2>/dev/null); then
        uplink=0
        while read -r line; do
          case "$line" in
            *" lo "* | *" tailscale0 "*) continue ;;
          esac
          # Only a line that parses as `<idx>: <dev> inet <addr>/<len>` counts;
          # a device line with no inet is not an uplink.
          case "$line" in
            *" inet "* | *" inet6 "*) uplink=1 ;;
          esac
        done <<< "$out"
        {
          echo '# HELP quadlet_stack_uplink 1 when the pod netns still has an interface other than lo and tailscale0.'
          echo '# TYPE quadlet_stack_uplink gauge'
          echo 'quadlet_stack_uplink{stack="${name}"}' "$uplink"
          echo '# HELP quadlet_stack_uplink_last_run_timestamp_seconds Unix time the uplink check last ran, whatever its result.'
          echo '# TYPE quadlet_stack_uplink_last_run_timestamp_seconds gauge'
          echo 'quadlet_stack_uplink_last_run_timestamp_seconds{stack="${name}"}' "$(date +%s)"
        } | emit_textfile
      fi
    '';
  };

  runbook =
    alert:
    "https://github.com/ashebanow/nix-config/blob/main/docs/runbooks/quadlet-stacks.md#${lib.toLower alert}";
  podmanState = extra: ''podman_container_state{job="podman",instance="${instance}"${extra}}'';
  # Textfile metrics arrive through node_exporter, so job="node".
  probeSeries = metric: ''${metric}{job="node",instance="${instance}",stack="${name}"}'';
  alertRule =
    {
      alert,
      expr,
      for,
      severity,
      summary,
      description,
    }:
    {
      inherit alert expr;
      "for" = for;
      labels = {
        inherit severity;
        stack = name;
      };
      annotations = {
        inherit summary description;
        runbook_url = runbook alert;
      };
    };

  # Native vmalert YAML, written as JSON (a YAML subset) so it is generated
  # from data rather than templated text. Each alert's name is shared by every
  # stack; the `stack` label tells them apart. Each expression is scoped to this
  # stack, so three groups never alert twice for one container.
  rulesFile = builtins.toFile "quadlet-stack-${name}.rules.yaml" (
    builtins.toJSON {
      groups = [
        {
          name = "quadlet-stack-${name}";
          interval = "1m";
          rules = [
            # Exists but not running (state 2 is running; the encoding is in
            # llm.rules.yaml). No series when all are running. 5 minutes rides
            # out a restart (RestartSec, tailscale up) and bifrost-vacuum's
            # seconds-long stop of bifrost-app.
            (alertRule {
              alert = "QuadletStackContainerNotRunning";
              expr = "max by (instance, name) (${podmanState '',name=~"${lib.concatStringsSep "|" containers}"''}) != 2";
              for = "5m";
              severity = "warning";
              summary = "{{ $labels.name }} on {{ $labels.instance }} is not running";
              description = "Container {{ $labels.name }} of the ${name} pod has not been running for 5 minutes. Its unit is in podman's user manager: `systemctl --user -M podman@ status {{ $labels.name }}` and `journalctl --user -M podman@ -u {{ $labels.name }}` on {{ $labels.instance }} (the infra container belongs to ${name}-pod.service).";
            })
            # Does not exist at all. One absent() per container names the
            # missing one; a `count < N` returns nothing, and so never fires,
            # when every container is gone. Silenced while the exporter itself
            # is down (up == 0): that is its own alert, not nine of these.
            (alertRule {
              alert = "QuadletStackContainerMissing";
              expr = "(${
                lib.concatMapStringsSep " or " (c: "absent(${podmanState '',name="${c}"''})") containers
              }) unless on(instance) (up{job=\"podman\",instance=\"${instance}\"} == 0)";
              for = "5m";
              severity = "warning";
              summary = "{{ $labels.name }} does not exist on {{ $labels.instance }}";
              description = "The podman exporter has reported no container {{ $labels.name }} for 5 minutes, so the ${name} pod is incomplete. Its units may have failed to start: `systemctl --user -M podman@ status ${name}-pod ${name}-ts ${name}-app` on {{ $labels.instance }}.";
            })
            # The end-to-end probe failed. Critical: this is the outage itself,
            # whatever the containers look like. `for: 2m` needs two failed
            # probes (one a minute), so a single restart blip does not page.
            (alertRule {
              alert = "QuadletStackUnreachable";
              expr = "${probeSeries "quadlet_stack_probe_success"} == 0";
              for = "2m";
              severity = "critical";
              summary = "${probeUrl} is unreachable from {{ $labels.instance }}";
              description = "The ${name} stack's tailnet URL has not answered HTTP ${toString probe.status} for 2 minutes (last status {{ with printf \"quadlet_stack_probe_http_status{instance=%q,stack=%q}\" $labels.instance \"${name}\" | query }}{{ . | first | value }}{{ end }}; 0 is no response, 502 is serve with no backend). Check the host's own `tailscale status` first, then `podman ps --pod` and `podman exec ${name}-ts tailscale serve status` as podman on {{ $labels.instance }}.";
            })
            # The probe stopped producing data, so Unreachable cannot fire.
            # A missing series (never ran, or the file is gone) counts too.
            (alertRule {
              alert = "QuadletStackProbeStale";
              # `max by` reduces the old-timestamp branch to the labels absent()
              # yields, so a probe going from old to missing stays one alert.
              expr = "(max by (job, instance, stack) (time() - ${probeSeries "quadlet_stack_probe_last_run_timestamp_seconds"}) > 300) or absent(${probeSeries "quadlet_stack_probe_last_run_timestamp_seconds"})";
              for = "10m";
              severity = "warning";
              summary = "the ${name} stack probe on {{ $labels.instance }} has not run for 5+ minutes";
              description = "textfile-check-${probeName} has not published a result recently, so QuadletStackUnreachable for ${name} is blind. `systemctl status textfile-check-${probeName}.timer textfile-check-${probeName}.service` on {{ $labels.instance }}.";
            })
            # The pod's namespace lost its uplink (BOX-439). Warning, not
            # critical: the stack is unreachable, but QuadletStackUnreachable
            # already pages for that, and this one exists to say *why* — the
            # runbook's first step for a status-0 probe sends you at the
            # sidecar's tailnet membership, which is where the symptom shows
            # and never the cause. 2m so a pod restart (which drops this
            # interface briefly) does not fire it.
            (alertRule {
              alert = "QuadletStackUplinkLost";
              expr = "${probeSeries "quadlet_stack_uplink"} == 0";
              for = "2m";
              severity = "warning";
              summary = "the ${name} pod on {{ $labels.instance }} has no uplink in its netns";
              description = "The ${name} pod's network namespace has no interface other than `lo` and `tailscale0`, so nothing inside it can reach the network. Its tailscaled will have paused itself (\"all links down\") and every probe will time out. Restarting ${name}-ts does NOT fix this — the namespace belongs to the pod. Run `systemctl --user -M podman@ restart ${name}-pod` on {{ $labels.instance }} (this briefly drops ${name}-app), then check `podman exec ${name}-ts ip -o addr` for the uplink's return.";
            })
          ];
        }
      ];
    }
  );
in
{
  # `uid` and `userSystemctl` are for callers that need to address the same
  # user manager; `config` is the fragment to merge.
  inherit uid userSystemctl;
  config = lib.mkMerge [
    {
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

      # After the feature's own files, so a hand-written `<name>.rules.yaml`
      # keeps index 0 (`lumquat-bifrost.0.yaml` is bifrost's log-growth rules).
      my.observability.rules.${name}.files = lib.mkAfter [ rulesFile ];
      my.observability.textfileChecks.${probeName} = probeCheck;
      my.observability.textfileChecks.${uplinkName} = uplinkCheck;

      # The stack's own bridge, when it asked for one (BOX-440).
      virtualisation.quadlet = {
        enable = true;

        pods.${name} = {
          inherit uid;
          podConfig = {
            PodName = name;
          }
          // lib.optionalAttrs (network != null) { Network = network; }
          // podConfig;
          # A pod on a network that may be late (a bridge made by a system unit
          # that a switch can race) retries rather than landing in `failed`.
          unitConfig = lib.optionalAttrs (podRetry || network != null) noStartLimit // podUnitConfig;
          serviceConfig =
            lib.optionalAttrs (podRetry || network != null) {
              Restart = "on-failure";
              RestartSec = "10s";
            }
            // lib.optionalAttrs (network != null) {
              ExecStartPre = [ waitForNetwork ];
              TimeoutStartSec = 180;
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
          # A switch that restarts the network stack races this unit's restart;
          # the retry above recovers, but too late for switch-to-configuration,
          # which reports the failed job (lib/wait-for-dns.nix).
          ExecStartPre = "${bwsDnsWait}";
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
    }
    # Its own list element, so `systemd.services` here and the secrets unit
    # above merge as two module definitions instead of contending.
    (lib.mkIf (network != null) { systemd.services = networkUnit; })
  ];
}
