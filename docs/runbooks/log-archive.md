# Runbook: daily redacted log archive to storage2 (BOX-337)

Every day calamansi exports the previous **UTC** day of logs from VictoriaLogs,
with secrets redacted, to storage2's archive share. Day-files are kept 3
years. Config: `modules/features/observability-log-archive.nix` (the share and
its automount are BOX-336's, `modules/features/observability-archive.nix`).

| What | Where |
| --- | --- |
| Share | `10.40.0.59:<my.observabilityArchiveExport>` (NFSv3), automounted at `/mnt/archive` |
| Day-files | `/mnt/archive/logs/YYYY/MM/DD.jsonl.zst` (UTC days, one JSON object per log) |
| Job | `observability-log-archive.service`, timer `01:30 UTC` daily, `Persistent` |
| Catch-up | each run also exports any missing day of the past 7 |
| Retention | day-files older than 1096 days are deleted by each run |
| Success stamp | `/var/lib/observability-archive/logs.last-success` |
| Alert | `ArchiveOrBackupStale{kind="logs"}`, 2 days after the last success |

Lines in a day-file are in VictoriaLogs' storage order, not strictly by time.
Sort on `_time` when it matters (examples below).

## What redaction does and does not do

Redaction happens at export; the live store (90 days) is not redacted.
Patterns are the built-in list in the module plus every agent host's
`my.observability.redactions`, applied to each log's string values. A match is
replaced by `[REDACTED]`, keeping the keyword (`password=[REDACTED]`,
`Authorization: Bearer [REDACTED]`).

It removes known **shapes**: keyword assignments (`password=`, `api_key:`,
`token=`, `-e FOO_API_KEY=`), `Authorization`/`Bearer`, vendor prefixes
(`sk-`, `ghp_`, `xox?-`, `AKIA`, `AIza`, `glpat-`, `tskey-`, BWS tokens), JWTs,
`user:password@` in URLs, and a PEM private key within one log line.

It does **not** remove a credential with no recognisable prefix and no keyword
beside it, nor a PEM key printed over several lines (journald stores each line
as its own log). Treat the archive as "logs with common credential shapes
removed", not as secret-free. It also over-redacts a little, e.g. the word after
`determinate_nixd::auth::static_token:`.

If a secret shows up in a day-file: add a pattern (feature-specific ones go in
that feature's `my.observability.redactions`), deploy calamansi, re-export the
affected days (below), and rotate the secret.

## Before the first run

BOX-336's runbook (`docs/runbooks/metrics-backup.md`, "Before the first run" and
"Check the mount") covers the share. Nothing else is needed.

## Run an export now

```sh
sudo systemctl start observability-log-archive
journalctl -u observability-log-archive -e      # "exported YYYY-MM-DD to …" per missing day
cat /var/lib/observability-archive/logs.last-success   # recent Unix time
ls -l /mnt/archive/logs/$(date -u -d yesterday +%Y/%m/%d).jsonl.zst
```

Re-running is a no-op for days that already have a file:

```sh
sha256sum /mnt/archive/logs/$(date -u -d yesterday +%Y/%m/%d).jsonl.zst
sudo systemctl start observability-log-archive
sha256sum /mnt/archive/logs/$(date -u -d yesterday +%Y/%m/%d).jsonl.zst   # unchanged
```

## Re-export a day

To replace a day-file (new redaction pattern; logs that arrived late after an
outage), pass the UTC days. Only closed days (before today, UTC) are accepted,
and only days still in VictoriaLogs (90 days) have anything to export.

A plain run only looks back 7 days (the catch-up window). After an outage
longer than that, name the older missing days the same way; each is exported
only if it has no day-file or is named.

```sh
exe=$(systemctl show observability-log-archive -p ExecStart --value | grep -o '/nix/store/[^ ;]*/bin/observability-log-archive' | head -1)
cd /mnt/archive   # keeps the share mounted for the run
sudo env $(systemctl show observability-log-archive -p Environment --value) "$exe" 2026-11-26 2026-11-27
```

## Read the archive back

One day with `jq`:

```sh
f=/mnt/archive/logs/2026/11/27.jsonl.zst
zstdcat $f | jq -c 'select(.CONTAINER_NAME == "bifrost-app") | {_time, _msg}' | head
zstdcat $f | jq -s -c 'sort_by(._time)[] | {_time, _HOSTNAME, _msg}' | tail     # by time (loads the day into memory)
```

Pick a container by `CONTAINER_NAME`, not by unit. The tailscale-sidecar
stacks' containers run as the `podman` user, so every one of them has
`_SYSTEMD_UNIT` = `user@1001.service`. Since the quadlet migration (BOX-361,
2026-12-02) the per-container unit is in `_SYSTEMD_USER_UNIT`
(`bifrost-app.service`); before it, and for a container restarted by hand
since, that field is a transient `podman-<pid>.scope`. `CONTAINER_NAME` is the
one filter that works across both.

Many days with DuckDB (`nix shell nixpkgs#duckdb`):

```sql
SELECT _time, _HOSTNAME, _SYSTEMD_UNIT, _msg
FROM read_json_auto('/mnt/archive/logs/2026/11/*.jsonl.zst', format = 'newline_delimited', compression = 'zstd', union_by_name = true)
WHERE _msg ILIKE '%oom%'
ORDER BY _time;
```

Or re-ingest into a scratch VictoriaLogs and use LogsQL. Never into the live
store:

```sh
vl=$(systemctl show victorialogs -p ExecStart --value | grep -o '/nix/store/[^ ]*/bin' | head -1)
scratch=$(mktemp -d /var/tmp/vlrestore.XXXX)
$vl/victoria-logs -storageDataPath=$scratch -httpListenAddr=127.0.0.1:19428 -retentionPeriod=100y &
zstdcat /mnt/archive/logs/2026/11/27.jsonl.zst \
  | curl -sS -X POST -H 'Content-Type: application/stream+json' --data-binary @- \
      'http://127.0.0.1:19428/insert/jsonline?_stream_fields=_HOSTNAME,_SYSTEMD_UNIT,_SYSTEMD_USER_UNIT'
curl -sS -X POST http://127.0.0.1:19428/internal/force_flush; sleep 2
curl -s http://127.0.0.1:19428/select/logsql/query --data-urlencode 'query=* | stats count()'
kill %1; rm -rf "$scratch"
```

## Prove the stale alert

Pretend the last success was three days ago, then publish:

```sh
date -d '3 days ago' +%s | sudo tee /var/lib/observability-archive/logs.last-success
sudo systemctl start textfile-check-archive-logs
```

`ArchiveOrBackupStale{kind="logs"}` (warning) fires within a couple of
minutes. Restore it with a real run (`systemctl start observability-log-archive`).

A single missed run does not alert: the next run catches the day up within
the 2-day allowance. Two in a row do.

## If the export fails

- `journalctl -u observability-log-archive`: a failed run leaves no partial
  day-file (temp file, then rename) and does not move the stamp. A day that
  fails does not stop the others: the run exports every day it can, then ends
  with `failed: no day-file written for <days>`.
- `error: … wrote N lines, VictoriaLogs holds M`: the day's stream ended short
  without an error, or rows for that day landed mid-export. The next run
  retries it.
- `curl: (56) chunk hex-length char not a hex digit` (or another curl error
  after the response started): VictoriaLogs cut the query off and wrote its
  error into the body. `journalctl -u victorialogs` says why; "couldn't be
  executed in N seconds" is `-search.maxQueryDuration` (30 s). The export
  spools each hour at the store's speed before redacting it, so only an hour
  too big to *read* in 30 s hits that now (BOX-420: a 735k-line day read in
  3 s; it failed only while the redactor was reading straight off the stream).
  The `timeout` query arg cannot raise the limit.
- `input line N is not JSON`: the VictoriaLogs stream changed shape; check
  `journalctl -u victorialogs`.
- `error: … has no logs in VictoriaLogs`: that closed UTC day came back with
  no rows. The run exports every other day, then fails without writing a
  day-file for it or moving the stamp, and every later run retries it until
  it leaves the 7-day catch-up window, so `ArchiveOrBackupStale{kind="logs"}`
  stays firing that long. Query the store for that day
  (`_time:[2026-11-20T00:00:00Z, 2026-11-21T00:00:00Z) | stats count()`). If
  the logs really are gone (calamansi was off all day), there is nothing to
  recover: silence the alert until the day ages out of the window.
