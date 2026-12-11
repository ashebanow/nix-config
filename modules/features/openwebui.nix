# Open WebUI — chat front end for the bifrost gateway (BOX-364).
#
# A quadlet pod (docs/adr/0007, lib/tailscale-sidecar-stack.nix): a Tailscale
# sidecar (openwebui-ts) and the app (openwebui-app) share the pod's network
# namespace. Served at https://openwebui.fluffy-walleye.ts.net; it talks to the
# bifrost gateway (my.bifrostServe, modules/features/bifrost.nix) for every
# model.
#
# Gated behind my.llmServe, as it was when it lived in llm.nix. TODO: give it
# its own flag (e.g. my.openwebuiServe, one feature per flag); deferred because
# it touches host config (hosts/lumquat/configuration.nix). See ADR 0007.
_: {
  my.modules.nixos.openwebui =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      mkStack = import ../../lib/tailscale-sidecar-stack.nix { inherit lib pkgs config; };

      # The bifrost gateway's tailnet node. The app URL and the pod's pinned
      # /etc/hosts entry must agree, so both come from here (rule and the
      # reason for the pin: ADR 0007).
      gatewayHost = "ai.fluffy-walleye.ts.net";
      gatewayAddr = "100.106.204.40";

      stack = mkStack {
        name = "openwebui";
        scope = "openwebui";
        secretVars = [
          "OPENWEBUI_TS_AUTHKEY"
          "VK_OPENWEBUI"
          "WEBUI_SECRET_KEY"
        ];
        tsAuthKeyVar = "OPENWEBUI_TS_AUTHKEY";
        tsHostname = "openwebui";
        # `<compose project>_<volume>`: the volume podman-compose created. It
        # holds the tailnet identity; renaming it re-registers the node.
        tsStateVolume = "openwebui_ts-state";
        serveTarget = "http://localhost:8080";
        # Its own bridge, not podman's default `pasta` (BOX-440), for the reason
        # in memory.nix: pasta ties the pod's uplink to the host's physical
        # link. Deliberately a *dedicated* bridge rather than sharing
        # `llm-internal`, so this pod is not on the same L2 as the model
        # containers and cannot reach `qwen-35b-a3b` directly, bypassing the
        # gateway. MagicDNS stays on (the helper's default `tsAcceptDns`),
        # because this stack *does* need it: it reaches the gateway by name at
        # `gatewayHost`, unlike bifrost which must keep aardvark's resolver.
        network = "openwebui-internal";
        # Open WebUI's unauthenticated health endpoint: {"status":true}.
        probe = {
          path = "/health";
          status = 200;
        };
        # MagicDNS does not resolve in the shared netns, so the gateway node's
        # address is pinned in the pod's /etc/hosts (on the POD: podman rejects
        # add-host on a member). If `ai` is re-keyed, update gatewayAddr; the
        # failure is a hard connection error. Why: ADR 0007, Open WebUI section.
        podConfig.AddHost = "${gatewayHost}:${gatewayAddr}";
        app = {
          # Open WebUI sends VK_OPENWEBUI as the bearer key (BOX-199, parent
          # BOX-149): the gateway records it as `virtual_key_name: openwebui`.
          # It is an attribution label, not authorization (BOX-193 owns that).
          secrets = [
            "VK_OPENWEBUI"
            "WEBUI_SECRET_KEY"
          ];
          secretTargets.VK_OPENWEBUI = "OPENAI_API_KEY";
          containerConfig = {
            # Pinned by digest to the image lumquat was running: the `:main`
            # build of commit ecd48e2, the source of release v0.10.2. The
            # v0.10.2 *tag* is a different build (9fcea9c6...), so pinning the
            # tag would swap the image at cutover. Open WebUI runs database
            # migrations on upgrade: bump deliberately, with a backup of
            # openwebui_webui-data (ADR 0007, Open WebUI section).
            Image = "ghcr.io/open-webui/open-webui@sha256:a26effeb220e132482bf7e0560b3404843e7bc40d23051144e062960df8df6b0";
            Volume = [ "openwebui_webui-data:/app/backend/data" ];
            Environment = {
              OPENAI_API_BASE_URL = "https://${gatewayHost}/v1";
              # Curated model list for connection 0: lib/openwebui-api-configs.nix.
              OPENAI_API_CONFIGS = builtins.toJSON (import ../../lib/openwebui-api-configs.nix);
            };
          };
        };
      };
    in
    {
      # Container-state and reachability alerts come with the stack
      # (lib/tailscale-sidecar-stack.nix, BOX-365).
      config = lib.mkIf config.my.llmServe stack.config;
    };
}
