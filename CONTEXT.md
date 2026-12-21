# nix-config

Glossary for the NixOS/dendritic configuration of ashebanow's machines. It is a
glossary only: the vocabulary this config uses, and the words it deliberately
does not.

## Configuration model

**capability flag**:
A `my.<name>` boolean declared in `lib/my-options-module.nix` and set by a host;
a feature module activates its config only when its flag is true.
_Avoid_: feature toggle, enable option.

**feature module**:
A self-registering file under `modules/features/` that contributes config to
`my.modules.nixos` or `my.modules.home-manager` and is guarded by a capability
flag.
_Avoid_: service module, plugin.

**NixOS scope**, **Home Manager scope**:
The two module-system instances that evaluate a host — NixOS modules and Home
Manager modules. They do not share `config.my`: a value that only NixOS modules
read may be set in the host config, but a value a Home Manager module reads must
be set somewhere both scopes import.
_Avoid_: system scope, user scope.

## Desktop

**session**:
One selectable entry at the login screen that starts a graphical session, named
by its compositor or desktop environment (`niri`, `umbriel`, `gnome`).
_Avoid_: desktop, DE, WM.

**default session**:
The session the display manager starts when nobody chooses one
(`my.desktopDefaultSession`).
_Avoid_: primary session, main desktop.

**desktop environment**:
A complete environment that brings its own shell, settings daemon and
applications — GNOME on these hosts.
_Avoid_: desktop.

**compositor**:
A Wayland compositor: windows, inputs and outputs, with no shell or status bar
of its own — niri and umbriel on these hosts.
_Avoid_: window manager, WM.

**shell**:
The layer drawn on top of a compositor — bar, launcher, notifications,
clipboard, lock screen, OSD. The niri session's is selected by `my.desktopShell`
(`"dank"`, or `null` for a bare compositor); the umbriel session's is always
Noctalia. Exactly one runs per session, because they all claim the same D-Bus
names. Each shell
has its own module under `modules/features/`, and that module — not the
compositor's — installs the optional dependencies its features call out to.
_Avoid_: desktop, bar, DE.

**display manager**:
The program that presents the login screen and launches the chosen session —
GDM here; its login UI is a greeter, and DankGreeter would be a greetd-based
alternative to GDM itself, not an addition to it.
_Avoid_: greeter, login manager.

## Observability

**observability host**:
The one machine that stores, queries, alerts on and displays every server's
logs and metrics — calamansi.
_Avoid_: monitoring server, log server.

**observability agent**:
The set of collector processes on a machine that gathers its logs and metrics
and ships them to the observability host. There is one per machine, shared by
every service on it; a service never brings its own.
_Avoid_: exporter (an agent runs several), sidecar.

**source**:
Anything that emits logs or metrics for an observability agent to collect — the
host itself, a container, a scrape endpoint, a periodic check.
_Avoid_: target (a scrape target is one kind of source), input.

**archive**:
Long-term storage of older logs and summary data, kept off the observability
host and not queried live — storage2.
_Avoid_: backup.

**monitoring**:
Not used for this stack. It named the Cockpit capability until BOX-325
renamed that flag to `my.cockpit`; it is not used for Cockpit either. Say
observability for logs, metrics, alerting and dashboards.
