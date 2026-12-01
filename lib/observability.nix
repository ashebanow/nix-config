# Rendering helpers for the `my.observability` option set.
#
# These turn the collections declared in lib/my-options-module.nix into the
# native config formats the services actually read: Prometheus scrape config
# for vmagent, and Grafana provisioning for the host. The point of keeping them
# here rather than inline in a module is that two consumers need the same
# shape — the agent renders what it scrapes, the host renders what it gathers
# from everyone — and a single implementation cannot drift from itself.
#
# The textfile-check builders (BOX-332's `sqliteCheck` and `textfileScript`) are
# here for the same reason: the agent renders the runner, and the contract test
# and a feature module both reason about the same rendered script.
{ lib }:
rec {
  # ── Scrape targets ────────────────────────────────────────────────────
  #
  # One `scrape_configs` entry per named target. The entry's name is the
  # `job_name`, which is what a dashboard filters on, so it is deliberately
  # the key from `my.observability.scrapeTargets` and nothing else.
  #
  # `targets` is a list even for a single address because that is what
  # Prometheus' config requires; the option takes a string and may carry
  # several comma-separated addresses for a multi-instance service.
  scrapeTargetToJob =
    name: target:
    let
      hosts = map (s: lib.trim s) (lib.splitString "," target.address);
      staticConfig = {
        targets = hosts;
      }
      // lib.optionalAttrs (labelsWithoutInstance != { }) {
        labels = labelsWithoutInstance;
      };
      # `instance`, when declared, is applied by the relabel rule instead of as a
      # static label: Prometheus rejects a static label that collides with a
      # relabel target, and keeping one path for it means the override cannot
      # silently disagree with the relabel below.
      labelsWithoutInstance = builtins.removeAttrs target.labels [ "instance" ];
    in
    {
      job_name = name;
      metrics_path = target.metricsPath;
      static_configs = [ staticConfig ];
      # `instance` names what is monitored, not the loopback port the exporter
      # happens to sit on. A target may override it by setting `instance` in its
      # `labels`, which is how storage2 reports the NAS address rather than the
      # local exporter: that target scrapes `127.0.0.1:9116/snmp?target=<nas>`,
      # so the declared address says nothing about which device is behind it.
      relabel_configs = [ (rewriteInstanceTo (target.labels.instance or (lib.head hosts))) ];
    }
    // lib.optionalAttrs (target.interval != null) { scrape_interval = target.interval; }
    // lib.optionalAttrs (target.scrapeTimeout != null) { scrape_timeout = target.scrapeTimeout; };

  # `scrapeTargets` attrset -> the `scrape_configs` list vmagent reads.
  # Sorted by name so the rendered config is byte-stable: an attrset's order
  # is not defined, and a config that reorders on every eval would restart
  # vmagent for no reason and make the diff worthless.
  renderScrapeConfigs = scrapeTargets: lib.mapAttrsToList scrapeTargetToJob scrapeTargets;

  # ── Why `instance` is rewritten ────────────────────────────────────────
  #
  # Every exporter these agents scrape binds to loopback, so Prometheus records
  # `instance` as the address it dialled: `127.0.0.1:9100`, `127.0.0.1:9882`,
  # `127.0.0.1:9116`. That is literally true and completely useless — the value
  # is identical on every host and carries no information a reader can act on,
  # yet it is the label stock Grafana panels put in legends and the label the
  # alert templates interpolate, so the noisy value ends up in front of a human:
  #
  #   "The SNMP poll of 127.0.0.1:9116 has failed for at least 10 minutes."
  #
  #   ...which names the exporter, not the NAS at 10.40.0.59 that is down.
  #
  # So `instance` is relabelled per job to the thing being monitored:
  #
  #   job="node"           -> instance = the host's own name
  #   job="storage2"       -> instance = the device address (10.40.0.59)
  #   job="<other target>" -> instance = the target address as declared
  #
  # `host` stays the collector, which is what separates one agent's series from
  # another's. `instance` becomes the monitored subject, which is what dashboards
  # and alerts should show. The two are different questions and now have
  # different labels.
  #
  # Implemented as `relabel_configs`, NOT `metric_relabel_configs`. Prometheus
  # assigns `instance` from `__address__` during *target* relabeling unless it
  # was already set there; metric relabeling runs afterwards on the scraped
  # series and cannot change the identity. Using the metric stage silently did
  # nothing — the config was correct on paper and every sample kept arriving as
  # `127.0.0.1:9100` (measured on lumquat 2026-11-27, after the relabel was
  # confirmed present in the rendered config and vmagent had restarted).
  #
  # `regex` is `""` (match everything) with no `source_labels`, which is the
  # documented way to write a constant into a label at target-relabel time.
  rewriteInstanceTo = value: {
    target_label = "instance";
    replacement = value;
  };

  # A `metric_relabel_configs` rule that gives a VictoriaMetrics component's
  # `vm_app_version` the upstream release format (BOX-349). nixpkgs builds the
  # binaries with a bare version string (`version="1.154.1"`, measured on
  # calamansi 2026-11-30), while the vendored dashboards pick their `job`
  # variable with `version=~"victoria-metrics-.*"`, `"^vmagent.*"` or
  # `"^vmalert.*"`. Prefixing at scrape time makes them resolve unchanged.
  # Only a version starting with a digit is touched, so an upstream-format
  # build passes through as-is. Metric stage, unlike `rewriteInstanceTo`:
  # `version` is a label on the scraped series, not part of target identity.
  prefixVmAppVersion = prefix: {
    source_labels = [
      "__name__"
      "version"
    ];
    regex = "vm_app_version;([0-9].*)";
    target_label = "version";
    replacement = "${prefix}$1";
  };

  # The whole Prometheus scrape config document. Named after the file the
  # service consumes so a reader can go straight from a rendered path to this
  # function.
  mkPrometheusScrapeConfig = scrapeTargets: {
    scrape_configs = renderScrapeConfigs scrapeTargets;
  };

  # ── Scrape config validation ───────────────────────────────────────────
  #
  # `vmagent -dryRun` is NOT strict about a malformed *job*. It rejects a broken
  # top-level document, but for a bad regex, relabel action or similar inside one
  # job it logs "skipping `scrape_config` for job_name=... because of error",
  # carries on, and ends with "all the configs are ok; exiting with 0 status
  # code" (BOX-349/BOX-355; vmagent 1.154.1). No flag changes that:
  # `-promscrape.config.strictParse` (default true) only denies unknown fields,
  # and `-promscrape.config.dryRun` behaves the same. At runtime vmagent drops
  # the job the same way, so a broken job just vanishes.
  #
  # So the gate greps the log. It is a separate derivation from nixpkgs' own
  # `checkConfig` (which stays on and still catches a bad top level) because that
  # one's command line is not ours to extend.
  mkScrapeConfigCheck =
    {
      pkgs,
      vmagent,
      prometheusConfig,
    }:
    pkgs.runCommand "vmagent-scrape-config-check"
      {
        nativeBuildInputs = [ vmagent ];
        configFile = (pkgs.formats.yaml { }).generate "prometheusConfig.yaml" prometheusConfig;
      }
      ''
        set -u
        status=0
        vmagent -promscrape.config="$configFile" -dryRun >log 2>&1 || status=$?
        cat log
        if [ "$status" -ne 0 ] || grep -Eq 'skipping .?scrape_config' log; then
          echo "vmagent rejected a scrape job: -dryRun drops a malformed job and still exits 0, so this check fails on the 'skipping scrape_config' log line (BOX-355)" >&2
          exit 1
        fi
        touch $out
      '';

  # ── Dashboards ────────────────────────────────────────────────────────
  #
  # A dashboard provider watches a directory, so gathering every host's
  # dashboards is a link farm: one symlink per declared file, named after the
  # collection key. Two hosts declaring the same key is a collision, and the
  # assertion in observability-host.nix catches it — a silent overwrite would
  # look like one host's dashboard simply not existing.
  #
  # There is one entry point to this shape, `dashboardEntries` below, and the
  # host module uses it for *both* halves of the directory (the fetched
  # prebuilts and the gathered dashboards). It used to also exist as
  # `mkDashboardLinks`, which nothing called — one rendering shape with two
  # names is exactly the drift this file exists to prevent.
  dashboardEntries =
    dashboards:
    lib.mapAttrsToList (name: dashboard: {
      name = "${name}.json";
      path = dashboard.path;
    }) dashboards;

  # ── Alert rules ───────────────────────────────────────────────────────
  #
  # A ruleset is a named entry in `my.observability.rules` with a list of YAML
  # files; vmalert loads a *directory* of them. Two transformations are needed
  # and both are here because the host and the contract test must agree on the
  # result exactly.
  #
  # The file name is derived from the ruleset key and the position in `files`
  # (`<ruleset>.0.yaml`, `<ruleset>.1.yaml`), never from the source file's own
  # name: two features may both ship `alerts.yaml`, and a collision there would
  # silently drop one of them. Sorting by name makes the directory listing
  # byte-stable, so a rebuild that changed nothing re-uses the same derivation.
  mkRuleFiles =
    rulesets:
    lib.sort (a: b: a.name < b.name) (
      lib.concatLists (
        lib.mapAttrsToList (
          name: ruleset:
          lib.imap0 (index: path: {
            name = "${name}.${toString index}.yaml";
            inherit path;
          }) ruleset.files
        ) rulesets
      )
    );

  # ── Expected hosts (BOX-358) ──────────────────────────────────────────
  #
  # `up{job="node"}` only exists for a host that has pushed at least once, so
  # "how many hosts report" cannot be computed from `up` alone: a host that was
  # never scraped (or whose agent died long enough for its series to go stale)
  # is in neither the numerator nor the denominator. HostDown cannot see it
  # either, since it looks for `up == 0`. The expected set therefore comes from
  # config: one recording rule per agent host, `vector(1)` labelled with the
  # same `host` the agent stamps on everything it pushes, and an alert on the
  # difference. `hostNames` is `my.hostName` of every agent host.
  expectedHostMetric = "observability:expected_host";

  expectedHostsRuleset = hostNames: {
    type = "metrics";
    files = [
      (builtins.toFile "observability-expected-hosts.rules.yaml" (
        builtins.toJSON {
          groups = [
            {
              name = "expected-hosts";
              interval = "1m";
              rules =
                map (host: {
                  record = expectedHostMetric;
                  expr = "vector(1)";
                  labels = { inherit host; };
                }) hostNames
                ++ [
                  {
                    alert = "HostNotReporting";
                    expr = ''${expectedHostMetric} unless on(host) up{job="node"}'';
                    "for" = "5m";
                    labels.severity = "critical";
                    annotations = {
                      summary = "{{ $labels.host }} has no metrics at all";
                      description = "The host is in the config but no node_exporter series for it exists: its agent never started shipping, or has been silent long enough for the series to expire. HostDown cannot fire without a series.";
                    };
                  }
                ];
            }
          ];
        }
      ))
    ];
  };

  # The rulesets that belong to one vmalert instance. `type` is `metrics` or
  # `logs`, and it selects which datasource the files are evaluated against.
  rulesetsOfType = type: rulesets: lib.filterAttrs (_: ruleset: ruleset.type == type) rulesets;

  # ── Alertmanager configuration ────────────────────────────────────────
  #
  # Rendered as an attrset and serialised by the caller, so the route tree can
  # be read (and asserted on) as data rather than as YAML text.
  #
  # ## The secret indirection
  #
  # `token`/`user_key`/`url` below are `${VAR}` *references*, not values: the
  # Alertmanager module runs `envsubst` over the rendered file at build time, and
  # the environment it sees has none of these variables set — so they survive
  # into the store as literal `${PUSHOVER_APP_TOKEN}` text and are substituted at
  # start-up by `secretspec run`, which holds the only copy of the values. That
  # is the whole mechanism, and it is why the store never contains a token.
  #
  # The `${VAR}` text is deliberate, and `\${` is what the caller writes so
  # that Nix emits exactly it — not an interpolation of a Nix variable, and not
  # the `$${VAR}` escaping Alertmanager documents for a `$` it should keep.
  #
  # ## Grouping
  #
  # BOX-320: group by rule and host, 30 s group wait, repeat critical hourly and
  # warning every 12 h. `host` is not a label the rules have to carry: vmagent
  # attaches `instance` to every series it scrapes and vmalert copies the
  # alerting series' labels onto the alert, so the generic rules get their
  # hostname for free. The Watchdog (`vector(1)`) has no `instance`, so it
  # groups by `alertname` alone — which for a single always-firing alert is the
  # same thing.
  #
  # ## Severity → Pushover priority
  #
  # Pushover's `priority` is a per-notification value, so the receiver's is a
  # Go template over the alert's severity label rather than two receivers. The
  # `pushover_configs` field is a string so the template survives serialisation
  # unquoted.
  alertmanagerConfig = {
    global = {
      resolve_timeout = "5m";
    };
    route = {
      receiver = "pushover";
      group_by = [
        "alertname"
        "host"
      ];
      group_wait = "30s";
      group_interval = "5m";
      repeat_interval = "1h";
      routes = [
        {
          # The Watchdog is not an alert for a human: it goes only to
          # healthchecks.io, at the one-minute cadence that service expects,
          # and never to the phone.
          receiver = "healthchecks";
          matchers = [ "severity=\"none\"" ];
          group_wait = "0s";
          group_interval = "1m";
          repeat_interval = "1m";
        }
        {
          # BOX-320: a warning repeats every 12 h rather than hourly, so a
          # slow-burning condition does not become a phone that buzzes all
          # day. Critical keeps the route default (hourly).
          receiver = "pushover";
          matchers = [ "severity=\"warning\"" ];
          repeat_interval = "12h";
        }
      ];
    };
    receivers = [
      {
        name = "pushover";
        pushover_configs = [
          {
            token = "\${PUSHOVER_APP_TOKEN}";
            user_key = "\${PUSHOVER_USER_KEY}";
            # 1 for critical (sounds once, bypasses quiet hours), 0 for
            # warning (respects them). No emergency priority in v1: an
            # unacknowledged repeat-until-ack at 3 a.m. is how Pushover gets
            # muted, and then nothing arrives at all.
            priority = "{{ if eq .CommonLabels.severity \"critical\" }}1{{ else }}0{{ end }}";
            # A resolve is worth knowing about; Pushover shows it at normal
            # priority because Alertmanager sends its own notification.
            send_resolved = true;
            title = "{{ .CommonLabels.alertname }}";
            message = "{{ range .Alerts }}{{ .Annotations.summary }}{{ if .Annotations.description }}\n{{ .Annotations.description }}{{ end }}{{ end }}";
          }
        ];
      }
      {
        name = "healthchecks";
        webhook_configs = [
          {
            # Straight to the capability URL. healthchecks.io accepts POST
            # pings ("HEAD|GET|POST https://hc-ping.com/<uuid>", body optional
            # and stored as diagnostics), so Alertmanager's JSON POST is a
            # valid heartbeat. There used to be a loopback bash bridge here
            # that re-issued it as a GET; it never delivered a single ping
            # (see docs/runbooks/alerting-accounts.md).
            #
            # A `${VAR}` reference like the Pushover pair above, for the same
            # reason: the URL is a capability, so it must not reach the store.
            # Alertmanager treats a webhook URL as a secret and prints it as
            # `<redacted>` in its logs and `<secret>` in its status API.
            url = "\${HEALTHCHECKS_PING_URL}";
            # A resolved Watchdog means vmalert or Alertmanager restarted.
            # Pinging on it would paper over exactly that gap.
            send_resolved = false;
            max_alerts = 1;
          }
        ];
      }
    ];
    # No `inhibit_rules`: v1's rule list has no alert whose firing makes
    # another meaningless, and an unnecessary inhibition is an alert that
    # silently never arrives. Add one only alongside the rule that needs it.
    inhibit_rules = [ ];
  };

  # ── VictoriaLogs endpoints ────────────────────────────────────────────
  #
  # The journald ingest URL, in one place because two modules need to agree on
  # it: the host opens a firewall port for it, the agent uploads to it. A
  # mismatch there is the worst kind of bug — the firewall looks right, the
  # uploader looks right, and nothing arrives.
  #
  # `/insert/journald` is VictoriaLogs' native systemd-journal ingest endpoint:
  # it accepts the journal's own binary encoding
  # (`application/vnd.fdo.journal`), which is exactly what
  # `systemd-journal-upload` sends. It is not a JSON endpoint with a journald
  # name; VictoriaLogs' own error string is "only application/vnd.fdo.journal
  # encoding is supported for Journald". So no translation layer is needed — see
  # the module header in modules/features/observability-agent.nix for the
  # alternatives that were rejected.
  #
  # Upstream writes the same URL path (`/insert/journald`) in its setup docs;
  # `/insert/journald/upload` also exists and is what the metric name
  # `vl_http_request_duration_seconds{path="/insert/journald/upload"}` reports,
  # but the documented value is used here so a future reader comparing our
  # config to the upstream page sees the same string.
  journalUploadUrl = hostAddress: port: "http://${hostAddress}:${toString port}/insert/journald";

  # ── Textfile checks (BOX-332) ─────────────────────────────────────────
  #
  # node_exporter's textfile collector reads `*.prom` out of one directory on
  # every scrape (`--collector.textfile.directory`, set by the agent module). A
  # *check* answers a question only a command can answer — a database's size, a
  # certificate's remaining days — so the arrangement is a systemd timer that
  # runs the command and drops its output into that directory as
  # `<name>.prom`.
  #
  # Three properties this section exists to guarantee, each with its comment
  # where it is implemented:
  #
  #   the file lands whole         `emitTextfile` below (temp file + rename(2))
  #   the reader can read it       `install -m 0644`, not the writer's umask
  #   the check cannot write       `sqliteCheck` opens `mode=ro&immutable=1`
  #
  # The directory is root-owned and NOT writable by a check's user: a check that
  # could create files there could also replace another check's output.
  textfileDirectory = "/var/lib/node_exporter/textfile";

  # The group that owns the textfile directory, so a check can write its own
  # `<name>.prom` without running as root.
  #
  # `ReadWritePaths` (which every check unit sets) only lifts systemd's
  # `ProtectSystem=strict` namespace restriction; it is not a POSIX permission.
  # A root-owned 0755 directory therefore still refuses the write from the
  # non-root account a check deliberately runs as — which is what made
  # `textfile-check-bifrost-logs-db` fail on lumquat with
  # "`.bifrost-logs-db.prom.<pid>`: Permission denied" on the first switch that
  # enabled it.
  #
  # A shared group fixes both halves without weakening the property the old
  # comment was reaching for: the directory stays root-owned and NOT
  # world-writable, so an unrelated account still cannot create files in it,
  # while each check gets exactly the write it was granted. `02770` keeps the
  # group inherited (setgid) so a `.prom` a check creates is group-writable too
  # and the next run can still replace it.
  textfileGroup = "node-exporter-textfile";

  # The shell prelude every generated check script is wrapped in.
  #
  # `emitTextfile` takes prom text on stdin, so a builder pipes its output
  # straight in. The temp file is created in the *same* directory as the target
  # so `mv` is a rename within one filesystem — atomic, so a scrape sees either
  # the previous complete file or the new complete file, never a truncated one.
  # (A half-written file is a parse error for that scrape, which looks exactly
  # like the check having failed.) `$$` keeps two invocations from colliding.
  #
  # `chmod 0644` is explicit rather than inherited because the writer's umask is
  # whatever systemd gives it and node_exporter reads as its own user.
  emitTextfile = name: ''
    emit_textfile() {
      tmp="${textfileDirectory}/.${name}.prom.$$"
      trap 'rm -f "$tmp"' EXIT
      cat > "$tmp"
      chmod 0644 "$tmp"
      mv -f "$tmp" "${textfileDirectory}/${name}.prom"
      trap - EXIT
    }
  '';

  # A complete check script: the prelude, then the caller's body, which is
  # expected to end by piping prom text into `emit_textfile`.
  #
  # `set -u` and `pipefail` but deliberately **not** `set -e`: a check that
  # fails partway should still publish what it knows (`..._success 0`) rather
  # than leaving the previous file in place looking healthy forever.
  textfileScript = name: body: ''
    set -uo pipefail
    umask 022
    ${emitTextfile name}
    ${body}
  '';

  # ── sqlite checks ─────────────────────────────────────────────────────
  #
  # A `sqliteCheck` reports one sqlite file's byte size, its row count and how
  # old its newest row is — BOX-207's list, and the shape that closes "the file
  # grew to 1.6 GB in eight days and nothing noticed".
  #
  # ## THE BOX-202 TRAP: this must never open the database for writing
  #
  # A sqlite connection that takes a write lock on a database another uid owns
  # can leave `-wal`/`-shm` sidecars owned by *the reader's* uid. The owning
  # service then crash-loops on "attempt to write a readonly database". That
  # happened on lumquat while diagnosing BOX-149; it is why the vacuum script
  # captures and restores ownership rather than hardcoding a uid.
  #
  # Every query here is therefore opened `mode=ro&immutable=1`:
  #
  #   mode=ro       the connection cannot write. A write is refused with
  #                 SQLITE_READONLY instead of taking a lock.
  #   immutable=1   sqlite treats the file as unchanging: it skips the whole
  #                 lock protocol and reads no `-wal`. So it creates no `-shm`
  #                 when one is missing, takes no lock, and cannot create or
  #                 chown a sidecar. This is the flag that makes "read the file
  #                 without touching the directory" literal rather than
  #                 hopeful.
  #
  # `-readonly` is passed to the CLI as well, belt and braces: it is a *second*
  # refusal at the sqlite3 layer, and it is what makes the query read-only even
  # if a future edit drops the URI.
  #
  # **The cost of immutable=1, stated plainly**: uncommitted `-wal` content is
  # invisible, so the row count can trail the live database by whatever the
  # writer has not checkpointed, and `oldest_row_age_seconds` is the age of the
  # newest *checkpointed* row. For a growth signal over hours that is a fine
  # trade — and it is the only reading guaranteed to be side-effect-free, which
  # is the property BOX-202 says must win.
  #
  # ## Other choices worth knowing
  #
  #   - **The database is opened by path, never copied.** A copy of a 1.6 GB
  #     database is a second 1.6 GB write on the disk that just ran out of
  #     space.
  #   - **`size_bytes` is `stat`, not sqlite.** It is the number that grew, it
  #     survives a failed query (so "size fine, rows unreadable" is
  #     distinguishable from "size zero"), and it is the on-disk size including
  #     the freelist — `page_count * page_size` is the *logical* size and misses
  #     exactly the gap BOX-202 hit.
  #   - **A failure is emitted, not swallowed.** The script writes
  #     `<prefix>_success 0` and exits 1, so the series says "collected and
  #     broken" (not "never collected") and the unit's failed state shows up in
  #     `node_systemd_unit_state`. One silently dead check for a month is the
  #     failure mode this whole ticket exists to remove.
  #   - **No rows means NaN, not zero.** An empty database's "oldest row" has no
  #     age; reporting 0 would read as "just wrote a row".
  #
  # ## Parameters
  #
  #   `name`        the collection key. Becomes `<name>.prom` and the metric
  #                 prefix — `bifrost-logs-db` emits
  #                 `bifrost_logs_db_size_bytes`, with `-`/`.` replaced by `_`
  #                 because a Prometheus metric name may not contain them.
  #   `database`    absolute path to the sqlite file on this host.
  #   `table`       table to count. Required, not guessed: a wrapper's own
  #                 bookkeeping tables are not a log.
  #   `timeColumn`  column whose maximum is the newest row's timestamp.
  #   `timeFormat`  `iso` (a SQLite text timestamp such as bifrost's
  #                 `2026-09-16T20:36:21Z`, compared with `strftime('%s', …)`),
  #                 `unix` (integer seconds) or `unixmilli`.
  #   `user`        the account the check runs as — the database's **owning**
  #                 user, so it needs read permission rather than privilege.
  #   `unreadableAs`  see "the escape hatch" below. `null` by default.
  #
  # ## The escape hatch (`unreadableAs`), and why it is not the default
  #
  # A rootless container's volume is owned by a uid mapped into the owning
  # user's *subuid* range. The owning user therefore cannot read its own
  # container's data, while root can — so "run as the owning user" would
  # produce a permanently failing unit on exactly the host this ticket targets.
  #
  # `unreadableAs` names the path the owning user is expected to read. Each run
  # probes it **as that user** (`runuser -u <user> -- test -r <path>`); if the
  # probe fails, the check re-execs itself as root. The unit is consequently
  # `User=root` (a unit that started as the owning user could not become root
  # for the fallback), and `sudo`/`runuser` is what drops to the owning account —
  # the direction is root → user, so this can only ever *retain* privilege, not
  # escalate it.
  #
  # Running it as root is safe here **only because the query cannot write**: the
  # BOX-202 trap is a write-lock sidecar, and `mode=ro&immutable=1` takes no
  # lock at all. A builder that writes to its data must not offer this option.
  sqliteCheck =
    {
      name,
      database,
      table,
      timeColumn ? "created_at",
      timeFormat ? "iso",
      user,
      unreadableAs ? null,
    }:
    let
      prefix = builtins.replaceStrings [ "-" "." ] [ "_" "_" ] name;

      # Epoch seconds of the newest row, per format. `iso` compares with
      # `strftime` on the same call path that wrote the value, so nothing here
      # assumes a timezone.
      newestExpr =
        {
          iso = "CAST(strftime('%s', ${timeColumn}) AS INTEGER)";
          unix = "CAST(${timeColumn} AS INTEGER)";
          unixmilli = "CAST(${timeColumn} AS INTEGER) / 1000";
        }
        .${timeFormat} or (throw "sqliteCheck: timeFormat must be iso, unix or unixmilli");

      # One row, two columns, space-separated: `<count> <newest-epoch>`.
      # `coalesce(…, 0)` so an empty table reports 0 rather than NULL, and the
      # caller turns 0 into NaN.
      query = "SELECT count(*) || ' ' || coalesce(max(${newestExpr}), 0) FROM ${table};";

      header = ''
        echo '# HELP ${prefix}_size_bytes On-disk size of the sqlite file in bytes (includes the freelist).'
        echo '# TYPE ${prefix}_size_bytes gauge'
        echo "${prefix}_size_bytes ''${size}"
      '';

      body = ''
        db=${lib.escapeShellArg database}

        # Always published, even if the query below fails: this is the series
        # that would have caught BOX-202.
        size=$(stat -c %s "$db" 2>/dev/null || echo 0)

        if read -r rows newest < <(
          sqlite3 "file:$db?mode=ro&immutable=1" -readonly -noheader ${lib.escapeShellArg query} 2>/dev/null
        ); then
          now=$(date +%s)
          # No rows means no age to report. NaN rather than 0 so an empty
          # database does not read as a freshly written one.
          if [ "''${newest:-0}" -gt 0 ]; then
            age=$(( now - newest ))
          else
            age=NaN
          fi
          {
            ${header}
            echo '# HELP ${prefix}_rows Rows in ${table}.'
            echo '# TYPE ${prefix}_rows gauge'
            echo "${prefix}_rows ''${rows}"
            echo '# HELP ${prefix}_oldest_row_age_seconds Age of the newest persisted row in seconds.'
            echo '# TYPE ${prefix}_oldest_row_age_seconds gauge'
            echo "${prefix}_oldest_row_age_seconds ''${age}"
            echo '# HELP ${prefix}_success 1 when the check could read the database.'
            echo '# TYPE ${prefix}_success gauge'
            echo "${prefix}_success 1"
          } | emit_textfile
        else
          {
            ${header}
            echo '# HELP ${prefix}_success 1 when the check could read the database.'
            echo '# TYPE ${prefix}_success gauge'
            echo "${prefix}_success 0"
          } | emit_textfile
          echo "sqlite check failed: could not read $db" >&2
          exit 1
        fi
      '';
    in
    {
      script = textfileScript name body;
      inherit user unreadableAs;
    };

  # The account a check's unit declares. A check with an escape hatch must be
  # able to become root, so its unit is root and the script drops to the owning
  # user itself; a check without one runs directly as the owning user.
  checkUnitUser = check: if check.unreadableAs == null then check.user else "root";

  # The shell that runs just before a check's own body: without an escape hatch
  # it is empty, with one it is the probe-and-maybe-re-exec.
  checkPrelude =
    check:
    lib.optionalString (check.unreadableAs != null) ''
      # The owning user may not be able to read this (a rootless volume is owned
      # by a uid in its subuid range). Prefer the owning user; fall back to root
      # when it cannot read the file, which is safe because the query is
      # read-only by construction.
      if runuser -u ${lib.escapeShellArg check.user} -- test -r ${lib.escapeShellArg check.unreadableAs} 2>/dev/null; then
        exec runuser -u ${lib.escapeShellArg check.user} -- "$0" "$@"
      fi
      echo "textfile check: ${check.user} cannot read ${check.unreadableAs}, running as root (read-only query)" >&2
    '';

  # ── The build-time gather (BOX-318) ───────────────────────────────────
  #
  # The hosts the observability host gathers rules, dashboards and redactions
  # from: every host whose `observabilityAgent` flag is on. `selfHosts` is the
  # committed flake's `nixosConfigurations`; `gatheredHosts` is the
  # `my.observabilityGatheredHosts` test hook, which replaces it when non-empty.
  # One function so every gather reads the same set.
  agentHostsOf =
    { gatheredHosts, selfHosts }:
    lib.filterAttrs (_: host: host.config.my.observabilityAgent or false) (
      if gatheredHosts == { } then selfHosts else gatheredHosts
    );

  # ── Archive freshness (BOX-336; BOX-337 plugs in) ─────────────────────
  #
  # A job that writes to the archive (storage2) cannot report that it stopped
  # running, so each one leaves a stamp and a textfile check publishes it:
  #
  #   archive_last_success_timestamp_seconds{kind}  Unix time of the newest
  #                                                 success; 0 = never
  #   archive_max_age_seconds{kind}                 how old that may get
  #
  # `ArchiveOrBackupStale` (modules/features/archive.rules.yaml) fires on
  # `time() - last_success > max_age` for *every* kind, so a new job joins the
  # alert by declaring a check, never by editing the rule. The max age travels
  # with the job because the jobs' periods differ (weekly metrics, daily logs).
  #
  # A timestamp rather than an age: if the check itself stops, the last
  # published stamp stays put and the age still grows.
  #
  # The contract for a job, `kind` being e.g. "logs" (`archiveJob` below
  # implements all of it):
  #   - on success only, write `date +%s` to `archiveStampFile kind`
  #     (`recordArchiveSuccess kind` does it atomically);
  #   - declare `my.observability.textfileChecks.archive-<kind> =
  #     obs.archiveFreshnessCheck { inherit kind; maxAgeSeconds = …; };`
  #   - a failed run needs nothing extra: the unit fails (SystemdUnitFailed)
  #     and the stamp does not move.
  archiveStateDirectory = "/var/lib/observability-archive";

  # Where the archive share is mounted (observability-archive.nix declares the
  # mount). Each job writes its own subdirectory: `vmbackup/` (metrics),
  # `logs/` (BOX-337). A constant, not an option: no host has a reason to move
  # it, and every job reads it from here.
  archivePath = "/mnt/archive";

  archiveStampFile = kind: "${archiveStateDirectory}/${kind}.last-success";

  # Shell snippet for a job's success path. Writes the stamp atomically so the
  # check never reads half a number. Needs write access to
  # `archiveStateDirectory` (root-owned, created by the archive module).
  recordArchiveSuccess = kind: ''
    stamp_tmp=$(mktemp ${archiveStateDirectory}/.${kind}.XXXXXX)
    date +%s > "$stamp_tmp"
    chmod 0644 "$stamp_tmp"
    mv -f "$stamp_tmp" ${archiveStampFile kind}
  '';

  archiveFreshnessCheck =
    {
      kind,
      maxAgeSeconds,
      stampFile ? archiveStampFile kind,
      interval ? "15m",
    }:
    {
      # The stamp is world-readable; root only because the check needs *some*
      # account in the textfile group and this one exists on every host.
      user = "root";
      inherit interval;
      script = textfileScript "archive-${kind}" ''
        stamp=$(cat ${lib.escapeShellArg stampFile} 2>/dev/null || true)
        case "$stamp" in
          "" | *[!0-9]*) stamp=0 ;;
        esac
        {
          echo '# HELP archive_last_success_timestamp_seconds Unix time of the newest successful archive write (0 = never).'
          echo '# TYPE archive_last_success_timestamp_seconds gauge'
          echo 'archive_last_success_timestamp_seconds{kind="${kind}"}' "$stamp"
          echo '# HELP archive_max_age_seconds Age the newest successful archive write may reach before it is stale.'
          echo '# TYPE archive_max_age_seconds gauge'
          echo 'archive_max_age_seconds{kind="${kind}"} ${toString maxAgeSeconds}'
        } | emit_textfile
      '';
    };

  # ── An archive job ────────────────────────────────────────────────────
  #
  # A module fragment for one job that writes to the archive share: the
  # oneshot unit, its Persistent timer and its freshness check. Every archive
  # job has the same shape, so it is written once:
  #
  #   - `RequiresMountsFor` the share (the mount, not just the automount), and
  #     `WorkingDirectory` inside it, so another job's unmount cannot take it
  #     away mid-run and the job can never write to the local disk instead;
  #   - `archiveUnmount` (below) in ExecStopPost, so the share is released when
  #     the job ends, whether it succeeded or not;
  #   - root, low priority, the usual hardening (it writes the NFS share and
  #     the root-owned stamp directory);
  #   - the stamp moves in ExecStartPost, which systemd runs only after
  #     ExecStart succeeded, and only if `verifySuccess` (shell) exits 0;
  #   - `schedule` and `maxAgeSeconds` are given together, so how often a job
  #     runs and how stale it may get are never decided in two places.
  #
  # Release the archive share after a job. It replaces the automount's idle
  # timeout, which never fired on calamansi (2026-11-28: systemd asked every
  # minute, the kernel refused each expire with nothing using the share).
  # Unmounting per job also means every run gets a fresh mount, so a storage2
  # reboot between runs cannot leave a stale handle behind.
  #
  # It runs in PID 1's mount namespace (`nsenter -t 1 -m`). `+` alone is not
  # enough: an ExecStopPost still runs in the unit's private namespace
  # (ProtectSystem, PrivateTmp), where `umount` removes only the unit's own
  # copy and the host's mount stays (seen on calamansi 2026-11-28). `+` is
  # still needed for the privileges nsenter wants. A plain `umount`, not
  # `systemctl stop`: if another job or a person is still in the share it
  # fails with EBUSY and the share stays for them, where stopping the mount
  # unit would stop that other job too. Only an NFS mount is unmounted, never
  # the autofs point beneath it.
  archiveUnmount =
    pkgs:
    pkgs.writeShellScript "archive-unmount" ''
      cd /
      host() { ${pkgs.util-linux}/bin/nsenter -t 1 -m -- "$@"; }
      if host ${pkgs.util-linux}/bin/findmnt -n -t nfs,nfs4 --mountpoint ${archivePath} >/dev/null; then
        host ${pkgs.util-linux}/bin/umount ${archivePath} \
          || echo "archive share still in use; left mounted" >&2
      fi
    '';

  # Run only from the timer, never at boot: a backup per switch is not wanted.
  archiveJob =
    {
      pkgs,
      name,
      kind,
      description,
      # Services the job reads from: required and ordered after.
      needs,
      execStart,
      schedule,
      maxAgeSeconds,
      timeout,
      environment ? { },
      verifySuccess ? "",
    }:
    {
      systemd.services.${name} = {
        inherit description environment;
        requires = needs;
        after = needs;
        unitConfig.RequiresMountsFor = [ archivePath ];
        serviceConfig = {
          Type = "oneshot";
          WorkingDirectory = archivePath;
          ExecStart = execStart;
          ExecStartPost = pkgs.writeShellScript "${name}-record" ''
            set -eu
            ${verifySuccess}
            ${recordArchiveSuccess kind}
          '';
          ExecStopPost = "+${archiveUnmount pkgs}";
          TimeoutStartSec = timeout;
          Nice = 10;
          IOSchedulingClass = "idle";
          ProtectSystem = "full";
          ProtectHome = true;
          PrivateTmp = true;
          NoNewPrivileges = true;
        };
      };
      systemd.timers.${name} = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = schedule;
          Persistent = true;
        };
      };
      my.observability.textfileChecks."archive-${kind}" = archiveFreshnessCheck {
        inherit kind maxAgeSeconds;
      };
    };

  # ── Grafana datasource UIDs ───────────────────────────────────────────
  #
  # Fixed, because dashboards reference a datasource by UID and a generated UID
  # would break them on every rebuild. VictoriaLogs was reserved before it
  # existed (BOX-326) and is now provisioned by BOX-330. There is deliberately
  # no Alertmanager entry: Grafana has unified alerting off, so its Alertmanager
  # datasource plugin is unavailable (BOX-357).
  datasourceUids = {
    victoriaMetrics = "victoriametrics";
    victoriaLogs = "victorialogs";
  };
}
