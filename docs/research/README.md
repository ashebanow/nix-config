# Research notes

Point-in-time investigations: what we read, measured or tested before a decision. The decision
itself lives in an ADR (`docs/adr/`) or a runbook; a note here is the reasoning behind it.

Files are named by topic, not by issue. Each note names its issue(s) and date in its opening lines,
and carries a status line right under its title:

- `> Status: current.` — still describes how things are, or feeds work that is still open.
- `> Status: superseded by <path>.` — overtaken by a later decision. Kept, not moved or deleted, so
  links and history stay intact.

List the superseded ones with `grep -l "^> Status: superseded" docs/research/*.md`.
