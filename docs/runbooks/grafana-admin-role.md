# Runbook: promote an existing Grafana account to org Admin

A one-shot for calamansi's Grafana. Ticketed as BOX-345 (finding F1 in
`docs/grafana-audit-findings.md`).

## Why this exists

Grafana's login is Tailscale Serve's identity header via auth proxy, with
`auto_sign_up = true`. An account is created on its first visit and gets the
role in `users.auto_assign_org_role`. Until BOX-345 nothing set that, so Grafana
used its default, **Viewer**. `disable_initial_admin_creation = true` means
there is no built-in `admin` either, so nobody can promote anyone from the UI.

BOX-345 sets `auto_assign_org_role = "Admin"`, but Grafana applies it only when
it **creates** an account. The operator's account (`ashebanow@gmail.com`,
created 2026-11-27) already exists and stays a Viewer. This runbook changes
that one `org_user` row. The user decided on 2026-11-30 to update the row in
`grafana.db` and **not** delete the user. Deleting the user would also have
removed its stars, preferences and API keys.

### Why it is a runbook and not a declarative oneshot

A boot-time unit that sets this user's role to `Admin` would undo any later
deliberate change. If someone demoted the account on purpose, the next boot
would quietly make it Admin again. The fix is needed once, for one row that
already exists. New accounts get Admin from the setting, so nothing has to be
repeated.

## Preconditions

1. The BOX-345 config (`users.auto_assign_org_role = "Admin"`,
   `users.allow_sign_up = false`) is **deployed to calamansi first**. If
   Grafana's auth-proxy sync ever re-applies the default role on login, that
   default is now Admin rather than Viewer. The promotion cannot be undone on
   the next visit either way.
2. You have a shell on calamansi with sudo.

## Steps (on calamansi)

Grafana must be **stopped** while its database is edited. Every `sqlite3` call
runs **as the `grafana` user**: SQLite creates a `-journal` sidecar (Grafana
runs with `wal=false`) owned by whoever writes the file. A root-owned sidecar would make Grafana fail with
`attempt to write a readonly database` on its next start. Bifrost broke on
lumquat for exactly this reason.

```sh
DB=/var/lib/grafana/data/grafana.db       # services.grafana.settings.database.path
LOGIN=ashebanow@gmail.com
SQLITE=$(nix build --no-link --print-out-paths 'nixpkgs#sqlite^bin')/bin/sqlite3

sudo systemctl stop grafana.service

# Back up first, as grafana, so the copy has the right owner.
sudo -u grafana cp -p "$DB" "$DB.box345.bak"

# Look before changing. Expect exactly one row: org 1, role Viewer.
sudo -u grafana "$SQLITE" "$DB" \
  "SELECT u.id, u.login, ou.org_id, ou.role
     FROM \"user\" u JOIN org_user ou ON ou.user_id = u.id
    WHERE u.login = '$LOGIN';"

# Promote. Idempotent: the WHERE clause matches nothing once the role is Admin,
# so a second run changes 0 rows.
sudo -u grafana "$SQLITE" "$DB" \
  "UPDATE org_user SET role = 'Admin', updated = datetime('now')
    WHERE org_id = 1
      AND role <> 'Admin'
      AND user_id = (SELECT id FROM \"user\" WHERE login = '$LOGIN');
   SELECT changes();"

sudo systemctl start grafana.service
```

**Check:** the `SELECT changes();` prints `1` on the first run and `0` on any
later run. If the first `SELECT` returned no row, stop. The login does not
match, and the `UPDATE` would change nothing.

## Verify

Ask Grafana as that identity, from calamansi's loopback. This is the same
header Serve sends:

```sh
curl -s -H 'Tailscale-User-Login: ashebanow@gmail.com' \
  http://127.0.0.1:3000/api/user/orgs
```

Expect `"role":"Admin"` for org 1. Then confirm that the requests F1 listed
as denied now succeed:

```sh
curl -s -o /dev/null -w '%{http_code}\n' \
  -H 'Tailscale-User-Login: ashebanow@gmail.com' \
  http://127.0.0.1:3000/api/org/users                       # expect 200
```

Load Grafana through Serve in a browser and check the role again after
`sync_ttl` (60 minutes) has passed. A role that switched back would mean the
auth-proxy sync overwrites it, which this runbook assumes it does not.

## Rollback

```sh
sudo systemctl stop grafana.service
sudo -u grafana cp -p "$DB.box345.bak" "$DB"
sudo systemctl start grafana.service
```

When you are satisfied, delete `$DB.box345.bak`. It is a full copy of
Grafana's state.
