# The daily redacted log archive (BOX-337): every closed UTC day of logs in
# VictoriaLogs, exported to storage2 as `logs/YYYY/MM/DD.jsonl.zst` and kept
# for `retentionDays` (3 years).
#
# It plugs into BOX-336's archive (modules/features/observability-archive.nix)
# and adds only a job: the share, its automount, the stamp directory and the
# `ArchiveOrBackupStale` rule are that module's. Same flag, same mount point.
#
# ## A run
#
#   1. For each of the past `catchUpDays` UTC days with no day-file yet (and
#      for each day named on the command line, which is re-exported even if
#      present): query VictoriaLogs for `_time:[day, day+1)`, redact, zstd,
#      write a temp file beside the target, rename it into place. A day-file
#      therefore exists only when complete, and a plain re-run is a no-op —
#      the idempotency the ticket asks for.
#   2. Delete day-files older than the retention, by the date in their path.
#   3. ExecStartPost moves the `logs` success stamp; the freshness check
#      publishes it, and the generic stale rule fires after 2 days without.
#
# A closed day for which VictoriaLogs returns no rows at all is a failure, not
# an empty day-file: the run exports what it can, then exits non-zero, so the
# stamp stays put and the day is retried by every run until it leaves the
# catch-up window. A healthy host logs every day; an empty one is lost data.
#
# Today is never exported (it is not closed), and the catch-up window is why
# one missed run heals itself instead of leaving a hole.
#
# ## Redaction
#
# At export, never in the live store: VictoriaLogs keeps 90 days on calamansi
# for debugging; only the 3-year off-host copy is redacted. The redactor
# (log-archive-redact.py) runs Python regexes over each log's decoded string
# values, so its output is valid JSON by construction. Patterns are the
# built-in list below plus every agent host's `my.observability.redactions`,
# gathered at build time (`obs.agentHostsOf`, the same set the rules come
# from) and compiled at build time, so a bad pattern fails the build.
#
# A pattern list removes known *shapes*. A credential with no recognisable
# prefix and no keyword beside it survives; the archive is "logs with common
# credential shapes removed", and the runbook says so.
#
# ## Runs as root
#
# Like the metrics backup: it writes to the NFS share (root_squash is an
# on-host check, BOX-333) and the root-owned stamp directory. It reads
# VictoriaLogs over loopback HTTP only.
{ inputs, ... }:
{
  my.modules.nixos.observability-log-archive =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      obs = import ../../lib/observability.nix { inherit lib; };
      cfg = config.my;

      archiveDir = obs.archivePath;
      logsDir = "${archiveDir}/logs";

      # When the export runs and how old its newest success may get before
      # ArchiveOrBackupStale fires. Day-files are UTC days, so it runs 90
      # minutes after a UTC day closes, leaving the agents' journal uploads
      # time to land. 2 days is BOX-320's "no success in 2 days": one missed
      # run is healed by the next (catch-up) before it fires; two in a row
      # alert. The timer is Persistent, so a run missed while the host was off
      # happens at the next boot.
      schedule = "*-*-* 01:30:00 UTC";
      maxAgeSeconds = 2 * 86400;

      # BOX-319's three years, plus a leap day. Each run deletes day-files
      # older than this, by the date in their path (not their mtime).
      retentionDays = 1096;

      # Missing days this far back are exported by any run. A week covers a
      # host that was off for a few days; it must stay well under the
      # VictoriaLogs retention (90 days), or old days would export empty.
      catchUpDays = 7;

      # ── Built-in redactions ─────────────────────────────────────────
      #
      # Python `re`; `(?P<secret>…)` limits the replacement to that group.
      # Each is checked against a planted example in the contract test.
      builtinRedactions = [
        # `password=…`, `api_key: …`, `"token": "…"`, `client_secret=…`. The
        # keyword must be followed by `:` or `=`, so `n_tokens = 512` (llama.cpp)
        # and prose survive.
        ''(?i)(?:password|passwd|passphrase|secret|token|api[_-]?key|apikey|access[_-]?key|private[_-]?key|credentials?)["']?\s*[:=]\s*["']?(?P<secret>[^\s"',;&]+)''
        # The same keywords as a separate CLI argument: `--password hunter2`.
        # Not `--secret`: podman's `--secret <name>` names a secret, and the
        # live logs are full of it.
        ''(?i)--(?:password|passwd|passphrase|token|api-?key)\s+(?P<secret>[^\s"']+)''
        # `Authorization: Bearer …` (header and scheme survive).
        ''(?i)\bauthorization["']?\s*[:=]\s*["']?(?:(?:bearer|basic|digest|token)\s+)?(?P<secret>[^\s"',;]+)''
        ''(?i)\bbearer\s+(?P<secret>[A-Za-z0-9._~+/=-]{16,})''
        # Vendor prefixes: OpenAI/Anthropic, GitHub, Slack, AWS, Google,
        # GitLab, Tailscale, Bitwarden Secrets Manager access tokens.
        ''\b(?:sk|rk)-[A-Za-z0-9_-]{20,}''
        ''\bgh[pousr]_[A-Za-z0-9]{30,}''
        ''\bgithub_pat_[A-Za-z0-9_]{30,}''
        ''\bxox[abprs]-[A-Za-z0-9-]{10,}''
        ''\b(?:AKIA|ASIA)[0-9A-Z]{16}\b''
        ''\bAIza[0-9A-Za-z_-]{35}''
        ''\bglpat-[A-Za-z0-9_-]{20,}''
        ''\btskey-[A-Za-z0-9-]{10,}''
        ''\b0\.[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\.[A-Za-z0-9]+:[A-Za-z0-9+/=]+''
        # JSON Web Tokens: three base64url segments, the first a `{"`.
        ''\beyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}''
        # `scheme://user:password@host` (scheme, user and host survive).
        ''(?i)\b[a-z][a-z0-9+.-]*://[^/\s:@"']+:(?P<secret>[^/\s@"']+)@''
        # A PEM private key within one log line. journald splits a multi-line
        # write into lines, so a key printed to stdout is NOT caught; see the
        # runbook.
        ''(?s)-----BEGIN [A-Z ]*PRIVATE KEY-----(?P<secret>.*?)-----END [A-Z ]*PRIVATE KEY-----''
      ];

      agentHosts = obs.agentHostsOf {
        gatheredHosts = cfg.observabilityGatheredHosts;
        selfHosts = inputs.self.nixosConfigurations;
      };
      gatheredRedactions = lib.concatMapAttrs (
        hostName: host:
        lib.mapAttrs' (
          name: redaction: lib.nameValuePair "${hostName}-${name}" redaction.patterns
        ) host.config.my.observability.redactions
      ) agentHosts;

      redactor = pkgs.writers.writePython3Bin "log-archive-redact" {
        flakeIgnore = [ "E501" ];
      } (builtins.readFile ./log-archive-redact.py);

      # Compiled at build time: a pattern that does not compile fails here.
      redactionsFile =
        pkgs.runCommand "log-archive-redactions.json"
          {
            patterns = builtins.toJSON ({ builtin = builtinRedactions; } // gatheredRedactions);
            passAsFile = [ "patterns" ];
          }
          ''
            ${lib.getExe redactor} --check "$patternsPath"
            cp "$patternsPath" "$out"
          '';

      vlUrl = "http://127.0.0.1:${toString cfg.observabilityLogsPort}";

      exporter = pkgs.writeShellApplication {
        name = "observability-log-archive";
        runtimeInputs = [
          pkgs.coreutils
          pkgs.curl
          pkgs.findutils
          pkgs.zstd
          redactor
        ];
        text = ''
          # Environment (set by the unit; the contract test points the first
          # two at a scratch VictoriaLogs and directory):
          #   LOG_ARCHIVE_URL  LOG_ARCHIVE_DIR  LOG_ARCHIVE_REDACTIONS
          #   LOG_ARCHIVE_RETENTION_DAYS  LOG_ARCHIVE_CATCH_UP_DAYS
          # Arguments: UTC days (YYYY-MM-DD) to (re-)export even if present.
          url=$LOG_ARCHIVE_URL
          dir=$LOG_ARCHIVE_DIR
          today=$(date -u +%F)
          # Days that came back empty. The run carries on (other days and
          # retention still happen) and fails at the end.
          empty_days=()

          dayfile() { echo "$dir/''${1:0:4}/''${1:5:2}/''${1:8:2}.jsonl.zst"; }

          export_day() {
            local day=$1 next file tmp
            next=$(date -u -d "$day + 1 day" +%F)
            file=$(dayfile "$day")
            mkdir -p "$(dirname "$file")"
            tmp=$(mktemp "$(dirname "$file")/.$(basename "$file").XXXXXX")
            # shellcheck disable=SC2064 # expand now: $tmp is local
            trap "rm -f '$tmp'" EXIT
            curl -sS --fail --no-buffer "$url/select/logsql/query" \
              --data-urlencode "query=_time:[''${day}T00:00:00Z, ''${next}T00:00:00Z)" \
              | log-archive-redact "$LOG_ARCHIVE_REDACTIONS" \
              | zstd -q -12 -T0 > "$tmp"
            zstd -tq "$tmp"
            # Every closed day has logs on a healthy host, so none means they
            # were lost (or never arrived). Not a day-file: no file means the
            # next run retries it, and the failed run keeps the stamp still so
            # the stale alert says so.
            if [ "$(zstd -dc "$tmp" | head -c 1 | wc -c)" -eq 0 ]; then
              echo "error: $day has no logs in VictoriaLogs; no day-file written" >&2
              rm -f "$tmp"
              trap - EXIT
              empty_days+=("$day")
              return 0
            fi
            chmod 0644 "$tmp"
            mv -f "$tmp" "$file"
            trap - EXIT
            echo "exported $day to $file"
          }

          valid_day() {
            [[ $1 =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] && [ "$(date -u -d "$1" +%F 2>/dev/null)" = "$1" ]
          }

          for day in "$@"; do
            if ! valid_day "$day"; then
              echo "not a day (YYYY-MM-DD): $day" >&2; exit 2
            fi
            if [[ ! $day < $today ]]; then
              echo "refusing to export $day: only closed UTC days (before $today) are archived" >&2; exit 2
            fi
          done

          for day in "$@"; do export_day "$day"; done
          for i in $(seq "$LOG_ARCHIVE_CATCH_UP_DAYS" -1 1); do
            day=$(date -u -d "$today - $i days" +%F)
            [ -e "$(dayfile "$day")" ] || export_day "$day"
          done

          # Retention, by the date in the path. Anything that is not a
          # day-file is left alone.
          cutoff=$(date -u -d "$today - $LOG_ARCHIVE_RETENTION_DAYS days" +%F)
          find "$dir" -mindepth 3 -maxdepth 3 -type f -name '[0-9][0-9].jsonl.zst' -print0 |
            while IFS= read -r -d "" f; do
              rel=''${f#"$dir"/}
              day="''${rel:0:4}-''${rel:5:2}-''${rel:8:2}"
              if valid_day "$day" && [[ $day < $cutoff ]]; then
                echo "retention: deleting $f"
                rm -f "$f"
              fi
            done
          find "$dir" -mindepth 1 -type d -empty -delete
          # Temp files of a run that was killed outright (no EXIT trap).
          find "$dir" -name '.*.jsonl.zst.*' -mmin +1440 -delete

          if [ ''${#empty_days[@]} -gt 0 ]; then
            echo "failed: no logs in VictoriaLogs for ''${empty_days[*]}" >&2
            exit 1
          fi
        '';
      };
    in
    {
      config = lib.mkIf cfg.observabilityArchive {
        systemd.services.observability-log-archive = {
          description = "Export closed days of logs, redacted, to the storage2 archive";
          requires = [ "victorialogs.service" ];
          after = [ "victorialogs.service" ];
          # As the metrics backup: require the mount itself, and sit in it so
          # the idle timeout cannot expire it mid-run.
          unitConfig.RequiresMountsFor = [ archiveDir ];
          environment = {
            LOG_ARCHIVE_URL = vlUrl;
            LOG_ARCHIVE_DIR = logsDir;
            LOG_ARCHIVE_REDACTIONS = "${redactionsFile}";
            LOG_ARCHIVE_RETENTION_DAYS = toString retentionDays;
            LOG_ARCHIVE_CATCH_UP_DAYS = toString catchUpDays;
          };
          serviceConfig = {
            Type = "oneshot";
            WorkingDirectory = archiveDir;
            ExecStart = lib.getExe exporter;
            ExecStartPost = pkgs.writeShellScript "observability-log-archive-record" (
              obs.recordArchiveSuccess "logs"
            );
            TimeoutStartSec = "2h";
            Nice = 10;
            IOSchedulingClass = "idle";
            ProtectSystem = "full";
            ProtectHome = true;
            PrivateTmp = true;
            NoNewPrivileges = true;
          };
        };

        systemd.timers.observability-log-archive = {
          wantedBy = [ "timers.target" ];
          timerConfig = {
            OnCalendar = schedule;
            Persistent = true;
          };
        };

        my.observability.textfileChecks.archive-logs = obs.archiveFreshnessCheck {
          kind = "logs";
          inherit maxAgeSeconds;
        };
      };
    };
}
