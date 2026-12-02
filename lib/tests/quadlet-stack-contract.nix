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

  # name: the stack (pod) name; secrets: every variable of its secretspec
  # scope, which must never appear as `NAME=value` in anything Nix renders.
  stacks = [
    {
      name = "memory";
      secrets = [
        "MEMORY_TS_AUTHKEY"
        "MNEMOSYNE_MCP_TOKEN"
      ];
    }
    {
      name = "bifrost";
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
      secrets = [
        "OPENWEBUI_TS_AUTHKEY"
        "VK_OPENWEBUI"
        "WEBUI_SECRET_KEY"
      ];
      # VK_OPENWEBUI reaches the app under the name Open WebUI reads.
      passedAs.VK_OPENWEBUI = "OPENAI_API_KEY";
    }
  ];

  stackAssertions =
    s:
    let
      pod = q.pods.${s.name};
      ts = q.containers."${s.name}-ts";
      app = q.containers."${s.name}-app";
      secretsUnit = cfg.systemd.services."${s.name}-secrets";
      envFile = "/run/${s.name}-secrets/env";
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
      # Secrets: names only, from a tmpfs file, never values in unit text.
      (mustHave (lib.hasPrefix "/run/" envFile) "env file must live on tmpfs")
      (mustHave (
        has "EnvironmentFile=-${envFile}" ts.text && has "EnvironmentFile=-${envFile}" app.text
      ) "both containers must read ${envFile}")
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
      # Every secret reaches a container by name only (`Environment=NAME`).
      (mustHave (builtins.all (
        v:
        builtins.any (t: hasLine "Environment=${s.passedAs.${v} or v}" t) [
          ts.text
          app.text
        ]
      ) s.secrets) "each secret variable must be passed through by name to a container")
      # Restart semantics: bare `podman restart` makes systemd see the main
      # process exit, and on-failure would not bring it back.
      (mustHave (
        hasLine "Restart=always" ts.text && hasLine "Restart=always" app.text
      ) "containers must be Restart=always")
      # The wait for the secrets file is bounded and shorter than the start timeout.
      (mustHave (
        has "-secrets-wait" ts.text && has "-secrets-wait" app.text
      ) "both containers must wait (bounded) for the secrets file")
      (mustHave (
        hasLine "TimeoutStartSec=300" ts.text && hasLine "TimeoutStartSec=300" app.text
      ) "containers must set an explicit TimeoutStartSec above the 120s secrets wait")
      (mustHave (hasLine "StartLimitIntervalSec=0" ts.text) "a stack waiting on late secrets must keep retrying, not hit the start limit")
      # Pod retry is opt-in: only a pod that waits on something retries (no
      # start-limit window, 10 s). The others keep quadlet-nix's own pod
      # defaults (RestartSec=5, a 600 s start-limit window), unchanged.
      (mustHave
        (
          if s.podRetry or false then
            hasLine "RestartSec=10s" pod.text && hasLine "StartLimitIntervalSec=0" pod.text
          else
            hasLine "RestartSec=5" pod.text && hasLine "StartLimitIntervalSec=600" pod.text
        )
        "${s.name}: the pod's retry policy must be ${
          if s.podRetry or false then "the opt-in one" else "quadlet-nix's default"
        }"
      )
      (mustHave (!(has ":latest" ts.text)) "the sidecar image must be pinned, not :latest")
      # One pin in the helper serves every stack.
      (mustHave (hasLine "Image=docker.io/tailscale/tailscale:v1.98.4" ts.text) "${s.name}-ts must run the shared tailscale:v1.98.4 pin")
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
      secrets = (builtins.head (builtins.filter (s: s.name == "bifrost") stacks)).secrets;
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
      (mustHave (hasLine "Image=docker.io/maximhq/bifrost:v2.3.0" app.text) "bifrost-app image pinned to v2.3.0")
      (mustHave (has "Volume=bifrost_bifrost-data:/app/data" app.text) "bifrost-app must reuse the bifrost_bifrost-data volume")
      # config.json's store path is in the unit text, so a config change
      # restarts the app (replaces the compose unit's restartTriggers).
      (mustHave (has "Volume=${configJson}:/app/data/config.json:ro" app.text) "config.json must be mounted read-only from the store")
      (mustHave (hasLine "Environment=\"APP_HOST=127.0.0.1\"" app.text) "bifrost-app must bind loopback only")
      (mustHave (hasLine "Environment=\"APP_PORT=8080\"" app.text) "bifrost-app must listen on 8080")
      (mustHave (
        !(has "Environment=BIFROST_TS_AUTHKEY" app.text)
      ) "the sidecar auth key must not reach the app")
      (mustHave (builtins.all (v: hasLine "Environment=${v}" app.text) (
        lib.remove "BIFROST_TS_AUTHKEY" secrets
      )) "the app must receive every other bifrost secret by name")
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
      (mustHave (
        builtins.any (r: has "bifrost" r) (
          map (f: builtins.readFile f) cfg.my.observability.rules.bifrost.files
        )
        && has "podman_container_state" (
          builtins.readFile (builtins.head cfg.my.observability.rules.bifrost.files)
        )
      ) "bifrost rules must alert on podman_container_state")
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

  assertions = lib.concatMap stackAssertions stacks ++ memoryExtra ++ bifrostExtra ++ openwebuiExtra;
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
