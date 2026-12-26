# Secrets module — secretspec/BWS bootstrap and host-level secret population.
#
# This is the single place the shared secretspec wiring lives:
#   - /etc/secretspec.toml      (symlink to the repo-root shared manifest)
#   - /var/lib/secrets/         (root-only dir for the out-of-band BWS token)
#   - /run/secrets/             (tmpfs for the two file-backed host secrets)
#   - host-secrets-populate.service (root) — resolves the host's scope from BWS
#     and materializes its node's tailscale key plus flakehub as root-only
#     files, then the `dev` scope for operator-tool secrets (currently the
#     Linear CLI key) as files readable only by the operator user. Two
#     `secretspec run` invocations, so neither subprocess sees the other scope.
#     See docs/adr/0001 for why operator tools get their secrets this way.
#
# The profile is always `production` (development/default declare nothing, so a
# bare secretspec invocation cannot resolve a production value). The node's
# Tailscale auth key is a per-host secret in that profile, selected by the
# host's scope `host-<my.hostName>`; the variable name is derived from the
# hostname to match the manifest's <HOST>_TAILSCALE_AUTH_KEY declaration.
#
# Container/compose secrets (bifrost, openwebui, memory) resolve
# their own scopes directly via `secretspec run` in their own feature modules;
# they do not land in this module.
_: {
  my.modules.nixos.secrets =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      manifest = config.my.secretspecManifest;
      accessToken = config.my.bwsAccessTokenFile;
      populate = ../../scripts/populate-host-secrets.sh;
      # <HOST>_TAILSCALE_AUTH_KEY, declared in [profiles.production] and selected
      # by the [scopes.host-<host>] scope below.
      tailscaleVar = "${lib.toUpper config.my.hostName}_TAILSCALE_AUTH_KEY";
      # The Rex tsnet node's own one-time key, same naming shape. Only passed
      # when this host runs a Rex tailnet node; the script skips the file
      # otherwise, so hosts without one keep working unchanged.
      rexTailscaleVar = "REX_${lib.toUpper config.my.hostName}_TS_AUTHKEY";
      populateScript = pkgs.writeShellScript "populate-host-secrets" ''
        set -euo pipefail
        ${pkgs.secretspec}/bin/secretspec run -P production -S host-${config.my.hostName} -- \
          ${pkgs.bash}/bin/bash ${populate} host ${tailscaleVar} ${lib.optionalString config.my.rexServer rexTailscaleVar}
        ${pkgs.secretspec}/bin/secretspec run -P production -S dev -- \
          ${pkgs.bash}/bin/bash ${populate} dev ${config.my.baseUsername}
        # The git signing key (BOX-472 follow-on). A `developer` scope, not a
        # `dev` one, because it is the operator's personal signing key and
        # does not belong in the bag of tool credentials every host gets —
        # but it *is* populated on every host: a headless box that has to fix
        # something from a dev shell can then commit. The key lands in
        # /run/secrets/git-signing-key (0400, operator) and is only loaded
        # into an agent on a host that wants it (git-signing.nix on a desktop,
        # the dev shell on a server).
        ${pkgs.secretspec}/bin/secretspec run -P production -S developer -- \
          ${pkgs.bash}/bin/bash ${populate} developer ${config.my.baseUsername}
      '';
    in
    {
      config = lib.mkIf (config.my.access || config.my.llm) {
        # Shared paths: manifest symlink + the two secret directories.
        systemd.tmpfiles.rules = [
          "L+ /etc/secretspec.toml - - - - ${../../secretspec.toml}"
          "d /var/lib/secrets 0700 root root -"
          "d /run/secrets 0755 root root -"
        ];

        # Resolve the host scope from BWS and write the file-backed secrets that
        # root system services consume, then the `dev` scope for the operator
        # user's tools. Runs once at boot, before tailscale autoconnect and
        # flakehub auth need the files.
        systemd.services.host-secrets-populate = {
          description = "Populate host + dev secrets (tailscale, flakehub, linear, vk-pi, vk-gate, bifrost-admin-password) from BWS via secretspec";
          wantedBy = [ "multi-user.target" ];
          wants = [ "network-online.target" ];
          after = [ "network-online.target" ];
          before = lib.optionals config.my.access [ "tailscaled-autoconnect.service" ];
          restartTriggers = [ "${../../secretspec.toml}" ];
          path = [
            pkgs.secretspec
            pkgs.bws # secretspec 0.17+ invokes the official bws CLI
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            Environment = [
              "SECRETSPEC_FILE=${manifest}"
              "SECRETSPEC_PROVIDER=bws-service"
            ];
            # access_token is the SEMANTIC credential name the bws-service
            # alias looks up in systemd-credential:// (see secretspec.toml).
            LoadCredential = [ "access_token:${accessToken}" ];
            ExecStart = populateScript;
          };
        };
      };
    };
}
