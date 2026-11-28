# Redact secret-shaped strings from a VictoriaLogs JSON-lines export
# (BOX-337). Used by modules/features/observability-log-archive.nix.
#
#   log-archive-redact PATTERNS.json < export.jsonl > redacted.jsonl
#   log-archive-redact --check PATTERNS.json
#
# PATTERNS.json is `{"<declaration name>": ["<regex>", ...], ...}`: the
# built-in list plus every `my.observability.redactions` entry gathered from
# the agent hosts. `--check` compiles every pattern and exits; the module
# runs it at build time, so a bad regex fails the build, not the nightly job.
#
# Patterns are Python `re` syntax. A match is replaced by `[REDACTED]`; when a
# pattern has a named group `secret`, only that group is replaced, so
# `password=[REDACTED]` keeps the keyword and a reader can still tell a
# password from an API key.
#
# Each line is parsed as JSON and the patterns run over every string *value*
# (decoded, so a JSON escape cannot hide a secret or be half-consumed), then
# the line is re-serialised. The output is valid JSON by construction, which
# a regex over the raw line (sed) cannot promise. Keys are left alone.
#
# A line that is not JSON fails the run: VictoriaLogs never emits one, so it
# means a truncated or wrong stream, and a failed run is what alerts.
import json
import re
import sys

REDACTED = "[REDACTED]"


def load(path):
    with open(path, encoding="utf-8") as f:
        declared = json.load(f)
    compiled = []
    for name, patterns in sorted(declared.items()):
        for pattern in patterns:
            try:
                compiled.append(re.compile(pattern))
            except re.error as e:
                sys.exit(f"redaction {name!r}: bad pattern {pattern!r}: {e}")
    return compiled


def replacer(rx):
    if "secret" not in rx.groupindex:
        return lambda text: rx.sub(REDACTED, text)

    def repl(m):
        start, end = m.span("secret")
        if start < 0:
            return m.group(0)
        whole = m.group(0)
        base = m.start()
        return whole[:start - base] + REDACTED + whole[end - base:]

    return lambda text: rx.sub(repl, text)


def walk(value, subs):
    if isinstance(value, str):
        for sub in subs:
            value = sub(value)
        return value
    if isinstance(value, dict):
        return {k: walk(v, subs) for k, v in value.items()}
    if isinstance(value, list):
        return [walk(v, subs) for v in value]
    return value


def main(argv):
    if len(argv) == 3 and argv[1] == "--check":
        print(f"{len(load(argv[2]))} redaction patterns compile")
        return
    if len(argv) != 2:
        sys.exit("usage: log-archive-redact [--check] PATTERNS.json")
    subs = [replacer(rx) for rx in load(argv[1])]
    # Journal fields can hold bytes that are not UTF-8, and VictoriaLogs
    # passes them through. They become U+FFFD here: the archive is read with
    # jq and DuckDB, and DuckDB rejects a whole file over one invalid byte.
    # The patterns still run over the text around them.
    sys.stdout.reconfigure(encoding="utf-8", errors="strict")
    out = sys.stdout
    count = 0
    for number, line in enumerate(sys.stdin.buffer, 1):
        if not line.strip():
            continue
        try:
            record = json.loads(line.decode("utf-8", "replace"))
        except ValueError as e:
            sys.exit(f"input line {number} is not JSON: {e}")
        out.write(json.dumps(walk(record, subs), ensure_ascii=False,
                             separators=(",", ":")))
        out.write("\n")
        count += 1
    print(f"{count} lines", file=sys.stderr)


if __name__ == "__main__":
    main(sys.argv)
