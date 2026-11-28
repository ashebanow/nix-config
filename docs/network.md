# Home network addresses

The LAN addresses these hosts and devices actually use, so nobody has to infer
them from git history again. Three BOX-311 observability tickets independently
concluded that "lumquat's address appears nowhere in this repo" and each guessed
at one; the guesses were wrong, and wrong in a way that fails closed (a firewall
rule for the wrong subnet silently matches nothing).

Keep this file current. It is the source of truth for anything that writes an
address into a firewall rule or a remote-write URL.

## Two subnets, not one

The house runs two `/24`s, which is the thing that misled those tickets: git
history only ever mentions `10.40.60.0/24`, so it looks like the whole LAN.

**`10.40.0.0/24`** — the servers and storage side:

| Host | Address | Notes |
| --- | --- | --- |
| lumquat | `10.40.0.87` | the AI server; observability **agent**, remote-writes to calamansi |
| storage2 | `10.40.0.59` | UniFi UNAS Pro; SMB `smb://10.40.0.59`; SNMPv3 + CEF syslog source; archive |
| unifi (`unifi.cattivi.com`) | `10.40.0.234` | Cloud Key Gen2 Plus running UniFi Network; sends the site's CEF syslog (BOX-335) |
| miraclemax (secondary) | `10.40.0.240` | macOS workstation; also on `.60` |

**`10.40.60.0/24`** — the workstation and device side:

| Host | Address | Notes |
| --- | --- | --- |
| gateway | `10.40.60.1` | UniFi gateway; also `10.40.0.1` on the server side (see below) |
| bergamot | `10.40.60.74` | macOS workstation |
| miracle_max | `10.40.60.97` | macOS workstation |
| printer | `10.40.60.111` | IPP Everywhere (`hosts/yuzu/configuration.nix`) |

**calamansi** — the observability host, on the server side at **`10.40.0.61`**.

DHCP-assigned and therefore provisional: BOX-324 will pin it in the UniFi
console. Its durable identity is the tailnet name `calamansi`, which is what
code should prefer once Tailscale is up; the LAN address exists because the
first install has no tailnet to join.

## Why the subnets are routed, not bridged

The observability design has hosts talking directly over the LAN with
per-source firewall rules rather than trusting a subnet, so a rule names a
`/32` for one machine wherever that is practical. That is also why a wrong
subnet is a silent failure rather than an obvious one: `iptables -s` against an
address the packet never had simply does not match, and the symptom is "the
ingest port is unreachable" rather than "the rule is wrong".

## Addresses this repo writes into config

| Appears in | Value | Set by |
| --- | --- | --- |
| `hosts/calamansi/configuration.nix` → `my.observabilityHostAllowedSources` | `10.40.0.87` | this file |
| `hosts/lumquat/configuration.nix` → `my.observabilityHostAddress` | `10.40.0.61` | this file (BOX-324) |
| `hosts/calamansi/configuration.nix` → `my.observabilitySyslogSources` | `10.40.0.234`, `10.40.0.59` | this file (BOX-335) |

## UniFi's syslog comes from the Cloud Key, not the gateway

UniFi Network's SIEM/CEF export — gateway events such as WAN failover and
firewall blocks included — is sent by the Cloud Key that runs the Network app
(`10.40.0.234`), not by the gateway (`10.40.60.1` / `10.40.0.1`). Verified with
`tcpdump -ni any udp port 514` on calamansi on 2026-11-28: every UniFi event
arrived from `.234` with `Cattivi-CK2Plus` as the syslog host. So `remote_ip`
identifies the sender, and the device an event is about is in its CEF fields
(`UNIFIhost`, `UNIFIconnectedToDeviceName`, …). A rule naming the gateway would
match nothing.

The syslog devices are deliberately not in `my.observabilityHostAllowedSources`:
that list opens the TCP ingest ports, and the devices get UDP 514 only.
