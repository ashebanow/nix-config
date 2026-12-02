# Bifrost LLM gateway — replaces the LiteLLM proxy.
#
# Bifrost is a Go gateway; LiteLLM is Python. The switch is specifically to
# escape the streaming-body truncation that forced clients to disable
# streaming, and the occasional hangs the relay workaround never fixed.
#
# Runs as a quadlet pod (docs/adr/0007, lib/tailscale-sidecar-stack.nix): a
# Tailscale sidecar (bifrost-ts) and the gateway (bifrost-app) share the pod's
# network namespace, so nothing is published on the host. Served at
# https://ai.fluffy-walleye.ts.net — named for its function, so a future
# gateway swap does not move the endpoint.
#
# Secrets (bifrost scope: BIFROST_TS_AUTHKEY for the sidecar; the remote
# provider keys, the VK_* virtual keys and BIFROST_ADMIN_PASSWORD for the app)
# are resolved from BWS by bifrost-secrets.service into a tmpfs env file and
# handed to the containers by name. config.json references them by name
# (env.<VAR>), never by value, and is bind-mounted read-only from the store
# (its store path is in the unit text, so a change restarts the app).
#
# SubQ (https://docs.subq.ai) is reached over its OpenAI-compatible Chat
# Completions API as the `subq` custom provider. Only subq-savant-1.4 is wired:
# SubQ Snap's Decisions API (/v1/systemone) returns typed probabilities in a
# shape that is not OpenAI-compatible, so bifrost cannot proxy it — call it
# directly, reading the same SUBQ_API_KEY from BWS.
#
# Gated behind my.bifrostServe, separate from my.llmServe, so bifrost and
# LiteLLM can run side by side until the cutover completes.
#
# The pod joins the `llm-internal` bridge (podman-network-llm-internal
# .service, in llm.nix) and bifrost reaches llama-server at `qwen-35b-a3b:8080`
# on it — not over the tailnet. Two tailnet nodes on one host can't hole-punch,
# so that hop is DERP-relayed and truncates request bodies over ~5 KB
# (BOX-140). host.containers.internal isn't an option: bifrost's SSRF guard
# hard-blocks link-local (169.254.x). RFC1918 over the bridge + the provider's
# allow_private_network flag is the fix.
_: {
  my.modules.nixos.bifrost =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      obs = import ../../lib/observability.nix { inherit lib; };

      # ── Where bifrost's request log lives ────────────────────────────
      #
      # bifrost-app mounts the named volume `bifrost_bifrost-data` at `/app/data`
      # (kept verbatim from the compose project, which prefixed it with its
      # project name `bifrost`), and this is the same path the vacuum timer in
      # this module uses. Rootless podman puts a named volume under the *owning
      # user's* data dir.
      bifrostDataDir = "/home/${config.my.baseUsername}/.local/share/containers/storage/volumes/bifrost_bifrost-data/_data";
      bifrostLogsDb = "${bifrostDataDir}/logs.db";

      # The table the request-log rows live in, and the column carrying their
      # time.
      #
      # **This is bifrost's internal schema and upstream may rename it.** It was
      # read from source rather than guessed: `framework/logstore/tables.go` in
      # maximhq/bifrost defines `type Log struct` with `func (Log) TableName()
      # string { return "logs" }` and a `Timestamp time.Time` field (GORM's
      # default column name, so the column is `timestamp`). There is no
      # `created_at` on that struct — `agent_logs` and `mcp_tool_logs` have one,
      # `logs` does not, so using it would have produced a permanently broken
      # check.
      #
      # The check is nevertheless written so a wrong name is a *visible* failure
      # rather than a silent zero: a sqlite error (no such column) makes
      # `sqliteCheck` emit `_success 0` and exit non-zero, so the unit goes
      # failed, the generic `SystemdUnitFailed` rule fires, and the cause is one
      # `journalctl` away.
      #
      # `iso` is the right time format: the driver opens with
      # `_journal_mode=WAL` and no `_time_format` override, so GORM stores
      # `time.Time` as a text timestamp that `strftime('%s', …)` parses.
      bifrostLogTable = "logs";
      bifrostLogTimeColumn = "timestamp";

      mkStack = import ../../lib/tailscale-sidecar-stack.nix { inherit lib pkgs config; };
      podman = config.virtualisation.podman.package;

      # Provider keys the scope marks `required = false`: an unset one is an
      # empty string, as compose's `${VAR}` substitution made it.
      optionalVars = [
        "DEEPSEEK_API_KEY"
        "ANTHROPIC_API_KEY"
        "GEMINI_API_KEY"
        "SUBQ_API_KEY"
      ];
      appSecrets = optionalVars ++ [
        # Per-client virtual keys (BOX-149): one per client tool, so the log
        # view can attribute each request. Enforcement stays off (BOX-193).
        "VK_PI"
        "VK_HERMES"
        "VK_ZED"
        "VK_ZED_DELTA"
        "VK_RAYCAST"
        "VK_OPENWEBUI"
        "VK_GATE"
        # Dashboard admin password, referenced by governance.auth_config.
        "BIFROST_ADMIN_PASSWORD"
      ];

      # The `llm-internal` bridge is created by a *system* unit (llm.nix,
      # podman-network-llm-internal.service, as the rootless user), and the
      # user manager cannot order against a system unit. So the pod waits,
      # bounded, for the network to exist instead; the log says why it gave up.
      waitForNetwork = pkgs.writeShellScript "bifrost-wait-for-llm-internal" ''
        for _ in $(${pkgs.coreutils}/bin/seq 120); do
          ${podman}/bin/podman network exists llm-internal && exit 0
          ${pkgs.coreutils}/bin/sleep 1
        done
        echo "ERROR: podman network llm-internal not present after 120s; check podman-network-llm-internal.service" >&2
        exit 1
      '';

      stack = mkStack {
        name = "bifrost";
        scope = "bifrost";
        secretVars = [ "BIFROST_TS_AUTHKEY" ] ++ appSecrets;
        inherit optionalVars;
        tsAuthKeyVar = "BIFROST_TS_AUTHKEY";
        tsHostname = "ai";
        # --accept-dns=false: keep podman's own resolver (aardvark) so bifrost
        # can resolve `qwen-35b-a3b` on llm-internal; MagicDNS would overwrite
        # resolv.conf and this stack has no .ts.net upstreams to lose.
        tsAcceptDns = false;
        # `<compose project>_<volume>`: the volume podman-compose created. It
        # holds the tailnet identity; renaming it re-registers the node.
        tsStateVolume = "bifrost_ts-state";
        serveTarget = "http://localhost:8080";
        tsImage = "docker.io/tailscale/tailscale:v1.98.4";
        # BOX-140: bifrost reaches llama-server over this bridge, not the
        # tailnet. The pod's infra container owns the netns now, so the bridge
        # attaches to the *pod*; both containers see it, and aardvark resolves
        # `qwen-35b-a3b`. Outbound internet (provider APIs) is NAT'd by the
        # bridge, so no second network is needed.
        podConfig.Network = "llm-internal";
        # Like the containers: keep retrying while the bridge or secrets are late.
        podUnitConfig.StartLimitIntervalSec = 0;
        podServiceConfig = {
          ExecStartPre = [ "${waitForNetwork}" ];
          TimeoutStartSec = 180;
          Restart = "on-failure";
          RestartSec = "10s";
        };
        app = {
          secretEnv = appSecrets;
          containerConfig = {
            Image = "docker.io/maximhq/bifrost:v2.3.0";
            Volume = [
              "bifrost_bifrost-data:/app/data"
              # Bifrost never writes it; `source_of_truth: "config.json"` means
              # the file wins over the config DB on every restart. The store
              # path is in the unit text, so editing it restarts the app.
              "${../../compose/llm/bifrost-config.json}:/app/data/config.json:ro"
            ];
            Environment = {
              # Loopback only: tailscale serve (same netns) proxies from
              # localhost, so 0.0.0.0 would also expose the raw port on the tailnet.
              APP_HOST = "127.0.0.1";
              APP_PORT = "8080";
              LOG_LEVEL = "info";
              LOG_STYLE = "json";
            };
          };
        };
      };
    in
    {
      config = lib.mkIf config.my.bifrostServe (
        lib.mkMerge [
          stack.config
          {
            # A runtime bump must cycle the gateway: its containers were created by
            # the old podman. Re-running the secrets unit bounces the pod (ADR 0007).
            systemd.services.bifrost-secrets.restartTriggers = [ podman ];

            # Bifrost's log cleaner deletes expired rows in batches and never
            # VACUUMs (framework/logstore/cleaner.go), so the pages it frees land in
            # SQLite's freelist rather than back on the filesystem. logs.db only
            # ratchets upward no matter what log_retention_days says: dropping
            # retention 30 -> 7 deleted 93 rows and moved the file 1,627,226,112 ->
            # 1,627,258,880 bytes, i.e. up. This timer is what actually reclaims the
            # space; retention alone does not (BOX-202).
            #
            # VACUUM rewrites the whole database and wants exclusive access, so the
            # stack goes down for the duration. The trap fires on any exit path, so
            # a sqlite failure costs the space, never the gateway.
            systemd.services.bifrost-vacuum = {
              description = "Reclaim freelist space in the bifrost sqlite databases";
              path = [
                pkgs.sqlite
                pkgs.coreutils
                pkgs.systemd
                pkgs.util-linux
              ];
              serviceConfig = {
                Type = "oneshot";
                # A 1.6 GB rewrite is seconds on NVMe, but the stack is down for it.
                TimeoutStartSec = "30m";
                ExecStart = pkgs.writeShellScript "bifrost-vacuum" ''
                  set -euo pipefail
                  data=${bifrostDataDir}

                  # The app is a unit in ${config.my.baseUsername}'s systemd *user*
                  # manager (ADR 0007), which this root system unit reaches by
                  # running systemctl as that user with XDG_RUNTIME_DIR set. Only
                  # the app stops: the sidecar keeps the tailnet node up, and the
                  # database is the app's alone.
                  user_systemctl() {
                    runuser -u ${config.my.baseUsername} -- \
                      env XDG_RUNTIME_DIR=/run/user/${toString stack.uid} \
                      systemctl --user "$@"
                  }

                  trap 'user_systemctl start bifrost-app.service || true' EXIT
                  user_systemctl stop bifrost-app.service

                  for db in logs.db config.db; do
                    f="$data/$db"
                    [ -f "$f" ] || continue

                    # These files belong to the container's uid (999, mapped into
                    # podman's subuid range), not to root. sqlite recreates the
                    # database and its -wal/-shm sidecars as whoever ran it, and a
                    # sidecar the container cannot write makes bifrost crash-loop on
                    # "attempt to write a readonly database" at the next start — so
                    # capture ownership first and put it back afterwards rather than
                    # hardcoding the mapped uid.
                    owner="$(stat -c '%u:%g' "$f")"
                    before="$(stat -c %s "$f")"

                    sqlite3 "$f" 'VACUUM;'

                    for p in "$f" "$f-wal" "$f-shm"; do
                      if [ -e "$p" ]; then chown "$owner" "$p"; fi
                    done

                    echo "$db: $before -> $(stat -c %s "$f") bytes"
                  done
                '';
              };
            };

            systemd.timers.bifrost-vacuum = {
              description = "Weekly bifrost sqlite vacuum";
              wantedBy = [ "timers.target" ];
              timerConfig = {
                # The cleaner prunes daily, so freelist pages accumulate daily too;
                # weekly keeps the file near its steady state without paying the
                # downtime every night. Persistent so a box that was off over the
                # window still catches up.
                OnCalendar = "Sun 04:00";
                RandomizedDelaySec = "30m";
                Persistent = true;
              };
            };

            # ── Observability: what the request log is doing (BOX-332) ───────
            #
            # BOX-207: the log grew to 1.63 GB in eight days and nothing noticed,
            # because the only way to see it was to SSH in and run `stat` by hand.
            # This publishes its size, row count and newest-row age as metrics so
            # the growth is a graph and an alert instead of a diagnosis.
            #
            # The query is read-only by construction — `obs.sqliteCheck` opens
            # `file:…?mode=ro&immutable=1` and passes `-readonly` — so it cannot take
            # the write lock that leaves `-wal`/`-shm` sidecars owned by the reader
            # and crash-loops bifrost on "attempt to write a readonly database"
            # (BOX-202). That is the whole reason the builder exists rather than a
            # shell one-liner in this module.
            #
            # `user = podman` is the owning account, as the contract asks. It is not
            # quite enough on its own: rootless podman stores the volume's files as
            # a uid mapped into `podman`'s *subuid* range, so `podman` cannot read
            # its own container's data. `unreadableAs` is the documented escape
            # hatch for exactly that — the check probes the file as `podman` and
            # re-execs as root when it cannot. Root is safe here only because the
            # query cannot write, which the builder guarantees. This is also why it
            # is right to state it in the option rather than discovering it as a
            # permanently red unit on the host.
            my.observability.textfileChecks.bifrost-logs-db = obs.sqliteCheck {
              name = "bifrost-logs-db";
              database = bifrostLogsDb;
              table = bifrostLogTable;
              timeColumn = bifrostLogTimeColumn;
              user = config.my.baseUsername;
              unreadableAs = bifrostLogsDb;
            };

            # The rules live beside this module, per the rules contract: they are
            # native vmalert YAML and are gathered by the observability host at
            # build time, which means adding or changing one is a `just switch` on
            # calamansi.
            my.observability.rules.bifrost = {
              files = [ ./bifrost.rules.yaml ];
              type = "metrics";
            };

            # The dashboard is BBOX-331's LLM dashboard territory, so this ticket
            # ships its own instead of editing a file another ticket owns. See
            # BOX-332.md for what BOX-331/BOX-338 need to link to it.
            my.observability.dashboards.bifrost = {
              path = ./bifrost.dashboard.json;
            };
          }
        ]
      );
    };
}
