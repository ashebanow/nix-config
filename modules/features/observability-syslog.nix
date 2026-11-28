# Network-device syslog — CEF events from the UniFi gateway and storage2 into
# VictoriaLogs, and the WAN failover alert (BOX-335).
#
# ## What sends what
#
#   gateway   UniFi Network's "SIEM Server" export. The Network app's events:
#             admin activity, devices, IPS, firewall, WAN failover, VPN.
#   storage2  UniFi OS's own SIEM export (UNAS Pro). UniFi OS events only —
#             system, updates, admins, backups, users. Nothing about storage,
#             SMART, capacity or pools (BOX-314); those stay with UniFi's own
#             notifications, as `storage2.nix` says from the SNMP side.
#
# Which categories storage2 really sends was untested when this was written
# (BOX-314); the device was not yet pointed here (BOX-333). Record the real
# list in BOX-335 once events arrive.
#
# ## Why `vlagent` receives, rather than VictoriaLogs itself
#
#   device --UDP 514--> vlagent --HTTP /insert/native--> victorialogs
#
# 1. **VictoriaLogs cannot bind :514 as packaged.** nixpkgs runs it with
#    `PrivateUsers = true`, so it cannot hold `CAP_NET_BIND_SERVICE` over the
#    host's ports; ambient capabilities do not survive into the private user
#    namespace. The alternative is `PrivateUsers = mkForce false` on the
#    service that parses untrusted network input. `services.vlagent` uses
#    `DynamicUser` without `PrivateUsers`, so one capability grant suffices.
# 2. **vlagent buffers.** UDP syslog has no acknowledgement and the devices do
#    not retry, so anything sent while VictoriaLogs restarts is gone. vlagent
#    queues to disk (`-remoteWrite.tmpDataPath`) and drains when the store is
#    back. A WAN failover is the event most likely to coincide with a
#    disturbance, so this is the one feature that cannot shrug that off.
#
# Both are the same VictoriaLogs source and version (1.53.0), so parsing is
# identical either way.
#
# ## CEF parsing and "searchable by device"
#
# There is no parser here on purpose: VictoriaLogs' syslog ingest parses a CEF
# message into `cef.version`, `cef.device_vendor`, `cef.device_product`,
# `cef.device_event_class_id`, `cef.name`, `cef.severity` and
# `cef.extension.<key>` (checked against the shipped binary, not only the
# docs). `-syslog.useRemoteIP.udp` adds `remote_ip`, which is the reliable
# per-device field — a syslog `hostname` is whatever each device chooses to
# put there. So, in VictoriaLogs or Grafana Explore:
#
#   remote_ip:=10.40.0.1     the gateway
#   remote_ip:=10.40.0.59    storage2
{ ... }:
{
  my.modules.nixos.observability-syslog =
    {
      lib,
      config,
      ...
    }:
    let
      # Fixed by BOX-311 and by what both devices default to. Not an option:
      # the listener and the firewall rule below both read this one binding,
      # so they cannot disagree.
      syslogPort = 514;

      # vlagent's own HTTP listener (`/metrics`), loopback only. Upstream's
      # default number.
      vlagentHttpPort = 9429;
    in
    {
      config = lib.mkIf config.my.observabilitySyslog {
        # Each of these is a configuration that would build, start and then
        # quietly receive nothing.
        assertions = [
          {
            assertion = config.my.observabilityHost;
            message = "my.observabilitySyslog is set on a host that is not the observability host. The receiver forwards to VictoriaLogs and the WAN failover rule runs in vmalert, both of which exist only there.";
          }
          {
            assertion = config.my.observabilitySyslogSources != [ ];
            message = "my.observabilitySyslog is enabled but my.observabilitySyslogSources is empty, so the firewall admits no device. List the gateway and storage2 addresses (docs/network.md).";
          }
          {
            assertion = lib.all (s: !lib.hasInfix "/" s) config.my.observabilitySyslogSources;
            message = "A my.observabilitySyslogSources entry is a CIDR. Each entry must be one device's address: the rule admits the gateway and storage2, not their subnets.";
          }
        ];

        # ── The firewall: one accept per device ─────────────────────────
        #
        # `extraCommands`, not `allowedUDPPorts`, which would open the port to
        # every source. Same chain and `-w` as the ingest rules in
        # observability-host.nix. UDP only: neither device is configured for
        # TCP, and a TCP rule would open a port nothing listens on.
        #
        # Those accepts are appended, so they come after NixOS' blanket accept
        # for each trusted interface. `tailscale0` is one (access.nix), which
        # would let every tailnet node send syslog. So the port is refused on
        # every trusted interface first, *inserted* at the head of the chain,
        # for IPv4 and IPv6 alike. Derived from `trustedInterfaces` rather than
        # naming tailscale0, so an interface trusted later is covered too.
        # Loopback stays open: the runbook replays an event to 127.0.0.1:514.
        networking.firewall.extraCommands = lib.mkAfter (
          lib.concatLines (
            map (
              iface:
              "ip46tables -w -I nixos-fw -i ${iface} -p udp --dport ${toString syslogPort} -j nixos-fw-refuse"
            ) (lib.remove "lo" config.networking.firewall.trustedInterfaces)
            ++ map (
              source:
              "iptables -w -A nixos-fw -p udp -s ${source} --dport ${toString syslogPort} -j nixos-fw-accept"
            ) config.my.observabilitySyslogSources
          )
        );

        # ── The receiver ────────────────────────────────────────────────
        #
        # nixpkgs' module (ADR 0006). It renders `-remoteWrite.url` and a
        # `-remoteWrite.tmpDataPath` under its CacheDirectory, i.e. on the same
        # SSD as the stores rather than in RAM.
        services.vlagent = {
          enable = true;
          remoteWrite.url = "http://127.0.0.1:${toString config.my.observabilityLogsPort}/insert/native";
          # The disk buffer is unbounded upstream; a long VictoriaLogs outage
          # would then fill the disk both stores share. Oldest events are
          # dropped first once the cap is reached. Two devices send a few MB a
          # month, so 1 GB is far more backlog than any outage worth surviving.
          remoteWrite.maxDiskUsagePerUrl = "1GB";
          extraArgs = [
            # Every interface: the devices are on the LAN. The firewall rule
            # below is what restricts who may reach it.
            "-syslog.listenAddr.udp=:${toString syslogPort}"
            # Record the sender's address as `remote_ip`: the per-device field.
            "-syslog.useRemoteIP.udp"
            # Use receive time as `_time`. UniFi Network switched its CEF
            # header to zone-less *local* time at 9.4.17 (BOX-314); parsed any
            # other way, events land hours away from the window WanFailover
            # queries and it never fires. The device's stamp is kept as a field.
            "-syslog.useLocalTimestamp.udp"
            # Loopback: /metrics and vlagent's own ingest API are nobody else's
            # business. Not `openFirewall`, which would open TCP 9429 to the LAN.
            "-httpListenAddr=127.0.0.1:${toString vlagentHttpPort}"
          ];
        };

        # `DynamicUser` has an empty capability set, so a non-root process
        # cannot bind below 1024. Grant exactly that one capability and bound
        # the set to it.
        systemd.services.vlagent = {
          after = [ "victorialogs.service" ];
          serviceConfig = {
            AmbientCapabilities = [ "CAP_NET_BIND_SERVICE" ];
            CapabilityBoundingSet = [ "CAP_NET_BIND_SERVICE" ];
          };
        };

        # Until now "are the devices delivering anything?" had no answer but an
        # absent log line. vlagent's `/metrics` has the UDP receive counters and
        # the disk buffer's depth (a VictoriaLogs outage accumulating events).
        my.observability.scrapeTargets.vlagent = {
          address = "127.0.0.1:${toString vlagentHttpPort}";
        };

        # ── The WAN failover alert ──────────────────────────────────────
        #
        # `type = "logs"`: the observability host loads it into the vmalert
        # instance that queries VictoriaLogs (see observability-host.nix).
        my.observability.rules.syslog = {
          files = [ ./observability-syslog.rules.yaml ];
          type = "logs";
        };
      };
    };
}
