# Issue tracker: Linear

Issues, specs, and tickets for this repo live in **Linear**, not GitHub.

- **Team**: Boxbow, key `BOX` (issue IDs look like `BOX-130`)
- **Project**: [Nix-Config](https://linear.app/boxbow/project/nix-config-3a7db48354b6)
- **Access**: the `linear` CLI ([schpet/linear-cli](https://github.com/schpet/linear-cli)) on
  PATH. `linear skill show` prints the installed version's own guide (the `linear-cli` skill
  just points there); read it when a recipe below is not enough. The recipes here are the ones this repo's
  skills need, verified against this workspace.

GitHub is used only for code (PRs against `ashebanow/nix-config`). GitHub Issues are **not** a tracked
surface here; do not create or triage them.

## Auth

`linear auth whoami` must print `Workspace: Boxbow`. It authenticates from `LINEAR_API_KEY`;
there is no login step and no OAuth.

- **Darwin workstations**: the key is exported by `~/.config/shell/secrets.sh` (BWS cache,
  8 h). If `whoami` fails, open a fresh shell; if it still fails, `bws` or the keychain token
  is the problem, not Linear.
- **lumquat** (headless): the `linear` wrapper reads `/run/secrets/linear-api-key`, written at
  boot by `host-secrets-populate.service`. If `whoami` fails, check
  `systemctl status host-secrets-populate` and that the file is `0400 podman`. `linear auth
login` is the wrong fix there — it needs a keyring the host does not have.

## Conventions

**Name the project on every write and every list.** `~/.config/linear/linear.toml` sets only
the team; the CLI has no project default. Pass `--project Nix-Config` to `issue create` and
`issue query`, and pass `--team BOX` to `issue query` (it warns otherwise).

Design decisions are recorded in the ticket body — treat the body as the spec. Markdown goes
through `--description-file` / `--body-file`, never inline `-d`/`-b`, so nothing is
shell-mangled.

| Operation        | Command                                                                                                                                                                                                                                           |
| ---------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Fetch a ticket   | `linear issue view BOX-<n> --json` (fields: `description`, `state.name`, `labels[].name`, `parent`, `children[]`, `assignee`)                                                                                                                       |
| Read its history | `linear issue comment list BOX-<n> --json` (an array, newest first: `body`, `user`, `createdAt`)                                                                                                                                                   |
| List tickets     | `linear issue query --team BOX --project Nix-Config --state unstarted --state started --json --limit all` — `--state` takes state **types** (`triage`, `backlog`, `unstarted`, `started`, `completed`, `canceled`), never names; repeat it to union |
| Create a ticket  | `linear issue create --no-input --project Nix-Config --title "…" --description-file body.md` (`--label <name>` repeatable; `--parent BOX-<n>` for a sub-issue; `--state Todo`)                                                                      |
| Comment          | `linear issue comment add BOX-<n> --body-file note.md`                                                                                                                                                                                            |
| Labels           | `linear issue update BOX-<n> --add-label "Ready For Agent"` / `--remove-label …` (by name; `--label` _replaces_ the whole set). Inventory: `linear label list`                                                                                    |
| Priority         | `linear issue update BOX-<n> --priority <1-4>` (1 urgent … 4 low). Triage always sets one — see `docs/agents/triage-labels.md`                                                                                                                       |
| Change state     | `linear issue update BOX-<n> --state "In Progress"` (by name; `linear team states` lists them)                                                                                                                                                    |
| Close            | `linear issue update BOX-<n> --state Done` — or `Canceled` / `"Won't Fix"` / `"Can't Reproduce"` / `Duplicate`, with a comment saying why                                                                                                         |
| Claim / assign   | `linear issue update BOX-<n> --assignee self` (`--unassign` to release)                                                                                                                                                                           |
| Block            | `linear issue relation add BOX-<a> blocked-by BOX-<b>` (also `blocks`, `related`, `duplicate`); `linear issue relation list BOX-<a>` to inspect                                                                                                   |
| Anything else    | `linear api` with a heredoc GraphQL query (`linear schema` for the types)                                                                                                                                                                         |

**`--json` is arrays all the way down (3.0.0+).** Every `--json` list is a plain JSON array —
no `{ nodes, pageInfo }` wrapper, no `totalCount` — and every nested connection inside a
viewed entity is a plain array too, so `issue view --json` gives `labels[]`, `children[]`,
`comments[]`, not `.nodes[]`. JQ accordingly: `.[]` for a list, `.labels[].name` inside an
issue. The one exception is `linear api`, which returns Linear's raw GraphQL response and
keeps the `{ nodes }` shape you wrote in the query — the wayfinder frontier query below still
uses it.

**`--limit` never takes `0`.** It is a positive number or `all`; `0` is a usage error
(exit 2). Lists that are not explicitly limited default to 50 (`issue query`,
`document list`), so pass `--limit all` when you mean "everything".

**Non-interactive is `--no-input`.** `--no-interactive` was removed in 3.0.0. It still
happens to parse because the argument parser accepts an unambiguous prefix, but that is an
accident of abbreviation that any future flag could take away — write `--no-input`.

**Labels and states.** The workspace labels are `Ready For Agent`, `Deferred`, `Feature`,
`Bug`, `Improvement`, plus the team's `wayfinder:*`. Triage roles map through
`docs/agents/triage-labels.md` — four of the five have no label because Boxbow models triage
in workflow **states**: `Backlog`, `Icebox`, `Todo`, `In Progress`, `In Review`, `Ready to
Merge`, `Done`, `Canceled`, `Won't Fix`, `Can't Reproduce`, `Duplicate`. Prefer a state where
one matches; use labels only for roles with no matching state.

**Priorities.** Triage also assigns a Linear priority (`--priority 1-4`). The levels and when
to use each are defined in `docs/agents/triage-labels.md`. An issue that has been through
triage should never be left at priority `0`.

**Merged work closes the issue — no prompting.** When a change lands on `main`, mark its
issue `Done` in the same session; do not leave it in `Backlog` / `In Progress` / `In Review`
and do not ask whether to close it. A squash merge counts, so "the commit on `main` has a
different hash than the branch" is not a reason to skip closing, and neither is an absent
`fixes #N` trailer — verify against the tree.

Verify by inspecting `main`, not by trusting a state or a PR description:

- the described change is actually present (grep the file, read the pin, run the command)
- for a branch-carried change, `git merge-base --is-ancestor <commit> origin/main`

**A branch that is pushed is not merged.** `In Review` means a PR exists and is awaiting
review; a pushed remote branch with no PR is unlanded work that still shows as started.
Before setting `In Review`, confirm with `gh pr list --head <branch>`. If the outcome was
achieved by other work (a newer pin leapfrogging the ticket's own bump), closing as `Done`
is fine — say so in a comment and note the stranded branch.

## Generating issue markdown

When generating markdown for an issue, PR, etc. be mindful of word wrapping. Markdown can be read as plain text or as formatted markdown. In the former case, word wrapping matters. Linear wraps at about 50 or so columns, and the formatting starts looking like:

```
this is a very long line of text that will wrap
around
and then do a long line, and then it will wrap
again.
```

Best not to use newlines in the middle of prose paragraphs, or wrap at 50 columns if that isn't practical.

Code and such in blocks is different, it doesn't wrap.

## When a skill says "publish to the issue tracker"

`linear issue create --no-input --project Nix-Config --title "…" --description-file …`.
For a set of tickets, create blockers first so each `relation add` can name a real id.

## When a skill says "fetch the relevant ticket"

`linear issue view BOX-<n> --json`, then `linear issue comment list BOX-<n> --json` when the
conversation history matters.

## Blocking / dependencies

Linear models these as **issue relations**; use `relation add … blocked-by …`. A ticket is
unblocked when every blocker is in a `completed` or `canceled` state — read that from the
`inverseRelations` of the frontier query below, not from a `Blocked by:` line.

## Wayfinding operations

Used by `/wayfinder`. The **map** is one issue; **child** tickets are its Linear sub-issues.

- **Map**: an issue with the `wayfinder:map` label holding the Notes / Decisions-so-far / Fog
  body. `linear issue view BOX-<map> --json` lists its children under `children[]`
  (identifier, title, state name).
- **Child ticket**: `linear issue create --no-input --project Nix-Config --parent
BOX-<map> --label wayfinder:<type> --title "…" --description-file …` with `<type>` one of
  `research` / `prototype` / `grilling` / `task`.
- **Blocking**: `linear issue relation add BOX-<child> blocked-by BOX-<other>`.
- **Frontier query** — open, unblocked, unclaimed children, in one call:

  ```sh
  linear api --variable id=BOX-<map> <<'GRAPHQL'
  query($id: String!) {
    issue(id: $id) {
      children { nodes {
        identifier title
        state { type name }
        assignee { displayName }
        inverseRelations { nodes { type issue { identifier state { type } } } }
      } }
    }
  }
  GRAPHQL
  ```

  A child is on the frontier when `state.type` is `unstarted`/`started`/`backlog`/`triage`,
  `assignee` is null, and no `inverseRelations` node has `type == "blocks"` with an `issue`
  whose `state.type` is outside `completed`/`canceled`. `children.nodes` comes back newest
  first — note the `{ nodes }` wrapper here is from the GraphQL query itself, not the CLI's
  `--json` shaping, which is why this one keeps it; map order is the reverse, so take the
  _last_ frontier match.

- **Claim**: `linear issue update BOX-<child> --assignee self --state "In Progress"` — the
  session's first write.
- **Resolve**: `linear issue comment add BOX-<child> --body-file answer.md`, then
  `linear issue update BOX-<child> --state Done`, then append a context pointer to the map's
  Decisions-so-far (`linear issue update BOX-<map> --description-file map.md` with the edited
  body from `issue view --json`).
