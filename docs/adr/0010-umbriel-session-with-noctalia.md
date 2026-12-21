# Umbriel as its own session, with Noctalia as its shell

Status: accepted (2026-12-20); amends ADR 0004

Noctalia was reachable only by setting `my.desktopShell = "noctalia"`, which
swapped Dux Shell out of the niri session at the next rebuild. Noctalia now ships
its own compositor, Umbriel, and yuzu moves the pairing there.

We decided:

- **`umbriel` is a session, beside `niri` and `gnome`.** Choosing Dux or Noctalia
  is now a choice at the login screen instead of a rebuild. niri with Dux Shell
  stays the default session.
- **Noctalia belongs to the umbriel session and is no longer a `my.desktopShell`
  value.** That option keeps its meaning for niri. The rule behind it — one shell
  per session, since they claim the same D-Bus names — still holds: Dux Shell is
  bound to `niri.service`, and Noctalia is started by Umbriel's own autostart.
- **Both run on upstream defaults.** Umbriel's packaged config is included by
  store path, with only the autostart, the monitor and the terminal keybind
  (ghostty; upstream's kitty is not installed) set here. Noctalia gets no
  declared settings, so its Settings window owns them. The old niri fragment and
  the Catppuccin theme setting are deleted, not ported.
- **The flakes, not nixpkgs**, on their `cachix` branches without a nixpkgs
  `follows`, and with `noctalia.cachix.org` added to our substituters. The
  noctalia input already relied on that cache, but it had never been enabled.

## Consequences

- We trust noctalia-dev's CI signing key for what runs in the desktop session.
- `flake.lock` gains another nixpkgs. Suspect a Mesa mismatch with
  `/run/opengl-driver` first if Umbriel fails at GPU init after an update.
- `~/.config/umbriel/config.toml` is a read-only store symlink. Changes go
  through `modules/features/umbriel.nix`.
- GUI settings from the October Noctalia trial live in
  `~/.local/state/noctalia` and override defaults until that directory is removed.
