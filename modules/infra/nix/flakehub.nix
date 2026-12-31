# FlakeHub cache authentication for determinate-nixd.
#
# cache.flakehub.com is an active substituter (Determinate's own nix.conf adds
# it; lib/nix-caches.nix says why it bypasses ncro) but requires a
# FlakeHub login. determinate-nixd stores auth state itself over its daemon
# socket — there is no nix.conf knob for it. This module provisions the
# FlakeHub token from BWS (via the shared secretspec `host` scope, materialized
# as /run/secrets/flakehub-token by host-secrets-populate.service) and logs nixd
# in once at boot, re-running whenever the nixd binary changes (a version
# upgrade invalidates the daemon's auth state, e.g. 3.21.7 → 3.22.0).
#
# Gated on determinate being enabled (the determinate module — default true —
# runs nixd as nix-daemon.service) and on the same flags that activate the
# host-secrets-populate service (my.access or my.llm).
{
  lib,
  config,
  pkgs,
  inputs,
  ...
}:
{
  config = lib.mkIf (config.determinate.enable && (config.my.access || config.my.llm)) {
    systemd.services.flakehub-nixd-auth = {
      description = "Authenticate determinate-nixd to FlakeHub";
      wantedBy = [ "multi-user.target" ];
      wants = [ "host-secrets-populate.service" ];
      after = [
        "host-secrets-populate.service"
        "nix-daemon.service"
        "determinate-nixd.socket"
      ];
      serviceConfig = {
        Type = "oneshot";
        # Same determinate-nixd binary the determinate module runs as the
        # daemon (from the determinate flake input, not nixpkgs). The token
        # file is written by host-secrets-populate.service.
        ExecStart = "${
          inputs.determinate.packages.${pkgs.stdenv.system}.default
        }/bin/determinate-nixd auth login token --token-file /run/secrets/flakehub-token";
        # Retry hourly, e.g. after BWS was unreachable at boot.
        Restart = "on-failure";
        RestartSec = "1h";
      };
      # Re-run when the nixd / nix packages change (version upgrade), so the
      # cache keeps authenticating without manual steps. restartTriggers fires
      # when any listed path's mtime is newer than the last start — a rebuilt
      # store path always has a fresh mtime, an unchanged one does not. Token
      # rotation is picked up only at next boot, or by restarting
      # host-secrets-populate (it rewrites the file) and then this unit; the
      # hourly retry rereads the same stale file. docs/runbooks/secret-rotation.md.
      restartTriggers = [
        config.nix.package
        inputs.determinate.packages.${pkgs.stdenv.system}.default
      ];
    };
  };
}
