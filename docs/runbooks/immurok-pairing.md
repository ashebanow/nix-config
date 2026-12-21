# Runbook: pairing and recovering the immurok fingerprint keys

The parts of the immurok setup that no package can do: which key is which, the
switch finger, binding a second host, the daily rituals, removing a host, and
getting back from a bad slot. Spec: BOX-385. Decisions: BOX-380 (slots and
procedure), BOX-378 (PAM), BOX-383 (Macs).

Not here: installing anything. On yuzu, `my.immurok` installs the client and
runs the daemon (`modules/features/immurok.nix`). On the Macs,
`my.immurokCask` installs the vendor's cask (the app, `imk` and the PAM
module) and declares its `/etc/pam.d/sudo_local` line through nix-darwin
(`modules/features/immurok-cask.nix`). The cask's own scripts still wire
`/etc/pam.d/authorization`. Repeating any of that here would go out of date
within a release.

This was written **before** the keys were paired. Correct it wherever the
hardware disagrees, and record the surprise under "What actually happened" at
the end (BOX-393).

## The two keys

| Key            | Lives                        | Slot 1     | Slot 2            | Switch finger                       |
| -------------- | ---------------------------- | ---------- | ----------------- | ----------------------------------- |
| **G** (garage) | the shared desk              | yuzu       | bergamot          | right middle, in fingerprint slot 5 |
| **M** (mobile) | with miraclemax, at its dock | miraclemax | empty, on purpose | **none**, on purpose                |

**Why G is split this way.** yuzu and bergamot share one monitor, keyboard and
mouse, so one key covers both. yuzu keeps slot 1, the slot it already holds:
slot numbers mean nothing, and moving yuzu would mean clearing its own slot,
which is the operation the firmware handles worst (see "The one-way door").

**Why M has one slot and no switch finger.** A switch finger on a single-host
key moves it into the empty slot. While its active slot is empty, the key
accepts new Bluetooth bonds (`WAIT_FOR_REQ` instead of `NO_PAIRING`). That is
the wrong default for a key left unattended at a dock. Don't add one later
"for symmetry".

### Telling them apart

Neither the case nor the box has a serial number or address. The only way to
identify a key is to connect it and read the result:

1. Wake one key (touch it) with the other key out of range, or switched off.
2. On a host that can see it, run `immurok-cli info` (Linux) or open the app
   (Mac). Write the Bluetooth address and firmware version in the table under
   "Device record".
3. Put a **physical label** on it at once (G or M). This is the one fact that
   can't be recovered later without repeating the whole exercise.

Each slot advertises its own Bluetooth address, so record the address _with
its slot_. Key G has two.

### Device record

Fill this in during BOX-393.

| Key | Slot | Host       | BLE address | Firmware | Auth fingers | Switch finger         |
| --- | ---- | ---------- | ----------- | -------- | ------------ | --------------------- |
| G   | 1    | yuzu       |             |          |              | right middle (slot 5) |
| G   | 2    | bergamot   |             | (same)   | (same)       | (same)                |
| M   | 1    | miraclemax |             |          |              | none                  |

Firmware, the Mac app (1.6.x) and the Linux client (0.9.x) have separate
version numbers. Dual-host needs firmware 1.7.0 or later. A Mac app version
below 1.7 does **not** mean the feature is missing.

## Enrolment order: an auth finger first, the switch finger last

Enrol **an authentication finger before the switch finger.** Once a key has
any fingerprint, every further enrolment (and every delete) has to be approved
by touching an enrolled finger. The switch finger can't approve anything: a
slot-5 match always switches hosts, even while the key is waiting for an
approval. So a key whose only fingerprint is the switch finger is stuck. It
can't enrol another finger and can't delete the switch finger (`0xfe`, or the
key switches and the command times out). Only a factory reset gets it out.
Found the hard way on key G, 2026-12-19.

The cost: from the first auth finger on, the one-way door below can be
entered. A key with no fingerprints is the only state in which every recovery
path works, and that state now ends at step 2. **Don't unpair yuzu until
bergamot is bound as well.**

The switch finger is still the only way to move a key between hosts. Without
it, key G stays on whichever host it is serving, and bergamot can never be
bound.

Fingerprint slots: **0–4 authenticate; 5 only switches hosts.** The firmware
never accepts slot 5 for authentication, and an auth finger never switches.
So an ordinary touch can't move the key by accident, and the switch finger
can't satisfy a password prompt.

Fingers: **right middle = switch** (slot 5, key G only). **Right index =
authentication** (slot 0), with **left index** as a backup (slot 1), on both
keys.

Fingerprints are stored on the key, not per host slot: a factory reset wipes
"all fingerprints, all keys, both host slots" as separate things. So each
finger is enrolled **once** and works on whichever host the key is switched
to. Don't enrol the same finger again for the second host; it would only use
up an auth slot.

## Walk-through: setting up key G

Each step names the machine you're at. The procedure crosses machines, because
a host can only bind itself to a key from that host.

**On yuzu — 1. Daemon up, key visible.** With `my.immurok = true` switched in:

```sh
systemctl status immurok-daemon      # active (running)
immurok-cli status                   # connection, pairing, battery, firmware
immurok-cli slot status              # which host slots are taken, which is active
```

If `status` says _not paired_, pair now with `immurok-cli pair` and press the
key's button when asked. **The button is on the bottom of the key, not the
fingerprint sensor on top.** Press it briefly: holding it for 3 seconds is a
factory reset. yuzu's old daemon pairing data (`/var/lib/immurok`)
did not survive. A BlueZ bond alone isn't the daemon's pairing, so expect to
do this once. Pairing into a key with no fingerprints is always allowed.

**On yuzu — 2. Enrol the fingers: auth first, switch last.**

```sh
immurok-cli fp enroll 0              # right index (the everyday finger); no approval needed on an empty key
immurok-cli fp enroll 1              # left index (backup); approve with the right index
immurok-cli fp enroll 5              # right middle = switch; approve with an index finger
immurok-cli fp list                  # slots 0, 1 and 5; slot 5 marked as the switch
immurok-cli fp verify                # touch an index finger: should match
immurok-cli settings                 # sudo and polkit unlock: on (the defaults)
```

When it says "Verify with an enrolled finger to authorize enrollment", touch an
**index** finger. The right middle finger would switch the key instead. Vary
the angle and the part of the finger across the enrolment touches (tip, both
sides). A wide enrolment matches more reliably.

`immurok-cli set sudo` / `set polkit` turn the **daemon's** willingness to
answer each service on and off. That is separate from the PAM rule. Both must
be on for a finger to work.

The one-way door is open from here on: **don't unpair yuzu** until bergamot is
bound too.

(The TUI does the same: `immurok-cli tui`, `H`, then `s`. **`R` sits in the
same menu and is factory reset.** See "The busy menu".)

**At the key — 3. Prove it switches.** Touch the right middle finger until
the light flashes green, then take your hand away. The key restarts on its
other slot. Each slot has its own Bluetooth address and the key is visible to
one host at a time, so **while it is on slot 2, yuzu can't reach it at all**:
`immurok-cli status` says Disconnected and `slot status` says
`NOT_CONNECTED`. Judge by the light:

| Light | Meaning |
| --- | --- |
| blinking white | on slot 2, "waiting to connect as Computer 2" (manual) |
| dark, right after switching to slot 1 | restarting; waiting for yuzu to connect (~8s) |
| solid blue, then off | connected to yuzu; off is just idle |

Touch it again to come back to yuzu, then **wait without touching** until it
shows solid blue, or `immurok-cli status` says Connected. The dark wait looks
like a failed switch, and a second touch while it's dark sends the key straight
back to slot 2. The key never changes slot without a matched switch finger.
A touch of an index finger never switches.

_BOX-389 ends here: key G has two auth fingers and a switch finger. Key M has
no switch finger. Check M explicitly; adding one there will be tempting later._

**On yuzu — 4.** (Merged into step 2: auth fingers are enrolled before the
switch finger.)

**On yuzu — 5. Let a finger satisfy sudo.** Set `my.immurokPam = true` in
`hosts/yuzu/configuration.nix` and switch. **Keep a root shell or an SSH
session open while you do it.** If sudo breaks, that session runs
`nixos-rebuild switch --rollback`. Login is never affected. Then check:

| Check                                              | Expect                                                                                           |
| -------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| `sudo -k; sudo true`, touch the right index        | succeeds without a password                                                                      |
| `sudo -k; sudo true`, press any key at the prompt  | the password prompt appears                                                                      |
| `sudo -k; sudo true` with key G switched to slot 2 | a short wait, then the password prompt                                                           |
| `sudo -k; sudo true` over ssh or in a Rex terminal | the password prompt at once; no finger is asked for                                              |
| a polkit dialog (e.g. `pkexec true`), touch        | succeeds                                                                                         |
| the same dialog, key away                          | the password works                                                                               |
| the same dialog, key in range, don't touch         | the password is accepted after ~10s (polkit-1's `timeout=10`; a dialog has no keypress escape). The field shows at once, but a typed password waits for the window to end |

**On bergamot — 6. Install.** `my.immurokCask` is already on, so a
`just switch` installs it. Open the immurok app.

**At the key — 7. Move it to the empty slot.** Touch the right middle finger.
The key blinks white, advertising bergamot's slot, and yuzu can no longer see
it.

**On bergamot — 8. Bind.** Start pairing in the app. Binding a second host
takes two physical steps, in this order: **touch a registered auth finger**
(the right index), **then briefly press the button on the bottom of the
key.** Someone who finds the key can't
bind it to their own computer without both.

**On bergamot — 9. Verify.** `sudo -k; sudo true`, then touch: succeeds.
Remove the key from range: the password works.

**On yuzu — 10. Confirm the other host is silent.** With key G on bergamot,
`sudo` on yuzu must **not** be satisfied by a touch; it falls through to the
password. Confirm this rather than assuming it.

**At the key — 11. Switch back to yuzu.** Touch the right middle finger, then
leave it alone: yuzu reconnects in about 8 seconds (dark, then solid blue). **Leave the key on yuzu**, the desk machine, by default.

## Walk-through: key M on miraclemax

At the dock, with the cask installed: open the app, pair, press the button
when asked. Then enrol right index (slot 0) and left index (slot 1) **from
miraclemax**. No switch finger, no second slot. Verify: `sudo` succeeds after
a touch. With the key away, `sudo` shows the password prompt exactly as
before.

## The rituals

**At the desk (yuzu ⇄ bergamot)**, three actions:

1. switch the KVM (keyboard and mouse)
2. toggle the monitor input (yuzu is on DisplayPort, bergamot on HDMI)
3. touch the right middle finger on key G once, then don't touch it again

The key needs a few seconds to reach the other host (about 8 to reach yuzu,
with the light dark meanwhile). A second touch in that window switches it
straight back. Step 3 is the only new one. It slots into a ritual that already has two
steps, which is why the extra touch is acceptable. The key's resting state is
yuzu. If it's left on bergamot, nothing breaks: yuzu just asks for passwords
until it's switched back.

**At the dock (miraclemax)**, nothing to do. Key M answers when miraclemax is
in range and is ignored when it isn't. The Mac's PAM line falls through to
the password, so travelling never means reconfiguring anything.

## Removing a host

Clearing a host's slot gives that slot a **new Bluetooth address**, so the
removed host never sees the key again. The other slot is untouched: same
address, same keys, no re-pairing.

- **Clear your own slot** (from the host in that slot): no fingerprint needed.
  The key restarts.
- **Clear the other slot** (that host is lost or away): `immurok-cli tui`,
  `H`, then `1` or `2`. This is fingerprint-gated. **Not tested by upstream on
  hardware.** See "Recovery".

Order of operations: **never unpair the last bound slot while fingerprints are
enrolled.** That's the one-way door. Clearing one of two bound slots is safe:
the other slot stays bound.

### The one-way door

If a key has only one slot bound **and** fingerprints enrolled, unpairing that
slot leaves a key that:

- can't be paired again (`PAIR_INIT` → `SEC_ERR_NEEDS_RESET`);
- can't be factory reset or have fingerprints deleted (both →
  `SEC_ERR_NOT_PAIRED`, because unpaired keys only accept six commands).

The only way out is the **3-second button hold**, which erases every SSH, OTP
and API key on the device. To avoid it: **delete every fingerprint first
(`immurok-cli fp delete <n>`), then unpair.** With no fingerprints, pairing is
allowed again.

This applies to key M whenever it is unpaired, and to key G if it ever goes
back to one host.

## Recovery

| Situation                                      | Way back                                                                                                                                                                                   |
| ---------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| bergamot lost or wiped                         | from yuzu, clear slot 2 (`H`, `2`, touch a finger). **Untested upstream** (compile-checked only). If it fails, use the button hold below.                                                  |
| yuzu's slot broken                             | clear it from bergamot (bergamot's slot stays bound, so fingerprints can stay). Re-pair yuzu. Only if yuzu's is the **last** bound slot, delete the fingerprints first (the one-way door). |
| key stuck on a slot whose host you can't reach | touch the switch finger. That's what it's for.                                                                                                                                             |
| only the switch finger enrolled (can't enrol or delete) | button hold (below), re-pair yuzu, then enrol from step 2 in order. |
| no switch finger, key on an unreachable slot   | button hold (below).                                                                                                                                                                       |
| all else                                       | **hold the key's button 3 seconds.** Erases both slots, every fingerprint and all SSH/OTP/API keys (seen on key G, 2026-12-19: slot 5 re-enrolled without approval afterwards). Re-pair each host. There is no wired recovery: USB-C only charges.                    |
| sudo broken on yuzu after a switch             | from the root shell or SSH session you kept open, `nixos-rebuild switch --rollback`. Login is never affected, because `login`, `gdm-password` and the shell's lock stack are untouched.    |

## The busy menu

In the TUI's Hosts menu (`H`), **`s` (enrol switch finger) and `R` (factory
reset) are one keypress apart**, and `R` confirms with a single `y/n`. Factory
reset wipes every fingerprint, both host pairings and every key on the device.
It's fingerprint-gated when fingerprints exist, which is the only thing
between a slip and a full re-setup. Prefer the plain commands
(`immurok-cli fp enroll 5`) to the menu.

Two more upstream features to leave alone on NixOS:

- `immurok-cli pam ...` and the TUI's PAM toggles edit `/etc/pam.d` directly.
  Here those files are generated from the config. Use `my.immurokPam` instead.
- `immurok-cli factory-reset` and `imk`'s deprecated `PAIR:RESET` path are the
  real erase.

## Macs: removing the app

Remove it **only** by setting `my.immurokCask = false` in the host's
`capabilities.nix` and switching. That one switch drops the `sudo_local`
line first, then Homebrew cleanup uninstalls the cask, whose uninstall script
removes the `authorization` line. **Not** `brew uninstall` by hand: the next
switch would put the `sudo_local` line back and reinstall the cask. And not
by dragging the app to the Bin or deleting
`/usr/local/lib/pam/pam_immurok.so`: that leaves `sudo_local` and
`authorization` pointing at a missing module, PAM fails to start the whole
service, and **sudo and the admin dialog both stop working.**

`sudo_local` is a regular file on the Macs, rewritten from the declared text
on every switch (`modules/infra/darwin-sudo-local.nix`). Rolling back to a
generation from before that change needs the file moved aside first;
`just rollback` does it.

Open question for BOX-394: can the Mac app's Hosts panel remove and re-add a
host, or only switch? Record the answer here. yuzu's TUI can do both, so it
is the place to manage slots either way.

## Untouched, on purpose

On yuzu only `sudo` and `polkit-1` take a finger. The graphical unlock
(`gdm-password`), the shell's lock screen (`dankshell`) and console `login`
don't. That's deliberate, not an oversight: see
`modules/features/immurok.nix`. `lib/tests/pam-contract.nix` fails if that
changes.

## What actually happened

(BOX-393: record here where the real procedure differed from the above.)
