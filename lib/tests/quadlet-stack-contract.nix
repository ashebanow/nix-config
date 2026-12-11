# Contract test for the Tailscale-sidecar quadlet stacks (BOX-361; the memory
# stack is the pilot, BOX-362). The design is in docs/adr/0007.
#
# Run: nix eval --impure --file lib/tests/quadlet-stack-contract.nix --json
#
# A plain eval, in the style of observability-contract.nix: the interesting
# properties of a quadlet unit are in its rendered text, and the text is a pure
# function of the configuration, so there is nothing to boot. What this cannot
# see is runtime behaviour (that `podman restart` keeps the netns); that is
# checked by hand on the host, per the ADR's acceptance steps.
#
# `nix eval` exits 0 whatever the JSON says, so `assertions` is the gate: every
# broken assertion is thrown together, so one failing eval lists everything
# that broke. Each entry is `{ ok; msg }`.
#
# The stacks are looked up by name, so BOX-363 / BOX-364 add bifrost and
# openwebui to `stacks` below rather than writing a new test.
let
  flake = builtins.getFlake (toString ../../.);
  host = flake.nixosConfigurations.lumquat;
  cfg = host.config;
  lib = host.pkgs.lib;
  q = cfg.virtualisation.quadlet;

  has = needle: hay: lib.hasInfix needle hay;
  lines = text: lib.splitString "\n" text;
  hasLine = line: text: builtins.elem line (lines text);

  # secretspec.toml uses TOML 1.1 inline tables that builtins.fromTOML rejects,
  # so a variable's `required` flag is read from its declaration line. The
  # production profile declares each variable first.
  secretspecLines = lines (builtins.readFile ../../secretspec.toml);
  isRequired =
    v: has "required = true" (lib.findFirst (l: lib.hasPrefix "${v} = {" l) "" secretspecLines);

  # name: the stack (pod) name; secrets: every variable of its secretspec
  # scope, which must never appear as `NAME=value` in anything Nix renders.
  stacks = [
    {
      name = "memory";
      tsKey = "MEMORY_TS_AUTHKEY";
      # Its own bridge (BOX-440), so the pod waits on a network a system unit
      # makes and a failed start retries.
      network = "memory-internal";
      secrets = [
        "MEMORY_TS_AUTHKEY"
        "MNEMOSYNE_MCP_TOKEN"
      ];
    }
    {
      name = "bifrost";
      tsKey = "BIFROST_TS_AUTHKEY";
      # Its pod waits for the llm-internal bridge, so a failed start retries.
      podRetry = true;
      secrets = [
        "BIFROST_TS_AUTHKEY"
        "DEEPSEEK_API_KEY"
        "ANTHROPIC_API_KEY"
        "GEMINI_API_KEY"
        "SUBQ_API_KEY"
        "VK_PI"
        "VK_HERMES"
        "VK_ZED"
        "VK_ZED_DELTA"
        "VK_RAYCAST"
        "VK_OPENWEBUI"
        "VK_GATE"
        "BIFROST_ADMIN_PASSWORD"
      ];
    }
    {
      name = "openwebui";
      tsKey = "OPENWEBUI_TS_AUTHKEY";
      # Its own bridge (BOX-440).
      network = "openwebui-internal";
      secrets = [
        "OPENWEBUI_TS_AUTHKEY"
        "VK_OPENWEBUI"
        "WEBUI_SECRET_KEY"
      ];
      # VK_OPENWEBUI reaches the app under the name Open WebUI reads.
      target.VK_OPENWEBUI = "OPENAI_API_KEY";
    }
  ];

  stackAssertions =
    s:
    let
      pod = q.pods.${s.name};
      ts = q.containers."${s.name}-ts";
      app = q.containers."${s.name}-app";
      secretsUnit = cfg.systemd.services."${s.name}-secrets";
      dir = "/run/${s.name}-secrets";
      ready = "${dir}/ready";
      # The secrets unit runs `secretspec run ... -- <script>`; the script is the
      # last word, a store path whose text is what must hold the invariants.
      createScript = lib.last (lib.splitString " " secretsUnit.serviceConfig.ExecStart);
      createText = builtins.readFile createScript;
      createLines = lines createText;
      waitText = builtins.readFile (
        lib.removePrefix "ExecCondition=" (lib.findFirst (l: has "-secrets-wait" l) "" (lines ts.text))
      );
      secretName = v: "${s.name}-${v}";
      targetOf = v: s.target.${v} or v;
      secretLine = v: "Secret=${secretName v},type=env,target=${targetOf v}";
      appVars = lib.remove s.tsKey s.secrets;
      secretLines = text: builtins.filter (l: lib.hasPrefix "Secret=" l) (lines text);
      sorted = lib.sort (a: b: a < b);
      # The one line that hands a value to podman: printf into `secret create`.
      pipeline = builtins.filter (l: has "secret create" l) createLines;
      unitTexts = [
        pod.text
        ts.text
        app.text
      ];
      mustHave = ok: msg: { inherit ok msg; };
    in
    [
      (mustHave (
        pod.owner != "system"
      ) "${s.name}: pod must be rootless (a user-manager unit), owner=${pod.owner}")
      (mustHave (
        ts.owner == pod.owner && app.owner == pod.owner
      ) "${s.name}: sidecar and app must share the pod's owner")
      # The netns lives in the pod's infra container, so a restart of either
      # container (systemctl OR a bare `podman restart`) cannot orphan the other.
      (mustHave (hasLine "Pod=${pod.ref}" ts.text) "${s.name}-ts must be in pod ${pod.ref}")
      (mustHave (hasLine "Pod=${pod.ref}" app.text) "${s.name}-app must be in pod ${pod.ref}")
      (mustHave (
        !(has "Network=container:" app.text) && !(has "Network=${s.name}-ts" app.text)
      ) "${s.name}-app must not join the sidecar's netns directly")
      (mustHave (
        hasLine "ContainerName=${s.name}-ts" ts.text && hasLine "ContainerName=${s.name}-app" app.text
      ) "container names must stay ${s.name}-ts / ${s.name}-app (podman exporter labels, alerts)")
      (mustHave (hasLine "PodName=${s.name}" pod.text) "pod name must be ${s.name}")
      # Secrets are podman secrets (shell driver, backed by tmpfs): the container
      # gets each one as `Secret=<name>,type=env,target=VAR`, so no value is in
      # the unit text, in `podman inspect` or in podman's db (docs/adr/0007).
      (mustHave (lib.hasPrefix "/run/" dir) "secret backing files must live on tmpfs")
      (mustHave (
        !(has "EnvironmentFile=" ts.text) && !(has "EnvironmentFile=" app.text)
      ) "containers must not read secrets through an EnvironmentFile")
      (mustHave (
        secretLines ts.text == [ (secretLine s.tsKey) ]
      ) "${s.name}-ts must receive exactly its auth key as a podman secret")
      (mustHave (
        sorted (secretLines app.text) == sorted (map secretLine appVars)
      ) "${s.name}-app must receive every non-sidecar secret, and only those, as podman secrets")
      (mustHave (!(has (secretName s.tsKey) app.text)) "the sidecar auth key must not reach the app")
      # No secret travels as a plain Environment= (by name or by value): both
      # would put it in `podman inspect`.
      (mustHave (
        !(builtins.any
          (
            t:
            builtins.any (
              v:
              builtins.any (n: hasLine "Environment=${n}" t || has "Environment=\"${n}=" t) [
                v
                (targetOf v)
              ]
            ) s.secrets
          )
          [
            ts.text
            app.text
          ]
        )
      ) "a secret must not be passed as Environment=")
      (mustHave (
        secretsUnit.serviceConfig.RuntimeDirectory == "${s.name}-secrets"
        && secretsUnit.serviceConfig.RuntimeDirectoryMode == "0700"
      ) "secrets dir must be a 0700 RuntimeDirectory")
      (mustHave (builtins.elem "access_token:${cfg.my.bwsAccessTokenFile}" secretsUnit.serviceConfig.LoadCredential) "secrets unit must receive the BWS token as a credential")
      (mustHave (
        !(builtins.any (t: builtins.any (v: has "${v}=" t) s.secrets) unitTexts)
      ) "a secret variable is assigned a value in quadlet unit text")
      (mustHave (
        !(builtins.any (t: has "tskey-" t) unitTexts)
      ) "an auth key literal appears in quadlet unit text")
      # The creation script: shell driver over tmpfs, `rm -f` as the delete
      # (a secret whose file vanished at reboot must still be replaceable), a
      # store that sets its own umask, one secret per variable, marker last.
      (mustHave
        (has "secret create" createText && has "--driver shell" createText && has "secret rm" createText)
        "${s.name}-secrets must create podman secrets with the shell driver, removing any previous one first"
      )
      (mustHave (has "delete=$coreutils/rm -f " createText) "the shell driver's delete must be `rm -f`")
      (mustHave (
        has "list=" createText && has "lookup=" createText && has "store=" createText
      ) "the shell driver needs list, lookup and store commands")
      (mustHave (has "store=umask 077 && " createText) "the driver's store command must set its own umask (the script's does not reach it)")
      (mustHave (has "${dir}/data" createText) "the driver must be backed by ${dir}/data")
      (mustHave (builtins.all (
        v: builtins.elem "create ${secretName v} ${v}" createLines
      ) s.secrets) "${s.name}-secrets must create `${s.name}-<VAR>` for every variable")
      # Values reach podman on stdin only: exactly one line runs `secret create`,
      # it is `printf '%s' "$val" | podman secret create ... "$1" -`, and its
      # arguments never expand a value.
      (mustHave
        (
          builtins.length pipeline == 1
          &&
            builtins.match "[ ]*printf '%s' \"\\$val\" \\| /nix/store/[^ ]+/bin/podman secret create --driver shell --driver-opts \"\\$driver_opts\" \"\\$1\" - > /dev/null" (
              builtins.head pipeline
            ) != null
        )
        "values must reach `podman secret create` on stdin: printf '%s' \"$val\" | podman secret create ... \"$1\" -"
      )
      (mustHave (
        builtins.length (builtins.filter (l: has "printf" l) createLines) == 1
        && !(builtins.any (l: has "echo" l || has "set -x" l || has "set -o xtrace" l) createLines)
      ) "the create script must not echo, trace or printf a value anywhere else")
      (mustHave (
        !(has "--secret" createText)
        && !(builtins.any (l: has "podman" l && has "$val" l && !(has "printf" l)) createLines)
      ) "a secret value must never be a podman argument")
      (mustHave (
        !(builtins.any (t: has "tskey-" t) [ createText ])
      ) "an auth key literal appears in the secrets script")
      (mustHave (
        let
          afterLastCreate = lib.last (lib.splitString "\ncreate " createText);
        in
        has "touch ${ready}" afterLastCreate
      ) "the readiness marker must be written after the last secret is created")
      (mustHave (
        has ready waitText && !(has "/env" waitText)
      ) "containers must wait for the readiness marker ${ready}")
      # Podman refuses an empty secret and a container whose Secret= is missing
      # does not start, so every variable must be required: a missing one then
      # fails the secrets unit by name instead of reaching a container as junk.
      (mustHave (builtins.all isRequired s.secrets) "every ${s.name} secret must be `required = true` in secretspec.toml")
      (mustHave (
        !(has "unset" createText) && has ":?$2 is not set" createText
      ) "${s.name}-secrets must fail on an unset variable, not substitute a placeholder")
      # Restart semantics: bare `podman restart` makes systemd see the main
      # process exit, and on-failure would not bring it back.
      (mustHave (
        hasLine "Restart=always" ts.text && hasLine "Restart=always" app.text
      ) "containers must be Restart=always")
      # The sidecar's start script is PID 1: without a TERM trap a stop waits
      # out podman's grace period and ends in SIGKILL.
      (mustHave (
        let
          script = builtins.readFile (
            lib.removeSuffix ":/ts-start.sh:ro" (
              lib.removePrefix "Volume=" (lib.findFirst (l: has ":/ts-start.sh:ro" l) "" (lines ts.text))
            )
          );
        in
        has "trap 'kill -TERM \"$tsd\"" script && has "wait \"$tsd\"" script
      ) "${s.name}-ts start script must forward SIGTERM to tailscaled")
      # The wait for the secrets file is bounded and shorter than the start
      # timeout. It is an ExecCondition, so a timeout skips the start instead of
      # failing it: a failed ExecStartPre is retried by Restart=always forever,
      # which hung a switch on 2026-12-01 (ADR 0007).
      (mustHave (builtins.all
        (t: builtins.any (l: lib.hasPrefix "ExecCondition=" l && has "-secrets-wait" l) (lines t))
        [
          ts.text
          app.text
        ]
      ) "both containers must wait for the secrets in ExecCondition=")
      (mustHave (
        !(builtins.any (l: lib.hasPrefix "ExecStartPre=" l && has "-secrets-wait" l) (
          lines (ts.text + app.text)
        ))
      ) "the secrets wait must not be an ExecStartPre= (Restart= retries it forever)")
      # A switch must neither stop the secrets unit up front nor wipe its
      # directory: containers restarted by the switch need the marker.
      (mustHave (!(secretsUnit.stopIfChanged or true)) "${s.name}-secrets must set stopIfChanged = false")
      (mustHave (
        secretsUnit.serviceConfig.RuntimeDirectoryPreserve or false == true
      ) "${s.name}-secrets must preserve its runtime directory across restarts")
      # The secrets unit starts a stack whose start was skipped.
      (mustHave (
        let
          post = secretsUnit.serviceConfig.ExecStartPost;
          bounce = builtins.readFile (lib.removePrefix "-" (toString post));
        in
        has "start --no-block ${s.name}-ts.service ${s.name}-app.service" bounce
      ) "${s.name}-secrets must start the containers once the secrets exist")
      (mustHave (
        hasLine "TimeoutStartSec=300" ts.text && hasLine "TimeoutStartSec=300" app.text
      ) "containers must set an explicit TimeoutStartSec above the 120s secrets wait")
      (mustHave (hasLine "StartLimitIntervalSec=0" ts.text) "a stack waiting on late secrets must keep retrying, not hit the start limit")
      # Pod retry is opt-in: a pod that waits on something retries (no
      # start-limit window, 10 s) — either because the stack asked (`podRetry`)
      # or because it is on its own bridge, which a system unit creates and a
      # switch can race (BOX-440). The others keep quadlet-nix's own pod
      # defaults (RestartSec=5, a 600 s start-limit window), unchanged.
      (mustHave
        (
          if (s.podRetry or false) || (s.network or null) != null then
            hasLine "RestartSec=10s" pod.text && hasLine "StartLimitIntervalSec=0" pod.text
          else
            hasLine "RestartSec=5" pod.text && hasLine "StartLimitIntervalSec=600" pod.text
        )
        "${s.name}: the pod's retry policy must be ${
          if (s.podRetry or false) || (s.network or null) != null then
            "the opt-in one"
          else
            "quadlet-nix's default"
        }"
      )
      (mustHave (!(has ":latest" ts.text)) "the sidecar image must be pinned, not :latest")
      # The dedicated bridge (BOX-440). Off pasta, the pod has its own veth
      # instead of a copy of the host's interface, so a host link flap cannot
      # empty its netns.
      (mustHave (
        if (s.network or null) == null then
          !(hasLine "Network=" pod.text)
        else
          hasLine "Network=${s.network}" pod.text
      ) "${s.name}: the pod must join its own bridge ${toString (s.network or "<unset>")}")
      (mustHave (
        if (s.network or null) == null then
          true
        else
          let
            netUnit = cfg.systemd.services."podman-network-${s.network}" or null;
          in
          netUnit != null
          && has "podman network create ${s.network}" netUnit.script
          && netUnit.serviceConfig.User == "podman"
      ) "${s.name}: a pod on its own bridge must come with a system unit that creates it as the stack owner")
      (mustHave (
        if (s.network or null) == null then
          true
        else
          has "ExecStartPre=" pod.text
          && has "wait-for-${s.network}" pod.text
      ) "${s.name}: the pod must wait, bounded, for its bridge before starting")
      # One pin in the helper serves every stack.
      (mustHave (hasLine "Image=docker.io/tailscale/tailscale:v1.106.4" ts.text) "${s.name}-ts must run the shared tailscale:v1.106.4 pin")
      # The old compose unit and its symlinks are gone.
      (mustHave (
        !(cfg.systemd.services ? "${s.name}-compose")
      ) "${s.name}-compose.service must be removed")
      (mustHave (
        !(builtins.any (r: has "/etc/${s.name}/" r) cfg.systemd.tmpfiles.rules)
      ) "/etc/${s.name} tmpfiles symlinks must be removed")
      # Nothing still orders against the deleted unit.
      (mustHave (
        !(builtins.any (
          u:
          builtins.elem "${s.name}-compose.service" (
            (cfg.systemd.services.${u}.after or [ ]) ++ (cfg.systemd.services.${u}.requires or [ ])
          )
        ) (builtins.attrNames cfg.systemd.services))
      ) "a unit still orders after ${s.name}-compose.service")
    ];

  memoryExtra =
    let
      ts = q.containers.memory-ts;
      app = q.containers.memory-app;
      build = q.builds.mnemosyne;
      dockerfile = ../../containers/mnemosyne/Dockerfile;
      hash = builtins.substring 0 12 (builtins.hashFile "sha256" dockerfile);
      # `has` cannot take a string that carries store-path context.
      imageDir = builtins.unsafeDiscardStringContext "${../../containers/mnemosyne}";
      mustHave = ok: msg: { inherit ok msg; };
    in
    [
      # The health check waits (bounded) for the stack, in the user manager.
      (mustHave (
        let
          pre = cfg.systemd.services.memory-health-check.serviceConfig.ExecStartPre or null;
        in
        pre != null && has "memory-wait-for-stack" (toString pre)
      ) "memory-health-check must have the bounded wait-for-stack ExecStartPre")
      (mustHave (
        let
          waitText = builtins.readFile (
            toString cfg.systemd.services.memory-health-check.serviceConfig.ExecStartPre
          );
        in
        has "memory-user-systemctl" waitText && !(has "XDG_RUNTIME_DIR" waitText)
      ) "the health check's wait must use the stack's user-systemctl helper, not its own XDG_RUNTIME_DIR")
      (mustHave (
        build.owner == q.pods.memory.owner
      ) "the build unit must belong to the stack's user manager")
      # The tailnet identity lives in the existing named volume.
      (mustHave (has "Volume=memory_ts-state:/var/lib/tailscale" ts.text) "memory-ts must reuse the memory_ts-state volume")
      (mustHave (has "Volume=/var/lib/mnemosyne:/data" app.text) "memory-app must keep the /var/lib/mnemosyne bind mount")
      (mustHave (hasLine "Exec=/bin/sh /ts-start.sh" ts.text) "memory-ts must run the mounted start script")
      # A Dockerfile change changes the tag, which changes the app's unit text,
      # which restarts it; the .build unit rebuilds on its own restart.
      (mustHave (has "File=${imageDir}/Dockerfile" build.text) "the build unit must build the repo Dockerfile")
      (mustHave (has ":${hash}" build.text) "the image tag must carry the Dockerfile hash")
      (mustHave (has "Image=${build.ref}" app.text) "memory-app must reference the build unit")
    ];

  bifrostExtra =
    let
      pod = q.pods.bifrost;
      ts = q.containers.bifrost-ts;
      app = q.containers.bifrost-app;
      vacuum = cfg.systemd.services.bifrost-vacuum;
      # The sidecar's start script is a store path in the unit text (Volume=).
      tsStart = builtins.readFile (
        lib.removeSuffix ":/ts-start.sh:ro" (
          lib.removePrefix "Volume=" (lib.findFirst (l: has ":/ts-start.sh:ro" l) "" (lines ts.text))
        )
      );
      vacuumScript = builtins.readFile (
        builtins.head (lib.splitString " " (toString vacuum.serviceConfig.ExecStart))
      );
      # The helper the vacuum calls: found by its name among the script's words.
      userSystemctl = lib.findFirst (lib.hasSuffix "-bifrost-user-systemctl") null (
        builtins.filter builtins.isString (builtins.split "[[:space:]'\"]+" vacuumScript)
      );
      userSystemctlText = if userSystemctl == null then "" else builtins.readFile userSystemctl;
      owner = cfg.my.baseUsername;
      ownerUid = toString cfg.users.users.${owner}.uid;
      # `has` cannot take a string that carries store-path context.
      configJson = builtins.unsafeDiscardStringContext "${../../compose/llm/bifrost-config.json}";
      mustHave = ok: msg: { inherit ok msg; };
    in
    [
      # BOX-140: the netns belongs to the pod now, so the bridge attaches to the
      # POD; a sidecar-level Network= would be rejected for a pod member.
      (mustHave (hasLine "Network=llm-internal" pod.text) "the bifrost pod must join the llm-internal bridge")
      # The bridge is created by a system unit the user manager cannot order
      # against, so the pod waits (bounded) for it and keeps retrying.
      (mustHave (has "bifrost-wait-for-llm-internal" pod.text) "the bifrost pod must wait for the llm-internal network")
      (mustHave (hasLine "StartLimitIntervalSec=0" pod.text) "the bifrost pod must keep retrying, not hit the start limit")
      (mustHave (
        hasLine "Restart=on-failure" pod.text && hasLine "RestartSec=10s" pod.text
      ) "the bifrost pod must retry a failed start")
      (mustHave (
        !(has "Network=" ts.text)
      ) "bifrost-ts must not set Network= (a pod member shares the pod's)")
      # The sidecar must not let MagicDNS replace podman's resolver (aardvark
      # resolves qwen-35b-a3b on llm-internal), and must serve the gateway port.
      (mustHave (has "--accept-dns=false" tsStart) "bifrost-ts must run tailscale up with --accept-dns=false")
      (mustHave (has "--hostname=ai " tsStart) "bifrost-ts must keep the `ai` tailnet hostname")
      (mustHave (has "tailscale serve --bg http://localhost:8080" tsStart) "bifrost-ts must serve the gateway on localhost:8080")
      (mustHave (has "Volume=bifrost_ts-state:/var/lib/tailscale" ts.text) "bifrost-ts must reuse the bifrost_ts-state volume")
      (mustHave (hasLine "Image=docker.io/maximhq/bifrost:v2.8.0" app.text) "bifrost-app image pinned to v2.8.0")
      (mustHave (has "Volume=bifrost_bifrost-data:/app/data" app.text) "bifrost-app must reuse the bifrost_bifrost-data volume")
      # config.json's store path is in the unit text, so a config change
      # restarts the app (replaces the compose unit's restartTriggers).
      (mustHave (has "Volume=${configJson}:/app/data/config.json:ro" app.text) "config.json must be mounted read-only from the store")
      (mustHave (hasLine "Environment=\"APP_HOST=127.0.0.1\"" app.text) "bifrost-app must bind loopback only")
      (mustHave (hasLine "Environment=\"APP_PORT=8080\"" app.text) "bifrost-app must listen on 8080")
      # Maintenance: stops/starts the app through the user manager, never the
      # deleted compose unit, and still restores ownership.
      (mustHave (
        !(has "bifrost-compose" vacuumScript)
      ) "bifrost-vacuum must not reference bifrost-compose")
      (mustHave (
        userSystemctl != null && has "bifrost-app.service" vacuumScript
      ) "bifrost-vacuum must control bifrost-app through the stack's user-systemctl helper")
      (mustHave (
        !(has "bifrost-ts.service" vacuumScript)
      ) "bifrost-vacuum must leave the sidecar running")
      # The helper must act as the stack's owner, on the owner's user manager.
      (mustHave
        (
          has "runuser -u ${owner} " userSystemctlText
          && has "/run/user/${ownerUid}" userSystemctlText
          && has "systemctl --user" userSystemctlText
        )
        "the user-systemctl helper must run systemctl --user as the stack owner (${owner}, uid ${ownerUid})"
      )
      (mustHave (has "chown" vacuumScript) "bifrost-vacuum must restore db ownership")
      (mustHave (has "trap" vacuumScript) "bifrost-vacuum must restart the app on any exit path")
      # The log-growth rules stay the feature's own file, first in the ruleset
      # (observability-contract pins `lumquat-bifrost.0.yaml` to them); the
      # container-state rules are generated by the stack helper (BOX-365).
      (mustHave (has "BifrostLogGrowth" (builtins.readFile (builtins.head cfg.my.observability.rules.bifrost.files))) "bifrost.rules.yaml must stay the first file of the bifrost ruleset")
    ];

  openwebuiExtra =
    let
      ts = q.containers.openwebui-ts;
      app = q.containers.openwebui-app;
      pod = q.pods.openwebui;
      mustHave = ok: msg: { inherit ok msg; };
    in
    [
      # The tailnet identity and the users/chats live in the compose project's
      # existing named volumes.
      (mustHave (has "Volume=openwebui_ts-state:/var/lib/tailscale" ts.text) "openwebui-ts must reuse the openwebui_ts-state volume")
      (mustHave (has "Volume=openwebui_webui-data:/app/backend/data" app.text) "openwebui-app must reuse the openwebui_webui-data volume")
      # The app reaches bifrost by its tailnet URL. MagicDNS does not resolve in
      # the shared netns, so the pod pins the gateway node's address; podman
      # rejects extra hosts on a container that joins another's netns, and a
      # pod is the namespace owner here.
      (mustHave (has "AddHost=ai.fluffy-walleye.ts.net:100.106.204.40" pod.text) "the pod must pin ai.fluffy-walleye.ts.net in the shared /etc/hosts")
      (mustHave (
        !(has "AddHost=" app.text) && !(has "AddHost=" ts.text)
      ) "extra hosts belong on the pod, not a member container")
      (mustHave (hasLine "Environment=\"OPENAI_API_BASE_URL=https://ai.fluffy-walleye.ts.net/v1\"" app.text) "openwebui-app must keep its bifrost URL")
      (mustHave (
        !(has ":main" app.text) && !(has ":latest" app.text)
      ) "the app image must be pinned, not a floating tag")
      (mustHave (has "Image=ghcr.io/open-webui/open-webui@sha256:" app.text) "openwebui-app must pin the Open WebUI image by digest")
      # The container-state alerts: the stack's units are invisible to node_exporter.
      (mustHave (builtins.elem "openwebui" (builtins.attrNames cfg.my.observability.rules)) "the openwebui stack must declare its container-state alert rules")
      # systemd unquotes `Environment="..."`: `\"` and `\\` are escapes and `%`
      # starts a specifier (`%%` is a literal percent). Un-escaping the rendered
      # line must give back exactly the value the module is built from.
      (mustHave (
        let
          line = lib.findFirst (l: lib.hasPrefix "Environment=\"OPENAI_API_CONFIGS=" l) "" (
            lines (builtins.unsafeDiscardStringContext app.text)
          );
          quoted = lib.removeSuffix "\"" (lib.removePrefix "Environment=\"OPENAI_API_CONFIGS=" line);
          unescaped = builtins.replaceStrings [ "\\\\" "\\\"" "%%" ] [ "\\" "\"" "%" ] quoted;
          noLoosePercent = !(has "%" (builtins.replaceStrings [ "%%" ] [ "" ] quoted));
        in
        line != "" && noLoosePercent && builtins.fromJSON unescaped == import ../openwebui-api-configs.nix
      ) "OPENAI_API_CONFIGS must round-trip through the rendered unit to the module's exact value")
    ];

  # BOX-365 (stack-alerts)
  #
  # Every stack's alerts and its end-to-end probe come from the stack helper
  # (lib/tailscale-sidecar-stack.nix), so a fourth stack gets them by being a
  # stack. Asserted per stack:
  #   - one generated rule file in `my.observability.rules.<stack>`, parsed as
  #     JSON (the helper renders YAML's JSON subset), with the four alerts;
  #   - container alerts cover infra, ts and app, by pinned name and host;
  #   - "missing" is one `absent()` per container (a `count < N` is empty, and
  #     so silent, when every container is gone);
  #   - a textfile check probes the stack's own ts.net URL — through its
  #     sidecar's `tailscale serve`, not localhost — and publishes success,
  #     latency and last-run time;
  #   - every alert carries a severity and a runbook link whose heading exists;
  #   - the hand-written stopgap rules (BOX-362/363/364) are gone.
  box365 =
    let
      mustHave = ok: msg: { inherit ok msg; };
      hostName = cfg.my.hostName;
      domain = cfg.my.observabilityTailnetDomain;
      runbookPath = "docs/runbooks/quadlet-stacks.md";
      runbookFile = ../../docs/runbooks/quadlet-stacks.md;
      runbookText = if builtins.pathExists runbookFile then builtins.readFile runbookFile else "";
      # GitHub's anchor for a `## Name` heading is the lower-cased name.
      runbookHeadings = map (l: lib.toLower (lib.removePrefix "## " l)) (
        builtins.filter (lib.hasPrefix "## ") (lines runbookText)
      );
      alertNames = [
        "QuadletStackContainerNotRunning"
        "QuadletStackContainerMissing"
        "QuadletStackUnreachable"
        "QuadletStackProbeStale"
        "QuadletStackUplinkLost"
      ];
      # What each stack's URL answers when the request went all the way
      # through the sidecar to the app. memory's MCP server wants a bearer
      # token, so its own 401 is the proof; a dead backend is serve's 502.
      probes = {
        memory = {
          tsHostname = "memory";
          path = "/health";
          status = 401;
        };
        bifrost = {
          tsHostname = "ai";
          path = "/health";
          status = 200;
        };
        openwebui = {
          tsHostname = "openwebui";
          path = "/health";
          status = 200;
        };
      };
      perStack =
        name: p:
        let
          files = (cfg.my.observability.rules.${name} or { files = [ ]; }).files;
          generated = builtins.filter (
            f: lib.hasSuffix "quadlet-stack-${name}.rules.yaml" (toString f)
          ) files;
          ruleDoc =
            if builtins.length generated == 1 then
              builtins.fromJSON (builtins.readFile (builtins.head generated))
            else
              { groups = [ ]; };
          rules = lib.concatMap (g: g.rules) ruleDoc.groups;
          alert = a: lib.findFirst (r: (r.alert or null) == a) { } rules;
          exprOf = a: (alert a).expr or "";
          containers = [
            "${name}-infra"
            "${name}-ts"
            "${name}-app"
          ];
          check = cfg.my.observability.textfileChecks."quadlet-stack-probe-${name}" or null;
          script = if check == null then "" else check.script;
          uplinkCheck = cfg.my.observability.textfileChecks."quadlet-stack-uplink-${name}" or null;
          uplinkScript = if uplinkCheck == null then "" else uplinkCheck.script;
          url = "https://${p.tsHostname}.${domain}${p.path}";
          tsStart = builtins.readFile (
            lib.removeSuffix ":/ts-start.sh:ro" (
              lib.removePrefix "Volume=" (
                lib.findFirst (l: has ":/ts-start.sh:ro" l) "" (lines q.containers."${name}-ts".text)
              )
            )
          );
          allRuleText = lib.concatMapStrings (f: builtins.readFile f) files;
        in
        [
          (mustHave (builtins.length generated == 1)
            "${name}: the stack helper must contribute exactly one generated rule file to my.observability.rules.${name}"
          )
          (mustHave (builtins.all (
            a: alert a != { }
          ) alertNames) "${name}: generated rules must define ${lib.concatStringsSep ", " alertNames}")
          (mustHave (builtins.all (
            g: g.name == "quadlet-stack-${name}"
          ) ruleDoc.groups) "${name}: generated group must be named quadlet-stack-${name}")
          (mustHave (builtins.all (c: has c (exprOf "QuadletStackContainerNotRunning"))
            containers
          ) "${name}: QuadletStackContainerNotRunning must cover ${lib.concatStringsSep ", " containers}")
          (mustHave (
            has "!= 2" (exprOf "QuadletStackContainerNotRunning")
            && has "instance=\"${hostName}\"" (exprOf "QuadletStackContainerNotRunning")
          ) "${name}: QuadletStackContainerNotRunning must test state != 2 on ${hostName}")
          (mustHave (builtins.all (
            c:
            has "absent(podman_container_state{job=\"podman\",instance=\"${hostName}\",name=\"${c}\"})" (
              exprOf "QuadletStackContainerMissing"
            )
          ) containers) "${name}: QuadletStackContainerMissing must absent() each container by name")
          (mustHave (!(has "count" (exprOf "QuadletStackContainerMissing")))
            "${name}: QuadletStackContainerMissing must not count (a count of nothing is no series, and no alert)"
          )
          (mustHave (
            has "quadlet_stack_probe_success" (exprOf "QuadletStackUnreachable")
            && has "stack=\"${name}\"" (exprOf "QuadletStackUnreachable")
            && has "== 0" (exprOf "QuadletStackUnreachable")
          ) "${name}: QuadletStackUnreachable must fire on a failed probe of this stack")
          (mustHave (
            (alert "QuadletStackUnreachable").labels.severity or "" == "critical"
            && (alert "QuadletStackUnreachable")."for" or "" == "2m"
          ) "${name}: QuadletStackUnreachable must be critical, for 2m (the 'within a few minutes' budget)")
          (mustHave (
            has "quadlet_stack_probe_last_run_timestamp_seconds" (exprOf "QuadletStackProbeStale")
            && has "absent(" (exprOf "QuadletStackProbeStale")
          ) "${name}: QuadletStackProbeStale must fire on an old or missing last-run timestamp")
          # absent() yields only the selector's equality labels, so the "old"
          # branch must be reduced to the same set; otherwise one stale probe
          # is two alerts (with and without `url`) as it goes from old to gone.
          (mustHave (has "max by (job, instance, stack) (" (exprOf "QuadletStackProbeStale")) "${name}: QuadletStackProbeStale's old-timestamp branch must aggregate to the labels absent() produces (job, instance, stack)")
          (mustHave (builtins.all (
            a:
            builtins.elem ((alert a).labels.severity or "") [
              "warning"
              "critical"
            ]
            && (alert a).labels.stack or "" == name
          ) alertNames) "${name}: every generated alert needs a severity and a stack label")
          (mustHave (builtins.all (
            a:
            let
              link = (alert a).annotations.runbook_url or "";
            in
            has "${runbookPath}#${lib.toLower a}" link && builtins.elem (lib.toLower a) runbookHeadings
          ) alertNames) "${name}: every generated alert must link a ${runbookPath} heading that exists")
          (mustHave (
            !(builtins.any (n: has n allRuleText) [
              "MemoryStackContainer"
              "BifrostStackContainer"
              "OpenWebUIStackContainer"
            ])
          ) "${name}: the hand-written per-stack container rules must be gone")
          # The probe.
          (mustHave (check != null) "${name}: textfile check quadlet-stack-probe-${name} must exist")
          (mustHave (has "--hostname=${p.tsHostname} " tsStart) "${name}: the probe's tailnet hostname must be the sidecar's")
          (mustHave (has url script) "${name}: the probe must request ${url} (the sidecar's serve, not localhost)")
          (mustHave (
            !(has "localhost" script) && !(has "127.0.0.1" script)
          ) "${name}: the probe must not short-circuit the sidecar")
          (mustHave (has "expected=${toString p.status}" script) "${name}: the probe must expect HTTP ${toString p.status}")
          (mustHave (builtins.all (m: has "${m}{stack=\"${name}\"" script) [
            "quadlet_stack_probe_success"
            "quadlet_stack_probe_duration_seconds"
            "quadlet_stack_probe_http_status"
            "quadlet_stack_probe_last_run_timestamp_seconds"
          ]) "${name}: the probe must publish success, duration, status and last-run time")
          (mustHave (
            has "/bin/curl" script && has "--max-time" script
          ) "${name}: the probe must call curl by store path with a bounded --max-time")
          (mustHave (check != null && check.interval == "1m") "${name}: the probe must run every minute")
          (mustHave (
            check != null && check.user != "root" && check.unreadableAs == null
          ) "${name}: the probe must not run as root")
          # The uplink check (BOX-439).
          (mustHave (uplinkCheck != null)
            "${name}: textfile check quadlet-stack-uplink-${name} must exist"
          )
          (mustHave (
            has "podman exec ${name}-ts ip -o addr" uplinkScript
          ) "${name}: the uplink check must read the sidecar's interfaces (it shares the pod netns and has ip)")
          (mustHave (has "quadlet_stack_uplink{stack=\"${name}\"}" uplinkScript)
            "${name}: the uplink check must publish quadlet_stack_uplink for this stack"
          )
          (mustHave (
            has "lo " uplinkScript && has "tailscale0" uplinkScript
          ) "${name}: the uplink check must exclude lo and tailscale0 (the broken state was only those two)")
          (mustHave (uplinkCheck != null && uplinkCheck.user != "root")
            "${name}: the uplink check must not run as root (podman exec works as the owning user)"
          )
          (mustHave (uplinkCheck != null && uplinkCheck.interval == "1m")
            "${name}: the uplink check must run every minute"
          )
          (mustHave (
            has "quadlet_stack_uplink" (exprOf "QuadletStackUplinkLost")
            && has "stack=\"${name}\"" (exprOf "QuadletStackUplinkLost")
            && has "== 0" (exprOf "QuadletStackUplinkLost")
          ) "${name}: QuadletStackUplinkLost must fire when the pod netns has no uplink")
          (mustHave (
            has "restart ${name}-pod" ((alert "QuadletStackUplinkLost").annotations.description or "")
          ) "${name}: QuadletStackUplinkLost must name the pod restart (a sidecar restart cannot repair the netns)")
        ];
    in
    lib.concatLists (lib.mapAttrsToList perStack probes)
    ++ [
      (mustHave (
        !(builtins.pathExists ../../modules/features/memory.rules.yaml)
        && !(builtins.pathExists ../../modules/features/openwebui.rules.yaml)
      ) "the stopgap memory.rules.yaml / openwebui.rules.yaml must be replaced by generated rules")
    ];
  # end BOX-365 (stack-alerts)

  assertions =
    lib.concatMap stackAssertions stacks ++ memoryExtra ++ bifrostExtra ++ openwebuiExtra ++ box365;
  failed = builtins.filter (a: !a.ok) assertions;
in
if failed == [ ] then
  {
    ok = true;
    checked = builtins.length assertions;
    memory = {
      pod = q.pods.memory.text;
      ts = q.containers.memory-ts.text;
      app = q.containers.memory-app.text;
      build = q.builds.mnemosyne.text;
    };
  }
else
  throw "quadlet stack contract broken:\n${lib.concatMapStringsSep "\n" (a: "  - ${a.msg}") failed}"
