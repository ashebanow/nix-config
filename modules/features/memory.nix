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
        # Its own bridge, not podman's default `pasta` (BOX-440). pasta copies
        # the host's `eno1` and IP into the pod's netns, so the pod's uplink is
        # the host's physical link: when that flapped on 2026-12-11 the netns
        # was left with only lo and tailscale0 and the stack went dark for 3.5
        # hours (BOX-439). A bridge gives the pod its own veth and its own
        # address. MagicDNS is unaffected — nothing on this bridge needs
        # resolving by name — so `tsAcceptDns` keeps the helper's default.
        network = "memory-internal";
        # Mnemosyne's MCP server refuses an unauthenticated request with its own
        # 401 ("missing bearer token"), which proves the request reached the
        # app; serve answers 502 when it cannot. No token, so the probe holds
        # no secret. The deep check (an MCP write/recall) is memory-health-check.
        probe = {
          path = "/health";
          status = 401;
        };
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
          secrets = [ "MNEMOSYNE_MCP_TOKEN" ];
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
      # Runs as `podman` (the unit's User=), whose user manager owns the stack;
      # the stack's helper reaches it with no polkit.
      waitForStack = pkgs.writeShellScript "memory-wait-for-stack" ''
        for _ in $(${pkgs.coreutils}/bin/seq 60); do
          ${stack.userSystemctl} is-active --quiet memory-app.service && exit 0
          ${pkgs.coreutils}/bin/sleep 1
        done
        msg="FAIL: memory-app.service not active after 60s (systemctl --user, uid ${toString stack.uid})"
        echo "[$(date -u +%Y-%m-%dT%H:%M:%SZ)] $msg" | tee -a "${dataDir}/health.log" >&2
        exit 1
      '';

      podman = "${config.virtualisation.podman.package}/bin/podman";

      # SQLite runs inside memory-app, never as the host user. The database
      # belongs to the container's user (a subuid on the host), and a host-side
      # sqlite3 that opens it while the app is down creates -wal/-shm owned by
      # `podman`, which the app then cannot write ("attempt to write a readonly
      # database"). That crash-looped memory-app on 2026-12-01. The image has
      # python3, not the sqlite3 CLI. Runs as `podman`, so XDG_RUNTIME_DIR must
      # point at its podman.
      inApp = "${podman} exec memory-app python3 -c";
      userRuntimeDir = "XDG_RUNTIME_DIR=/run/user/${toString stack.uid}";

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

        # 1. SQLite integrity, inside the app container (see inApp)
        if [ ! -f "$DB" ] || ! ${inApp} "import sqlite3; print(sqlite3.connect('/data/mnemosyne.db').execute('PRAGMA integrity_check').fetchone()[0])" 2>/dev/null | grep -qx "ok"; then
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
        REMEMBER_START=$(date -u +%Y-%m-%dT%H:%M:%SZ)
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

        # 4. The test memory was embedded. Plain recall works without
        # embeddings, so a broken embedding write is otherwise silent: BOX-360
        # logged "embedding storage failed" on every remember for days while
        # this check passed. Checks both the row and the warning, because the
        # legacy dual-write can fill memory_embeddings after the BEAM write fails.
        EMBEDDED=$(${inApp} "import sqlite3,sys; print(sqlite3.connect('/data/mnemosyne.db').execute('SELECT count(*) FROM working_memory w JOIN memory_embeddings e ON e.memory_id = w.id WHERE w.content = ?', (sys.argv[1],)).fetchone()[0])" "$TEST_CONTENT" 2>/dev/null || echo 0)
        if [ "$EMBEDDED" = "0" ]; then
          log "FAIL: Test memory has no embedding"
          exit 1
        fi
        # Fetched on its own line so a failing `podman logs` trips the ERR trap
        # rather than feeding its error text to grep and passing as 0 matches.
        APP_LOGS=$(${podman} logs --since "$REMEMBER_START" memory-app 2>&1)
        EMBED_ERRORS=$(grep -c "embedding storage failed" <<<"$APP_LOGS" || true)
        if [ "$EMBED_ERRORS" != "0" ]; then
          log "FAIL: memory-app logged $EMBED_ERRORS embedding storage failure(s) since $REMEMBER_START"
          exit 1
        fi

        log "PASS: integrity OK, MCP functional, write/recall verified, embedding stored"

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
            # Container-state and reachability alerts come with the stack
            # (lib/tailscale-sidecar-stack.nix, BOX-365).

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
              ];
              serviceConfig = {
                Type = "oneshot";
                User = cfg.baseUsername;
                Environment = [
                  "SECRETSPEC_FILE=${config.my.secretspecManifest}"
                  "SECRETSPEC_PROVIDER=bws-service"
                  userRuntimeDir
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
              # Through the app container (see inApp), so it needs memory-app up. If
              # it is down the backup fails, and the failed unit alerts, rather than
              # opening the database as the host user. The backup file is written as
              # the container's user into the bind-mounted backups dir (0777).
              serviceConfig = {
                Type = "oneshot";
                User = cfg.baseUsername;
                Environment = [ userRuntimeDir ];
              };
              script = ''
                set -euo pipefail
                DB="${dataDir}/mnemosyne.db"
                BACKUP="${backupDir}/mnemosyne-$(date +%Y%m%d).db"
                RETENTION_DAYS=7

                if [ -f "$DB" ]; then
                  ${inApp} "import sqlite3, sys; d = sqlite3.connect(sys.argv[1]); sqlite3.connect('/data/mnemosyne.db').backup(d); d.close()" "/data/backups/$(basename "$BACKUP")"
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
