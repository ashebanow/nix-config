# Contract test for the `my.observability` option set (BOX-326), extended by
# BOX-327 (a remote agent, GPU telemetry, the Host detail dashboard), BOX-330
# (journal shipping and the log store), BOX-329 (rules and the alerting path),
# BOX-331 (container metrics, llama.cpp scrape targets, rules, dashboards) and
# BOX-332 (textfile checks and the bifrost dashboard), BOX-336 (the archive
# share, the weekly metrics backup and the generic archive-stale rule) and
# BOX-337 (the daily redacted log export, run against a scratch VictoriaLogs).
#
# The seam this ticket establishes is "a feature module declares a source and
# the machine's machinery picks it up". That is exactly what BOX-331
# (containers/llama.cpp) and BOX-338 (dashboards) will do, so this exercises
# their future call shape rather than the option set in isolation.
#
# Run: nix eval --impure --file lib/tests/observability-contract.nix --json
#
# A plain eval, not a NixOS test: there is no host to boot (calamansi is not
# installed until BOX-324), and a broken contract shows up in rendered
# configuration values long before it shows up as a running system.
#
# Nine seams are covered, because they gather differently:
#
#   scrapeTargets -> this host's agent       extended in-process
#   dashboards    -> the observability host  gathered from `inputs.self`
#   a remote agent -> where it remote-writes extended in-process
#   journald      -> every agent host        extended in-process (BOX-330)
#   retention/UID -> the observability host  extended in-process (BOX-330)
#   the committed agent host                 read from `inputs.self`
#   GPU telemetry -> per-host collector flag extended in-process
#   rules         -> the observability host  gathered, via the documented
#                                            `my.observabilityGatheredHosts` hook
#   alerting      -> Alertmanager's config   rendered, asserted as data
#   textfileChecks -> this host's agent      extended in-process (BOX-332)
#   the bifrost check + dashboard             read from the committed lumquat
#
# The dashboard seam reads the *committed* flake's host configurations, so it
# cannot be exercised by `extendModules` (an extended config is not in
# `inputs.self`). It is asserted on the committed hosts instead: whatever
# dashboards calamansi declares must appear in the provider's directory
# alongside the prebuilts.
#
# The rules seam has the same problem and a documented answer:
# `my.observabilityGatheredHosts`, empty on every real host, lets a test supply
# the set of hosts to gather. Without it there is no way to demonstrate "a rule
# declared on lumquat reaches calamansi" before the rule itself is committed.
#
# ## How this fails
#
# `nix eval` exits 0 whatever the output JSON says, so printing a `false` is
# not a gate. `assertions` below is the gate: every broken assertion's message
# is thrown together, so the eval fails with the whole list of what broke. The
# returned attribute set is the readable output that makes a failure
# diagnosable without re-deriving the values by hand.
let
  flake = builtins.getFlake (toString ../../.);

  lib = flake.nixosConfigurations.calamansi.pkgs.lib;

  # What a consuming feature module will look like. Deliberately uses the
  # public option paths only — no internals of the rendering helpers — so this
  # test breaks if the contract breaks, not merely if the implementation moves.
  featureModule = {
    config.my.observability = {
      # The BOX-331 shape: a container's metrics, published on loopback, with
      # the model name as a label and a slower interval.
      scrapeTargets.llama-qwen = {
        address = "127.0.0.1:8080";
        labels.model = "qwen-27b";
        interval = "30s";
      };
      # Defaults-only shape: address is the only required field.
      scrapeTargets.plain = {
        address = "127.0.0.1:9101";
      };
    };
  };

  # The direction that has to work in production: an *agent host that is not
  # the observability host* — BOX-327's lumquat. Simulated here by moving the
  # remote-write address off loopback, so the simulation does not depend on any
  # committed host's LAN address.
  remoteAgentModule = {
    # Deliberately a documentation-range address (TEST-NET-3), not any host's
    # real one: this asserts the *mechanism* (remote-write follows the option),
    # and must not start failing because the house LAN was re-addressed.
    config.my.observabilityHostAddress = "203.0.113.10";
  };

  # A host with a GPU whose telemetry node_exporter can read.
  gpuModule = {
    config.my.observabilityGpuMetrics = true;
  };

  cfg =
    (flake.nixosConfigurations.calamansi.extendModules {
      modules = [ featureModule ];
    }).config;

  remoteCfg =
    (flake.nixosConfigurations.calamansi.extendModules {
      modules = [
        featureModule
        remoteAgentModule
      ];
    }).config;

  gpuCfg =
    (flake.nixosConfigurations.calamansi.extendModules {
      modules = [ gpuModule ];
    }).config;

  scrapeConfigs = cfg.services.vmagent.prometheusConfig.scrape_configs;
  jobNamed = name: builtins.head (builtins.filter (j: j.job_name == name) scrapeConfigs);
  jobNames = map (j: j.job_name) scrapeConfigs;

  # ── The real agent host (BOX-327's lumquat) ─────────────────────────
  #
  # `extendModules` above simulates a remote agent; this is the committed one,
  # and it is the host the dashboard's target names must match. Node Exporter
  # Full selects its series with `job="node"`, and that job is named in the
  # agent module, not in the dashboard: asserting the name here is what stops
  # the two drifting apart without anything in between noticing.
  lumquat = flake.nixosConfigurations.lumquat.config;

  # BOX-334's two jobs, read from calamansi's *rendered* agent config so a
  # module that stops declaring them fails here rather than on the host.
  storage2Job = jobNamed "storage2";
  storage2ExporterJob = jobNamed "storage2-exporter";
  storage2Address = flake.nixosConfigurations.calamansi.config.my.storage2Address;
  snmpAuth =
    flake.nixosConfigurations.calamansi.config.services.prometheus.exporters.snmp.configuration.auths.storage2;

  lumquatJobNames = map (j: j.job_name) lumquat.services.vmagent.prometheusConfig.scrape_configs;
  lumquatNodeJob = builtins.head (
    builtins.filter (j: j.job_name == "node") lumquat.services.vmagent.prometheusConfig.scrape_configs
  );
  lumquatNodeExporterTarget = "127.0.0.1:${toString lumquat.services.prometheus.exporters.node.port}";
  lumquatCollectors = lumquat.services.prometheus.exporters.node.enabledCollectors;

  # BOX-353: every committed agent host, found by its flag rather than listed,
  # so a host added later is covered without editing this file.
  agentHosts = lib.filterAttrs (
    _: h: h.config.my.observabilityAgent or false
  ) flake.nixosConfigurations;
  agentHostsMissing =
    collectorOrFlag: pick:
    builtins.attrNames (
      lib.filterAttrs (
        _: h: !builtins.elem collectorOrFlag (pick h.config.services.prometheus.exporters.node)
      ) agentHosts
    );

  # The remote-write URL a host that is not the observability host must *not*
  # have: its own loopback. Computed rather than written out so the assertion
  # does not go stale if the default port changes.
  loopbackRemoteWrite = "http://127.0.0.1:${toString lumquat.my.observabilityIngestPort}/api/v1/write";

  # ── The dashboard seam ──────────────────────────────────────────────
  #
  # The provider directory as it will exist on the host, and the prebuilts as
  # fetched — both are derivations, so this also proves each pinned hash still
  # resolves to the JSON it claims to.
  dashboardProvider = builtins.elemAt flake.nixosConfigurations.calamansi.config.services.grafana.provision.dashboards.settings.providers 0;
  dashboardFiles = builtins.attrNames (builtins.readDir dashboardProvider.options.path);

  # One reader for every dashboard JSON: file name in the provider directory ->
  # parsed body. (BOX-359: it used to be copied at each call site.)
  readDashboard = f: builtins.fromJSON (builtins.readFile (dashboardProvider.options.path + "/${f}"));

  # One regex-capture helper. `regex` must hold exactly one capture group;
  # `builtins.split` interleaves the text pieces (strings) with one list per
  # match, so keeping the lists and taking each one's head yields the captures.
  capturesOf =
    regex: text: map builtins.head (builtins.filter builtins.isList (builtins.split regex text));

  # Every panel, with the panels inside rows (collapsed or not) lifted out, so
  # a check cannot miss a panel just because a row holds it.
  flattenPanels = panels: builtins.concatMap (p: [ p ] ++ flattenPanels (p.panels or [ ])) panels;

  declaredDashboardKeys = builtins.attrNames (
    flake.nixosConfigurations.calamansi.config.my.observability.dashboards
  );

  # The dashboard as Grafana will actually serve it — read **through** the
  # provider directory, not from the module's source file. `readFile` does
  # follow the farm's symlinks (an earlier comment here claimed otherwise and a
  # reviewer disproved it), and going through the farm is strictly stronger: it
  # proves the bytes Grafana loads are the ones asserted, rather than proving
  # something about a file the farm might in principle not point at. Same shape
  # as `nodeExporterFullJson` below.
  storage2DashboardJson = readDashboard "storage2.json";

  # ── BOX-330: the agent's always-on collectors ──────────────────────
  #
  # The observability host is also an agent, so its own config proves the shared
  # module wires journal shipping. The remote case — an agent host that is not
  # the observability host — is `remoteCfg` below, which is BOX-327's call shape.
  hostCfg = flake.nixosConfigurations.calamansi.config;
  hostJournal = hostCfg.services.journald.upload;

  nodeExporterFullJson = readDashboard "prebuilt-node-exporter-full.json";

  # Enough of Node Exporter Full to prove the pinned bytes are the dashboard
  # and not an error page: its uid, its title, and the datasource variable
  # Grafana binds to whatever Prometheus datasource exists. A hardcoded UID
  # here would mean the dashboard needed vendoring before it could render.
  nodeExporterFullFacts = {
    inherit (nodeExporterFullJson) uid title schemaVersion;
    panelCount = builtins.length nodeExporterFullJson.panels;
    datasourceVariables = map (v: v.name) (
      builtins.filter (v: v.type == "datasource") nodeExporterFullJson.templating.list
    );
  };

  # ── BOX-330: the log store's retention and its datasource UID ───────
  #
  # ExecStart is where nixpkgs' VictoriaLogs module puts the binary's flags, and
  # `services.victorialogs` has no retention option — so this is the only place
  # to prove BOX-319's "90 days, 80% disk cap" actually reaches the process.
  victorialogsExecStart = hostCfg.systemd.services.victorialogs.serviceConfig.ExecStart;

  # The UID was reserved by BOX-326 before the datasource existed; this asserts
  # the provisioned datasource uses that exact value, because every dashboard
  # written in between already points at it. The literal is deliberate: it is
  # the contract, so a test that read it from the same place the implementation
  # does could not catch a typo in it.
  logDatasource = builtins.head (
    builtins.filter (
      d: d.uid == "victorialogs"
    ) hostCfg.services.grafana.provision.datasources.settings.datasources
  );

  # ── BOX-357: no Alertmanager datasource while unified alerting is off ─
  #
  # Grafana only ships the Alertmanager datasource plugin with unified
  # alerting, which is disabled (vmalert evaluates, BOX-320). Provisioning one
  # anyway gives a datasource whose health check returns 500 plugin.unavailable.
  provisionedDatasourceTypes = map (
    d: d.type
  ) hostCfg.services.grafana.provision.datasources.settings.datasources;

  # ── BOX-329: alert rules, gathered and rendered ─────────────────────
  #
  # The gather reads `inputs.self`, so the lumquat side of the acceptance
  # criterion is simulated the one way it can be: an extended lumquat (carrying
  # the fixture ruleset and the agent flag BOX-327 sets) handed to calamansi
  # through `my.observabilityGatheredHosts`.
  obsHelper = import ../../lib/observability.nix { inherit lib; };

  lumquatWithRules = flake.nixosConfigurations.lumquat.extendModules {
    modules = [
      {
        config.my.observability.rules.llama-queue.files = [
          ./fixtures/box329-sample-lumquat.rules.yaml
        ];
      }
    ];
  };

  gatherHosts = {
    calamansi = flake.nixosConfigurations.calamansi;
    lumquat = lumquatWithRules;
  };

  gatherCfg =
    (flake.nixosConfigurations.calamansi.extendModules {
      modules = [ { config.my.observabilityGatheredHosts = gatherHosts; } ];
    }).config;

  # The rule farm's file names, computed with the *same* helper the host module
  # uses. Reading the rendered directory instead would make this eval depend on
  # a build (the farm is a derivation), and the farm contains exactly one
  # symlink per entry here, so the two cannot differ without this changing too.
  defaultRulesets = {
    generic = {
      type = "metrics";
      files = [
        (builtins.path {
          path = ../../modules/features/observability-default.rules.yaml;
          name = "observability-default.rules.yaml";
        })
        (builtins.path {
          path = ../../modules/features/observability-watchdog.rules.yaml;
          name = "observability-watchdog.rules.yaml";
        })
      ];
    };
    expected-hosts = obsHelper.expectedHostsRuleset expectedHostNames;
  };

  committedRuleEntries = obsHelper.mkRuleFiles (
    obsHelper.rulesetsOfType "metrics" (
      defaultRulesets
      // lib.concatMapAttrs (
        hostName: host:
        lib.mapAttrs' (
          name: ruleset: lib.nameValuePair "${hostName}-${name}" ruleset
        ) host.config.my.observability.rules
      ) (lib.filterAttrs (_: host: host.config.my.observabilityAgent or false) flake.nixosConfigurations)
    )
  );

  gatheredRuleEntries = obsHelper.mkRuleFiles (
    obsHelper.rulesetsOfType "metrics" (
      defaultRulesets
      // lib.concatMapAttrs (
        hostName: host:
        lib.mapAttrs' (
          name: ruleset: lib.nameValuePair "${hostName}-${name}" ruleset
        ) host.config.my.observability.rules
      ) (lib.filterAttrs (_: host: host.config.my.observabilityAgent or false) gatherHosts)
    )
  );

  # Every committed agent host now declares at least one feature ruleset —
  # BOX-334 on calamansi (storage2), BOX-331 (`llm`) and BOX-332 (`bifrost`) on
  # lumquat — so "a new agent host gets the generic defaults for free" can no
  # longer be read off any of them. It is asserted instead on calamansi with its
  # own feature switched off *and* with no gathered hosts at all: the shape of a
  # brand-new agent host that has declared nothing.
  #
  # Listing the committed lumquat here (as this did before BOX-331) would defeat
  # the point: its rulesets would be gathered in, and this would assert that
  # feature rules are generic rules.
  genericOnlyFlake = {
    calamansi = flake.nixosConfigurations.calamansi.extendModules {
      modules = [
        { config.my.storage2 = lib.mkForce false; }
        { config.my.observabilityArchive = lib.mkForce false; }
        { config.my.observabilityGatheredHosts = { }; }
      ];
    };
  };

  genericOnlyRuleFiles = map (f: f.name) (
    obsHelper.mkRuleFiles (
      obsHelper.rulesetsOfType "metrics" (
        defaultRulesets
        // lib.concatMapAttrs (
          hostName: host:
          lib.mapAttrs' (
            name: ruleset: lib.nameValuePair "${hostName}-${name}" ruleset
          ) host.config.my.observability.rules
        ) (lib.filterAttrs (_: host: host.config.my.observabilityAgent or false) genericOnlyFlake)
      )
    )
  );

  committedRuleFiles = map (f: f.name) committedRuleEntries;
  gatheredRuleFiles = map (f: f.name) gatheredRuleEntries;

  # The directory each vmalert unit actually loads, from its own `-rule=` flag.
  ruleDirOf =
    unit: builtins.head (builtins.match ".*-rule=(/[^ ']+)/\\*\\.yaml.*" unit.serviceConfig.ExecStart);

  committedRuleDir = ruleDirOf hostCfg.systemd.services.vmalert;
  gatheredRuleDir = ruleDirOf gatherCfg.systemd.services.vmalert;

  # Every `alert:` name in a rule file, so a reader sees which rules ship
  # without opening the YAML.
  alertNamesIn =
    file:
    let
      text =
        builtins.readFile
          (builtins.head (builtins.filter (f: f.name == file) committedRuleEntries)).path;
      lines = builtins.filter builtins.isString (builtins.split "\n" text);
      matched = map (line: builtins.match "[ ]*- alert: (.*)" line) lines;
    in
    map builtins.head (builtins.filter (m: builtins.isList m && m != [ ]) matched);

  # Only the generic files: `committedRuleFiles` now also contains BOX-334's
  # storage2 ruleset and BOX-331's lumquat `llm` ruleset, and this list is the
  # *stack's* default alert set.
  defaultRuleNames = builtins.concatMap alertNamesIn [
    "generic.0.yaml"
    "generic.1.yaml"
  ];
  storage2RuleNames = alertNamesIn "calamansi-storage2.0.yaml";

  # The stack's own rules, i.e. those in the two `generic.*` files. BOX-332 and
  # BOX-331 add feature rules to the same committed farm, and "the defaults are
  # the stack's" is a statement about `generic.*`, not about everything loaded.
  genericRuleFiles = builtins.filter (n: lib.hasPrefix "generic." n) committedRuleFiles;
  genericRuleNames = builtins.concatMap alertNamesIn genericRuleFiles;

  alertmanagerConfig = hostCfg.services.prometheus.alertmanager.configuration;
  alertmanagerRoute = alertmanagerConfig.route;
  alertmanagerReceivers = alertmanagerConfig.receivers;
  receiverNamed = name: builtins.head (builtins.filter (r: r.name == name) alertmanagerReceivers);

  pushoverConfig = builtins.head (receiverNamed "pushover").pushover_configs;

  # ── BOX-331: containers and llama.cpp ───────────────────────────────
  #
  # lumquat is the host that owns the model containers and the podman exporter,
  # so everything here is read from the committed lumquat config rather than an
  # extended one: these are properties of the real deployment, and a test that
  # extended a host could pass while the committed one stayed broken.

  # The container unit's `ports` argument, as `virtualisation.oci-containers`
  # renders it. That option is a passthrough list of `podman run -p` strings, so
  # the port mapping *is* the string and loopback binding is readable only from
  # its shape — hence the parse below rather than a substring search.
  qwenContainer = lumquat.virtualisation.oci-containers.containers.qwen-35b-a3b;
  qwenPorts = qwenContainer.ports;

  # "[<bind>:]<hostPort>:<containerPort>" -> the bind, or null when unbound
  # (which podman answers by listening on every interface — the thing this test
  # exists to prevent).
  bindOf =
    spec:
    let
      parts = lib.splitString ":" spec;
    in
    if builtins.length parts >= 3 then builtins.head parts else null;

  # Only the metrics publish: the inference port is a separate mapping whose
  # host side is models.nix's `port`, not `metricsPort`.
  metricsPorts = builtins.filter (spec: lib.hasInfix ":8080" spec) qwenPorts;

  lumquatScrapeTargets = lumquat.my.observability.scrapeTargets;
  llamaTargetNames = builtins.filter (n: lib.hasPrefix "llama-" n) (
    builtins.attrNames lumquatScrapeTargets
  );

  # The agent's rendered scrape config, as the committed lumquat has it.
  lumquatScrapeJobs = lumquat.services.vmagent.prometheusConfig.scrape_configs;
  llamaJobs = builtins.filter (j: lib.hasPrefix "llama-" j.job_name) lumquatScrapeJobs;
  podmanJobs = builtins.filter (j: j.job_name == "podman") lumquatScrapeJobs;

  # The podman exporter unit, and where it listens.
  #
  # `ExecStart` is a generated launcher script, not a command line: the unit needs
  # to set XDG_RUNTIME_DIR and CONTAINER_HOST from the running user's uid and then
  # `exec` the exporter, and a raw multi-line ExecStart is rejected by systemd.
  # So the properties worth asserting live in the script's text and are read from
  # there. Reading the file keeps these as real assertions rather than dropping
  # them — they still fail if the socket path or the listen address regresses,
  # which is exactly the mistake they were written to catch.
  podmanExporterUnit = lumquat.systemd.services.prometheus-podman-exporter;
  podmanExporterExecStart = podmanExporterUnit.serviceConfig.ExecStart;
  podmanExporterScript = builtins.readFile podmanExporterExecStart;
  podmanExporterEnv = podmanExporterUnit.serviceConfig.Environment;

  # The BOX-331 ruleset and dashboards, as committed.
  lumquatRulesets = lumquat.my.observability.rules;
  lumquatDashboards = lumquat.my.observability.dashboards;

  # ── BOX-348: which podman series carry `name` ────────────────────────
  #
  # prometheus-podman-exporter labels its container series with `id`, `pod_id`
  # and `pod_name` only; `name` (and `image`, `ports`) live on
  # `podman_container_info` alone — unless the exporter runs with
  # `--collector.enhance-metrics`, which copies the info labels onto every
  # container series. Without it, `sum by (instance, name)` over
  # `podman_container_cpu_seconds_total` silently collapses every container into
  # one series per host, `label_values(…_state, name)` is empty, and
  # `name=~"$container"` matches everything. Nothing errors; the panels just
  # lie. So: every dashboard expression or variable query that reads a
  # non-info `podman_container_*` series and uses `name` must either join the
  # name in from `podman_container_info` or rely on the flag being set.
  podmanDashboardBodies =
    map (d: builtins.fromJSON (builtins.readFile d.path)) (builtins.attrValues lumquatDashboards)
    ++ [ overviewDashboard ];
  podmanDashboardQueries = lib.concatMap (
    body:
    let
      panels = flattenPanels (body.panels or [ ]);
      exprs = lib.concatMap (p: map (t: t.expr or "") (p.targets or [ ])) panels;
      vars = lib.concatMap (
        v:
        [ (v.definition or "") ]
        ++ (if builtins.isAttrs (v.query or null) then [ (v.query.query or "") ] else [ (v.query or "") ])
      ) (body.templating.list or [ ]);
    in
    exprs ++ vars
  ) podmanDashboardBodies;
  # Reads a container series other than `_info`.
  readsPodmanContainerSeries =
    q: lib.hasInfix "podman_container_" (builtins.replaceStrings [ "podman_container_info" ] [ "" ] q);
  # Groups, filters or extracts by the `name` label (not `pod_name`).
  usesNameLabel =
    q:
    builtins.match ".*[(, ]name[,) ].*" q != null
    || builtins.match ".*[{, ]name ?(=~|!~|!=|=).*" q != null;
  joinsNameFromInfo = q: lib.hasInfix "group_left(name) podman_container_info" q;
  podmanNameQueries = builtins.filter (
    q: readsPodmanContainerSeries q && usesNameLabel q && !joinsNameFromInfo q
  ) podmanDashboardQueries;
  podmanExporterEnhancesMetrics = lib.hasInfix "--collector.enhance-metrics" podmanExporterScript;

  # ── BOX-354: the Containers table joins on one key ──────────────────
  #
  # The table builds one row per container from several instant queries and a
  # `merge` transform. Merge joins rows on *every* field the frames share, so a
  # frame carrying an extra label (`id`, `pod_id`, `image`, vmagent's `host`)
  # that another frame lacks or aggregates away splits a container across rows
  # and leaves cells blank. The invariant: every target reduces to exactly the
  # join key, `max by (instance, name)`, and a field filter keeps only that key
  # and the values, so no frame can bring a stray label into the join.
  containersTable = builtins.head (
    builtins.filter (p: p.title or "" == "Containers" && p.type == "table") (
      flattenPanels (readDashboard "containers.json").panels
    )
  );
  containersTableJoinedTargets = builtins.filter (
    t: builtins.match "max by \\(instance, name\\) \\(.*\\)" t.expr != null
  ) containersTable.targets;
  containersTableTransformIds = map (t: t.id) containersTable.transformations;
  containersTableFieldFilter = builtins.head (
    builtins.filter (t: t.id == "filterFieldsByName") containersTable.transformations ++ [ { } ]
  );

  # The rule file text, read from the committed YAML — not through vmalert's
  # rendered farm, because this eval must not depend on a build. Alert names are
  # extracted from the same `- alert: <name>` shape the generic rules use.
  llmRulesText = builtins.readFile ../../modules/features/llm.rules.yaml;
  llmRulesLines = builtins.filter builtins.isString (builtins.split "\n" llmRulesText);
  llmAlertNames = map builtins.head (
    builtins.filter (m: builtins.isList m && m != [ ]) (
      map (line: builtins.match "[ ]*- alert: (.*)" line) llmRulesLines
    )
  );

  # The ruleset name the host renders for lumquat's `llm` entry, in the
  # `<host>-<ruleset>.<n>.yaml` scheme (obs.mkRuleFiles).
  committedLlmRuleFiles = builtins.filter (n: lib.hasPrefix "lumquat-llm." n) committedRuleFiles;
  # ── BOX-332: textfile checks ───────────────────────────────────────────
  #
  # The acceptance criterion is "the helper is generic: another feature could add
  # a sqlite check in a few lines", so the test declares **two** checks that it
  # did not have to write: one from `obs.sqliteCheck`, against a database that
  # does not exist on any host (the point is the rendering, not the file), and
  # one hand-written `textfileScript`. Between them they prove the shape a future
  # feature copies.

  # A trivial second consumer: a plain textfile check with no helper at all,
  # which is what "not every check is a sqlite check" looks like.
  secondConsumerModule = {
    config.my.observability.textfileChecks.disk-snapshot = {
      user = "podman";
      interval = "1h";
      script = obsHelper.textfileScript "disk-snapshot" ''
        printf '# TYPE sample_gauge gauge\nsample_gauge 1\n' | emit_textfile
      '';
    };
  };

  # A sqlite check, in the shape a feature module writes it.
  sqliteConsumerModule = {
    config.my.observability.textfileChecks.demo-db = obsHelper.sqliteCheck {
      name = "demo-db";
      database = "/var/lib/demo/demo.db";
      table = "events";
      user = "podman";
    };
  };

  checkCfg =
    (flake.nixosConfigurations.calamansi.extendModules {
      modules = [
        sqliteConsumerModule
        secondConsumerModule
      ];
    }).config;

  checkNames = builtins.filter (n: lib.hasPrefix "textfile-check-" n) (
    builtins.attrNames checkCfg.systemd.services
  );
  checkTimers = builtins.filter (n: lib.hasPrefix "textfile-check-" n) (
    builtins.attrNames checkCfg.systemd.timers
  );

  demoService = checkCfg.systemd.services."textfile-check-demo-db";
  demoScript = demoService.script;
  diskService = checkCfg.systemd.services."textfile-check-disk-snapshot";
  demoTimer = checkCfg.systemd.timers."textfile-check-demo-db".timerConfig;
  diskTimer = checkCfg.systemd.timers."textfile-check-disk-snapshot".timerConfig;

  # The directory node_exporter is told to read, from its own flag. This is the
  # assertion that matters most: the checks write into the directory the
  # collector actually scans, and both sides get it from
  # `obs.textfileDirectory` so a rename cannot half-apply.
  textfileDirFlag = builtins.head (
    builtins.filter (f: lib.hasPrefix "--collector.textfile.directory=" f) (
      checkCfg.services.prometheus.exporters.node.extraFlags
    )
  );
  textfileDir =
    builtins.substring (builtins.stringLength "--collector.textfile.directory=") 1000
      textfileDirFlag;

  # ── BOX-332: the committed bifrost check and its dashboard ───────────
  #
  # Read from the committed lumquat, because the host that matters is the one
  # that will run it. The assertions below are what stops the rendered script
  # drifting away from the read-only contract BOX-202 established.
  bifrostService = lumquat.systemd.services."textfile-check-bifrost-logs-db";
  bifrostScript = bifrostService.script;
  bifrostTimer = lumquat.systemd.timers."textfile-check-bifrost-logs-db".timerConfig;

  # The bifrost dashboard's identity, read out of the provider directory. A
  # dashboard whose datasource UID is wrong renders empty, which looks exactly
  # like "no data yet" — so the UID is asserted, not eyeballed.
  bifrostDashboard =
    if builtins.elem "bifrost.json" dashboardFiles then readDashboard "bifrost.json" else { };

  # A panel and each of its targets must both name the datasource: Grafana
  # resolves the panel-level one for display, and a target with no `datasource`
  # of its own inherits it — but an *explicitly wrong* one on either renders the
  # panel empty, so both are collected. `uid` may be a bare string in older
  # schema versions, so both spellings are accepted rather than reported as
  # missing.
  uidOf =
    ds:
    if builtins.isAttrs ds then
      ds.uid or ""
    else if builtins.isString ds then
      ds
    else
      "";
  bifrostDashboardDatasources_raw = builtins.concatMap (
    panel:
    [ (uidOf (panel.datasource or "")) ] ++ map (t: uidOf (t.datasource or "")) (panel.targets or [ ])
  ) (flattenPanels (bifrostDashboard.panels or [ ]));

  bifrostDashboardDatasources = builtins.filter (d: d != "") bifrostDashboardDatasources_raw;

  bifrostAlertsInGathered = builtins.filter (n: n == "lumquat-bifrost.0.yaml") gatheredRuleFiles;

  # ── BOX-338: the Overview home dashboard ────────────────────────────
  #
  # Read through the provider directory like every other dashboard here, plus
  # the Grafana `[dashboards]` setting that makes it the page Grafana opens on.
  # The two must agree: a home path naming a file that is not in the directory
  # makes Grafana silently fall back to its own home page, and nothing in the
  # config looks wrong.
  grafanaSettings = hostCfg.services.grafana.settings;
  homeDashboardPath = grafanaSettings.dashboards.home_dashboard_path;
  overviewFile = builtins.baseNameOf homeDashboardPath;

  overviewDashboard =
    if builtins.elem overviewFile dashboardFiles then readDashboard overviewFile else { };

  # Flattened: a panel inside a collapsed row is still a panel on the page.
  overviewPanels = flattenPanels (overviewDashboard.panels or [ ]);

  # Every hyperlink a reader can click, flattened out of the `text` panels.
  # Every link on this dashboard is one: the sections are `text` panels and the
  # status tiles are `stat` panels, which carry no link of their own. That is a
  # deliberate layout choice rather than a limitation — see the ticket notes —
  # and it is what makes the link inventory below exhaustive rather than a
  # sample: `text` panels are the only place this dashboard can hold a link.
  #
  # One capture group, so `split` hands back exactly the path for each link and
  # the interleaved text pieces can be dropped by keeping only the lists.
  overviewLinks = builtins.concatMap (
    p: if p.type == "text" then capturesOf "href=\"([^\"]*)\"" (p.options.content or "") else [ ]
  ) overviewPanels;

  # The detail dashboards of BOX-322's list, by the uid each one actually
  # declares in the provider directory. Node Exporter Full is the prebuilt Host
  # detail dashboard (asserted above as uid rYdddlPWk); the other four are
  # ours. The literal here, rather than a lookup, is deliberate: a dashboard
  # that renamed its uid would make this list stale, and the Overview's links
  # would 404 to Grafana's dashboard-not-found page.
  detailDashboardUids = [
    "rYdddlPWk" # Host detail — Node Exporter Full (BOX-327), prebuilt
    "containers-v1" # Containers (BOX-331)
    "llm-v1" # LLM (BOX-331)
    "bifrost-logs-db" # Bifrost (BOX-332)
    "storage2-nas" # storage2 (BOX-334)
  ];

  # The uid each of our own dashboards declares, read from the directory, so
  # the list above is checked against reality instead of trusted.
  declaredUidsOf = files: map (f: (readDashboard f).uid or null) files;
  # Our own dashboards: every provisioned file except the vendored `prebuilt-*`
  # ones (upstream JSON, not ours to police). The Overview is one of them; the
  # four detail dashboards are the same list without it.
  ownDashboardFiles = builtins.filter (f: !lib.hasPrefix "prebuilt-" f) dashboardFiles;
  ownDetailDashboardFiles = builtins.filter (f: f != overviewFile) ownDashboardFiles;
  ourDashboardUids = declaredUidsOf ownDetailDashboardFiles;
  # Named, not counted, so a guard fails by saying which dashboard went missing.
  expectedOwnDashboardFiles = [
    overviewFile
    "containers.json"
    "llm.json"
    "bifrost.json"
    "storage2.json"
  ];

  # ── BOX-352: every query string our own dashboards send ─────────────
  #
  # Every one of our dashboards (`ownDashboardFiles`: Overview included,
  # the vendored prebuilts excluded) as
  # Grafana serves it, walked recursively for the PromQL it will actually run: panel `expr`s and
  # the templating `query`/`definition` strings. Descriptions are prose and are
  # deliberately not scanned, so a panel may *explain* a metric it no longer
  # queries.
  queryKeys = [
    "expr"
    "query"
    "definition"
  ];
  queryStringsOf =
    v:
    if builtins.isAttrs v then
      lib.concatLists (
        lib.mapAttrsToList (
          k: x: if builtins.elem k queryKeys && builtins.isString x then [ x ] else queryStringsOf x
        ) v
      )
    else if builtins.isList v then
      lib.concatMap queryStringsOf v
    else
      [ ];
  featureDashboardQueries = lib.concatMap (
    f:
    map (q: {
      file = f;
      expr = q;
    }) (queryStringsOf (readDashboard f))
  ) ownDashboardFiles;

  # `X or vector(0)` turns "X is absent" into a plausible 0, which is how the
  # LLM *KV cache in use* stat read 0% for a metric llama.cpp no longer emits.
  # One shape is exempt because there an empty result genuinely *is* zero:
  # `count(<selector> == <n>) or vector(0)` counts series in a given state,
  # and no series in that state is the answer 0, not a missing metric.
  orVectorZeroOffenders = builtins.filter (
    q:
    lib.hasInfix "or vector(0)" q.expr
    && builtins.match "count\\(.* == [0-9]+\\) or vector\\(0\\)" q.expr == null
  ) featureDashboardQueries;

  # llama.cpp removed `kv_cache_usage_ratio` and `kv_cache_tokens` from
  # llama-server's /metrics upstream (ggml-org/llama.cpp ef22b3e4a, which
  # documents the removal); lumquat's build (b10685, 17252c769) emits neither
  # and has no flag that restores them. A query for either is a panel that can
  # only ever read No data.
  removedLlamacppMetricQueries = builtins.filter (
    q: lib.hasInfix "llamacpp:kv_cache_" q.expr
  ) featureDashboardQueries;

  # BOX-356: a restart is counted per (instance, name), never per container id.
  # A quadlet restart often recreates the container under a new id, so
  # `changes(podman_container_started_seconds[w])` sees the new id's series start
  # at its first value and counts nothing. The counted shape reduces to the
  # newest start per name first, then takes changes_prometheus() over a
  # subquery. Not MetricsQL's changes(): with no sample before the window it
  # counts a series' first sample as a change, so a new container, or every
  # container after a label change, read as one phantom restart.
  barePerIdRestartQueries = builtins.filter (
    q: lib.hasInfix "changes(podman_container_started_seconds" q.expr
  ) featureDashboardQueries;
  # "changes", not "changes(", so a query that slips back to plain changes()
  # is still picked up and fails the shape check below.
  restartQueries = builtins.filter (
    q: lib.hasInfix "podman_container_started_seconds" q.expr && lib.hasInfix "changes" q.expr
  ) featureDashboardQueries;
  # A regex rather than a literal since BOX-365: the selector may carry more
  # matchers after `job="podman"` (the pod-infra filter), but must still be the
  # per-name max fed to a subquery. Matched per line, because Nix's regex `.`
  # does not cross a newline and the rule file is multi-line; the shape itself
  # always sits on one line.
  hasPerNameRestartShape =
    text:
    builtins.any (
      line:
      builtins.match ".*${lib.escapeRegex ''changes_prometheus(max by (instance, name) (podman_container_started_seconds{job="podman"''}[^}]*[}][)][[].*" line
      != null
    ) (lib.splitString "\n" text);

  # Every uid Grafana will actually provision: one per file in the provider
  # directory, prebuilts included. The vendored VictoriaMetrics dashboards
  # keep their *upstream* uids (wNf0q_kZk etc.), not their file names, so a
  # link written as `/d/<file name>` is a guess and 404s (BOX-350). Checking
  # links against this set, read from the bytes, is what makes that fail here.
  provisionedDashboardUids = builtins.filter (u: u != null) (declaredUidsOf dashboardFiles);

  # The uid a prebuilt dashboard declares, looked up by its link-farm key.
  prebuiltUid = name: (readDashboard "prebuilt-${name}.json").uid;
  stackDashboardUids = map prebuiltUid [
    "victoriametrics"
    "vmagent"
    "vmalert"
  ];

  # ── The narrow grid ────────────────────────────────────────────────
  #
  # "Readable without horizontal scrolling on an iPhone" cannot be observed
  # from a Nix eval, let alone from this workstation, so the *layout* is what is
  # asserted instead: a numerically narrow grid, stated as a rule rather than
  # eyeballed once.
  #
  # The rule, and why each number is what it is:
  #
  #   Grafana's grid is 24 columns wide at *every* viewport. It does not
  #   reflow — a panel with `w: 12` is half the grid on a desktop and half of a
  #   375-point phone, so "two columns" is the thing that breaks on a phone,
  #   not the grid itself.
  #
  #   Panels are therefore **at most 8 columns** (`overviewMaxPanelWidth`),
  #   i.e. a third of the grid, and they sit three to a row on a desktop. On a
  #   390-point iPhone the content area is about 375 points wide, so an
  #   8-column panel is 125 points: room for a 6-7 character number or word
  #   ("UP", "12.4%", "14 days") at Grafana's stat font, which is all a
  #   status panel shows. Ten characters is the measured worst case in the
  #   titles we ship and those are headers (full width), not values.
  #
  #   No panel is wider than 24 (the grid) and no panel is placed past
  #   `x + w > 24`, so there is nothing to scroll to horizontally at any
  #   zoom — the pathological cases are `w: 24` on a narrow panel and an `x`
  #   that pushes a panel off the right edge, and both are excluded below.
  #
  #   Section headers are the exception at `w: 24`, because they are one line
  #   of text and Grafana wraps text; that is modelled as `overviewSectionWidth`
  #   rather than as "text panels are exempt", so a *stat* panel cannot quietly
  #   grow to full width later.
  overviewMaxPanelWidth = 8;
  overviewSectionWidth = 24;
  overviewGridWidth = 24;

  # The Hosts panels cover every host with one multi-series stat each (one
  # value per instance, BOX-347) rather than a `repeat`, so the declared
  # `gridPos` is the rendered one. Should a panel ever `repeat`, each copy keeps
  # its declared width, so the bounds below still hold per copy — hence they
  # are checked on the declared `gridPos` regardless.
  overviewWidePanels = builtins.filter (
    p:
    let
      w = p.gridPos.w or 0;
      x = p.gridPos.x or 0;
      limit = if p.type == "text" || p.type == "row" then overviewSectionWidth else overviewMaxPanelWidth;
    in
    w > limit || x + w > overviewGridWidth
  ) overviewPanels;

  # The datasource bindings, gathered the same way as the bifrost dashboard's:
  # a panel and each of its targets must point at the variable, never at the
  # provisioned UID literal. A status panel bound to a hardcoded UID is the
  # failure that looks like "no data" after a datasource rename.
  overviewDatasources = builtins.filter (d: d != "") (
    builtins.concatMap (
      panel:
      [ (uidOf (panel.datasource or "")) ] ++ map (t: uidOf (t.datasource or "")) (panel.targets or [ ])
    ) overviewPanels
  );

  overallDatasourceUid = obsHelper.datasourceUids.victoriaMetrics;

  # ── BOX-347: every variable a query uses is one the dashboard defines ──
  #
  # Grafana sends an undefined `$host` to the datasource *unexpanded*, so
  # `instance=~"$host"` is a regex that matches nothing and the panel reads
  # "no data" — indistinguishable from a host that stopped reporting. The same
  # holds for a `repeat` naming a missing variable: the panel just renders once.
  # So for each of our own dashboards (the prebuilts are vendored, not ours),
  # every `$var` / `${var}` / `${var:fmt}` in a target `expr`, and every
  # `repeat`, must name a `templating` variable. Grafana's own `$__…` globals
  # ($__interval, $__rate_interval, $__range, …) are defined by Grafana itself.
  varsInExpr = capturesOf "\\$\\{?([A-Za-z_][A-Za-z0-9_]*)";
  undefinedDashboardVars = builtins.concatMap (
    f:
    let
      d = readDashboard f;
      panels = flattenPanels (d.panels or [ ]);
      defined = map (v: v.name) (d.templating.list or [ ]);
      used =
        builtins.concatMap (p: builtins.concatMap (t: varsInExpr (t.expr or "")) (p.targets or [ ])) panels
        ++ builtins.filter (r: builtins.isString r && r != "") (map (p: p.repeat or "") panels);
    in
    map (v: "${f}: \$${v}") (
      builtins.filter (v: !lib.hasPrefix "__" v && !builtins.elem v defined) (lib.unique used)
    )
  ) ownDashboardFiles;

  overviewText = builtins.toJSON overviewDashboard;

  # The source blocks the ticket names, in the order they appear, matched
  # against the section headers' titles. Keeping this as a list rather than a
  # count is what makes "every v1 source has a status panel" checkable: a
  # removed block fails here and not only visually.
  overviewSectionTitles = map (p: p.title) (builtins.filter (p: p.type == "text") overviewPanels);

  # Whether each alert-name a status panel colours on is a rule that exists.
  # Not every panel maps to an alert (load, queue depth and GPU temperature are
  # readings, not rules), so this asserts the ones that *are* alert-shaped, and
  # nothing is invented for the others.
  overviewAlertBoundNames = [
    "HostDown"
    "DiskFilling"
    "ContainerCrashLooping"
    "ContainerUnhealthy"
    "BifrostLogGrowth"
    "Storage2Unreachable"
    "Storage2PollDead"
    "Storage2Hot"
    "HotHardware"
  ];
  allAlertNames = builtins.concatMap alertNamesIn committedRuleFiles;

  # ── BOX-346: no unified-alerting panels without unified alerting ─────
  #
  # Grafana's `alertlist` panel reads Grafana's *own* alerting APIs
  # (/api/prometheus/grafana/..., /api/alertmanager/grafana/...), even when it
  # is pointed at an external Alertmanager. `unified_alerting.enabled = false`
  # removes those routes, so an alertlist on this host renders an error or an
  # empty list while alerts are firing. vmalert is the engine (BOX-329) and it
  # writes `ALERTS` into VictoriaMetrics, which is what an alert panel reads
  # instead. Every feature dashboard is checked (prebuilts are vendored
  # upstream bytes, not ours to shape), and row-nested panels are included.
  unifiedAlertingEnabled = hostCfg.services.grafana.settings.unified_alerting.enabled or true;
  # `ownDashboardFiles` and `flattenPanels` are the shared helpers above.
  alertlistDashboardFiles = builtins.filter (
    f: builtins.any (p: (p.type or "") == "alertlist") (flattenPanels (readDashboard f).panels or [ ])
  ) ownDashboardFiles;
  overviewFiringNow = builtins.head overviewPanels;

  # BOX-358: the expected-host set, from the same gather the rules use, and the
  # two Overview panels that must not spell it out.
  expectedHostNames = lib.sort (a: b: a < b) (
    lib.mapAttrsToList (_: host: host.config.my.hostName) (
      lib.filterAttrs (_: host: host.config.my.observabilityAgent or false) flake.nixosConfigurations
    )
  );
  expectedHostsPanelDescriptions = map (p: p.description or "") (
    builtins.filter (p: p.id == 10 || p.id == 11) overviewPanels
  );
  reportingExprs = builtins.concatMap (p: map (t: t.expr or "") (p.targets or [ ])) (
    builtins.filter (p: p.title or "" == "Reporting") overviewPanels
  );
  expectedHostsRulesText = builtins.readFile (
    builtins.head (obsHelper.expectedHostsRuleset expectedHostNames).files
  );

  # BOX-351: the GPU temperature panel, by title. Every hwmon sensor is named
  # `tempN`, so a `sensor=` filter matches every chip on every host — it read a
  # calamansi NVMe drive. Only a join to the chip's name narrows it to a GPU.
  overviewGpuTempExprs = builtins.concatMap (p: map (t: t.expr or "") (p.targets or [ ])) (
    builtins.filter (p: p.title or "" == "GPU temperature") overviewPanels
  );

  # ── BOX-335: network-device syslog ──────────────────────────────────
  #
  # The UniFi gateway and storage2 cannot run an agent, so they send CEF over
  # syslog to a receiver on the observability host. Everything here is read
  # from the committed calamansi, because that receiver and its firewall rule
  # exist nowhere else.
  #
  # The device addresses are **literals**, from docs/network.md and the probe
  # recorded in the syslog module: a test that read them from
  # `my.observabilitySyslogSources` would agree with any typo in it.
  syslogPort = 514;
  syslogUnifiSource = "10.40.0.234";
  syslogStorage2Source = "10.40.0.59";

  vlagentCfg = hostCfg.services.vlagent;
  vlagentArgs = vlagentCfg.extraArgs;

  # Every firewall line that mentions the syslog port, and the sources the
  # UDP ones accept. "Closed to every other source" is then: the accepted set
  # is exactly the two devices, no line opens it without `-s`, and no generic
  # port option opens it to everyone.
  firewallLines = builtins.filter builtins.isString (
    builtins.split "\n" hostCfg.networking.firewall.extraCommands
  );
  syslogFirewallLines = builtins.filter (
    l: lib.hasInfix "--dport ${toString syslogPort} " l
  ) firewallLines;
  syslogAcceptedSources = lib.sort (a: b: a < b) (
    map (l: builtins.head (builtins.match ".*-p udp -s ([^ ]+) .*-j nixos-fw-accept.*" l)) (
      builtins.filter (
        l: builtins.match ".*-p udp -s ([^ ]+) .*-j nixos-fw-accept.*" l != null
      ) syslogFirewallLines
    )
  );
  # Every interface the firewall trusts wholesale except loopback (on
  # calamansi: tailscale0). NixOS appends a blanket `-i <iface> -j
  # nixos-fw-accept` for each *before* `extraCommands`, so the per-source rules
  # above never see that traffic: every tailnet node would reach UDP 514. Each
  # must get a refuse rule *inserted* (`-I`) ahead of that accept, for IPv4 and
  # IPv6 (`ip46tables`). Loopback stays open: the runbook's replay sends to
  # 127.0.0.1:514.
  syslogTrustedInterfaces = lib.remove "lo" hostCfg.networking.firewall.trustedInterfaces;
  syslogRefusePattern = "ip46tables -w -I nixos-fw -i ([^ ]+) -p udp --dport ${toString syslogPort} -j nixos-fw-refuse";
  syslogRefusedInterfaces = map (l: builtins.head (builtins.match syslogRefusePattern l)) (
    builtins.filter (l: builtins.match syslogRefusePattern l != null) syslogFirewallLines
  );
  # The fail-closed guard, exercised: an enabled receiver with no sources (and
  # one with a CIDR) must be an eval-time assertion failure, not a quiet "no
  # logs". Read from `config.assertions` so nothing is built.
  failedAssertionsWith =
    module:
    map (a: a.message) (
      builtins.filter (a: !a.assertion) (
        (flake.nixosConfigurations.calamansi.extendModules { modules = [ module ]; }).config.assertions
      )
    );
  syslogNoSourcesFailures = failedAssertionsWith {
    config.my.observabilitySyslogSources = lib.mkForce [ ];
  };
  syslogCidrFailures = failedAssertionsWith {
    config.my.observabilitySyslogSources = lib.mkForce [ "10.40.0.0/24" ];
  };

  # The `logs` rulesets, rendered with the same helper the host uses, and the
  # second vmalert that must load them.
  committedLogRuleEntries = obsHelper.mkRuleFiles (
    obsHelper.rulesetsOfType "logs" (
      lib.concatMapAttrs (
        hostName: host:
        lib.mapAttrs' (
          name: ruleset: lib.nameValuePair "${hostName}-${name}" ruleset
        ) host.config.my.observability.rules
      ) (lib.filterAttrs (_: host: host.config.my.observabilityAgent or false) flake.nixosConfigurations)
    )
  );
  committedLogRuleFiles = map (f: f.name) committedLogRuleEntries;
  vmalertLogs = hostCfg.systemd.services.vmalert-logs or null;
  vmalertLogsExecStart = if vmalertLogs == null then "" else vmalertLogs.serviceConfig.ExecStart;
  syslogRulesText = builtins.readFile ../../modules/features/observability-syslog.rules.yaml;
  syslogAlertNames = map builtins.head (
    builtins.filter (m: builtins.isList m && m != [ ]) (
      map (line: builtins.match "[ ]*- alert: (.*)" line) (
        builtins.filter builtins.isString (builtins.split "\n" syslogRulesText)
      )
    )
  );

  syslogOpenToAll =
    let
      fw = hostCfg.networking.firewall;
      inRange = r: r.from <= syslogPort && syslogPort <= r.to;
    in
    builtins.elem syslogPort fw.allowedUDPPorts
    || lib.any inRange fw.allowedUDPPortRanges
    || lib.any (
      i:
      builtins.elem syslogPort (i.allowedUDPPorts or [ ])
      || lib.any inRange (i.allowedUDPPortRanges or [ ])
    ) (builtins.attrValues fw.interfaces);
  # ── BOX-336: the archive share and the weekly metrics backup ────────
  #
  # Read from the committed calamansi: the mount, the backup unit and the
  # freshness check are properties of the real deployment. The stale rule is
  # exercised for behaviour, not just presence, by `archiveRuleTest` below.
  archivePath = obsHelper.archivePath;
  archiveMount = hostCfg.fileSystems.${archivePath} or null;
  archiveMountOptions = if archiveMount == null then [ ] else archiveMount.options;
  backupService = hostCfg.systemd.services.observability-metrics-backup or { };
  backupExecStart = backupService.serviceConfig.ExecStart or "";
  backupTimer = (hostCfg.systemd.timers.observability-metrics-backup or { }).timerConfig or { };
  archiveMetricsCheck = hostCfg.systemd.services."textfile-check-archive-metrics" or { };
  archiveMetricsScript = archiveMetricsCheck.script or "";
  archiveRuleFiles = builtins.filter (n: lib.hasPrefix "calamansi-archive." n) committedRuleFiles;
  archiveRuleNames = builtins.concatMap alertNamesIn archiveRuleFiles;

  # The seam BOX-337 plugs into: a second archive job (the daily log export)
  # declared the way that ticket will declare it, with nothing but the helper
  # and the shared option. It must get its own check unit, publish its own
  # `kind`, and need no rule of its own (the stale rule is generic over kind).
  logArchiveConsumerModule = {
    config.my.observability.textfileChecks.archive-logs = obsHelper.archiveFreshnessCheck {
      kind = "logs";
      maxAgeSeconds = 2 * 86400;
    };
  };
  logArchiveCfg =
    (flake.nixosConfigurations.calamansi.extendModules {
      modules = [ logArchiveConsumerModule ];
    }).config;
  logArchiveScript = logArchiveCfg.systemd.services."textfile-check-archive-logs".script or "";

  # With the archive flag off, nothing about the share may exist: a mount unit
  # for a NAS a host never uses is a boot-time network dependency for nothing.
  archiveOffCfg =
    (flake.nixosConfigurations.calamansi.extendModules {
      modules = [ { config.my.observabilityArchive = lib.mkForce false; } ];
    }).config;

  # ── BOX-336: the stale rule, run ────────────────────────────────────
  #
  # `vmalert-tool unittest` against the committed rule file, built here (this
  # eval already builds alertmanager.yml, so it runs on a Linux host anyway).
  # Asserting the rule *fires* on a skipped backup is the acceptance criterion
  # in the only form a build can check; the on-host version replays it live.
  #
  # The test supplies its own `archive_max_age_seconds`, which is the point:
  # the rule compares each kind against the max age that kind publishes, so a
  # weekly job and a daily job share one rule without either borrowing the
  # other's threshold.
  archiveRulesFile = ../../modules/features/archive.rules.yaml;
  archiveRuleTest =
    let
      pkgs = flake.nixosConfigurations.calamansi.pkgs;
      testFile = pkgs.writeText "archive-rules-test.yaml" (
        builtins.toJSON {
          rule_files = [ "rules.yaml" ];
          evaluation_interval = "1m";
          tests = [
            {
              interval = "1m";
              input_series = [
                # vmalert-tool's clock starts at 2000-01-01T00:00:00Z (946684800),
                # not 0. Last success at that start, allowed age 1h: stale from 1h.
                {
                  series = ''archive_last_success_timestamp_seconds{kind="metrics",instance="calamansi"}'';
                  values = "946684800+0x180";
                }
                {
                  series = ''archive_max_age_seconds{kind="metrics",instance="calamansi"}'';
                  values = "3600+0x180";
                }
                # Same stamp, but a 2-day allowance: must stay quiet throughout.
                {
                  series = ''archive_last_success_timestamp_seconds{kind="logs",instance="calamansi"}'';
                  values = "946684800+0x180";
                }
                {
                  series = ''archive_max_age_seconds{kind="logs",instance="calamansi"}'';
                  values = "172800+0x180";
                }
                # Never succeeded: a 0 stamp is the stalest state there is.
                {
                  series = ''archive_last_success_timestamp_seconds{kind="never",instance="calamansi"}'';
                  values = "0+0x180";
                }
                {
                  series = ''archive_max_age_seconds{kind="never",instance="calamansi"}'';
                  values = "86400000+0x180";
                }
              ];
              alert_rule_test = [
                {
                  eval_time = "30m";
                  groupname = "archive-freshness";
                  alertname = "ArchiveOrBackupStale";
                  exp_alerts = [
                    {
                      exp_labels = {
                        kind = "never";
                        instance = "calamansi";
                        severity = "warning";
                      };
                    }
                  ];
                }
                {
                  eval_time = "2h";
                  groupname = "archive-freshness";
                  alertname = "ArchiveOrBackupStale";
                  exp_alerts = [
                    {
                      exp_labels = {
                        kind = "metrics";
                        instance = "calamansi";
                        severity = "warning";
                      };
                    }
                    {
                      exp_labels = {
                        kind = "never";
                        instance = "calamansi";
                        severity = "warning";
                      };
                    }
                  ];
                }
              ];
            }
          ];
        }
      );
    in
    pkgs.runCommand "archive-rules-unittest"
      {
        nativeBuildInputs = [
          hostCfg.services.victoriametrics.package
          pkgs.yq-go
        ];
      }
      ''
        cd "$TMPDIR"
        # The expression and labels are under test; annotations are prose that
        # vmalert-tool would otherwise insist on matching verbatim.
        yq 'del(.. | .annotations?)' ${archiveRulesFile} > rules.yaml
        cp ${testFile} test.yaml
        if vmalert-tool unittest --files test.yaml > log 2>&1; then
          echo pass > $out
        else
          { echo fail; cat log; } > $out
        fi
      '';
  archiveRuleTestResult = builtins.readFile archiveRuleTest;

  # ── BOX-337: the daily redacted log archive ─────────────────────────
  #
  # Wiring is read from the committed calamansi, like BOX-336's. Behaviour is
  # tested end to end by `logExportTest` below.
  logArchiveService = hostCfg.systemd.services.observability-log-archive or { };
  logArchiveEnv = logArchiveService.environment or { };
  logArchiveTimer = (hostCfg.systemd.timers.observability-log-archive or { }).timerConfig or { };
  archiveLogsCheckScript = hostCfg.systemd.services."textfile-check-archive-logs".script or "";
  logArchivePostScript =
    let
      post = logArchiveService.serviceConfig.ExecStartPost or null;
    in
    if post == null then "" else builtins.readFile post;

  # The gather half of "built-in patterns plus feature-declared redactions":
  # a pattern declared on lumquat (an agent host) must reach calamansi's export.
  # Same `my.observabilityGatheredHosts` hook as the rules gather above.
  plantedFeaturePattern = "zz-planted-[0-9]{6}";
  lumquatWithRedaction = flake.nixosConfigurations.lumquat.extendModules {
    modules = [
      { config.my.observability.redactions.planted-feature.patterns = [ plantedFeaturePattern ]; }
    ];
  };
  redactionGatherCfg =
    (flake.nixosConfigurations.calamansi.extendModules {
      modules = [
        {
          config.my.observabilityGatheredHosts = {
            calamansi = flake.nixosConfigurations.calamansi;
            lumquat = lumquatWithRedaction;
          };
        }
      ];
    }).config;
  gatheredExportService = redactionGatherCfg.systemd.services.observability-log-archive or { };
  gatheredExportEnv = gatheredExportService.environment or { };
  gatheredExportExecStart = gatheredExportService.serviceConfig.ExecStart or "";

  # ── BOX-337: the export, run ────────────────────────────────────────
  #
  # The acceptance criterion "a planted secret-shaped string does not appear in
  # the exported file", as a build: a scratch VictoriaLogs (the host's own
  # package) is loaded with log lines carrying planted secrets, then the
  # export unit's *own* ExecStart runs against it with the unit's *own*
  # environment (redactions file, retention), only the URL and the archive
  # directory pointed at scratch. What it writes is then read back.
  #
  # The planted strings are literals here, not derived from the pattern list,
  # so a pattern that stops matching fails this rather than agreeing with it.
  # Each line carries non-secret context beside its secret; that context must
  # survive, or "redaction" could be a job that writes nothing.
  #
  # Day placeholders (@Y@ yesterday, @B@ the day before, @T@ today, UTC) are
  # filled in at build time: VictoriaLogs only accepts recent-enough data.
  plantedSecrets = [
    "hunter2-planted-A1"
    "plantedBearerToken0123456789"
    "planted-json-key-77"
    "PLANTEDplantedPLANTED0123"
    "ghp_PLANTED0123456789abcdefABCDEF0123"
    "planted-url-pass"
    "eyJzdWIiOiJwbGFudGVkIn0"
    "AKIAPLANTED000000001"
    "kPLANTED0123-PLANTEDsecret456"
    "b3BlbnNzaC1rZXktdjEAAAAAplanted"
    "zz-planted-424242"
    "planted-binary-pw"
  ];
  # Context that must survive, as `jq` would print `._msg` or a field.
  survivingContext = [
    "password=[REDACTED] user=alice"
    "Authorization: Bearer [REDACTED]"
    ''"model": "qwen"''
    "using key [REDACTED] for upstream"
    "connect postgres://app:[REDACTED]@db1:5432/app failed"
    "-----BEGIN OPENSSH PRIVATE KEY-----[REDACTED]-----END OPENSSH PRIVATE KEY-----"
    "feature token [REDACTED] seen"
  ];
  plantedLogLines = [
    {
      _time = "@Y@T12:00:00Z";
      _msg = "login ok password=hunter2-planted-A1 user=alice";
      host = "lumquat";
    }
    {
      _time = "@Y@T12:00:01Z";
      _msg = "GET /v1/models";
      http_header = "Authorization: Bearer plantedBearerToken0123456789";
      host = "lumquat";
    }
    {
      _time = "@Y@T12:00:02Z";
      _msg = ''client config {"api_key": "planted-json-key-77", "model": "qwen"}'';
      host = "lumquat";
    }
    {
      _time = "@Y@T12:00:03Z";
      _msg = "using key sk-ant-api03-PLANTEDplantedPLANTED0123 for upstream";
      host = "lumquat";
    }
    {
      _time = "@Y@T12:00:04Z";
      _msg = "clone with ghp_PLANTED0123456789abcdefABCDEF0123";
      host = "calamansi";
    }
    {
      _time = "@Y@T12:00:05Z";
      _msg = "connect postgres://app:planted-url-pass@db1:5432/app failed";
      host = "calamansi";
    }
    {
      _time = "@Y@T12:00:06Z";
      _msg = "jwt eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJwbGFudGVkIn0.c2lnbmF0dXJlcGxhbnRlZA ok";
      host = "calamansi";
    }
    {
      _time = "@Y@T12:00:07Z";
      _msg = "aws AKIAPLANTED000000001 in env";
      host = "calamansi";
    }
    {
      _time = "@Y@T12:00:08Z";
      _msg = "tailscale up --authkey=tskey-auth-kPLANTED0123-PLANTEDsecret456";
      host = "calamansi";
    }
    {
      _time = "@Y@T12:00:09Z";
      _msg = "-----BEGIN OPENSSH PRIVATE KEY-----\nb3BlbnNzaC1rZXktdjEAAAAAplanted\n-----END OPENSSH PRIVATE KEY-----";
      host = "calamansi";
    }
    {
      _time = "@Y@T12:00:10Z";
      _msg = "feature token zz-planted-424242 seen";
      host = "lumquat";
    }
    {
      _time = "@Y@T23:59:59Z";
      _msg = "last of yesterday";
      host = "lumquat";
    }
    {
      _time = "@B@T08:00:00Z";
      _msg = "from the day before";
      host = "lumquat";
    }
    {
      _time = "@T@T00:00:00Z";
      _msg = "first of today";
      host = "lumquat";
    }
  ];
  # Lines dated yesterday: all but the day-before and today lines, plus the
  # non-UTF-8 line the test script adds itself.
  plantedYesterdayCount = builtins.length plantedLogLines - 2 + 1;
  # The unit's catch-up window, read from its environment. Every day in it
  # gets a line in the scratch store; the test then widens it by one empty day.
  catchUpDays = lib.toInt (gatheredExportEnv.LOG_ARCHIVE_CATCH_UP_DAYS or "7");
  # ── BOX-420: days the export must survive ──
  #
  # The scratch store runs with a 1 s `-search.maxQueryDuration` (production:
  # the 30 s default). VictoriaLogs counts the time it spends blocked on a slow
  # reader against that limit, and on hitting it writes its error into the
  # already-started chunked body: curl's "chunk hex-length char not a hex
  # digit". The redactor reads ~3k lines/s, so a day piped straight from curl
  # into it dies once it is too big to redact inside the limit. On calamansi
  # that was 2026-12-02 (735k lines, a lumquat user@1001 spike), and every run
  # died there, oldest day first, so no later day was exported either.
  #
  # The heavy day is that, scaled to the 1 s limit: ~1 KB lines, 30 MB, far
  # more than the socket buffers hold and seconds of redaction.
  heavyDayLines = 30000;
  # Days served through `streamBreaker` (below): one whose stream ends early
  # but cleanly, one whose stream breaks, and an ordinary one after them.
  proxiedDayLines = 3;
  # The planted lines, the non-UTF-8 one, one filler for each of days
  # 3..catchUpDays, the heavy day, and the three proxied days.
  ingestedCount =
    builtins.length plantedLogLines + 1 + (catchUpDays - 2) + heavyDayLines + 3 * proxiedDayLines;

  # A VictoriaLogs stand-in that forwards to the scratch store but damages
  # the export query (not the `stats` count) for two named days, in the two
  # ways a stream can go wrong without an HTTP error status:
  #   SHORT_DAY  every window loses its last line; the body is well-formed,
  #              so curl exits 0 and every line the redactor sees is JSON.
  #   BROKEN_DAY a window with rows stops halfway through its body, short of
  #              its Content-Length, so curl fails after a 200 (as with the
  #              chunk error). Empty windows pass, so the break is mid-day.
  streamBreaker = builtins.toFile "stream-breaker.py" ''
    import os
    import sys
    import urllib.parse
    import urllib.request
    from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

    UPSTREAM, PORT = sys.argv[1], int(sys.argv[2])
    SHORT, BROKEN = os.environ["SHORT_DAY"], os.environ["BROKEN_DAY"]


    class Handler(BaseHTTPRequestHandler):
        def do_POST(self):
            body = self.rfile.read(int(self.headers.get("Content-Length", 0)))
            query = urllib.parse.parse_qs(body.decode()).get("query", [""])[0]
            req = urllib.request.Request(UPSTREAM + self.path, data=body, headers={
                "Content-Type": self.headers.get("Content-Type", "")})
            with urllib.request.urlopen(req) as r:
                data = r.read()
            day = query[len("_time:["):][:10] if query.startswith("_time:[") else ""
            export = "| stats" not in query
            if export and day == SHORT and data:
                data = b"".join(data.splitlines(keepends=True)[:-1])
            self.send_response(200)
            self.send_header("Content-Type", "application/stream+json")
            if export and day == BROKEN and data:
                self.send_header("Content-Length", str(len(data) + 100))
                self.end_headers()
                self.wfile.write(data[:len(data) // 2])
                self.close_connection = True
                return
            self.send_header("Content-Length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def log_message(self, *args):
            pass


    ThreadingHTTPServer(("127.0.0.1", PORT), Handler).serve_forever()
  '';

  logExportTest =
    let
      pkgs = flake.nixosConfigurations.calamansi.pkgs;
      fixture = pkgs.writeText "planted-logs.jsonl" (
        lib.concatMapStrings (l: builtins.toJSON l + "\n") plantedLogLines
      );
      secretsFile = pkgs.writeText "planted-secrets.txt" (lib.concatLines plantedSecrets);
      contextFile = pkgs.writeText "surviving-context.txt" (lib.concatLines survivingContext);
      # The unit's own LOG_ARCHIVE_* environment, with the URL and (below)
      # the directory pointed at scratch. Not its PATH: the script has its own.
      exports = lib.concatStrings (
        lib.mapAttrsToList (k: v: "export ${k}=${lib.escapeShellArg (toString v)}\n") (
          lib.filterAttrs (k: _: lib.hasPrefix "LOG_ARCHIVE_" k) gatheredExportEnv
          // {
            LOG_ARCHIVE_URL = "http://127.0.0.1:19428";
          }
        )
      );
    in
    pkgs.runCommand "log-archive-export-test"
      {
        nativeBuildInputs = [
          hostCfg.services.victorialogs.package
          pkgs.curl
          pkgs.jq
          pkgs.python3
          pkgs.zstd
        ];
      }
      ''
        set -uo pipefail
        cd "$TMPDIR"
        results=$TMPDIR/results
        : > "$results"
        check() { # name, command...
          local name=$1; shift
          if "$@" >>"$TMPDIR/check.log" 2>&1; then echo "ok   $name" >> "$results"; else echo "FAIL $name" >> "$results"; fi
        }

        victoria-logs -storageDataPath="$TMPDIR/vl" -httpListenAddr=127.0.0.1:19428 \
          -retentionPeriod=100y -search.maxQueryDuration=1s > vl.log 2>&1 &
        for _ in $(seq 1 100); do curl -sf http://127.0.0.1:19428/health >/dev/null && break; sleep 0.1; done

        today=$(date -u +%F)
        y=$(date -u -d "$today - 1 day" +%F)
        b=$(date -u -d "$today - 2 days" +%F)
        old=$(date -u -d "$today - 30 days" +%F)
        # BOX-420's days, outside the catch-up window (and the gap day below).
        heavy=$(date -u -d "$today - 10 days" +%F)
        short=$(date -u -d "$today - 11 days" +%F)
        broken=$(date -u -d "$today - 12 days" +%F)
        good=$(date -u -d "$today - 13 days" +%F)
        dayfile() { echo "$LOG_ARCHIVE_DIR/''${1:0:4}/''${1:5:2}/''${1:8:2}.jsonl.zst"; }

        sed -e "s/@Y@/$y/g" -e "s/@B@/$b/g" -e "s/@T@/$today/g" ${fixture} \
          | curl -sS --fail -X POST -H 'Content-Type: application/stream+json' --data-binary @- \
              'http://127.0.0.1:19428/insert/jsonline?_stream_fields=host'
        # A line that is not valid UTF-8 (a binary journal field; the live
        # store has them): it must be exported, and redacted, not fail the run.
        printf '{"_time":"%sT12:00:11Z","_msg":"binary \xfc byte password=planted-binary-pw","host":"lumquat"}\n' "$y" \
          | curl -sS --fail -X POST -H 'Content-Type: application/stream+json' --data-binary @- \
              'http://127.0.0.1:19428/insert/jsonline?_stream_fields=host'

        # One line on each remaining day of the catch-up window: a closed day
        # with no logs is a failed export (below), so the plain runs need a
        # store with no gaps, as a healthy host has.
        for i in $(seq 3 ${toString catchUpDays}); do
          printf '{"_time":"%sT06:00:00Z","_msg":"filler","host":"lumquat"}\n' "$(date -u -d "$today - $i days" +%F)"
        done | curl -sS --fail -X POST -H 'Content-Type: application/stream+json' --data-binary @- \
          'http://127.0.0.1:19428/insert/jsonline?_stream_fields=host'

        # The heavy day: one ~1 KB line every 2 s from midnight, across 17 hours.
        awk -v d="$heavy" -v n=${toString heavyDayLines} 'BEGIN {
          pad = sprintf("%0900d", 0)
          for (i = 0; i < n; i++) {
            t = 2 * i
            printf "{\"_time\":\"%sT%02d:%02d:%02dZ\",\"_msg\":\"heavy %d %s\",\"host\":\"lumquat\"}\n", d, int(t / 3600), int(t / 60) % 60, t % 60, i, pad
          }
        }' | curl -sS --fail -X POST -H 'Content-Type: application/stream+json' --data-binary @- \
          'http://127.0.0.1:19428/insert/jsonline?_stream_fields=host'
        for d in "$short" "$broken" "$good"; do
          for i in $(seq 1 ${toString proxiedDayLines}); do
            printf '{"_time":"%sT%02d:00:00Z","_msg":"proxied %s","host":"lumquat"}\n' "$d" "$((i * 5))" "$i"
          done
        done | curl -sS --fail -X POST -H 'Content-Type: application/stream+json' --data-binary @- \
          'http://127.0.0.1:19428/insert/jsonline?_stream_fields=host'

        # Ingested rows become queryable a moment after the flush; wait for
        # all of them so the export cannot race the store.
        for _ in $(seq 1 100); do
          curl -sS --fail -X POST http://127.0.0.1:19428/internal/force_flush
          n=$(curl -sS http://127.0.0.1:19428/select/logsql/query \
                --data-urlencode 'query=* | stats count() n' | jq -r '.n // 0')
          [ "$n" = ${toString ingestedCount} ] && break
          sleep 0.2
        done
        check "every planted line was ingested" test "$n" = ${toString ingestedCount}

        ${exports}
        export LOG_ARCHIVE_DIR="$TMPDIR/archive/logs"

        # Pre-existing archive content: a day-file past retention, an
        # unrelated file, and a day outside the catch-up window.
        mkdir -p "$(dirname "$(dayfile 2020-01-01)")" "$(dirname "$(dayfile "$old")")"
        echo stale | zstd -q > "$(dayfile 2020-01-01)"
        echo keep > "$LOG_ARCHIVE_DIR/README.txt"
        echo keep | zstd -q > "$(dayfile "$old")"

        check "export run succeeds" ${gatheredExportExecStart}

        yf=$(dayfile "$y"); bf=$(dayfile "$b")
        zstdcat "$yf" > y.jsonl 2>/dev/null || : > y.jsonl
        check "yesterday's day-file exists" test -s "$yf"
        check "no day-file for today (not closed)" test ! -e "$(dayfile "$today")"
        check "every exported line is JSON" jq -e . y.jsonl
        # jq tolerates invalid UTF-8; DuckDB's read_json (the runbook's
        # many-day reader) rejects the whole file on one bad byte.
        check "every exported line is valid UTF-8" sh -c '! LC_ALL=C.UTF-8 grep -qaxv ".*" y.jsonl'
        check "yesterday holds exactly yesterday's lines" \
          test "$(jq -s 'length' y.jsonl)" = ${toString plantedYesterdayCount}
        check "yesterday holds only yesterday's times" \
          test "$(jq -r '._time[0:10]' y.jsonl | sort -u)" = "$y"
        check "the day before is exported too (catch-up)" \
          test "$(zstdcat "$bf" | jq -r ._msg)" = "from the day before"
        while IFS= read -r secret; do
          check "planted secret absent: $secret" bash -c '! grep -qF -- "$1" y.jsonl' _ "$secret"
        done < ${secretsFile}
        jq -r '.[]' y.jsonl > values.txt
        while IFS= read -r ctx; do
          check "context survives: $ctx" grep -qF -- "$ctx" values.txt
        done < ${contextFile}

        check "a day-file past retention is deleted" test ! -e "$(dayfile 2020-01-01)"
        check "its emptied directories are removed" test ! -e "$LOG_ARCHIVE_DIR/2020"
        check "a day-file within retention is kept" test -e "$(dayfile "$old")"
        check "non-day-files are left alone" test -e "$LOG_ARCHIVE_DIR/README.txt"
        check "no temporary files are left" test -z "$(find "$LOG_ARCHIVE_DIR" -name '.*')"

        # Idempotency: a second plain run changes nothing; an explicit
        # re-export of yesterday reproduces the same lines.
        (cd "$LOG_ARCHIVE_DIR" && find . -type f | sort | xargs sha256sum) > before.sum
        check "second run succeeds" ${gatheredExportExecStart}
        (cd "$LOG_ARCHIVE_DIR" && find . -type f | sort | xargs sha256sum) > after.sum
        check "second run leaves the archive unchanged" cmp before.sum after.sum
        check "explicit re-export of yesterday succeeds" ${gatheredExportExecStart} "$y"
        check "re-export reproduces the same lines" \
          bash -c 'cmp <(sort y.jsonl) <(zstdcat "$1" | sort)' _ "$yf"
        check "refuses to export today (not closed)" bash -c '! "$@"' _ ${gatheredExportExecStart} "$today"

        # A closed day with no logs is lost data, not an empty success: the run
        # fails (so ExecStartPost never moves the stamp and the stale alert
        # fires) and leaves no day-file, so the next run retries it. Once in
        # the catch-up window (one day further back than the unit looks)...
        gap=$(date -u -d "$today - $((LOG_ARCHIVE_CATCH_UP_DAYS + 1)) days" +%F)
        (cd "$LOG_ARCHIVE_DIR" && find . -type f | sort | xargs sha256sum) > before-gap.sum
        check "a closed day with no logs fails the run" \
          bash -c '! LOG_ARCHIVE_CATCH_UP_DAYS=$((LOG_ARCHIVE_CATCH_UP_DAYS + 1)) "$@"' _ ${gatheredExportExecStart}
        check "and leaves no day-file for it" test ! -e "$(dayfile "$gap")"
        check "the other days are untouched by the failed run" \
          bash -c 'cd "$LOG_ARCHIVE_DIR" && find . -type f | sort | xargs sha256sum | cmp - "$1"' _ "$TMPDIR/before-gap.sum"
        # ...and once named explicitly.
        empty=$(date -u -d "$today - 20 days" +%F)
        check "an explicit export of a day with no logs fails" bash -c '! "$@"' _ ${gatheredExportExecStart} "$empty"
        check "and writes no day-file" test ! -e "$(dayfile "$empty")"
        check "no temporary files are left after the failures" test -z "$(find "$LOG_ARCHIVE_DIR" -name '.*')"

        # ── BOX-420 ──
        # A day too big to redact inside the store's query limit. First, that
        # the fixture reproduces the production failure: a reader slower than
        # the limit gets a broken stream...
        check "fixture: a slow reader of the heavy day is cut off by the query limit" \
          bash -o pipefail -c '! curl -sS --fail --no-buffer "$1/select/logsql/query" \
            --data-urlencode "query=_time:[$2T00:00:00Z, $3T00:00:00Z)" | { sleep 4; cat; } > /dev/null' \
          _ "$LOG_ARCHIVE_URL" "$heavy" "$(date -u -d "$heavy + 1 day" +%F)"
        # ...then that the export, a reader that slow, still gets all of it.
        check "a day too big to redact inside the query limit exports" ${gatheredExportExecStart} "$heavy"
        check "and its day-file holds every one of its lines" \
          test "$(zstdcat "$(dayfile "$heavy")" | wc -l)" = ${toString heavyDayLines}
        check "each of them once" \
          test "$(zstdcat "$(dayfile "$heavy")" | jq -r ._msg | cut -d' ' -f2 | sort -u | wc -l)" = ${toString heavyDayLines}

        # Streams that go wrong without an HTTP error, served by the breaker.
        SHORT_DAY=$short BROKEN_DAY=$broken python3 ${streamBreaker} "$LOG_ARCHIVE_URL" 19429 > breaker.log 2>&1 &
        for _ in $(seq 1 100); do
          curl -sf -X POST http://127.0.0.1:19429/select/logsql/query --data-urlencode 'query=* | limit 1' >/dev/null && break
          sleep 0.1
        done
        proxied() { # day: the day's export query, through the breaker
          curl -sS --fail http://127.0.0.1:19429/select/logsql/query \
            --data-urlencode "query=_time:[$1T00:00:00Z, $(date -u -d "$1 + 1 day" +%F)T00:00:00Z)"
        }
        check "fixture: the short day's stream loses a line and still succeeds" \
          test "$(proxied "$short" | wc -l)" = $((${toString proxiedDayLines} - 1))
        fails() { ! "$@" > /dev/null; }
        check "fixture: the broken day's stream fails after a 200" fails proxied "$broken"
        # The broken day first: a failed day must not stop the days after it.
        check "a run with a short and a broken day fails" \
          bash -c '! LOG_ARCHIVE_URL=http://127.0.0.1:19429 "$@" 2> proxied.err' _ ${gatheredExportExecStart} "$broken" "$short" "$good"
        check "and names both days" bash -c 'grep -q "$1" proxied.err && grep -q "$2" proxied.err' _ "$broken" "$short"
        check "no day-file for the day whose stream ended short" test ! -e "$(dayfile "$short")"
        check "no day-file for the day whose stream broke" test ! -e "$(dayfile "$broken")"
        check "a day after the failed ones is still exported" \
          test "$(zstdcat "$(dayfile "$good")" | wc -l)" = ${toString proxiedDayLines}
        # The short stream alone: nothing but the count check can catch it.
        check "a stream that ends short, cleanly, fails the run on its own" \
          bash -c '! LOG_ARCHIVE_URL=http://127.0.0.1:19429 "$@"' _ ${gatheredExportExecStart} "$short"
        check "and still writes no day-file for it" test ! -e "$(dayfile "$short")"
        check "no temporary files are left after the broken streams" test -z "$(find "$LOG_ARCHIVE_DIR" -name '.*')"

        echo all-checks-ran >> "$results"
        if grep -q '^FAIL' "$results"; then
          { echo fail; cat "$results"; echo '--- check log'; tail -50 check.log; } > $out
        else
          echo pass > $out
        fi
      '';
  logExportTestResult =
    if gatheredExportExecStart == "" then
      "fail\nno observability-log-archive unit on calamansi, nothing to run\n"
    else
      builtins.readFile logExportTest;

  # ── BOX-365 (dashboards): quadlet pods on the container dashboards ──
  #
  # BOX-361 moved the sidecar stacks into quadlet pods. Each pod gains an infra
  # container (`<pod>-infra`, quadlet's --infra-name) that only holds the
  # network namespace, and the exporter (with --collector.enhance-metrics)
  # labels every member's series with `pod_name`. Read live from lumquat on
  # 2026-12-02, the pod members' net counters are the *netns's* counters,
  # reported identically for each member (infra included), so a sum by name
  # triples a pod's traffic.
  #
  # The decisions asserted here:
  # - infra is left out of counts, sums and per-container resource rows (it
  #   never restarts, or dies, without its pod's members doing so too, so it
  #   adds rows and inflates totals without adding signal);
  # - infra is shown deliberately in a per-pod state table and the pod-state
  #   stat, because it is what keeps the stack's netns, and so its service, up;
  # - network is aggregated per netns: the pod for pod members, the container
  #   for anything else;
  # - container state is shown per pod, with an explicit "missing" row for a
  #   container seen in the last day and absent now. Container units are user
  #   units node_exporter cannot see (docs/adr/0007), so the exporter's state is
  #   the only unit-state source a dashboard has.
  box365Dashboards =
    let
      containersBody = readDashboard "containers.json";
      containersPanels = flattenPanels containersBody.panels;
      overviewPanelsAll = flattenPanels (overviewDashboard.panels or [ ]);
      panelIn = panels: title: lib.findFirst (p: p.title or "" == title) { } panels;
      containersPanel = panelIn containersPanels;
      exprsOf = p: map (t: t.expr or "") (p.targets or [ ]);

      infraFilter = ''name!~".+-infra"'';
      # Every podman_container_* selector in the expression carries the infra
      # filter. Counted per selector, so a second selector added without it
      # (the "and on (instance, id)" in Up since, say) fails too.
      selectorsIn = q: capturesOf "(podman_container_[a-z_]+\\{[^}]*})" q;
      excludesInfra =
        q:
        let
          sels = builtins.filter (s: !lib.hasPrefix "podman_container_info" s) (selectorsIn q);
        in
        sels != [ ] && builtins.all (lib.hasInfix infraFilter) sels;

      countedContainerPanels = [
        "Containers running"
        "Restarts in the last hour"
        "Containers"
        "Container CPU"
        "Container memory"
        "Container restarts"
      ];
      countedOverviewPanels = [
        "Running"
        "Restarts (15m)"
      ];
      infraLeaks =
        builtins.concatMap (
          t:
          map (q: "containers / ${t}: ${q}") (
            builtins.filter (q: !excludesInfra q) (exprsOf (containersPanel t))
          )
        ) countedContainerPanels
        ++ builtins.concatMap (
          t:
          map (q: "overview / ${t}: ${q}") (
            builtins.filter (q: !excludesInfra q) (exprsOf (panelIn overviewPanelsAll t))
          )
        ) countedOverviewPanels;
      countedPanelsMissing =
        builtins.filter (t: exprsOf (containersPanel t) == [ ]) countedContainerPanels
        ++ builtins.filter (t: exprsOf (panelIn overviewPanelsAll t) == [ ]) countedOverviewPanels;

      network = containersPanel "Container network throughput";
      networkExprs = exprsOf network;
      networkPerNetns =
        networkExprs != [ ]
        && builtins.all (
          q:
          lib.hasPrefix "max by (instance, netns) (" q
          && lib.hasInfix ''"netns", "pod $1", "pod_name", "(.+)"'' q
          && lib.hasInfix ''"netns", "$1", "name", "(.+)"'' q
          && !lib.hasInfix "sum by (instance, name)" q
        ) networkExprs;

      # The exporter's container-state encoding (llm.rules.yaml), plus the
      # dashboard's own sentinel for "seen in the last day, absent now".
      containerStateCodes = [
        "-1"
        "0"
        "1"
        "2"
        "3"
        "4"
        "5"
        "6"
        "7"
      ];
      missingCode = "-100";
      mappedCodes =
        p:
        builtins.concatMap (m: builtins.attrNames (m.options or { })) (
          (p.fieldConfig.defaults.mappings or [ ])
          ++ builtins.concatMap (
            o: builtins.concatMap (pr: if pr.id == "mappings" then pr.value else [ ]) (o.properties or [ ])
          ) (p.fieldConfig.overrides or [ ])
        );
      mapsAll = codes: p: builtins.all (c: builtins.elem c (mappedCodes p)) codes;

      podTable = containersPanel "Container state by pod";
      podTableState = lib.findFirst (t: t.refId or "" == "A") { } (podTable.targets or [ ]);
      stateHistory = containersPanel "Container state history";
      podsStat = containersPanel "Pods";

      # The ContainerCrashLooping rule's text, up to its labels (the expression alone).
      crashLoopRule =
        let
          after = lib.splitString "- alert: ContainerCrashLooping\n" llmRulesText;
        in
        if builtins.length after < 2 then
          ""
        else
          builtins.head (lib.splitString "labels:" (builtins.elemAt after 1));

      # The infra filter is a name convention; it is only sound while no
      # container we run is *named* like an infra container.
      runContainerNames =
        lib.mapAttrsToList (
          n: c: c.containerConfig.ContainerName or n
        ) lumquat.virtualisation.quadlet.containers
        ++ builtins.attrNames lumquat.virtualisation.oci-containers.containers;
    in
    {
      inherit
        infraLeaks
        countedPanelsMissing
        networkExprs
        crashLoopRule
        ;
      podTableExprs = exprsOf podTable;
      stateHistoryExprs = exprsOf stateHistory;
      podsStatExprs = exprsOf podsStat;
      assertions = [
        {
          assertion = countedPanelsMissing == [ ];
          message = "BOX-365: a panel the infra filter is asserted on no longer exists (or has no query): ${builtins.toJSON countedPanelsMissing}. Rename it here too, or the infra check below passes vacuously.";
        }
        {
          assertion = infraLeaks == [ ];
          message = "BOX-365: a container count, sum or per-container resource row reads podman_container_* without ${infraFilter}. Pod infra containers only hold the netns; counting them inflates \"running\" and restart totals and adds a row per pod. Offenders: ${builtins.toJSON infraLeaks}";
        }
        {
          assertion = !builtins.any (n: lib.hasSuffix "-infra" n) runContainerNames;
          message = "BOX-365: a container lumquat runs is named *-infra, so the dashboards' ${infraFilter} would hide a real workload, not just a pod's infra container.";
        }
        {
          assertion = networkPerNetns;
          message = "BOX-365: \"Container network throughput\" is not aggregated per network namespace (`max by (instance, netns)` over a netns label set from pod_name, else name). Pod members report their shared netns's counters identically, so a per-name sum counts a pod's traffic once per member: ${builtins.toJSON networkExprs}";
        }
        {
          assertion =
            podTable.type or "" == "table"
            && lib.hasInfix "max by (instance, pod_name, name) (podman_container_state{" (
              podTableState.expr or ""
            )
            && !lib.hasInfix "-infra" (podTableState.expr or "")
            && lib.hasInfix "last_over_time(podman_container_state{" (podTableState.expr or "")
            && lib.hasInfix "unless on (instance, name)" (podTableState.expr or "")
            && mapsAll (containerStateCodes ++ [ missingCode ]) podTable
            && lib.hasInfix "infra" (podTable.description or "");
          message = "BOX-365: the containers dashboard has no \"Container state by pod\" table that shows every container (infra included) by pod_name, marks a recently-seen but absent container as ${missingCode}, maps every state code, and says why infra is shown there. Container units are user units node_exporter cannot see (docs/adr/0007), so this is the dashboard's only unit-state view.";
        }
        {
          assertion =
            stateHistory.type or "" == "state-timeline"
            && builtins.any (lib.hasInfix "podman_container_state{") (exprsOf stateHistory)
            && mapsAll containerStateCodes stateHistory;
          message = "BOX-365: no \"Container state history\" state-timeline over podman_container_state with every state code mapped.";
        }
        {
          assertion =
            builtins.any (lib.hasInfix "podman_pod_state{") (exprsOf podsStat)
            && mapsAll [
              "-1"
              "0"
              "1"
              "2"
              "3"
              "4"
              "5"
              "6"
            ] podsStat;
          message = "BOX-365: no \"Pods\" panel showing podman_pod_state with the exporter's pod encoding mapped (-1 unknown … 4 running, 5 degraded, 6 stopped).";
        }
        {
          assertion =
            lib.hasInfix "changes_prometheus(max by (instance, name) (podman_container_started_seconds{" crashLoopRule
            && lib.hasInfix infraFilter crashLoopRule;
          message = "BOX-365: ContainerCrashLooping does not exclude pod infra containers. A pod restart restarts infra and every member, so including infra fires a third alert for the same crash loop: ${crashLoopRule}";
        }
      ];
    };

  # ── BOX-365 (logs-docs) ─────────────────────────────────────────────
  #
  # The tailscale-sidecar stacks left `podman-compose` for quadlet (BOX-361),
  # so the oneshot `<stack>-compose.service` no longer exists: its containers
  # are per-container *user* units in the `podman` user's manager (ADR 0007).
  # A rule, panel, log query or runbook that still names the compose unit
  # matches nothing and says nothing, which is the failure worth a test.
  #
  # What is scanned is what the hosts actually load, not the source tree:
  # every metrics and logs rule file as rendered for vmalert, every dashboard
  # as Grafana's provider directory serves it, and the log archive's exporter
  # script and redactions file as the unit runs them. Runbooks and scripts
  # are read from the tree (nothing renders them). ADRs and docs/research are
  # deliberately not scanned: they are the record of how the compose units
  # worked and must keep naming them.
  #
  # The stack names are a literal on purpose: they are the three stacks that
  # ever had a compose unit. A stack added from now on is born on quadlet, so
  # the list cannot go stale in the direction that matters.
  composeStackNames = [
    "memory"
    "bifrost"
    "openwebui"
  ];
  # Any `*-compose.service`, plus a bare `<stack>-compose` (as in
  # `systemctl status memory-compose`). `podman-compose`, `docker-compose`
  # and the `compose/` source directory are not units and do not match.
  staleComposeRegex = "[A-Za-z0-9_@.-]+-compose\\.service|(${lib.concatStringsSep "|" composeStackNames})-compose";
  staleComposeRefsIn =
    text:
    map builtins.head (builtins.filter builtins.isList (builtins.split "(${staleComposeRegex})" text));

  # The scanned sources, `<kind>:<name>` -> text, so a failure names the file.
  composeScanSources =
    lib.listToAttrs (
      map (e: lib.nameValuePair "rule:${e.name}" (builtins.readFile e.path)) (
        committedRuleEntries ++ committedLogRuleEntries
      )
    )
    // lib.listToAttrs (
      map (
        f: lib.nameValuePair "dashboard:${f}" (builtins.readFile (dashboardProvider.options.path + "/${f}"))
      ) dashboardFiles
    )
    // {
      "log-archive:exporter" = builtins.readFile logArchiveService.serviceConfig.ExecStart;
      "log-archive:redactions" = builtins.readFile logArchiveEnv.LOG_ARCHIVE_REDACTIONS;
    }
    // treeTexts "runbook" ../../docs/runbooks (lib.hasSuffix ".md")
    // treeTexts "script" ../../scripts (_: true);
  # The regular files of one source directory (not recursive) that `keep`
  # accepts, as `<kind>:<file>` -> text.
  treeTexts =
    kind: dir: keep:
    lib.mapAttrs' (f: _: lib.nameValuePair "${kind}:${f}" (builtins.readFile (dir + "/${f}"))) (
      lib.filterAttrs (f: t: t == "regular" && keep f) (builtins.readDir dir)
    );
  staleComposeHits = lib.filterAttrs (_: refs: refs != [ ]) (
    builtins.mapAttrs (_: staleComposeRefsIn) composeScanSources
  );

  # The scanner's own guard: it must flag a planted reference of each shape
  # and leave the legitimate uses of the word alone, or the scan above could
  # pass by matching nothing.
  staleComposePlanted = staleComposeRefsIn "after bifrost-compose.service; systemctl restart openwebui-compose";
  staleComposeInnocent = staleComposeRefsIn "podman-compose docker-compose compose/llm/bifrost-config.json <compose project>_<volume>";

  # Container logs are now written by conmon under `user@1001.service`, so
  # journald files them in the *user* journal (`user-1001.journal`), not
  # `system.journal`. Checked live 2026-12-02: they reach VictoriaLogs with
  # `_SYSTEMD_UNIT=user@1001.service`, `_SYSTEMD_USER_UNIT=<container>.service`,
  # `CONTAINER_NAME` and `SYSLOG_IDENTIFIER` set to the container name. They
  # arrive only because `systemd-journal-upload` runs with neither `--system`
  # nor `--user`, i.e. reads every journal file. An ExecStart override adding
  # either flag would drop every quadlet container's logs (or every system
  # unit's) without an error, so it is asserted against on both hosts.
  journalUploadExecStartOf =
    cfg: toString (cfg.systemd.services.systemd-journal-upload.serviceConfig.ExecStart or "");
  journalUploadHosts = {
    lumquat = lumquat;
    calamansi = hostCfg;
  };
  journalUploadScoped =
    cfg: builtins.match ".*--(system|user)([[:space:]=].*)?" (journalUploadExecStartOf cfg) != null;
  # VictoriaLogs' journald stream fields, as the flag on its ExecStart sets
  # them (`[ ]` when the flag is absent, i.e. upstream's default). Setting the
  # flag *replaces* the default, so the upstream three must still be listed.
  journaldStreamFields =
    let
      # ExecStart quotes each argument, so the value stops at a quote.
      m = builtins.match ".*-journald\\.streamFields=([^ '\"]+).*" victorialogsExecStart;
    in
    if m == null then [ ] else lib.splitString "," (builtins.head m);
  journalUploadScopedHosts = builtins.attrNames (
    lib.filterAttrs (_: journalUploadScoped) journalUploadHosts
  );

  # ── Assertions ──────────────────────────────────────────────────────
  #
  # Each entry says what broke and what is affected. They are collected in one
  # list so the gate can report every failure at once rather than the first.
  assertions = [
    # Seam 1 — a feature declares a source, the agent scrapes it.
    {
      assertion = builtins.elem "node" jobNames;
      message = "The agent no longer scrapes its own node_exporter under job_name \"node\". A feature declaring a target must not displace it, and Node Exporter Full filters on that name.";
    }
    {
      assertion = builtins.elem "llama-qwen" jobNames;
      message = "A declared scrapeTargets entry did not reach vmagent's rendered config.";
    }

    # Seam 2 — dashboards reach the provider's directory.
    {
      assertion = builtins.elem "prebuilt-node-exporter-full.json" dashboardFiles;
      message = "Node Exporter Full is not in Grafana's dashboard provider directory, so the Host detail dashboard is missing on calamansi.";
    }
    {
      assertion =
        nodeExporterFullFacts.uid == "rYdddlPWk" && nodeExporterFullFacts.title == "Node Exporter Full";
      message = "The pinned Node Exporter Full JSON is not dashboard 1860 (uid rYdddlPWk / title \"Node Exporter Full\"). The URL or the hash is wrong.";
    }
    {
      assertion = builtins.elem "ds_prometheus" nodeExporterFullFacts.datasourceVariables;
      message = "Node Exporter Full has no `ds_prometheus` datasource variable, so it would need a datasource UID baked in and vendoring before it renders.";
    }
    {
      # BOX-334 is the first feature to declare a dashboard, so this is also the
      # first proof that the seam reaches Grafana and not only the option set.
      # The file name is derived from the key by the provider renderer, so a
      # declared-but-not-rendered dashboard passes the key check and fails here.
      assertion = builtins.elem "storage2.json" dashboardFiles;
      message = "my.observability.dashboards.storage2 did not reach Grafana's dashboard provider directory, so the storage2 dashboard is missing on calamansi.";
    }
    {
      assertion = storage2DashboardJson.uid == "storage2-nas";
      message = "The storage2 dashboard's uid is not `storage2-nas`. The uid is what a bookmark or a runbook link points at.";
    }
    {
      # The panels must select the job the module declares, or every panel is
      # empty against a successful scrape — the failure a file check misses.
      assertion = lib.any (
        p: builtins.any (t: lib.hasInfix "job=\"storage2\"" (t.expr or "")) (p.targets or [ ])
      ) storage2DashboardJson.panels;
      message = "No storage2 dashboard panel selects job=\"storage2\", so the dashboard would render empty while the scrape succeeds.";
    }

    # Seam 1 again, for the SNMP path (BOX-334): the device's metrics come
    # through snmp_exporter's query API, and the exporter is scraped a second
    # time for its own `snmp_scrape_*`. Losing the second job silently removes
    # the only series that distinguishes "device unreachable" from "poll
    # returning nothing", which is what Storage2PollDead is for.
    {
      assertion =
        storage2Job.metrics_path == "/snmp?target=${storage2Address}&module=storage2&auth=storage2";
      message = "The storage2 scrape job does not poll my.storage2Address through snmp_exporter's query API with the storage2 module and auth, so it is either scraping nothing or the wrong device.";
    }
    {
      assertion = storage2ExporterJob.metrics_path == "/metrics";
      message = "The storage2 exporter's self-metrics job does not scrape /metrics, so snmp_scrape_* series are never collected and Storage2PollDead can never fire.";
    }
    {
      # BOX-332: this reminder is now satisfied for real — `bifrost.json` is
      # asserted to reach the provider directory above, and its UID and
      # datasource bindings are asserted with it. The reminder is replaced rather
      # than deleted so the *property* (a declared dashboard key must be in the
      # directory) stays asserted for whatever BOX-331/BOX-338 declares next.
      assertion = lib.all (key: builtins.elem "${key}.json" dashboardFiles) declaredDashboardKeys;
      message = "A my.observability.dashboards key is declared on an agent host but is not in Grafana's provider directory. Either the gather dropped it or the key collides.";
    }

    # Seam 3 — a remote agent ships to the host, not to its own loopback.
    {
      assertion = cfg.services.vmagent.remoteWrite.url == "http://127.0.0.1:8428/api/v1/write";
      message = "The observability host's own agent must remote-write to loopback; anything else sends its metrics off-box.";
    }
    {
      assertion = remoteCfg.services.vmagent.remoteWrite.url != cfg.services.vmagent.remoteWrite.url;
      message = "my.observabilityHostAddress did not change the remote-write URL. A remote agent would buffer forever writing to its own localhost.";
    }

    # Seam 4 (BOX-330) — journal shipping arrives with the agent flag, and its
    # destination follows the same option vmagent uses.
    {
      assertion = hostJournal.enable;
      message = "The observability host's own agent does not upload its journal, so calamansi's logs are never stored even though it runs VictoriaLogs.";
    }
    {
      assertion = remoteCfg.services.journald.upload.enable;
      message = "A remote agent host does not upload its journal. Journal shipping must arrive from the agent flag alone, with no per-host wiring.";
    }
    {
      assertion = hostJournal.settings.Upload.URL == "http://127.0.0.1:9428/insert/journald";
      message = "The observability host's journal upload does not target its local VictoriaLogs. It must go over loopback, and it must use VictoriaLogs' native journald endpoint (/insert/journald) rather than a JSON bridge.";
    }
    {
      assertion =
        remoteCfg.services.journald.upload.settings.Upload.URL != hostJournal.settings.Upload.URL;
      message = "my.observabilityHostAddress did not change the journal upload URL. A remote agent would ship its journal to nothing.";
    }

    # Seam 5 (BOX-330) — the log store's retention and the datasource's UID.
    {
      assertion = lib.hasInfix "-retentionPeriod=90d" victorialogsExecStart;
      message = "VictoriaLogs does not run with a 90-day retention. BOX-319 decided 90 days of logs on calamansi.";
    }
    {
      assertion = lib.hasInfix "-retention.maxDiskUsagePercent=80" victorialogsExecStart;
      message = "VictoriaLogs does not cap itself at 80% disk usage. BOX-319 decided an 80% cap, and without it the log store fills the disk that the metrics store shares.";
    }
    {
      assertion = logDatasource.uid == "victorialogs";
      message = "The VictoriaLogs datasource does not use the reserved `victorialogs` UID. Every dashboard written between BOX-326 and now points at that literal.";
    }

    # BOX-357 — a datasource whose plugin Grafana cannot load is a dead entry.
    {
      assertion =
        hostCfg.services.grafana.settings.unified_alerting.enabled
        || !(builtins.elem "alertmanager" provisionedDatasourceTypes);
      message = "Grafana provisions an `alertmanager` datasource while `unified_alerting` is disabled. The plugin is unavailable then (health returns 500 plugin.unavailable), and nothing uses it (BOX-357).";
    }

    # Seam 4 — the committed lumquat agent.
    {
      assertion = lumquat.my.observabilityAgent;
      message = "lumquat is not an observability agent (my.observabilityAgent = true). It runs no collectors and contributes nothing to calamansi.";
    }
    {
      assertion = !lumquat.my.observabilityHost;
      message = "lumquat is flagged as the observability host. Exactly one host stores metrics; a second VictoriaMetrics and Grafana on lumquat contradicts BOX-311's design.";
    }
    {
      assertion = builtins.elem "node" lumquatJobNames;
      message = "lumquat's agent does not declare job_name \"node\". Node Exporter Full selects its series with job=\"node\", so the Host detail dashboard would be empty.";
    }
    {
      assertion = builtins.any (
        sc: builtins.elem lumquatNodeExporterTarget (sc.targets or [ ])
      ) lumquatNodeJob.static_configs;
      message = "lumquat's node job does not target its own node_exporter (${lumquatNodeExporterTarget}).";
    }
    {
      assertion = lumquat.services.vmagent.remoteWrite.url != loopbackRemoteWrite;
      message = "lumquat's vmagent remote-writes to loopback. On a host that is not the observability host that means samples buffer forever against a VictoriaMetrics that does not exist here: set my.observabilityHostAddress.";
    }
    {
      assertion = lumquat.services.prometheus.exporters.node.listenAddress == "127.0.0.1";
      message = "lumquat's node_exporter is not loopback-bound. A metrics endpoint on the LAN is an information leak with no upside.";
    }

    # Seam 4 — lumquat's collectors (BOX-315's decision, BOX-332's contract).
    {
      assertion = builtins.elem "drm" lumquatCollectors;
      message = "lumquat's node_exporter does not enable the drm collector, so it exposes no GPU metrics (BOX-315). Set my.observabilityGpuMetrics.";
    }
    {
      assertion = builtins.elem "hwmon" lumquatCollectors;
      message = "lumquat's node_exporter does not enable hwmon, so GPU temperature and package power are missing (BOX-315).";
    }
    {
      assertion = builtins.any (
        f: lib.hasInfix "collector.textfile.directory" f
      ) lumquat.services.prometheus.exporters.node.extraFlags;
      message = "lumquat's node_exporter has no textfile directory. BOX-332's checks write <name>.prom into /var/lib/node_exporter/textfile and nothing would read them.";
    }

    # Seam 5 — GPU telemetry is a per-host flag, not a global.
    {
      assertion = builtins.elem "drm" gpuCfg.services.prometheus.exporters.node.enabledCollectors;
      message = "my.observabilityGpuMetrics = true did not enable the drm collector.";
    }
    {
      assertion = !builtins.elem "drm" cfg.services.prometheus.exporters.node.enabledCollectors;
      message = "A host without my.observabilityGpuMetrics enabled the drm collector. It is AMD-specific and walks /sys/class/drm on every scrape for nothing.";
    }
    {
      assertion = builtins.elem "hwmon" cfg.services.prometheus.exporters.node.enabledCollectors;
      message = "hwmon is not on for a host without a GPU. Temperatures are host health, not GPU telemetry, and are needed everywhere.";
    }

    # ── BOX-353: Node Exporter Full's TCP and IRQ panels have data ────
    {
      assertion = builtins.all (h: agentHosts ? ${h}) [
        "calamansi"
        "lumquat"
      ];
      message = "The agent-host set the BOX-353 collector checks iterate over is missing calamansi or lumquat (found: ${toString (builtins.attrNames agentHosts)}), so those checks would pass vacuously.";
    }
    {
      assertion = agentHostsMissing "tcpstat" (n: n.enabledCollectors) == [ ];
      message = "The tcpstat collector is off on agent host(s) ${
        toString (agentHostsMissing "tcpstat" (n: n.enabledCollectors))
      }. Node Exporter Full's TCP Stat panels read node_tcp_connection_states, which only tcpstat emits.";
    }
    {
      assertion = agentHostsMissing "interrupts" (n: n.enabledCollectors) == [ ];
      message = "The interrupts collector is off on agent host(s) ${
        toString (agentHostsMissing "interrupts" (n: n.enabledCollectors))
      }. Node Exporter Full's IRQ Detail panel reads node_interrupts_total, which only interrupts emits.";
    }
    {
      assertion = agentHostsMissing "--no-collector.interrupts.include-zeros" (n: n.extraFlags) == [ ];
      message = "The interrupts collector keeps zero-valued per-CPU counters on agent host(s) ${
        toString (agentHostsMissing "--no-collector.interrupts.include-zeros" (n: n.extraFlags))
      }. That is ~2.8k series per host instead of ~250 (measured on lumquat and calamansi, BOX-353).";
    }

    # ── BOX-334: device credentials never reach the Nix store ────────
    #
    # The rendered `snmp.yml` carries the *variable names*; secretspec expands
    # them into the exporter's environment at start-up. Anything else would put a
    # NAS credential in the world-readable store and in every generation.
    {
      assertion = snmpAuth.username == "\${UNIFI_SNMP_USER}";
      message = "The SNMPv3 username is not a \${UNIFI_SNMP_USER} reference. Anything else would put a device credential in the Nix store.";
    }
    {
      assertion = snmpAuth.password == "\${UNIFI_SNMP_PASSWORD}";
      message = "The SNMPv3 auth password is not a \${UNIFI_SNMP_PASSWORD} reference. Anything else would put a device credential in the Nix store.";
    }
    {
      assertion = snmpAuth.priv_password == "\${UNIFI_SNMP_PASSWORD}";
      message = "The SNMPv3 privacy password is not a \${UNIFI_SNMP_PASSWORD} reference. Anything else would put a device credential in the Nix store.";
    }
    {
      assertion = lib.hasInfix "-S unifi-snmp" hostCfg.systemd.services.prometheus-snmp-exporter.serviceConfig.ExecStart;
      message = "The snmp_exporter unit does not resolve the `unifi-snmp` scope, so the \${VAR} references in snmp.yml would never be substituted and every poll would fail authentication.";
    }
    {
      # The exporter only expands ${VAR} when told to; without this flag the
      # literal reference is sent to the device as the username.
      assertion = lib.hasInfix "--config.expand-environment-variables" hostCfg.systemd.services.prometheus-snmp-exporter.serviceConfig.ExecStart;
      message = "snmp_exporter runs without --config.expand-environment-variables, so \${UNIFI_SNMP_USER} would be sent to storage2 verbatim.";
    }
    {
      # The poller is a native host service (ADR 0006), and it is only ever
      # loopback: the device's internals have no business on the LAN.
      assertion = hostCfg.services.prometheus.exporters.snmp.listenAddress == "127.0.0.1";
      message = "The SNMP exporter is not loopback-bound. It re-serves a NAS's internals and only this host's own agent scrapes it.";
    }

    # ── BOX-329: rules and the alerting path ──────────────────────────

    # The generic defaults are the stack's, not a feature's: they must be there
    # with no feature declaring anything, which is the "a new host gets them for
    # free" property.
    {
      # BOX-331 and BOX-332 both added gathered feature rulesets, so this asserts
      # the "for free" property against a flake whose features are all switched
      # off (`genericOnlyRuleFiles`), not against the committed farm.
      assertion =
        genericOnlyRuleFiles == [
          "expected-hosts.0.yaml"
          "generic.0.yaml"
          "generic.1.yaml"
        ];
      message = "A host with no feature rulesets of its own does not load exactly the two generic rule files. A new agent host is supposed to get the default rules with no declaration of its own.";
    }
    {
      # `generic.*` explicitly, not the whole committed farm: BOX-332 adds
      # bifrost's rules to the farm, and they are a feature's, not the stack's.
      assertion =
        genericRuleNames == [
          "HostDown"
          "DiskFilling"
          "DiskNearlyFull"
          "DiskFillingFast"
          "OutOfMemory"
          "SystemdUnitFailed"
          "SourceDown"
          "HotHardware"
          "Watchdog"
        ];
      message = "The generic rule set no longer matches BOX-320's decided v1 list (host down, disk filling, disk nearly full, OOM, unit failed, source down, hot hardware, watchdog). BOX-331's container and llama.cpp rules belong to lumquat's `llm` ruleset, not to this one.";
    }

    # The acceptance criterion: a rule declared by a lumquat feature appears in
    # calamansi's vmalert rule directory.
    {
      assertion = builtins.elem "lumquat-llama-queue.0.yaml" gatheredRuleFiles;
      message = "A ruleset declared on lumquat did not reach calamansi's vmalert rule directory. my.observability.rules is not being gathered across agent hosts.";
    }
    {
      assertion = lib.hasInfix "vmalert-rules-metrics" gatheredRuleDir;
      message = "calamansi's vmalert unit does not load its rules from the rendered rule farm.";
    }

    # BOX-334's rules. `Storage2PollDead` is the whole point: the device cannot
    # run an agent, so a dead SNMP poll is the only storage2 failure visible from
    # outside it, and it is silent without this rule.
    {
      assertion = builtins.elem "calamansi-storage2.0.yaml" committedRuleFiles;
      message = "The storage2 ruleset did not reach calamansi's vmalert rule directory, so a dead SNMP poll on storage2 raises nothing.";
    }
    {
      assertion = builtins.elem "Storage2PollDead" storage2RuleNames;
      message = "No Storage2PollDead rule exists. Nothing would notice storage2's SNMP agent going away.";
    }
    {
      # A reviewer's finding: once the per-file assertions became `elem` checks,
      # nothing pinned the committed host's rule set *exactly*, so a fourth
      # ruleset arriving unannounced would have passed. Re-pin it. This fails
      # when a feature adds rules — which is the point: the fix is to name the
      # new file here, so the gathered set stays a reviewed fact rather than an
      # accumulation.
      assertion =
        committedRuleFiles == [
          "calamansi-archive.0.yaml"
          "calamansi-storage2.0.yaml"
          "expected-hosts.0.yaml"
          "generic.0.yaml"
          "generic.1.yaml"
          "lumquat-bifrost.0.yaml"
          # BOX-365: the stack helper's generated container/probe rules.
          "lumquat-bifrost.1.yaml"
          "lumquat-llm.0.yaml"
          "lumquat-memory.0.yaml"
          "lumquat-openwebui.0.yaml"
        ];
      message = "calamansi's gathered rule file set changed. If a feature just added rules, name its file here so the set stays deliberate; if not, something is being gathered that should not be.";
    }

    # The delivery path, as BOX-320 decided it.
    {
      assertion =
        alertmanagerRoute.group_by == [
          "alertname"
          "host"
        ];
      message = "Alertmanager no longer groups by rule and host. BOX-320 decided grouping by (alertname, host).";
    }
    {
      assertion = alertmanagerRoute.group_wait == "30s";
      message = "Alertmanager's group_wait is not 30 s (BOX-320).";
    }
    {
      assertion = alertmanagerRoute.repeat_interval == "1h";
      message = "Alertmanager does not repeat a critical alert hourly (BOX-320).";
    }
    {
      assertion = builtins.elem "pushover" (map (r: r.name) alertmanagerReceivers);
      message = "Alertmanager has no Pushover receiver, so no alert reaches the phone.";
    }
    {
      assertion = builtins.elem "healthchecks" (map (r: r.name) alertmanagerReceivers);
      message = "Alertmanager has no healthchecks.io receiver, so the dead-man's switch is not wired.";
    }
    {
      assertion =
        (builtins.head alertmanagerRoute.routes).matchers == [ "severity=\"none\"" ]
        && (builtins.head alertmanagerRoute.routes).receiver == "healthchecks";
      message = "The Watchdog (severity=\"none\") is not routed to healthchecks.io. It must not reach the phone, and it must not go anywhere else.";
    }
    {
      assertion = (builtins.head alertmanagerRoute.routes).repeat_interval == "1m";
      message = "The Watchdog's route does not repeat every minute. healthchecks.io expects a ping a minute and alerts after its own grace period.";
    }
    {
      assertion = lib.hasInfix "severity" pushoverConfig.priority;
      message = "Pushover's priority is no longer a template over the alert's severity, so critical and warning cannot differ (BOX-320: critical = 1, warning = 0).";
    }

    {
      assertion =
        let
          hc = builtins.head (receiverNamed "healthchecks").webhook_configs;
        in
        hc.url == "\${HEALTHCHECKS_PING_URL}" && hc.send_resolved == false;
      message = "The healthchecks receiver does not POST straight to a \${HEALTHCHECKS_PING_URL} reference with send_resolved off. A literal URL would put the capability in the Nix store, and pinging on resolve would hide a vmalert/Alertmanager restart.";
    }

    # The Watchdog rule itself, which is what the healthchecks receiver pings for.
    {
      assertion = builtins.elem "Watchdog" defaultRuleNames;
      message = "No always-firing Watchdog alert exists. Without it nothing pings healthchecks.io, and the house going dark is silent.";
    }

    # Secrets: the rendered config carries the *variable name*, never a value.
    {
      assertion = pushoverConfig.token == "\${PUSHOVER_APP_TOKEN}";
      message = "Alertmanager's Pushover token is not a \${PUSHOVER_APP_TOKEN} reference. Anything else would put a credential in the Nix store.";
    }
    {
      assertion = pushoverConfig.user_key == "\${PUSHOVER_USER_KEY}";
      message = "Alertmanager's Pushover user key is not a \${PUSHOVER_USER_KEY} reference. Anything else would put a credential in the Nix store.";
    }
    # The unit's ExecStart is a generated shell script (it needs a shell for
    # `set -euo pipefail` and `exec`), so the property is checked against the
    # script's text rather than the ExecStart path. Reading the file keeps this a
    # real assertion: it still fails if the scope is dropped, just at the place
    # the command now lives.
    {
      assertion =
        let
          execStart = hostCfg.systemd.services.alertmanager.serviceConfig.ExecStart;
          script = builtins.readFile execStart;
        in
        lib.hasInfix "-S alerting" script;
      message = "Alertmanager's unit does not resolve the `alerting` scope, so the \${VAR} references in its config would never be substituted at start-up.";
    }

    # ── BOX-331: containers and llama.cpp ───────────────────────────────

    # The metrics port is published, and published **loopback-only**. A bare
    # "8081:8080" is the failure this catches: podman would listen on every
    # interface, including the LAN and the tailnet, and nothing else in the
    # config would look wrong.
    {
      assertion = builtins.length metricsPorts == 1;
      message = "The qwen container does not publish exactly one metrics port mapping (:8080). BOX-331 gives each model a loopback-only published port for llama.cpp's /metrics; without it neither the scrape target nor the LLM dashboard has a source.";
    }
    {
      assertion = builtins.all (spec: bindOf spec == "127.0.0.1") metricsPorts;
      message = "A model container publishes its llama.cpp metrics port on something other than 127.0.0.1. podman with no bind address listens on every interface, which would put the inference API's /metrics on the LAN and the tailnet for no benefit.";
    }
    {
      assertion = lib.elem "--metrics" qwenContainer.cmd;
      message = "The qwen container does not pass --metrics to llama-server, so /metrics is not served at all and every llama.cpp series (dashboard and LlamaCppBackingUp rule) is absent.";
    }

    # A scrape target per model, derived from the catalog rather than written
    # out, and carrying the label the dashboards and the alert group by.
    {
      assertion = llamaTargetNames == [ "llama-qwen-35b-a3b" ];
      message = "lumquat does not declare exactly one llama-* scrape target for its one catalog model. llm.nix derives these from lib/models.nix's `metricsPort`, so a mismatch means the derivation broke or a target was added by hand.";
    }
    {
      assertion = builtins.all (n: lumquatScrapeTargets.${n}.labels ? model) llamaTargetNames;
      message = "A llama-* scrape target has no `model` label. It is what the LLM dashboard groups by and what LlamaCppBackingUp names in its alert; without it every panel collapses to one series.";
    }
    {
      assertion = builtins.all (
        n: bindOf "${lumquatScrapeTargets.${n}.address}:x" == "127.0.0.1"
      ) llamaTargetNames;
      message = "A llama-* scrape target does not point at a loopback address. It must match the loopback-only publish above.";
    }
    {
      assertion = builtins.length llamaJobs == builtins.length llamaTargetNames;
      message = "The number of llama-* jobs in lumquat's rendered vmagent scrape config does not match the number of declared llama-* targets, so a target did not reach the agent.";
    }

    # The podman exporter itself.
    {
      assertion = lumquat.my.observabilityContainerMetrics;
      message = "lumquat runs the model containers but does not set my.observabilityContainerMetrics, so no container metrics are collected and the Containers dashboard and ContainerCrashLooping rule have no source.";
    }
    {
      assertion = podmanExporterUnit.serviceConfig.User == lumquat.my.baseUsername;
      message = "The podman exporter does not run as my.baseUsername. lumquat's containers are rootless under that account, so an exporter running as root would report an empty container list — indistinguishable from 'nothing is running'.";
    }
    {
      # The script exports CONTAINER_HOST rather than the unit setting it in
      # `Environment`, which is the whole reason the launcher exists: the socket
      # path needs the running user's uid, and systemd's %U expands against the
      # manager (uid 0), not the unit's User=.
      assertion = lib.hasInfix "CONTAINER_HOST=" podmanExporterScript;
      message = "The podman exporter unit sets no CONTAINER_HOST, so it would fall back to podman's own guess at the rootless socket from a system unit that has no $XDG_RUNTIME_DIR.";
    }
    {
      assertion = lib.hasInfix "--web.listen-address=127.0.0.1:" podmanExporterScript;
      message = "The podman exporter does not bind loopback. Its /metrics lists every container on the host, which is not something to publish on the LAN.";
    }
    {
      # BOX-348. The scan below must keep seeing the podman panels, or the
      # next assertion passes vacuously.
      assertion = builtins.any readsPodmanContainerSeries podmanDashboardQueries;
      message = "The BOX-348 scan found no podman_container_* query in the lumquat or Overview dashboards. Either the panels moved or the scan broke; either way the `name` check below is no longer checking anything.";
    }
    {
      assertion = podmanNameQueries == [ ] || podmanExporterEnhancesMetrics;
      message = "These dashboard queries group, filter or list by `name` on a podman_container_* series, but the exporter only puts `name` on podman_container_info (no --collector.enhance-metrics in the launcher), so every container collapses into one series per host: ${builtins.toJSON podmanNameQueries}";
    }
    # BOX-354: the Containers table's targets all share one join key.
    {
      assertion = containersTableJoinedTargets == containersTable.targets;
      message = "A Containers-table target is not `max by (instance, name) (…)`. The table's merge joins on every shared label, so a target that keeps `id`, `pod_id`, `host` or the enhance-metrics labels splits each container across rows and blanks its cells.";
    }
    {
      assertion =
        lib.take 2 containersTableTransformIds == [
          "filterFieldsByName"
          "merge"
        ]
        &&
          (containersTableFieldFilter.options.include.pattern or "") == "^(instance|name|Value( #[A-Z])?)$";
      message = "The Containers table does not filter its frames to `instance`, `name` and the values before merging. Without it the merge also keys on Time and anything else a frame carries, and the hidden-column list has to enumerate every suffixed duplicate by hand.";
    }
    {
      assertion = builtins.length podmanJobs == 1;
      message = "lumquat's rendered vmagent scrape config has no `podman` job. The exporter may be running but nothing scrapes it, which looks exactly like the exporter being down.";
    }
    {
      assertion = builtins.any (
        sc:
        builtins.elem "127.0.0.1:${toString lumquat.my.observabilityPodmanExporterPort}" (sc.targets or [ ])
      ) (builtins.head podmanJobs).static_configs;
      message = "The `podman` job does not target the exporter's configured port (my.observabilityPodmanExporterPort). The unit's --web.listen-address and the scrape config must come from the same option.";
    }

    # Rules and dashboards declared by the committing feature, gathered by the
    # observability host.
    {
      assertion =
        builtins.attrNames lumquatRulesets == [
          "bifrost"
          "llm"
          "memory"
          "openwebui"
        ];
      message = "lumquat's rulesets are not exactly `bifrost` (BOX-332), `llm` (BOX-331), `memory` (BOX-362) and `openwebui` (BOX-364). BOX-331's container and llama.cpp rules belong to modules/features/llm.nix, guarded by its own flag.";
    }
    {
      assertion = lumquatRulesets.llm.type == "metrics";
      message = "lumquat's `llm` ruleset is not a metrics ruleset. VictoriaLogs' vmalert instance does not exist (BOX-330 follow-up), so a logs ruleset here would be dead.";
    }
    {
      assertion = committedLlmRuleFiles == [ "lumquat-llm.0.yaml" ];
      message = "lumquat's `llm` ruleset did not reach the observability host's vmalert rule directory under the `<host>-<ruleset>.<n>.yaml` scheme.";
    }
    {
      # Both BOX-320 thresholds, named. The expressions are asserted by
      # substring because the *shape* (a range selector carrying the whole
      # threshold) is the decision, and an exact-expression assertion would have
      # to be rewritten for a whitespace change.
      assertion = builtins.all (n: builtins.elem n llmAlertNames) [
        "ContainerCrashLooping"
        "LlamaCppBackingUp"
      ];
      message = "modules/features/llm.rules.yaml does not declare both of BOX-320's container/llama.cpp rules (ContainerCrashLooping, LlamaCppBackingUp).";
    }
    {
      assertion =
        lib.hasInfix "changes_prometheus(max by (instance, name) (podman_container_started_seconds" llmRulesText
        && lib.hasInfix "[15m:1m]" llmRulesText;
      message = "ContainerCrashLooping no longer counts restarts from podman_container_started_seconds over 15m. The exporter has no restart counter, so that changes() is the only exact restart count available; BOX-320's threshold is '>3 in 15 min'.";
    }
    {
      assertion = lib.hasInfix "for: 10m" llmRulesText && lib.hasInfix "requests_deferred" llmRulesText;
      message = "LlamaCppBackingUp no longer holds llama.cpp's queue depth for 10 minutes. BOX-320's threshold is 'queued requests for 10 min'.";
    }

    # The dashboards, both committed and reaching the provider directory (the
    # seam-2 assertion above covers the gather; these name the keys and check
    # the JSON actually parses and carries no hardcoded datasource UID).
    {
      assertion =
        builtins.attrNames lumquatDashboards == [
          "bifrost"
          "containers"
          "llm"
        ];
      message = "lumquat's dashboards are not exactly `bifrost` (BOX-332), `containers` and `llm` (BOX-331).";
    }
    {
      assertion = builtins.all (d: builtins.isAttrs (builtins.fromJSON (builtins.readFile d.path))) (
        builtins.attrValues lumquatDashboards
      );
      message = "A declared dashboard is not valid JSON. Grafana's provider would refuse to load it and the dashboard would be absent with no error anywhere in Nix.";
    }
    {
      # Never a hardcoded UID: the dashboards bind to `ds_prometheus`, exactly
      # as Node Exporter Full does, so the VictoriaMetrics datasource UID can be
      # changed without rewriting them.
      assertion =
        builtins.all
          (
            key:
            let
              d = lumquatDashboards.${key};
              body = builtins.fromJSON (builtins.readFile d.path);
              vars = map (v: v.name) body.templating.list;
              text = builtins.readFile d.path;
            in
            builtins.elem "ds_prometheus" vars && !lib.hasInfix "\"uid\": \"victoriametrics\"" text
          )
          [
            "containers"
            "llm"
          ];
      message = "A BOX-331 dashboard has no `ds_prometheus` templating variable, or hardcodes the VictoriaMetrics datasource UID. Either way it breaks when the datasource is renamed, which is precisely what the variable exists to prevent.";
    }
    # BOX-352: a missing metric must read "No data", never a fabricated 0.
    {
      # The walk must actually find queries, or the two checks below pass
      # vacuously on an empty list.
      assertion = builtins.any (
        q: lib.hasInfix "llamacpp:requests_deferred" q.expr
      ) featureDashboardQueries;
      message = "The BOX-352 dashboard query walk found no llamacpp:requests_deferred expression, so it is not reading the dashboards and the or-vector(0) and kv_cache gates below are vacuous.";
    }
    {
      assertion = orVectorZeroOffenders == [ ];
      message = "A feature dashboard expression ends in `or vector(0)`, which renders an absent metric as 0 instead of No data (BOX-352). Only `count(<selector> == <n>) or vector(0)` is exempt. Offenders: ${
        lib.concatMapStringsSep "; " (q: "${q.file}: ${q.expr}") orVectorZeroOffenders
      }";
    }
    {
      assertion =
        barePerIdRestartQueries == [ ]
        && !lib.hasInfix "changes(podman_container_started_seconds" llmRulesText
        && restartQueries != [ ]
        && builtins.all (q: hasPerNameRestartShape q.expr) restartQueries
        && hasPerNameRestartShape llmRulesText;
      message = "A restart count (dashboard query or ContainerCrashLooping) uses bare `changes(podman_container_started_seconds[...])`, which is per container id and misses a restart that recreates the container under a new id (BOX-356). Use `changes_prometheus(max by (instance, name) (podman_container_started_seconds{job=\"podman\"})[<window>:1m])`. Offending dashboard queries: ${builtins.toJSON barePerIdRestartQueries}";
    }
    {
      assertion = removedLlamacppMetricQueries == [ ];
      message = "A feature dashboard queries llamacpp:kv_cache_*, which llama.cpp no longer emits (BOX-352); the panel can only read No data. Offenders: ${
        lib.concatMapStringsSep "; " (q: "${q.file}: ${q.expr}") removedLlamacppMetricQueries
      }";
    }
    # ── BOX-332: textfile checks ─────────────────────────────────────────

    # The collection is inert until a feature declares something: calamansi
    # declares no checks, so it must get no check units at all. Otherwise a
    # `mkIf`-guarded empty attrset would leave dead units on every host.
    {
      assertion =
        builtins.filter (n: lib.hasPrefix "textfile-check-" n) (builtins.attrNames hostCfg.systemd.services)
        == map (n: "textfile-check-${n}") (builtins.attrNames hostCfg.my.observability.textfileChecks);
      message = "The observability host has textfile-check units it does not declare. The check units must appear only with the entries that need them.";
    }

    # A declared check becomes a service *and* a timer, named after the entry.
    {
      assertion =
        checkNames == [
          "textfile-check-archive-logs" # calamansi's own (BOX-337)
          "textfile-check-archive-metrics" # calamansi's own (BOX-336)
          "textfile-check-demo-db"
          "textfile-check-disk-snapshot"
        ];
      message = "A declared my.observability.textfileChecks entry did not become a systemd service named textfile-check-<name>. Two checks were declared (one from obs.sqliteCheck, one hand-written) and both must be rendered.";
    }
    {
      assertion = checkTimers == checkNames;
      message = "A textfile check has a service but no timer, or a timer with no service. Each check needs both: the timer schedules, the service runs.";
    }
    {
      assertion = demoTimer.Unit == "textfile-check-demo-db.service";
      message = "A textfile check's timer does not point at its own service.";
    }
    {
      assertion = demoTimer.OnUnitInactiveSec == "15m" && diskTimer.OnUnitInactiveSec == "1h";
      message = "A textfile check's timer does not use the declared `interval` (default 15m, or the value the entry set).";
    }

    # The user contract: a check runs as the account that owns what it reads.
    # A check with no escape hatch runs directly as that user, so `User=` names
    # it — this is the option the whole shape exists for (BOX-202).
    {
      assertion = diskService.serviceConfig.User == "podman";
      message = "A textfile check without an escape hatch does not run as its declared `user`. That is the BOX-202 lesson: a check runs as the owner of what it reads, not as root.";
    }

    # The documentation's "another feature adds a check in a few lines" claim,
    # asserted rather than asserted-in-prose: two consumers, two shapes, no
    # per-check wiring anywhere.
    {
      assertion = lib.hasInfix "sample_gauge" diskService.script;
      message = "A hand-written textfile check's body did not reach its service script.";
    }

    # ── BOX-202: the bifrost check must be read-only ─────────────────
    #
    # This is the assertion that would have caught the crash-loop. Every query
    # the check runs has to open the database `mode=ro` **and** `immutable=1`:
    # ro refuses a write, immutable means sqlite takes no lock and reads no
    # -wal, so it can neither create a `-shm` sidecar nor leave one owned by the
    # wrong uid. `-readonly` is the second refusal at the CLI layer.
    {
      assertion = lib.hasInfix "mode=ro&immutable=1" bifrostScript;
      message = "The bifrost logs.db check does not open the database `mode=ro&immutable=1`. Without `immutable=1` sqlite takes a lock and may create a -shm sidecar owned by the check's user, which makes bifrost crash-loop on \"attempt to write a readonly database\" (BOX-202).";
    }
    {
      assertion = lib.hasInfix "-readonly" bifrostScript;
      message = "The bifrost logs.db check does not pass sqlite3's `-readonly` flag, so the read-only guarantee rests on the URI alone.";
    }
    {
      # A write anywhere in the script is the failure this ticket exists to
      # avoid. The only writes the script performs are its own .prom temp file
      # and the rename onto the target.
      assertion =
        !(lib.hasInfix "VACUUM" bifrostScript)
        && !(lib.hasInfix "INSERT" bifrostScript)
        && !(lib.hasInfix "DELETE" bifrostScript)
        && !(lib.hasInfix "UPDATE " bifrostScript)
        && !(lib.hasInfix "PRAGMA" bifrostScript);
      message = "The bifrost logs.db check's script contains a database write (VACUUM/INSERT/DELETE/UPDATE/PRAGMA). A check must never open bifrost's database for writing (BOX-202).";
    }
    {
      # The read-only query must actually query the table bifrost writes, and
      # with the column that table has. `logs`/`timestamp` was read from
      # bifrost's source (framework/logstore/tables.go), not guessed.
      assertion = lib.hasInfix "FROM logs" bifrostScript && lib.hasInfix "timestamp" bifrostScript;
      message = "The bifrost check does not query the `logs` table's `timestamp` column. That is bifrost's own schema (framework/logstore/tables.go), and a guessed name would make the check emit _success 0 forever.";
    }
    {
      assertion =
        lib.hasInfix "bifrost_logs_db_size_bytes" bifrostScript
        && lib.hasInfix "bifrost_logs_db_rows" bifrostScript
        && lib.hasInfix "bifrost_logs_db_oldest_row_age_seconds" bifrostScript;
      message = "The bifrost check does not publish all three of BOX-207's numbers: size, row count and oldest-row age.";
    }

    # The atomic write: a temp file in the same directory, then a rename. In
    # place would let a scrape read a half-written file.
    {
      assertion = lib.hasInfix "mv -f" bifrostScript && lib.hasInfix ".prom.$$" bifrostScript;
      message = "The bifrost check does not write atomically (temp file + rename in the textfile directory), so a scrape can read a half-written .prom file.";
    }
    {
      assertion = lib.hasInfix "chmod 0644" bifrostScript;
      message = "The bifrost check does not chmod its .prom file 0644, so the file's readability depends on the check user's umask and node_exporter may not be able to read it.";
    }

    # The writer and the reader must agree on the directory. Both come from
    # `obs.textfileDirectory`, and this asserts the check writes where
    # node_exporter is told to look.
    {
      assertion = lib.hasInfix textfileDir bifrostScript;
      message = "The bifrost check writes its .prom file somewhere other than node_exporter's textfile directory (${textfileDir}). Nothing would read it.";
    }
    {
      assertion = lib.hasInfix "ReadWritePaths" (builtins.toJSON bifrostService.serviceConfig);
      message = "The bifrost check's unit is not granted write access to the textfile directory, so it cannot publish its file under `ProtectSystem = strict`.";
    }

    # The bifrost timer is on a multi-minute clock, not a scrape interval.
    {
      assertion = bifrostTimer.OnUnitInactiveSec == "15m";
      message = "The bifrost check does not run on the default 15-minute interval.";
    }

    # ── BOX-332: the rule and the dashboard ──────────────────────

    # The recording rule and the alerts must be gathered by the observability
    # host — a rule file that stays on lumquat alerts on nothing.
    {
      assertion = bifrostAlertsInGathered != [ ];
      message = "lumquat's bifrost rules did not reach calamansi's vmalert rule directory. The ruleset is declared on lumquat and gathered across agent hosts.";
    }
    {
      assertion =
        let
          entry = builtins.head (
            builtins.filter (f: f.name == "lumquat-bifrost.0.yaml") (
              committedRuleEntries ++ gatheredRuleEntries
            )
          );
          text = builtins.readFile entry.path;
        in
        lib.hasInfix "bifrost:logs_db_growth_mib_per_day" text
        && lib.hasInfix "BifrostLogGrowth" text
        && lib.hasInfix "> 200" text
        && lib.hasInfix "> 8 * 1024^3" text;
      message = "The bifrost rule file no longer carries its decided thresholds: a `bifrost:logs_db_growth_mib_per_day` recording rule, a `BifrostLogGrowth` alert at 200 MB/day (BOX-320) and an 8 GiB total (raised from BOX-320's 1 GB once coding-agent traffic put the steady state at ~4.3 GB).";
    }
    # Every thresholded logs.db size panel turns red at the alert's 8 GiB, not
    # below it: the panels kept the old 1 GiB red after the alert was raised, so
    # the ~4 GiB steady state read as an emergency nothing was alerting on.
    {
      assertion =
        let
          sizePanels = builtins.filter (
            p:
            builtins.any (t: lib.hasInfix "bifrost_logs_db_size_bytes" (t.expr or "")) (p.targets or [ ])
            && (p.fieldConfig.defaults.thresholds or null) != null
          ) (builtins.concatMap (f: flattenPanels ((readDashboard f).panels or [ ])) ownDashboardFiles);
          redStep = p: (lib.last p.fieldConfig.defaults.thresholds.steps).value;
        in
        sizePanels != [ ] && builtins.all (p: redStep p == 8 * 1024 * 1024 * 1024) sizePanels;
      message = "A logs.db size panel's red threshold is not BifrostLogGrowth's 8 GiB total-size limit; keep the panel and the alert in step.";
    }

    # The dashboard reaches Grafana's provider directory, and its panels query
    # the datasource UID that is actually provisioned.
    {
      assertion = builtins.elem "bifrost.json" dashboardFiles;
      message = "BOX-332's bifrost dashboard is not in Grafana's provider directory. Declared on lumquat in my.observability.dashboards.bifrost, gathered by calamansi.";
    }
    {
      assertion = bifrostDashboard.uid == "bifrost-logs-db";
      message = "The bifrost dashboard's uid is not `bifrost-logs-db`. BOX-331/BOX-338 link to that literal, so changing it breaks their links.";
    }
    {
      assertion = lib.unique bifrostDashboardDatasources == [ "victoriametrics" ];
      message = "The bifrost dashboard does not bind every panel to the provisioned `victoriametrics` datasource UID. A wrong UID renders empty, which looks exactly like \"no data yet\".";
    }
    {
      assertion = builtins.length (bifrostDashboard.panels or [ ]) >= 5;
      message = "The bifrost dashboard has fewer than five panels, so it cannot show size, rows, oldest-row age and growth together (BOX-207's list).";
    }

    # ── BOX-345: the operator's Grafana role ────────────────────────────

    # Why Admin is the right default is on `settings.users` in
    # observability-host.nix; these pin it and the two settings it rests on.
    {
      assertion = (grafanaSettings.users.auto_assign_org_role or null) == "Admin";
      message = "Grafana's users.auto_assign_org_role is not \"Admin\". Auth-proxy sign-ups would get Grafana's default Viewer role and, with no built-in admin, nobody could promote them (BOX-345).";
    }
    {
      assertion = (grafanaSettings.users.allow_sign_up or null) == false;
      message = "Grafana's users.allow_sign_up is not false. The Admin auto-assign role must apply only to auth-proxy sign-ups through Serve, never to a self-service sign-up form (BOX-345).";
    }
    {
      assertion =
        (grafanaSettings."auth.proxy".auto_sign_up or null) == true
        && (grafanaSettings.security.disable_initial_admin_creation or null) == true;
      message = "Grafana's auth-proxy auto sign-up or disable_initial_admin_creation changed. BOX-345's Admin auto-assign role was reasoned against exactly that pair; revisit it before changing either.";
    }

    # ── BOX-338: the Overview home dashboard ────────────────────────────

    # It is reachable, and it is the page Grafana opens on. Both halves are
    # asserted separately because each fails silently on its own: a home path
    # naming a missing file makes Grafana fall back to its own home page with
    # no error, and a dashboard in the directory that nothing points at is a
    # page nobody opens.
    {
      assertion = builtins.elem overviewFile dashboardFiles;
      message = "Grafana's home dashboard path names ${overviewFile}, which is not in the dashboard provider directory. Grafana would silently fall back to its own home page (BOX-338).";
    }
    {
      assertion = homeDashboardPath == "/var/lib/grafana/dashboards/${overviewFile}";
      message = "Grafana's home dashboard path is not the provider directory's Overview. Grafana opens a blank home page, or worse, whatever dashboard sorts first, and nothing reports an error.";
    }
    {
      assertion = overviewDashboard.uid or "" == "overview";
      message = "The Overview dashboard's uid is not `overview`. Every dashboard-to-dashboard link on it is a `/d/overview`-style path, and so is any bookmark.";
    }
    {
      assertion = overviewDashboard.title or "" == "Overview";
      message = "The Overview dashboard's title is not \"Overview\". Grafana's flat dashboard list shows the title, and BOX-322 named it.";
    }

    # Every v1 source has a block, and each block links to the detail
    # dashboard a reader would go to next.
    {
      assertion =
        overviewSectionTitles == [
          "Hosts"
          "Containers"
          "LLM"
          "bifrost"
          "storage2"
          "Monitoring itself"
        ];
      message = "The Overview's section blocks are not BOX-322's v1 sources in order (hosts, containers, LLM, bifrost, storage2, the stack itself). A source without a block is a source nothing on the home screen answers \"is it wrong?\" for.";
    }
    {
      # Every detail dashboard's uid, from the directory rather than from the
      # Overview, so a renamed uid fails here instead of producing a link to
      # Grafana's dashboard-not-found page.
      assertion = lib.all (uid: builtins.elem uid ourDashboardUids) [
        "containers-v1"
        "llm-v1"
        "bifrost-logs-db"
        "storage2-nas"
      ];
      message = "A dashboard the Overview links to no longer declares the uid the Overview links by (containers-v1, llm-v1, bifrost-logs-db, storage2-nas). The link would open Grafana's not-found page.";
    }
    {
      assertion = lib.all (uid: builtins.elem "/d/${uid}" overviewLinks) detailDashboardUids;
      message = "The Overview does not link to every v1 detail dashboard (Host detail rYdddlPWk, Containers containers-v1, LLM llm-v1, bifrost bifrost-logs-db, storage2 storage2-nas). BOX-338's criterion is that every source's status panel leads somewhere.";
    }
    {
      # The other half of "the links match the dashboards": a link that names a
      # dashboard we do not ship is as broken as a dashboard we do not link to,
      # and it fails the same way — Grafana's not-found page.
      #
      # Checked against the uids every file in the provider directory
      # declares — vendored prebuilts included — rather than a hand-kept list,
      # because the hand-kept list is how BOX-350 happened: it agreed with the
      # Overview's guessed `/d/victoriametrics` and both were wrong.
      assertion = lib.all (
        h: (lib.hasPrefix "/d/" h) && (builtins.elem (builtins.substring 3 1000 h) provisionedDashboardUids)
      ) overviewLinks;
      message = "The Overview links to a uid no provisioned dashboard declares (links: ${lib.concatStringsSep ", " overviewLinks}; provisioned uids: ${lib.concatStringsSep ", " provisionedDashboardUids}). A dead drill-down link is indistinguishable from a dashboard that was never built.";
    }
    {
      # By the uid the vendored JSON declares, not by its file name (BOX-350).
      assertion = lib.all (uid: builtins.elem "/d/${uid}" overviewLinks) stackDashboardUids;
      message = "The Overview does not link to the VictoriaMetrics, vmagent and vmalert dashboards by the uids their vendored JSON declares (${lib.concatStringsSep ", " stackDashboardUids}). BOX-322's \"monitoring the monitoring\" row is part of v1, and those are the pages that explain a missing series.";
    }
    {
      # Relative, not absolute: the tailnet hostname changes with the tailnet
      # and Serve's URL, and a hardcoded one would 404 the whole page's links
      # on the day it changed. A `Null`-relative link is what Grafana itself
      # emits for its own navigation.
      assertion = lib.all (h: lib.hasPrefix "/d/" h) overviewLinks;
      message = "The Overview has a link that is not a root-relative `/d/<uid>` path. An absolute one would bake the tailnet hostname into a repo file that is deliberately free of hostnames.";
    }
    {
      assertion =
        lib.all (uid: lib.hasPrefix "/d/" uid) overviewLinks && builtins.length overviewLinks >= 8;
      message = "The Overview has fewer than eight drill-down links, so one of the four v1 detail dashboards or the three stack dashboards is unreachable from the home screen.";
    }

    # Datasource bindings: the variable, never the literal UID.
    {
      assertion = builtins.elem "ds_prometheus" (
        map (v: v.name) (overviewDashboard.templating.list or [ ])
      );
      message = "The Overview has no `ds_prometheus` templating variable. Every panel must bind through it, exactly as Node Exporter Full does, or the dashboard needs rewriting whenever the datasource UID changes.";
    }
    {
      assertion = builtins.all (ds: ds == "\${ds_prometheus}") overviewDatasources;
      message = "An Overview panel or target binds to a datasource other than \${ds_prometheus}. A hardcoded ${overallDatasourceUid} would break on a datasource rename and render empty, which reads as \"no data yet\".";
    }
    {
      assertion = !lib.hasInfix "\"uid\": \"${overallDatasourceUid}\"" overviewText;
      message = "The Overview hardcodes the VictoriaMetrics datasource uid somewhere. It must go through the ds_prometheus variable.";
    }
    # BOX-347: a query variable nobody defined reaches VictoriaMetrics as a
    # literal `$name` and the panel silently reads "no data".
    {
      assertion = undefinedDashboardVars == [ ];
      message = "A feature dashboard's query or `repeat` uses a variable its `templating` does not define (${lib.concatStringsSep ", " undefinedDashboardVars}). Grafana passes it through unexpanded, so the panel matches nothing and reads \"no data\".";
    }
    {
      # Without this the check above passes vacuously if the gather ever drops
      # the files it walks.
      assertion = lib.all (f: builtins.elem f ownDashboardFiles) expectedOwnDashboardFiles;
      message = "The walk over our own dashboards is missing ${lib.concatStringsSep ", " (lib.subtractLists ownDashboardFiles expectedOwnDashboardFiles)} (expected: ${lib.concatStringsSep ", " expectedOwnDashboardFiles}), so the undefined-variable and other per-dashboard checks are not looking at it.";
    }

    # The narrow grid, numerically. This is the closest a Nix eval can get to
    # "readable without horizontal scrolling on an iPhone"; the visual check is
    # an on-host one and is recorded as such in the ticket notes.
    {
      assertion = overviewWidePanels == [ ];
      # The offending panels are in `result.overviewWidePanels` rather than in
      # this string: a `toString` here would be forced even when the assertion
      # holds, and it makes the noise show up in every green run.
      message = "The Overview has a panel wider than ${toString overviewMaxPanelWidth} grid columns, or one placed past the ${toString overviewGridWidth}-column grid edge. Grafana's grid is 24 columns at every viewport, so a wide panel is one a phone cannot show without horizontal scrolling.";
    }
    {
      assertion = builtins.length overviewPanels > 0;
      message = "The Overview has no panels at all. Every grid assertion above then passes vacuously, which is why this one exists.";
    }
    {
      # The first panel is the firing-alert list, which is BOX-322's "firing
      # alerts" first line and the only thing on the page that requires action.
      # BOX-346: it reads vmalert's `ALERTS` series from VictoriaMetrics, not
      # Grafana's alerting APIs, which do not exist on this host.
      assertion =
        overviewFiringNow.title or "" == "Firing now"
        && overviewFiringNow.type or "" == "table"
        && builtins.any (t: lib.hasInfix "ALERTS{" (t.expr or "")) (overviewFiringNow.targets or [ ]);
      message = "The Overview does not start with the \"Firing now\" table over vmalert's ALERTS series. That is the one line of BOX-322's overview that a human must act on.";
    }
    {
      # BOX-346: an `alertlist` panel needs Grafana's unified alerting, which
      # is off here because vmalert is the only alert engine (BOX-329).
      assertion = unifiedAlertingEnabled || alertlistDashboardFiles == [ ];
      message = "A feature dashboard (${lib.concatStringsSep ", " alertlistDashboardFiles}) uses an `alertlist` panel while Grafana's unified_alerting is disabled. That panel reads Grafana's own alerting APIs, which return 404 here, so it shows an error or an empty list while alerts fire. Read vmalert's ALERTS series from VictoriaMetrics instead.";
    }

    # A status panel colours on the same series or threshold its alert fires
    # on, and each of those alert names has to exist — a panel that colours on
    # a rule renamed elsewhere is decoration.
    {
      assertion = lib.all (n: builtins.elem n allAlertNames) overviewAlertBoundNames;
      message = "A rule the Overview's status panels mirror (${lib.concatStringsSep ", " overviewAlertBoundNames}) is not among the committed alert names. Either a rule was renamed and the dashboard kept the old shape, or the panel was written against something that never existed.";
    }

    # BOX-358: the set of hosts the Overview reports on comes from config, not
    # from the text of a panel and not from whichever `up` series happen to
    # exist. A host that never pushed has no `up` series, so a ratio over
    # `count(up)` reads 100% with the host missing.
    {
      assertion = lib.all (
        text: !(lib.any (h: lib.hasInfix h text) expectedHostNames)
      ) expectedHostsPanelDescriptions;
      message = "The Overview's Hosts text panel or Reporting stat names a host (${lib.concatStringsSep ", " expectedHostNames}) in its description. The host list is config; a description that spells it out goes stale the day a host is added.";
    }
    {
      assertion =
        reportingExprs != [ ] && lib.all (e: lib.hasInfix obsHelper.expectedHostMetric e) reportingExprs;
      message = "A Reporting target does not read `${obsHelper.expectedHostMetric}`. Without the config-derived expected set, a host that has never been scraped is in neither the numerator nor the denominator and the panel reads 100%.";
    }
    {
      assertion =
        expectedHostNames != [ ]
        && lib.all (
          h:
          lib.hasInfix ''"record":"${obsHelper.expectedHostMetric}"'' expectedHostsRulesText
          && lib.hasInfix ''"host":"${h}"'' expectedHostsRulesText
        ) expectedHostNames
        && lib.hasInfix "HostNotReporting" expectedHostsRulesText
        && lib.hasInfix "unless on(host) up{job=\\\"node\\\"}" expectedHostsRulesText;
      message = "The expected-hosts ruleset does not declare one `${obsHelper.expectedHostMetric}` series per agent host plus a HostNotReporting alert comparing it to `up{job=\"node\"}`. HostDown cannot see a host with no series.";
    }

    # BOX-351: the GPU temperature panel reads only an amdgpu chip's `edge`
    # sensor, and a missing reading stays missing rather than becoming a
    # cool-looking zero. `edge` is pinned because the 80/90 °C steps are edge
    # thresholds; a discrete GPU's junction sensor runs far hotter by design.
    {
      assertion =
        overviewGpuTempExprs != [ ]
        && lib.all (
          e:
          lib.hasInfix "chip_name=\"amdgpu\"}" e
          && lib.hasInfix "group_left(chip_name)" e
          && lib.hasInfix "label=\"edge\"" e
          && !lib.hasInfix "vector(0)" e
        ) overviewGpuTempExprs;
      message = "The Overview's GPU temperature panel does not join node_hwmon_temp_celsius to node_hwmon_chip_names{chip_name=\"amdgpu\"} and the `edge` sensor label (or falls back to vector(0)). Without the chip join it reads the hottest sensor of any kind on any host — BOX-351 found it showing a calamansi NVMe drive.";
    }

    # ── BOX-335: the receiver ───────────────────────────────────────

    {
      assertion = vlagentCfg.enable;
      message = "calamansi runs no vlagent, so nothing receives the gateway's and storage2's syslog (BOX-335).";
    }
    {
      assertion = builtins.elem "-syslog.listenAddr.udp=:${toString syslogPort}" vlagentArgs;
      message = "vlagent does not listen for syslog on UDP ${toString syslogPort} on every interface. Both devices send there, and nothing else is configured on them.";
    }
    {
      # Without the sender's address the only per-device field is the syslog
      # header's hostname, which each device fills in its own way (or not at
      # all). `remote_ip` is what makes "searchable by device" a fact.
      assertion = builtins.elem "-syslog.useRemoteIP.udp" vlagentArgs;
      message = "vlagent does not record the sender's address (`-syslog.useRemoteIP.udp`), so gateway and storage2 events cannot be told apart reliably.";
    }
    {
      # BOX-314: UniFi's CEF timestamps are local time with no zone. Parsed as
      # anything else, events land hours away from the window WanFailover reads.
      assertion = builtins.elem "-syslog.useLocalTimestamp.udp" vlagentArgs;
      message = "vlagent trusts the devices' own syslog timestamps. UniFi sends zone-less local time, which puts events outside the WanFailover window.";
    }
    {
      assertion =
        vlagentCfg.remoteWrite.url
        == "http://127.0.0.1:${toString hostCfg.my.observabilityLogsPort}/insert/native";
      message = "vlagent does not forward to this host's VictoriaLogs at /insert/native, so received syslog goes nowhere.";
    }
    {
      # vlagent's HTTP side serves /metrics and its own ingest API; the LAN has
      # no business with either.
      assertion =
        lib.any (a: lib.hasPrefix "-httpListenAddr=127.0.0.1:" a) vlagentArgs && !vlagentCfg.openFirewall;
      message = "vlagent's HTTP listener is not loopback-only (or the module opened its firewall port).";
    }
    {
      # services.vlagent runs under DynamicUser, which cannot bind below 1024
      # without exactly this grant.
      assertion = builtins.elem "CAP_NET_BIND_SERVICE" (
        lib.toList (hostCfg.systemd.services.vlagent.serviceConfig.AmbientCapabilities or [ ])
      );
      message = "vlagent is not granted CAP_NET_BIND_SERVICE, so it cannot bind UDP ${toString syslogPort} and dies at startup.";
    }

    # ── BOX-335: UDP 514 is closed to every other source ────────────

    {
      assertion =
        syslogAcceptedSources == [
          syslogUnifiSource
          syslogStorage2Source
        ];
      message = "UDP ${toString syslogPort} is not accepted from exactly the UniFi Cloud Key (${syslogUnifiSource}) and storage2 (${syslogStorage2Source}); see result.syslogAcceptedSources.";
    }
    {
      # Every rule naming the port is a per-source accept above or a
      # trusted-interface refuse below; a line without `-s` would open it to
      # the whole LAN.
      assertion =
        builtins.length syslogFirewallLines
        == builtins.length syslogAcceptedSources + builtins.length syslogRefusedInterfaces;
      message = "A firewall rule mentions UDP ${toString syslogPort} without being a per-source accept for one of the two devices or a trusted-interface refuse.";
    }
    {
      # Literal, not only "every trusted interface": a test that derived the
      # set from the config would pass if tailscale0 stopped being listed there
      # while something else still trusted it.
      assertion =
        builtins.elem "tailscale0" syslogRefusedInterfaces
        && lib.all (i: builtins.elem i syslogRefusedInterfaces) syslogTrustedInterfaces;
      message = "UDP ${toString syslogPort} is not refused on every trusted interface (${lib.concatStringsSep ", " syslogTrustedInterfaces}) ahead of its blanket accept, so every tailnet node can send syslog; see result.syslogRefusedInterfaces.";
    }
    {
      assertion = !syslogOpenToAll;
      message = "UDP ${toString syslogPort} is in an allowedUDPPorts/allowedUDPPortRanges option, which opens it to every source.";
    }
    {
      assertion = lib.any (
        m: lib.hasInfix "observabilitySyslogSources is empty" m
      ) syslogNoSourcesFailures;
      message = "Enabling my.observabilitySyslog with no sources does not fail evaluation, so a receiver that admits nobody would deploy silently.";
    }
    {
      assertion = lib.any (m: lib.hasInfix "is a CIDR" m) syslogCidrFailures;
      message = "A CIDR in my.observabilitySyslogSources does not fail evaluation, so the per-device rule could silently widen to a subnet.";
    }

    # ── BOX-335: WAN failover, evaluated against the log store ──────

    {
      assertion = committedLogRuleFiles == [ "calamansi-syslog.0.yaml" ];
      message = "The gathered `logs` rulesets are not exactly calamansi's syslog rules (calamansi-syslog.0.yaml). If a feature just added log rules, name its file here.";
    }
    {
      assertion =
        builtins.elem "WanFailover" syslogAlertNames && lib.hasInfix "severity: warning" syslogRulesText;
      message = "No WanFailover alert at BOX-320's `warning` severity in observability-syslog.rules.yaml.";
    }
    {
      # LogsQL is not MetricsQL: a log rule in the metrics vmalert fails every
      # evaluation, silently. It needs its own instance on the log store.
      assertion = vmalertLogs != null && lib.hasInfix "vmalert-rules-logs" (ruleDirOf vmalertLogs);
      message = "No vmalert-logs unit loads the rendered `logs` rule farm, so WanFailover is never evaluated.";
    }
    {
      assertion =
        lib.hasInfix "-datasource.url=http://127.0.0.1:${toString hostCfg.my.observabilityLogsPort}" vmalertLogsExecStart
        && lib.hasInfix "-rule.defaultRuleType=vlogs" vmalertLogsExecStart;
      message = "vmalert-logs does not query VictoriaLogs with LogsQL (-datasource.url on the logs port, -rule.defaultRuleType=vlogs).";
    }
    {
      assertion = lib.hasInfix "-notifier.url=http://127.0.0.1:${toString hostCfg.my.observabilityAlertmanagerPort}" vmalertLogsExecStart;
      message = "vmalert-logs does not notify this host's Alertmanager, so a firing WanFailover reaches nobody.";
    }
    {
      # Measured with a replayed event: at vmalert's 30s default an event can
      # fall after the first evaluation's window and wait a whole interval.
      assertion = lib.hasInfix "-rule.evalDelay=5s" vmalertLogsExecStart;
      message = "vmalert-logs uses vmalert's default 30s -rule.evalDelay, tuned for VictoriaMetrics' ingest delay; VictoriaLogs has none.";
    }
    {
      assertion = !lib.hasInfix "vmalert-rules-logs" committedRuleDir;
      message = "The metrics vmalert loads the logs rule farm; it would evaluate LogsQL as MetricsQL and fail every iteration.";
    }
    {
      # Both new processes are watched by this host's own agent: a dead
      # receiver or a dead log vmalert is otherwise indistinguishable from a
      # quiet network.
      assertion = builtins.elem "vlagent" jobNames && builtins.elem "vmalert-logs" jobNames;
      message = "calamansi's agent does not scrape vlagent and vmalert-logs, so a dead receiver or log-rule evaluator is invisible.";
    }

    # ── BOX-349: the metrics store and its collectors scrape themselves ───
    #
    # Nothing scraped VictoriaMetrics or vmagent, so the vendored
    # *VictoriaMetrics - single-node* and *- vmagent* dashboards and the
    # Overview's *Metrics store* panel (`up{job="victoriametrics"}`) were empty.
    {
      assertion = builtins.any (
        j:
        j.job_name == "victoriametrics"
        && builtins.any (
          sc: builtins.elem "127.0.0.1:${toString cfg.my.observabilityIngestPort}" sc.targets
        ) j.static_configs
      ) scrapeConfigs;
      message = "calamansi's agent does not scrape VictoriaMetrics' own /metrics under job \"victoriametrics\" on loopback. The Overview's Metrics store panel and the VictoriaMetrics dashboard are empty.";
    }
    {
      # Every agent host, not only the observability host: lumquat's vmagent
      # is the one whose silence would otherwise go unnoticed. The target must
      # be the address vmagent actually listens on.
      assertion =
        builtins.all
          (
            host:
            let
              jobs = builtins.filter (
                j: j.job_name == "vmagent"
              ) host.services.vmagent.prometheusConfig.scrape_configs;
            in
            jobs != [ ]
            && builtins.any (
              t: builtins.elem "-httpListenAddr=${t}" host.services.vmagent.extraArgs
            ) (builtins.head (builtins.head jobs).static_configs).targets
          )
          [
            cfg
            lumquat
          ];
      message = "An agent host does not scrape its own vmagent under job \"vmagent\" at the address in -httpListenAddr. The vmagent dashboard is empty and a stalled collector is invisible.";
    }
    {
      assertion = !(builtins.elem "victoriametrics" lumquatJobNames);
      message = "lumquat scrapes a \"victoriametrics\" job, but it runs no VictoriaMetrics; the target would be permanently down.";
    }
    {
      # nixpkgs builds the binaries with a bare `version="1.154.1"`, while the
      # vendored dashboards pick their `job` variable with
      # `vm_app_version{version=~"victoria-metrics-.*"}` / `"^vmagent.*"` /
      # `"^vmalert.*"` (the
      # upstream release builds' format). Without the prefix the variable
      # resolves to nothing even when the job is scraped.
      assertion =
        builtins.all
          (
            { job, prefix }:
            builtins.any (
              j:
              builtins.any (
                r: (r.target_label or "") == "version" && lib.hasPrefix prefix (r.replacement or "")
              ) (j.metric_relabel_configs or [ ])
            ) (builtins.filter (j: j.job_name == job) scrapeConfigs)
          )
          [
            {
              job = "victoriametrics";
              prefix = "victoria-metrics-";
            }
            {
              job = "vmagent";
              prefix = "vmagent-";
            }
            {
              job = "vmalert";
              prefix = "vmalert-";
            }
          ];
      message = "The victoriametrics/vmagent/vmalert jobs do not prefix vm_app_version's `version` label the way the vendored dashboards' `job` variables expect, so those dashboards stay empty.";
    }

    # ── BOX-336: the archive share and the weekly metrics backup ─────────

    # The share is NFS from storage2, mounted on demand and released by the job
    # that used it (below), not by an idle timeout. NFSv3
    # because storage2's portmapper registers only `nfs` v3 (rpcinfo, probed
    # 2026-11-28); a v4 mount would fail with "Protocol not supported".
    {
      assertion =
        archiveMount != null
        && archiveMount.fsType == "nfs"
        && archiveMount.device == "${hostCfg.my.storage2Address}:${hostCfg.my.observabilityArchiveExport}";
      message = "calamansi has no NFS mount of storage2's archive export at obs.archivePath. The metrics backup would write to the local disk it is meant to survive.";
    }
    {
      assertion =
        lib.all (o: builtins.elem o archiveMountOptions) [
          "noauto"
          "x-systemd.automount"
          "nfsvers=3"
        ]
        && !lib.any (lib.hasPrefix "x-systemd.idle-timeout=") archiveMountOptions;
      message = "The archive mount is not an on-demand automount over NFSv3 (noauto, x-systemd.automount, nfsvers=3), or it still sets x-systemd.idle-timeout. The idle timeout never fired on calamansi (2026-11-28): the kernel refused every expire. The jobs release the share instead.";
    }
    # BOX-336 "unmounts when idle": each archive job unmounts the share when it
    # stops, success or failure, so the next run gets a fresh mount and a NAS
    # reboot in between cannot leave a stale handle. It acts in PID 1's mount
    # namespace (obs.archiveUnmount): from the unit's own it unmounts only a copy.
    {
      assertion =
        lib.all
          (
            svc:
            (svc.serviceConfig.ExecStopPost or null)
            == "+${obsHelper.archiveUnmount flake.nixosConfigurations.calamansi.pkgs}"
          )
          [
            backupService
            logArchiveService
          ];
      message = "An archive job does not unmount the share when it stops (ExecStopPost = \"+<obs.archiveUnmount>\"). Without it the share stays mounted indefinitely: the idle timeout does not work on this host.";
    }
    {
      assertion = lib.any (
        f:
        lib.hasPrefix "--collector.filesystem.mount-points-exclude=" f && lib.hasInfix "|${archivePath})" f
      ) hostCfg.services.prometheus.exporters.node.extraFlags;
      message = "node_exporter's filesystem collector does not exclude ${archivePath}. Its per-scrape statfs would re-mount the share after every job's unmount.";
    }
    {
      assertion =
        !(archiveOffCfg.fileSystems ? ${archivePath})
        && !(archiveOffCfg.systemd.services ? observability-metrics-backup);
      message = "With my.observabilityArchive off, the archive mount or the backup unit still exists. The flag must own both.";
    }
    {
      assertion = !(lumquat.fileSystems ? ${archivePath});
      message = "lumquat mounts the archive share. Only the observability host writes to it.";
    }

    # The backup: vmbackup, of the store's real data path, through a snapshot
    # on its loopback listener, into the share — the same -dst every week,
    # which is what makes it incremental.
    {
      assertion =
        lib.hasInfix "/bin/vmbackup" backupExecStart
        && lib.hasInfix "-storageDataPath=/var/lib/${hostCfg.services.victoriametrics.stateDir}" backupExecStart
        && lib.hasInfix "-snapshot.createURL=http://127.0.0.1:8428/snapshot/create" backupExecStart
        && lib.hasInfix "-dst=fs://${archivePath}/vmbackup" backupExecStart;
      message = "The metrics backup does not run vmbackup of /var/lib/victoriametrics via a loopback snapshot into fs://<archive>/vmbackup. Any of those wrong and the backup is empty, fails, or lands off the share.";
    }
    {
      assertion = builtins.elem archivePath (backupService.unitConfig.RequiresMountsFor or [ ]);
      message = "The backup unit does not require the archive mount, so it could run (and write) with the share absent.";
    }
    {
      # The process sits *in* the share for its whole run, so nothing else's
      # unmount (another job's ExecStopPost) can take it away mid-backup.
      assertion = (backupService.serviceConfig.WorkingDirectory or "") == archivePath;
      message = "The backup unit's working directory is not the archive mount point, so another archive job's unmount could take the share away between two of vmbackup's file writes.";
    }
    {
      assertion = !(builtins.elem "multi-user.target" (backupService.wantedBy or [ ]));
      message = "The backup service is wanted by multi-user.target, so every boot and every switch would start a full-store backup. The timer is the only thing that starts it.";
    }
    {
      assertion = (backupTimer.OnCalendar or null) != null && (backupTimer.Persistent or false);
      message = "The backup timer has no OnCalendar schedule with Persistent=true. Without Persistent, a calamansi that was off at backup time skips the week.";
    }

    # Freshness: the check publishes when the newest backup succeeded and the
    # age it is allowed to reach — the two series the stale rule compares.
    {
      assertion =
        lib.hasInfix ''archive_last_success_timestamp_seconds{kind="metrics"}'' archiveMetricsScript
        && lib.hasInfix ''archive_max_age_seconds{kind="metrics"}'' archiveMetricsScript;
      message = "calamansi has no textfile-check-archive-metrics publishing archive_last_success_timestamp_seconds and archive_max_age_seconds for kind=\"metrics\". The stale alert would have nothing to compare.";
    }
    {
      assertion =
        backupService ? serviceConfig.ExecStartPost
        && lib.hasInfix (obsHelper.archiveStampFile "metrics") (
          builtins.readFile backupService.serviceConfig.ExecStartPost
        );
      message = "The backup does not record its success in obs.archiveStampFile \"metrics\", the file the freshness check reads. The stamp would never move and the alert would fire forever.";
    }

    # The rule: one stale rule, generic over kind.
    {
      assertion = builtins.elem "ArchiveOrBackupStale" archiveRuleNames;
      message = "No ArchiveOrBackupStale rule reached calamansi's vmalert rule directory. A skipped backup would raise nothing.";
    }
    {
      assertion = !(lib.hasInfix "kind=" (builtins.readFile archiveRulesFile));
      message = "archive.rules.yaml selects a specific `kind`. The stale rule must be generic so BOX-337's log archive is covered by publishing its series, not by editing the rule.";
    }
    {
      assertion = archiveRuleTestResult == "pass\n";
      message = "vmalert-tool unittest of ArchiveOrBackupStale failed: a stale or never-succeeded archive job must fire, and one within its own max age must not.\n${archiveRuleTestResult}";
    }

    # The BOX-337 seam: a second kind plugs in with the helper alone.
    {
      assertion =
        lib.hasInfix ''archive_last_success_timestamp_seconds{kind="logs"}'' logArchiveScript
        && lib.hasInfix ''archive_max_age_seconds{kind="logs"} 172800'' logArchiveScript
        && lib.hasInfix (obsHelper.archiveStampFile "logs") logArchiveScript;
      message = "obs.archiveFreshnessCheck { kind = \"logs\"; ... } did not render a check publishing kind=\"logs\" series from obs.archiveStampFile \"logs\". BOX-337 cannot plug into the stale alert.";
    }

    # ── BOX-337: the daily redacted log archive ──────────────────────────
    {
      assertion = logExportTestResult == "pass\n";
      message = "The log archive export, run against a scratch VictoriaLogs loaded with planted secrets, failed. Either a planted secret reached the day-file, its context did not survive, or the day-file / idempotency / retention behaviour is wrong:\n${logExportTestResult}";
    }
    {
      assertion =
        logArchiveService != { }
        && builtins.elem archivePath (logArchiveService.unitConfig.RequiresMountsFor or [ ])
        && (logArchiveService.serviceConfig.WorkingDirectory or "") == archivePath
        && (logArchiveEnv.LOG_ARCHIVE_DIR or "") == "${archivePath}/logs";
      message = "calamansi's observability-log-archive does not write <archive>/logs from inside the required archive mount. Without RequiresMountsFor it could write to the local disk; without the WorkingDirectory another archive job's unmount could take the share away mid-run.";
    }
    {
      assertion =
        builtins.elem "victorialogs.service" (logArchiveService.requires or [ ])
        && builtins.elem "victorialogs.service" (logArchiveService.after or [ ])
        && !(builtins.elem "multi-user.target" (logArchiveService.wantedBy or [ ]));
      message = "The log export must require and follow victorialogs.service, and must run only from its timer (not at every boot/switch).";
    }
    {
      assertion = (logArchiveTimer.Persistent or false) && (logArchiveTimer.OnCalendar or null) != null;
      message = "The log export timer has no OnCalendar schedule or is not Persistent. A day missed while calamansi was off would never be caught up at boot.";
    }
    {
      assertion = (logArchiveEnv.LOG_ARCHIVE_RETENTION_DAYS or "") == "1096";
      message = "The log archive does not keep day-files for 3 years (1096 days, a leap day included). BOX-319's retention.";
    }
    {
      assertion = lib.hasInfix (obsHelper.archiveStampFile "logs") logArchivePostScript;
      message = "The log export does not record its success in obs.archiveStampFile \"logs\" after a successful run, so ArchiveOrBackupStale{kind=\"logs\"} would fire forever.";
    }
    {
      assertion = lib.hasInfix ''archive_max_age_seconds{kind="logs"} 172800'' archiveLogsCheckScript;
      message = "calamansi has no textfile-check-archive-logs with a 2-day max age (BOX-320: no success in 2 days). A missed export would never alert.";
    }
    {
      assertion =
        !(archiveOffCfg.systemd.services ? observability-log-archive)
        && !(archiveOffCfg.systemd.timers ? observability-log-archive);
      message = "With my.observabilityArchive off, the log export unit or timer still exists. The archive flag must own every archive job.";
    }
    {
      assertion =
        let
          file = gatheredExportEnv.LOG_ARCHIVE_REDACTIONS or null;
          rendered = if file == null then { } else builtins.fromJSON (builtins.readFile file);
        in
        (rendered.builtin or [ ]) != [ ]
        && (rendered."lumquat-planted-feature" or [ ]) == [ plantedFeaturePattern ];
      message = "The log export's redactions file does not hold both the built-in list and a pattern declared on lumquat (gathered as lumquat-planted-feature). Feature-declared redactions would be silently ignored.";
    }

    # ── BOX-365 (logs-docs) ──────────────────────────────────────────────
    {
      assertion =
        staleComposePlanted == [
          "bifrost-compose.service"
          "openwebui-compose"
        ]
        && staleComposeInnocent == [ ];
      message = "The BOX-365 compose-reference scanner no longer flags a planted `bifrost-compose.service` / `openwebui-compose` (got ${builtins.toJSON staleComposePlanted}), or it flags podman-compose/docker-compose/compose/ (got ${builtins.toJSON staleComposeInnocent}). The scan below is not checking what it claims.";
    }
    {
      assertion =
        builtins.any (lib.hasPrefix "rule:") (builtins.attrNames composeScanSources)
        && builtins.any (lib.hasPrefix "dashboard:") (builtins.attrNames composeScanSources)
        && builtins.any (lib.hasPrefix "runbook:") (builtins.attrNames composeScanSources);
      message = "The BOX-365 compose-reference scan has no rule files, dashboards or runbooks to read, so it passes vacuously.";
    }
    {
      assertion = staleComposeHits == { };
      message = "These still reference a tailscale-sidecar stack's compose unit, which no longer exists under quadlet (BOX-361; see docs/adr/0007): ${builtins.toJSON staleComposeHits}. Point them at the per-container user units (`systemctl --user -M podman@ status <stack>-app`), the pod (`podman pod ps`), or `CONTAINER_NAME` / `_SYSTEMD_USER_UNIT` for logs.";
    }
    {
      # On the observability host the uploader ships to VictoriaLogs over
      # loopback. A switch that restarts VictoriaLogs used to catch the
      # uploader in its failed-and-restarting window and exit 4. Tied to
      # VictoriaLogs, it is stopped cleanly with it and started again only
      # once VictoriaLogs answers (its ExecStartPost waits for /ping).
      assertion =
        let
          upload = hostCfg.systemd.services.systemd-journal-upload;
        in
        builtins.elem "victorialogs.service" (upload.partOf or [ ])
        && builtins.elem "victorialogs.service" (upload.after or [ ])
        && builtins.elem "systemd-journal-upload.service" (
          hostCfg.systemd.services.victorialogs.wants or [ ]
        );
      message = "On calamansi, systemd-journal-upload is not tied to victorialogs.service (needs partOf + after on the uploader and wants on victorialogs). A switch that restarts VictoriaLogs then leaves the uploader failed for a few seconds and fails with exit 4.";
    }
    {
      assertion =
        !(lumquat.systemd.services.systemd-journal-upload ? partOf)
        || lumquat.systemd.services.systemd-journal-upload.partOf == [ ];
      message = "On lumquat, systemd-journal-upload is partOf a unit. It uploads to calamansi, so there is no local VictoriaLogs to follow; the binding belongs to the observability host only.";
    }
    {
      assertion = journalUploadScopedHosts == [ ];
      message = "systemd-journal-upload on ${lib.concatStringsSep ", " journalUploadScopedHosts} runs with --system or --user. Quadlet containers log to the podman user's journal and system units to the system journal; either flag silently stops shipping one of them to VictoriaLogs.";
    }
    {
      assertion =
        lib.sort lib.lessThan journaldStreamFields == [
          "_HOSTNAME"
          "_MACHINE_ID"
          "_SYSTEMD_UNIT"
          "_SYSTEMD_USER_UNIT"
        ];
      message = "VictoriaLogs' -journald.streamFields is ${builtins.toJSON journaldStreamFields}, not upstream's _MACHINE_ID,_HOSTNAME,_SYSTEMD_UNIT plus _SYSTEMD_USER_UNIT. Without the user unit every quadlet container shares the one `user@1001.service` stream; without one of the upstream three, system units' logs collapse together.";
    }
  ]
  ++ box365Dashboards.assertions
  # BOX-365 (stack-alerts)
  #
  # The sidecar stacks' container and end-to-end alerts are generated per stack
  # on lumquat (lib/tailscale-sidecar-stack.nix). What matters on this side is
  # that they reach calamansi's vmalert, and that the probes feeding them are
  # real units on lumquat. The rule *contents* are asserted in
  # lib/tests/quadlet-stack-contract.nix, next to the stacks.
  ++ (
    let
      stackNames = [
        "memory"
        "bifrost"
        "openwebui"
      ];
      groupsIn =
        entry:
        let
          text = builtins.readFile entry.path;
        in
        # Hand-written YAML files are not JSON; only the generated ones parse.
        if lib.hasPrefix "{" text then map (g: g.name) (builtins.fromJSON text).groups else [ ];
      gatheredGroups = lib.concatMap groupsIn (
        builtins.filter (e: lib.hasPrefix "lumquat-" e.name) committedRuleEntries
      );
    in
    lib.concatMap (s: [
      {
        assertion = builtins.elem "quadlet-stack-${s}" gatheredGroups;
        message = "BOX-365: the generated quadlet-stack-${s} rule group does not reach calamansi's vmalert rule directory.";
      }
      {
        assertion =
          lumquat.systemd.services ? "textfile-check-quadlet-stack-probe-${s}"
          && lumquat.systemd.timers ? "textfile-check-quadlet-stack-probe-${s}";
        message = "BOX-365: lumquat has no textfile-check-quadlet-stack-probe-${s} service and timer; QuadletStackUnreachable for ${s} would have no data.";
      }
    ]) stackNames
  )
  # end BOX-365 (stack-alerts)
  ;

  failures = map (a: a.message) (builtins.filter (a: !a.assertion) assertions);

  result = {
    # ── Seam 1 output ──
    # The host's own exporter is still there (a feature does not displace it)
    # and both declared targets arrived, in declaration-independent order.
    jobNames = jobNames;
    # Optional fields survive the trip. `job_name` comes from the attrset key,
    # which is what a Grafana query filters on.
    llamaJob = jobNamed "llama-qwen";
    plainJob = jobNamed "plain";

    # ── Seam 2 output ──
    dashboardFiles = dashboardFiles;
    declaredDashboardKeys = declaredDashboardKeys;
    nodeExporterFullFacts = nodeExporterFullFacts;
    storage2DashboardUid = storage2DashboardJson.uid;
    storage2DashboardTitle = storage2DashboardJson.title;
    # BOX-346: feature dashboards carrying an `alertlist` panel (must be empty
    # while unified alerting is off).
    storage2Job = storage2Job;
    storage2ExporterJob = storage2ExporterJob;

    # ── BOX-346 output ──
    alertlistDashboardFiles = alertlistDashboardFiles;
    unifiedAlertingEnabled = unifiedAlertingEnabled;

    # ── Seam 3 output ──
    localRemoteWrite = cfg.services.vmagent.remoteWrite.url;
    remoteRemoteWrite = remoteCfg.services.vmagent.remoteWrite.url;

    # ── Seam 4 output ──
    lumquatIsAgent = lumquat.my.observabilityAgent;
    lumquatIsNotHost = !lumquat.my.observabilityHost;
    lumquatJobNames = lumquatJobNames;
    lumquatNodeTargets = lumquatNodeJob.static_configs;
    lumquatNodeExporterCollectors = lumquatCollectors;
    lumquatNodeExporterFlags = lumquat.services.prometheus.exporters.node.extraFlags;
    lumquatRemoteWrite = lumquat.services.vmagent.remoteWrite.url;

    # ── Seam 4 (BOX-330) output: journal shipping is part of the agent ──
    journalEnabledOnHost = hostJournal.enable;
    journalEnabledOnRemoteAgent = remoteCfg.services.journald.upload.enable;
    journalUrlOnHost = hostJournal.settings.Upload.URL;
    journalUrlOnRemoteAgent = remoteCfg.services.journald.upload.settings.Upload.URL;

    # ── Seam 5 (BOX-330) output: the log store ──
    victorialogsExecStart = victorialogsExecStart;
    logDatasourceUid = logDatasource.uid;

    # ── Seam 6 output ──
    gpuHostCollectors = gpuCfg.services.prometheus.exporters.node.enabledCollectors;
    nonGpuHostCollectors = cfg.services.prometheus.exporters.node.enabledCollectors;

    # ── Seam 8 output (BOX-329): rules ──
    committedRuleFiles = committedRuleFiles;
    committedRuleDir = committedRuleDir;
    gatheredRuleFiles = gatheredRuleFiles;
    gatheredRuleDir = gatheredRuleDir;
    defaultRuleNames = defaultRuleNames;
    storage2RuleNames = storage2RuleNames;
    snmpAuthIsReferences = {
      inherit (snmpAuth) username password priv_password;
    };
    genericOnlyRuleFiles = genericOnlyRuleFiles;

    # ── Seam 9 output (BOX-329): the delivery path ──
    alertmanagerGroupBy = alertmanagerRoute.group_by;
    alertmanagerGroupWait = alertmanagerRoute.group_wait;
    alertmanagerRepeatInterval = alertmanagerRoute.repeat_interval;
    alertmanagerReceiverNames = map (r: r.name) alertmanagerReceivers;
    watchdogRoute = builtins.head alertmanagerRoute.routes;
    pushoverPriority = pushoverConfig.priority;
    pushoverTokenIsReference = pushoverConfig.token;
    pushoverUserKeyIsReference = pushoverConfig.user_key;

    # ── BOX-331 output: containers and llama.cpp ──
    qwenMetricsPorts = metricsPorts;
    qwenMetricsPortBinds = map bindOf metricsPorts;
    llamaScrapeTargets = builtins.listToAttrs (
      map (n: lib.nameValuePair n lumquatScrapeTargets.${n}) llamaTargetNames
    );
    llamaJobs = llamaJobs;
    podmanExporterUser = podmanExporterUnit.serviceConfig.User;
    podmanExporterExecStart = podmanExporterExecStart;
    podmanExporterEnvironment = podmanExporterEnv;
    podmanJob = podmanJobs;
    llmRulesetTypes = builtins.mapAttrs (_: r: r.type) lumquatRulesets;
    llmAlertNames = llmAlertNames;
    committedLlmRuleFiles = committedLlmRuleFiles;
    lumquatDashboardKeys = builtins.attrNames lumquatDashboards;
    # ── Seam 10 output (BOX-332): textfile checks ──
    textfileDirectory = textfileDir;
    checkServices = checkNames;
    checkTimers = checkTimers;
    demoCheckUser = demoService.serviceConfig.User;
    demoCheckTimerInterval = demoTimer.OnUnitInactiveSec;
    bifrostCheckUser = bifrostService.serviceConfig.User;
    bifrostCheckInterval = bifrostTimer.OnUnitInactiveSec;
    bifrostCheckWritesTo = textfileDir;
    bifrostDashboardUid = bifrostDashboard.uid or null;
    bifrostDashboardPanels = builtins.length (bifrostDashboard.panels or [ ]);
    bifrostRuleFile = bifrostAlertsInGathered;

    # ── BOX-335 output: syslog ──
    syslogVlagentArgs = vlagentArgs;
    syslogFirewallLines = syslogFirewallLines;
    syslogAcceptedSources = syslogAcceptedSources;
    syslogRefusedInterfaces = syslogRefusedInterfaces;
    committedLogRuleFiles = committedLogRuleFiles;
    syslogAlertNames = syslogAlertNames;
    vmalertLogsExecStart = vmalertLogsExecStart;
    # ── BOX-337 ──
    logExportTest = logExportTestResult;
    # ── BOX-365 (logs-docs) output ──
    composeScanSources = builtins.attrNames composeScanSources;
    staleComposeHits = staleComposeHits;
    journaldStreamFields = journaldStreamFields;
    journalUploadExecStart = builtins.mapAttrs (_: journalUploadExecStartOf) journalUploadHosts;

    # ── The gate ──
    # Printed too, so a reader of the JSON sees the result without checking the
    # exit code; the throw below is what actually fails the eval.
    assertions = assertions;
  };
in
if failures == [ ] then
  result
else
  throw ''
    observability contract violated:
      - ${lib.concatStringsSep "\n  - " failures}''
