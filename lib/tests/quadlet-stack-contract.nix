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
        builtins.any (t: hasLine "Environment=${v}" t) [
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
      (mustHave (!(has ":latest" ts.text)) "the sidecar image must be pinned, not :latest")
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

  assertions = lib.concatMap stackAssertions stacks ++ memoryExtra;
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
