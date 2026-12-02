# Mnemosyne memory module — single-binary SQLite memory for AI agents.
#
# Image: custom (Python 3.12 + mnemosyne-memory[embeddings])
#   - Local-first, zero external dependencies
#   - SQLite-backed with vector search (sqlite-vec)
#   - MCP server over Streamable HTTP
#   - https://mnemosyne.site
#
# Access: https://memory.fluffy-walleye.ts.net (Tailscale-only)
#
# Database: /var/lib/mnemosyne/mnemosyne.db (WAL mode)
# Backups:  /var/lib/mnemosyne/backups/ (daily, 7-day retention)
_: {
  my.modules.nixos.memory =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      cfg = config.my;
      mkStack = import ../../lib/tailscale-sidecar-stack.nix { inherit lib pkgs config; };
      imageDir = ../../containers/mnemosyne;
      imageHash = builtins.substring 0 12 (
        builtins.hashFile "sha256" ../../containers/mnemosyne/Dockerfile
      );
      stack = mkStack {
        name = "memory";
        scope = "memory";
        secretVars = [
          "MEMORY_TS_AUTHKEY"
          "MNEMOSYNE_MCP_TOKEN"
        ];
        tsAuthKeyVar = "MEMORY_TS_AUTHKEY";
        tsHostname = "memory";
        # `<compose project>_<volume>`: the volume podman-compose created.
        # It holds the tailnet identity; renaming it re-registers the node.
        tsStateVolume = "memory_ts-state";
        serveTarget = "http://localhost:8000";
        # Pinned: the sidecar was running :latest at v1.98.4 (same image as
        # bifrost's pin) when this migrated, so nothing changes version.
        tsImage = "docker.io/tailscale/tailscale:v1.98.4";
        # The app image, built from the repo Dockerfile. The tag carries the
        # Dockerfile's hash, so editing it changes memory-app's unit text (which
        # restarts it) and the build unit's text (which rebuilds). It rebuilds
        # on a Dockerfile change only, so the Dockerfile pins what it installs.
        builds.mnemosyne = {
          File = "${imageDir}/Dockerfile";
          SetWorkingDirectory = "${imageDir}";
          ImageTag = "localhost/mnemosyne-memory:${imageHash}";
        };
        app = {
          secretEnv = [ "MNEMOSYNE_MCP_TOKEN" ];
          containerConfig = {
            Image = config.virtualisation.quadlet.builds.mnemosyne.ref;
            Volume = [ "${dataDir}:/data" ];
            Environment = {
              MNEMOSYNE_DATA_DIR = "/data";
              # Embedding model: local fastembed (bge-small-en-v1.5, 384-dim, ~133MB)
              MNEMOSYNE_EMBEDDING_MODEL = "BAAI/bge-small-en-v1.5";
              # LLM consolidation: disabled (Hermes handles LLM, this is storage only)
              MNEMOSYNE_LLM_ENABLED = "false";
              # Vector compression: int8 (384 bytes/vector, good balance)
              MNEMOSYNE_VEC_TYPE = "int8";
              # Working memory: 10K max items, 24h TTL for unconsolidated
              MNEMOSYNE_WM_MAX_ITEMS = "10000";
              MNEMOSYNE_WM_TTL_HOURS = "24";
              # Episodic memory: 50K max entries
              MNEMOSYNE_EP_LIMIT = "50000";
              # Recency halflife: 1 week
              MNEMOSYNE_RECENCY_HALFLIFE = "168";
            };
          };
        };
      };
      dataDir = "/var/lib/mnemosyne";
      backupDir = "${dataDir}/backups";
      # Runs as `podman` (the unit's User=), whose user manager owns the stack:
      # `systemctl --user` reaches it through XDG_RUNTIME_DIR, with no polkit.
      waitForStack = pkgs.writeShellScript "memory-wait-for-stack" ''
        export XDG_RUNTIME_DIR="/run/user/${toString stack.uid}"
        for _ in $(${pkgs.coreutils}/bin/seq 60); do
          ${pkgs.systemd}/bin/systemctl --user is-active --quiet memory-app.service && exit 0
          ${pkgs.coreutils}/bin/sleep 1
        done
        msg="FAIL: memory-app.service not active after 60s (systemctl --user, uid ${toString stack.uid})"
        echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $msg" | tee -a "${dataDir}/health.log" >&2
        exit 1
      '';

      # End-to-end health check script. Runs via `secretspec run -S memory`,
      # which injects MNEMOSYNE_MCP_TOKEN into the environment.
      healthCheckScript = pkgs.writeShellScript "memory-health-check" ''
        set -euo pipefail
        DB="${dataDir}/mnemosyne.db"
        BASE="https://memory.fluffy-walleye.ts.net"
        TIMESTAMP=$(date -u +%s)
        HEALTH_LOG="${dataDir}/health.log"
        FAILURES_FILE="${dataDir}/consecutive_failures"
        MCP_TOKEN="$MNEMOSYNE_MCP_TOKEN"

        log() { echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $*" | tee -a "$HEALTH_LOG"; }
        # Every exit path must leave a line in the journal: without this, a
        # command tripping `set -e` kills the unit with no output at all. Only
        # the line number is logged — $BASH_COMMAND would carry the MCP token.
        trap 'log "FAIL: unexpected error (exit $?) at line $LINENO"' ERR

        # 1. SQLite integrity
        if [ ! -f "$DB" ] || ! sqlite3 "$DB" "PRAGMA integrity_check;" 2>/dev/null | grep -q "ok"; then
          log "FAIL: SQLite integrity check failed"
          exit 1
        fi

        # 2+3. SSE reachability + MCP round-trip
        # SSE session must stay alive during POST requests
        SSE_OUT=$(mktemp)
        curl -sfN "$BASE/sse" -H "Authorization: Bearer $MCP_TOKEN" > "$SSE_OUT" 2>/dev/null &
        SSE_PID=$!
        sleep 2

        SESSION_ID=$(grep -o 'session_id=[^&"]*' "$SSE_OUT" 2>/dev/null | head -1 | cut -d= -f2 | tr -d '\r\n ' || true)
        if [ -z "$SESSION_ID" ]; then
          kill $SSE_PID 2>/dev/null || true
          rm -f "$SSE_OUT"
          log "FAIL: Could not obtain SSE session ID"
          exit 1
        fi
        AUTH="-H 'Authorization: Bearer $MCP_TOKEN'"
        MCP="curl -sf -X POST \"$BASE/messages/?session_id=$SESSION_ID\" -H 'Content-Type: application/json' $AUTH"

        # Initialize
        eval "$MCP -d '{\"jsonrpc\":\"2.0\",\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2024-11-05\",\"capabilities\":{},\"clientInfo\":{\"name\":\"health-check\",\"version\":\"1.0\"}},\"id\":1}'" >/dev/null 2>&1 || true

        # Wait for init response on SSE stream before sending tools/call
        INIT_OK=false
        for i in $(seq 1 10); do
          if grep -q '"id":1' "$SSE_OUT" 2>/dev/null; then INIT_OK=true; break; fi
          sleep 0.5
        done
        if ! $INIT_OK; then
          kill $SSE_PID 2>/dev/null || true; rm -f "$SSE_OUT"
          log "FAIL: MCP initialize timed out"
          exit 1
        fi

        # Write test memory
        TEST_CONTENT="health-check-ping-$TIMESTAMP"
        eval "$MCP -d '{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"mnemosyne_remember\",\"arguments\":{\"content\":\"$TEST_CONTENT\",\"source\":\"health-check\"}},\"id\":2}'" >/dev/null 2>&1 || true
        # Wait for remember response on SSE stream
        for i in $(seq 1 10); do
          if grep -q '"id":2' "$SSE_OUT" 2>/dev/null; then break; fi
          sleep 0.5
        done

        # Recall
        eval "$MCP -d '{\"jsonrpc\":\"2.0\",\"method\":\"tools/call\",\"params\":{\"name\":\"mnemosyne_recall\",\"arguments\":{\"query\":\"$TEST_CONTENT\"}},\"id\":3}'" >/dev/null 2>&1 || true
        # Wait for recall response
        for i in $(seq 1 10); do
          if grep -q '"id":3' "$SSE_OUT" 2>/dev/null; then break; fi
          sleep 0.5
        done

        kill $SSE_PID 2>/dev/null || true
        RESULT=$(cat "$SSE_OUT" 2>/dev/null)
        rm -f "$SSE_OUT"

        if ! echo "$RESULT" | grep -q "$TEST_CONTENT"; then
          log "FAIL: Write/recall test failed — SSE stream was $(echo "$RESULT" | wc -c) bytes"
          exit 1
        fi

        log "PASS: integrity OK, MCP functional, write/recall verified"

        # Reset consecutive failures
        echo 0 > "$FAILURES_FILE"

        # Rotate log
        tail -n 500 "$HEALTH_LOG" > "$HEALTH_LOG.tmp" 2>/dev/null
        mv "$HEALTH_LOG.tmp" "$HEALTH_LOG" 2>/dev/null || true
      '';
    in
    {
      config = lib.mkIf cfg.memory (
        lib.mkMerge [
          # ── Mnemosyne stack: a quadlet pod (docs/adr/0007) ───────
          # memory-ts (tailscale sidecar) and memory-app share the netns of the
          # `memory` pod, so restarting either keeps them in one namespace.
          stack.config
          {
            # The stack's units are in the podman *user* manager, which
            # node_exporter's systemd collector cannot see, so liveness is
            # alerted from the podman exporter instead (memory.rules.yaml).
            my.observability.rules.memory = {
              files = [ ./memory.rules.yaml ];
              type = "metrics";
            };

            # Data directory and backup directory
            systemd.tmpfiles.rules = [
              "d ${dataDir} 0777 ${cfg.baseUsername} ${cfg.baseUsername} -"
              "d ${backupDir} 0777 ${cfg.baseUsername} ${cfg.baseUsername} -"
            ];

            # ── Health check (systemd timer, every 30 min) ────────────
            systemd.services.memory-health-check = {
              description = "Mnemosyne end-to-end health check";
              # No `after`/`requires`: the stack's units live in the podman user
              # manager, which system units cannot name. The ExecStartPre below is
              # the substitute: it waits (bounded) for memory-app to be active, so
              # a check that fires just after boot or a deploy does not report a
              # stack that is merely starting, and fails with a logged reason if
              # it never comes up.
              path = [
                pkgs.secretspec
                pkgs.bws
                pkgs.curl
                pkgs.sqlite
              ];
              serviceConfig = {
                Type = "oneshot";
                User = cfg.baseUsername;
                Environment = [
                  "SECRETSPEC_FILE=${config.my.secretspecManifest}"
                  "SECRETSPEC_PROVIDER=bws-service"
                ];
                LoadCredential = [
                  "access_token:${config.my.bwsAccessTokenFile}"
                ];
                ExecStartPre = waitForStack;
                ExecStart = "${pkgs.secretspec}/bin/secretspec run -P production -S memory -- ${healthCheckScript}";
                # Journal lines would otherwise be tagged `secretspec`, the exec'ing process.
                SyslogIdentifier = "memory-health-check";
              };
            };

            systemd.timers.memory-health-check = {
              description = "Mnemosyne health check timer";
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnCalendar = "*:0/30";
                RandomizedDelaySec = 60;
                Persistent = true;
              };
            };

            # ── Daily SQLite backup ───────────────────────────────────
            systemd.services.memory-backup = {
              description = "Daily Mnemosyne database backup";
              # No ordering on the stack: the backup reads the SQLite file directly,
              # and `.backup` is safe while the app has it open.
              path = [ pkgs.sqlite ];
              serviceConfig = {
                Type = "oneshot";
                User = cfg.baseUsername;
              };
              script = ''
                set -euo pipefail
                DB="${dataDir}/mnemosyne.db"
                BACKUP="${backupDir}/mnemosyne-$(date +%Y%m%d).db"
                RETENTION_DAYS=7

                if [ -f "$DB" ]; then
                  sqlite3 "$DB" ".backup '$BACKUP'"
                  echo "Backup created: $BACKUP ($(stat -c%s "$BACKUP") bytes)"

                  # Rotate old backups
                  find "${backupDir}" -name "mnemosyne-*.db" -mtime +$RETENTION_DAYS -delete 2>/dev/null || true
                else
                  echo "No database to back up (not yet created)"
                fi
              '';
            };

            systemd.timers.memory-backup = {
              description = "Daily Mnemosyne database backup";
              wantedBy = [ "timers.target" ];
              timerConfig = {
                OnCalendar = "daily";
                RandomizedDelaySec = 1800;
                Persistent = true;
              };
            };
          }
        ]
      );
    };
}
