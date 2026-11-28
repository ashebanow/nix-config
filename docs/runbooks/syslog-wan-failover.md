# UniFi syslog and the WAN failover alert (BOX-335)

The gateway and storage2 send CEF over syslog (UDP 514) to calamansi.
`vlagent` receives it and forwards it to VictoriaLogs; `vmalert-logs` evaluates
`modules/features/observability-syslog.rules.yaml` against VictoriaLogs and
raises `WanFailover` (warning) through the normal Alertmanager route.

## Is anything arriving?

On calamansi:

```sh
sudo tcpdump -ni any udp port 514 -c 5          # packets, and their source address
curl -s localhost:9429/metrics | grep -E 'vl_udp_requests_total|pending_data_bytes'
curl -s localhost:9428/select/logsql/query --data-urlencode 'query=_time:1h remote_ip:=10.40.0.234' | head
curl -s localhost:9428/select/logsql/query --data-urlencode 'query=_time:1h remote_ip:=10.40.0.59' | head
```

The source address tcpdump shows must be in `my.observabilitySyslogSources`;
otherwise the firewall drops the packets and nothing reaches vlagent. Over
Tailscale the port is refused outright (tailscale0 is otherwise trusted), so a
test packet must come from the LAN address or from calamansi itself. In Grafana,
Explore → VictoriaLogs with the same `remote_ip:=…` filters is the per-device view.

## Replaying a failover

Loopback is trusted by the firewall, so a packet sent from calamansi itself
reaches the real receiver:

```sh
python3 -c 'import socket,time; socket.socket(socket.AF_INET,socket.SOCK_DGRAM).sendto(
  (time.strftime("<12>%b %e %H:%M:%S") + " UDM-Pro CEF:0|Ubiquiti|UniFi Network|9.5.21|400|WAN Failover Occurred|5|"
   "UNIFIcategory=Internet UNIFIsubCategory=WAN Failover").encode(), ("127.0.0.1", 514))'
```

Within about two minutes `curl -s localhost:8881/api/v1/alerts` shows
`WanFailover` firing, and a Pushover warning follows. It resolves 15 minutes
after the event.

## Narrowing the rule

The match (`cef.name` or `cef.extension.UNIFIsubCategory` containing
"failover") is a prediction from BOX-314; no real failover had been observed
when it was written. After the first real one, look at its fields:

```sh
curl -s localhost:9428/select/logsql/query \
  --data-urlencode 'query=remote_ip:=10.40.0.1 cef.extension.UNIFIcategory:Internet' -d limit=20
```

and tighten the expression to what the gateway actually sends. Record which
categories storage2 sends in BOX-335 as well.
