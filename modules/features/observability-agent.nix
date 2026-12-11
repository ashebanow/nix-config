# Observability agent — the collector set for one machine.
#
# Per CONTEXT.md an agent is "the set of collector processes on a machine that
# gathers its logs and metrics and ships them to the observability host. There
# is one per machine, shared by every service on it; a service never brings its
# own." So this module is the only place a collector is defined; feature modules
# contribute *sources* through `my.observability` and never a collector of their
# own.
#
# Native services, not containers: docs/adr/0006.
#
# v1 of this module is metrics and logs, plus the podman container exporter
# (BOX-331) — same flag, same machine, one agent.
#
# ## Log shipping: why `systemd-journal-upload` and nothing in between
#
# The whole local journal — every unit's, and every podman container's, because
# podman's default log driver is `journald` — is shipped to VictoriaLogs by
# `systemd-journal-upload`. VictoriaLogs has a native systemd-journal ingest
# endpoint (`/insert/journald`) that accepts the journal's own binary encoding
# (`application/vnd.fdo.journal`), which is exactly what this uploader emits. So
# there is **no bridge, no parser and no sidecar**: no `journalctl -o json`
# shipper, no `vector`, no `promtail`. That is the least-maintenance option,
# which is this project's first criterion, and it is why the plan's
# "systemd-journal-upload to VictoriaLogs' journald endpoint" was checked rather
# than replaced — it is correct.
#
# The alternatives were considered and rejected:
#   journalctl -o json + a cursor shipper   a second daemon to write, package,
#                                           alert on and debug, to re-speak a
#                                           protocol VictoriaLogs already speaks
#   vector / promtail / fluent-bit          a whole extra agent runtime and
#                                           config language beside
#                                           node_exporter + vmagent, reversing
#                                           BOX-317's one-collector decision
#                                           (and promtail is EOL upstream)
#   vlagent                                 a disk-buffered *push* agent for
#                                           files and syslog, not the journal:
#                                           it would add a hop, not remove one.
#                                           (It is the right answer for
#                                           BOX-335's CEF syslog, which has no
#                                           journal to read.)
#   systemd-journal-remote                  receives; it does not forward to
#                                           VictoriaLogs. Wrong direction.
#
# What matters going forward is the two properties this arrangement gives us
# for free, because a future ticket must not accidentally lose them:
#
#   - AC4 ("logs written while the host was down arrive after it returns").
#     `systemd-journal-upload` uploads from a cursor and systemd's own unit
#     passes `--save-state`, so the cursor is persisted to
#     /var/lib/systemd/journal-upload/state after each successfully uploaded
#     entry and the upload resumes there on reconnect. Entries that piled up
#     while the observability host was unreachable are therefore delivered when
#     it comes back. The bound on that catch-up is **local** journal retention,
#     not VictoriaLogs — a long outage on a small disk can outrun the local
#     journal. Do not set `NetworkTimeoutSec`: unset, the uploader waits out an
#     outage instead of exiting, which is what a home server rebooting needs.
#
#   - BOX-318's "logs need no declaration". Shipping the whole journal means a
#     new service is indexed by existing, with no change to this module and no
#     `my.observability` entry. That is why this module has no per-unit option
#     and no allowlist — an allowlist is the thing that would make a new service
#     silently unmonitored.
#
# "The whole journal" includes the rootless containers (BOX-365). The quadlet
# stacks run as user units in the `podman` user's manager, so conmon writes
# their output under `user@1001.service` and journald files it in that user's
# journal file, not `system.journal`. The uploader reads every journal file
# because it runs with neither `--system` nor `--user`; the contract test fails
# if an ExecStart override adds either. In VictoriaLogs such a line carries
# `_SYSTEMD_UNIT=user@1001.service`, `_SYSTEMD_USER_UNIT=<container>.service`
# (a stream field too, so each container gets its own stream; see
# observability-host.nix), and `CONTAINER_NAME` and
# `SYSLOG_IDENTIFIER` set to the container name. Filter on `CONTAINER_NAME`: a
# container started by hand (`podman restart`) logs under a transient
# `podman-<pid>.scope` user unit instead of its service, and so did every
# compose-era container (they never carried `<stack>-compose.service`).
#
# NOT covered here: the UniFi gateway and storage2, which send CEF syslog over
# the network rather than writing to any journal (BOX-335).
_: {
  my.modules.nixos.observability-agent =
    {
      lib,
      pkgs,
      config,
      ...
    }:
    let
      obs = import ../../lib/observability.nix { inherit lib; };

      # The exporter needs the running user's *numeric* uid for its socket path,
      # and nothing at build time can supply it: `users.users.<name>.uid` is
      # unset in config (NixOS assigns it at activation), and systemd's `%U`
      # specifier expands against the *manager's* uid — measured on lumquat, a
      # unit with `User=podman` and `Environment=XDG_RUNTIME_DIR=/run/user/%U`
      # received `/run/user/0`, which is why the exporter exited with
      # `lstat /run/user/0: no such file or directory` on the first switch that
      # enabled it. Both variants were also checked against the real binary:
      # `unix:///...` serves 170 `podman_*` series, `unix:/...` connects to
      # nothing.
      #
      # A wrapper script rather than an `ExecStart` one-liner because a
      # multi-line `ExecStart` is a "bad unit file setting" (systemd rejects the
      # embedded newlines), and a single escaped line is unreadable.
      podmanExporterLauncher = pkgs.writeShellApplication {
        name = "prometheus-podman-exporter-launch";
        # `exec` is the point of the wrapper, so the exporter is PID 1 of the
        # unit and gets systemd's signals directly rather than inheriting a
        # shell that has to forward them.
        #
        # `--collector.enhance-metrics` (BOX-348): without it the exporter puts
        # `name` (and `image`, `ports`) on `podman_container_info` only, and
        # every other container series carries just `id`/`pod_id`/`pod_name`.
        # The dashboards and ContainerCrashLooping group by `name`, so without
        # the flag all containers collapse into one series per host. The flag
        # copies the info labels onto every container series (checked against
        # the v2.0.0 source: `updateInfo`/`updateStats` use the info label set
        # when it is on), which fixes every consumer at once instead of a
        # `group_left` join in each query.
        text = ''
          uid="$(id -u)"
          export XDG_RUNTIME_DIR="/run/user/$uid"
          export CONTAINER_HOST="unix:///run/user/$uid/podman/podman.sock"
          exec ${pkgs.prometheus-podman-exporter}/bin/prometheus-podman-exporter \
            --web.listen-address=127.0.0.1:${toString config.my.observabilityPodmanExporterPort} \
            --collector.enable-all \
            --collector.enhance-metrics \
            --collector.container-stats-timeout=10s
        '';
      };

      # Everything the agent scrapes, as the Prometheus document vmagent
      # consumes. Four sources, in the order they matter:
      #
      #   node_exporter       the host itself (CPU, memory, disk, hwmon, drm)
      #   podman exporter     the containers (BOX-331), when there are any
      #   vmagent             the agent's own /metrics (BOX-349)
      #   my.observability    whatever a feature module declared
      #
      # Built as one list rather than several so a scrape-config collision is
      # impossible by construction: `renderScrapeConfigs` keys by name, and
      # "node", "podman" and "vmagent" are reserved here.
      scrapeConfig = {
        scrape_configs = [
          {
            job_name = "node";
            static_configs = [
              { targets = [ "127.0.0.1:${toString config.services.prometheus.exporters.node.port}" ]; }
            ];
            # `instance` becomes the host's name. Left alone it would be
            # `127.0.0.1:9100` on every machine, which is what Grafana legends
            # and alert templates would then show. See `rewriteInstanceTo` in
            # lib/observability.nix.
            relabel_configs = [ (obs.rewriteInstanceTo config.my.hostName) ];
          }
        ]
        ++ lib.optional config.my.observabilityContainerMetrics {
          job_name = "podman";
          static_configs = [
            { targets = [ "127.0.0.1:${toString config.my.observabilityPodmanExporterPort}" ]; }
          ];
          relabel_configs = [ (obs.rewriteInstanceTo config.my.hostName) ];
        }
        ++ [
          # vmagent's own /metrics (BOX-349): the "who watches the watcher"
          # layer, on every agent host, so a stalled collector shows up on the
          # vmagent dashboard instead of as a quiet gap in everyone else's.
          {
            job_name = "vmagent";
            static_configs = [ { targets = [ vmagentListenAddress ]; } ];
            relabel_configs = [ (obs.rewriteInstanceTo config.my.hostName) ];
            metric_relabel_configs = [ (obs.prefixVmAppVersion "vmagent-") ];
          }
        ]
        ++ obs.renderScrapeConfigs config.my.observability.scrapeTargets;
      };

      # Where vmagent serves its own metrics. One value for both the listen
      # flag and the self-scrape job, so they cannot point at different ports.
      vmagentListenAddress = "127.0.0.1:8429";

      # ── Textfile checks (BOX-332) ────────────────────────────────────
      #
      # One systemd service + timer pair per `my.observability.textfileChecks`
      # entry. A check answers a question only a command can answer (a
      # database's size, a certificate's remaining days), so the shape is
      # timer → run → write `<name>.prom` into node_exporter's textfile
      # directory; the next scrape exposes it as metrics with no exporter to
      # write.
      #
      # Built outside the `mkIf` so they can be named in `in`, then attached
      # under it. `lib.mkIf` cannot be applied to a bare attrset of units
      # without naming each one, so the whole conditional fragment uses
      # `mkIf` and merges these lists.
      #
      # Why a service unit per check instead of the timer's own ExecStart:
      # systemd timers cannot run commands. The service is also what gives a
      # check its own `User=`, its own failed state (visible as
      # `node_systemd_unit_state{state="failed"}`, which the generic rules
      # already alert on) and its own journal stream. One shared service would
      # make "which check broke" unanswerable.
      textfileCheckServices = lib.mapAttrs' (
        name: check:
        let
          unitUser = obs.checkUnitUser check;
        in
        lib.nameValuePair "textfile-check-${name}" {
          description = "Textfile check ${name} for node_exporter";
          path =
            with pkgs;
            [
              sqlite
              coreutils
              jq
              util-linux
            ]
            ++ check.path;
          serviceConfig = {
            Type = "oneshot";
            # The owning user of whatever the check reads. A check with an
            # escape hatch (`unreadableAs`) must be able to become root, so its
            # unit is root and the script drops to the owning user itself —
            # see obs.checkUnitUser.
            User = unitUser;
            # No `Group=`: systemd then derives the primary group from the user,
            # which is right for both cases — `podman:podman` for a check that
            # runs as the owning account, and `root:root` for one that may drop
            # to it. Setting it explicitly here was wrong for the first case.
            #
            # The check writes exactly one file, in the textfile directory, and
            # nothing else anywhere. `ReadWritePaths` lifts the namespace
            # restriction; membership of `obs.textfileGroup` is the POSIX
            # permission that actually lets the write through.
            SupplementaryGroups = [ obs.textfileGroup ];
            ProtectSystem = "strict";
            PrivateTmp = true;
            NoNewPrivileges = true;
            ReadWritePaths = [ obs.textfileDirectory ];
          };
          script = obs.checkPrelude check + "\n" + check.script;
        }
      ) config.my.observability.textfileChecks;

      textfileCheckTimers = lib.mapAttrs' (
        name: check:
        lib.nameValuePair "textfile-check-${name}" {
          description = "Periodic textfile check ${name}";
          wantedBy = [ "timers.target" ];
          timerConfig = {
            # A check reads a file or queries a database, so it runs on a
            # multi-minute clock, not a scrape interval.
            OnBootSec = "2m";
            OnUnitInactiveSec = check.interval;
            # `Persistent` only means something with a calendar spec, so it is
            # deliberately absent: `OnUnitInactiveSec` schedules from the last
            # run, and systemd's monotonic timers fire once on return anyway.
            RandomizedDelaySec = "30s";
            Unit = "textfile-check-${name}.service";
          };
        }
      ) config.my.observability.textfileChecks;
    in
    {
      config = lib.mkIf config.my.observabilityAgent {
        # ── Host metrics ────────────────────────────────────────────────
        #
        # node_exporter binds loopback: only this machine's vmagent scrapes it,
        # and a metrics endpoint on the LAN is an information leak with no
        # upside. `openFirewall` stays off for the same reason.
        #
        # Collectors: the defaults are the right baseline (cpu, meminfo,
        # filesystem, netdev, loadavg, ...). Added here are the ones that
        # matter for a headless server and are not on by default —
        #   systemd    unit states, so a failed unit is visible as a metric
        #   processes  per-unit counts rather than none
        #   hwmon      temperatures and fans, which is how "hot hardware"
        #              becomes alertable
        #   tcpstat    node_tcp_connection_states, for Node Exporter Full's
        #              TCP Stat panels. A handful of series (one per state
        #              that has connections). BOX-353.
        #   interrupts node_interrupts_total, for its IRQ Detail panel. It is
        #              per-CPU per-IRQ: measured 2722 cells on lumquat (87
        #              IRQs x 32 CPUs) and 2800 on calamansi (142 x 20), of
        #              which only ~250 are non-zero, because MSI vectors are
        #              pinned to one CPU. `--no-collector.interrupts.include-zeros`
        #              below drops the zero cells, so it costs ~250 series a
        #              host, not ~2.8k. A cell appears the first time its count
        #              leaves zero; the panel sums `without (cpu)`, so that is
        #              invisible there. BOX-353.
        # `drm` is per-host rather than universal: `my.observabilityGpuMetrics`
        # (lib/my-options-module.nix) is set by a host that has a GPU whose
        # telemetry node_exporter reads. Enabling it everywhere is meaningless
        # on a host without a GPU and costs a futile sysfs scan per scrape.
        services.prometheus.exporters.node = {
          enable = true;
          listenAddress = "127.0.0.1";
          enabledCollectors = [
            "systemd"
            "processes"
            "hwmon"
            "tcpstat"
            "interrupts"
          ]
          ++ lib.optional config.my.observabilityGpuMetrics "drm";
          # textfile: the directory BOX-332's checks write `<name>.prom` into.
          # Enabled with the directory created and empty, so the collector is
          # not switched on later as a second change to the same unit. The path
          # comes from `obs.textfileDirectory` so the collector's flag and the
          # checks' target cannot drift apart.
          extraFlags = [
            "--collector.textfile.directory=${obs.textfileDirectory}"
            # See `interrupts` above: ~250 series a host instead of ~2.8k.
            "--no-collector.interrupts.include-zeros"
          ];
        };

        # Granted to every account a check runs as, so a check can write its
        # own `<name>.prom`. See `obs.textfileGroup` for why a group is needed
        # at all and what it deliberately does not loosen.
        #
        # The check's *user* is added to it, not just the unit's
        # `SupplementaryGroups`: an `unreadableAs` check re-execs itself through
        # `runuser -u <user>`, and that starts a new session for that user with
        # its own group list. A group granted only to the unit therefore
        # disappears at exactly the point the check tries to write — which is
        # what kept `textfile-check-bifrost-logs-db` failing after the first
        # fix (journal: `runuser` closed the session, then
        # `.prom.<pid>: Permission denied`).
        users.groups.${obs.textfileGroup} = { };
        # Writers first, then the reader. Both are in one definition because
        # NixOS permits only one `users.users` path per module block.
        #
        # `node-exporter` needs the group too, not just the writers: the
        # directory is 2770, so the collector cannot even traverse it to reach
        # the 0644 `*.prom` files inside unless it is a member. The file mode
        # alone is not enough, which is why the textfile collector reported
        # success while emitting no `bifrost_logs_db_*` series on the first,
        # member-less layout.
        users.users =
          lib.mapAttrs' (
            _: check: lib.nameValuePair check.user { extraGroups = [ obs.textfileGroup ]; }
          ) config.my.observability.textfileChecks
          // {
            node-exporter.extraGroups = [ obs.textfileGroup ];
          };

        # Root-owned, group-writable by the checks' shared group, and NOT world
        # writable: an unrelated account still cannot create files here, so one
        # check cannot replace another's output. `ReadWritePaths` on each unit
        # lifts the `ProtectSystem=strict` restriction; this tmpfiles rule is
        # what supplies the POSIX permission — both are required, and the
        # first version of this module only had the former.
        #
        # `02770` (setgid) so files a check creates inherit the group and stay
        # group-writable, which the next run's `mv -f` needs.
        systemd.tmpfiles.rules = [
          "d ${obs.textfileDirectory} 02770 root ${obs.textfileGroup} -"
        ];

        systemd.timers = textfileCheckTimers;

        # A GPU host needs no extra device access for this: the drm and hwmon
        # collectors read `/sys/class/drm` and `/sys/class/hwmon`, which are
        # world-readable, so the exporter keeps its default hardening
        # (`DeviceAllow = [ "" ]`, `PrivateDevices = true`). Nothing here opens
        # `/dev/dri/cardN`; that would only be needed to talk to the GPU, which
        # a metrics scrape never does. See docs/lumquat-hardware.md for which
        # metrics the Strix Halo APU actually populates.

        # The checks themselves, if a feature declared any, plus BOX-331's
        # container exporter. The exporter is nested inside this one attrset
        # rather than declared as a second `systemd.services.<name>` in the same
        # block: NixOS permits only one definition of an option path per module
        # block, and the two spellings merged cleanly in git while failing to
        # evaluate.
        systemd.services = textfileCheckServices // {
          # The same group again on the collector's unit. `extraGroups` alone lives
          # in /etc/group, which a switch does not treat as a unit change, so a
          # node_exporter already running when the group was added keeps its old
          # group list until something restarts it. On calamansi that silently
          # broke every textfile check from 2026-11-27 to 2026-11-28
          # (`node_textfile_scrape_error 1`, "permission denied"). Naming it here
          # puts it in the unit file, so adding it restarts the collector.
          prometheus-node-exporter.serviceConfig.SupplementaryGroups = [ obs.textfileGroup ];

          prometheus-podman-exporter = lib.mkIf config.my.observabilityContainerMetrics {
            # ── Container metrics (BOX-331) ───────────────────────────────
            #
            # prometheus-podman-exporter speaks podman's own REST API, so what it
            # reports is labelled with the container names and pods this host
            # already thinks in, and it needs no cgroup or /sys/fs/cgroup access.
            # (`cadvisor` was the fallback and was not needed. BOX-331 first
            # packaged the exporter as an overlay; it now comes from nixpkgs.)
            #
            # ## Why it runs as the podman user, not root, and why that is the hard part
            #
            # lumquat's containers are **rootless**: `my.baseUsername` owns them and
            # the API socket is that user's
            # `/run/user/<uid>/podman/podman.sock`. So the exporter must run as that
            # user — a root exporter would see an empty container list and report
            # nothing, which looks identical to "no containers are running". Two
            # things follow:
            #
            #   * `CONTAINER_HOST` points at the user socket by explicit absolute
            #     path when the podman API service unit is present, so the exporter
            #     never has to guess the socket location from $XDG_RUNTIME_DIR.
            #     `podman.socket` (system) and `podman-user-api.socket` are both
            #     candidates; the user one is what rootless podman creates.
            #   * `XDG_RUNTIME_DIR` is set explicitly for the same reason — a system
            #     unit does not get one, and podman's Go client uses it as a
            #     fallback when CONTAINER_HOST is unset.
            #
            # The user must exist in the podman group's runtime dir *before* the
            # user's session starts, so this unit binds after `podman.socket` and
            # `linger-users` (which is what makes `/run/user/<uid>` exist for a user
            # who is not logged in — the same ordering `podman-network-llm-internal`
            # relies on in modules/features/llm.nix).
            #
            # ## Binding
            #
            # Loopback only, on `my.observabilityPodmanExporterPort`. Same argument
            # as node_exporter: a metrics endpoint on the LAN leaks which containers
            # exist on the machine for no benefit. `openFirewall` is deliberately not
            # used — there is no nixpkgs module here, so there is no firewall to
            # toggle; the bind address is the control.
            #
            # ## Collectors
            #
            # `--collector.enable-all` turns on container, pod, image, volume, network
            # and system. That is more than v1's dashboards use (containers and pods),
            # but the extras are cheap API reads against the same socket and they are
            # what makes "is the model image still on disk" answerable later without
            # another rebuild. `--collector.enhance-metrics` IS set (see the launcher
            # above, BOX-348): without it `name` exists only on the `_info` series and
            # every dashboard and alert that groups by container collapses to one
            # series per host.
            #
            # `--collector.container-stats-timeout` is raised from upstream's 2 s: a
            # rootless podman `stats` call for a container holding a 31 GB model can
            # exceed 2 s under load, and a timed-out stats read makes the whole
            # scrape fail rather than return stale numbers.
            description = "Prometheus exporter for podman containers";
            after = [
              "network-online.target"
              "podman.socket"
              "linger-users.service"
            ];
            wants = [ "network-online.target" ];
            wantedBy = [ "multi-user.target" ];
            # The runtime bump argument from llm.nix's container units applies
            # here too: the exporter was started against the old podman's API
            # socket, and after a bump the new podman serves a different one.
            restartTriggers = [ config.virtualisation.podman.package ];
            serviceConfig = {
              User = config.my.baseUsername;
              Group = config.my.baseUsername;
              # The socket path needs the user's numeric uid, which only the
              # running process can resolve; `podmanExporterLauncher` above does
              # that and documents both traps it exists to avoid. `HOME` is
              # still set here because it is a static, build-time value.
              Environment = [
                "HOME=${config.users.users.${config.my.baseUsername}.home}"
              ];
              ExecStart = "${podmanExporterLauncher}/bin/prometheus-podman-exporter-launch";
              Restart = "always";
              RestartSec = "10s";
            };
          };
        };

        # ── Shipping ────────────────────────────────────────────────────
        #
        # vmagent, not a second VictoriaMetrics: the split is scrape-here,
        # store-there, and on the observability host "there" happens to be
        # localhost. Keeping one binary per role means an agent host never
        # carries a time-series database it does not use.
        #
        # Disk buffering is the point of vmagent rather than a nice-to-have:
        # nixpkgs' module always passes `-remoteWrite.tmpDataPath` when a
        # remote-write URL is set, so samples survive a vmagent restart, a
        # calamansi reboot, or a network outage, and are delivered when the
        # path comes back. nixpkgs' `checkConfig` runs `vmagent -dryRun` over the
        # rendered scrape config at build time, but that only fails a broken
        # top-level document: a malformed *job* (bad regex, bad relabel action) is
        # logged as "skipping scrape_config" and dropped with exit 0 (BOX-355).
        # `obs.mkScrapeConfigCheck` below closes that gap by failing on that log
        # line, and `system.checks` puts it in the toplevel build.
        services.vmagent = {
          enable = true;
          remoteWrite.url = "http://${config.my.observabilityHostAddress}:${toString config.my.observabilityIngestPort}/api/v1/write";
          prometheusConfig = scrapeConfig;
        };

        # Evaluated from the *final* `prometheusConfig`, so the observability
        # host's extra jobs (merged in observability-host.nix) are covered too.
        system.checks = [
          (obs.mkScrapeConfigCheck {
            inherit pkgs;
            vmagent = config.services.vmagent.package;
            prometheusConfig = config.services.vmagent.prometheusConfig;
          })
        ];

        # vmagent's own metrics are the "who watches the watcher" layer: each
        # agent scrapes this port itself (the `vmagent` job above) and ships
        # the result with everything else, so a silent vmagent is visible.
        # VictoriaMetrics scrapes nothing. Loopback, like everything else on an
        # agent host.
        #
        # `remoteWrite.label` is not cosmetic and not optional here. Without it
        # every agent stamps its series with the *scraped target's* labels and
        # nothing about which machine they came from, so two hosts' samples
        # collide on the same label set once they reach one VictoriaMetrics:
        #
        #   lumquat   scrapes 127.0.0.1:9100 job="node"
        #   calamansi scrapes 127.0.0.1:9100 job="node"
        #
        # Both push `up{job="node",instance="127.0.0.1:9100"}` and the last
        # writer wins. That is what made lumquat's metrics appear to be missing
        # on calamansi while vmagent reported 331 successful remote writes and
        # the query side showed only local instances (measured on calamansi
        # 2026-11-27). Adding `host` separates them and gives every dashboard
        # and rule one label to filter on.
        #
        # VictoriaLogs did not need this because it stamps `_HOSTNAME` itself;
        # VictoriaMetrics has no automatic origin label, so it has to be
        # declared. The value is `my.hostName`, not the scraped instance, so it
        # identifies the machine that *collected* the sample.
        services.vmagent.extraArgs = [
          "-httpListenAddr=${vmagentListenAddress}"
          "-remoteWrite.label=host=${config.my.hostName}"
        ];

        # ── Logs ────────────────────────────────────────────────────────
        #
        # The whole journal, to the observability host's VictoriaLogs. See this
        # file's header for why `systemd-journal-upload` alone is the right
        # answer and what its two free properties are (offline catch-up, and no
        # per-service declaration).
        #
        # `services.journald.upload` is a real nixpkgs module, so the unit is
        # systemd's own `systemd-journal-upload.service` with nixpkgs'
        # `Restart = "always"` (upstream says `on-failure`) and a native
        # `journal-upload.conf` generated from `settings`. Nothing is
        # hand-written here, which is the point: the collector needs the
        # `systemd-journal` group to read the journal, and the upstream unit
        # already declares `SupplementaryGroups=systemd-journal` — so there is no
        # group membership for us to add, and nothing to get wrong on a new
        # host.
        #
        # The URL goes to `my.observabilityHostAddress`, which every agent host
        # already sets for vmagent, so logs and metrics cannot point at
        # different machines. On the observability host itself that is
        # loopback, which is correct: it stores its own journal locally and
        # ships it over the loopback interface.
        #
        # No `NetworkTimeoutSec`: unset means the uploader waits out an outage
        # rather than exiting, so a calamansi reboot does not need the unit to
        # be resurrected. Combined with `--save-state` in the upstream unit, that
        # is what makes "written while it was down, delivered after" work.
        services.journald.upload = {
          enable = true;
          settings.Upload.URL = obs.journalUploadUrl config.my.observabilityHostAddress config.my.observabilityLogsPort;
        };
      };
    };
}
