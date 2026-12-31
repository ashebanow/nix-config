#!/usr/bin/env python3
"""pinned-inputs.py — report flake inputs pinned to a release tag that upstream
has since moved past.

Usage: scripts/pinned-inputs.py [flake.lock]      (default: the repo's)
       just pinned-inputs

`nix flake update` never moves an input whose URL names a tag
(github:manic-systems/ncro/v2.5.0): the tag is the pin, and only editing it in
flake.nix bumps it. Nothing else notices when upstream releases. uptrail does
not either: it tracks whether a given fix (an issue or PR) has landed, not
whether a pinned version is behind. This fills that gap for every input pinned
that way (ncro, disko, quadlet-nix), with nothing to register per input.

Checked: this flake's own inputs whose `original` is a GitHub ref that looks
like a version (v1.2.3, 1.2). Branch-tracking inputs (nixos-unstable, master)
move with `nix flake update`, and inputs of inputs are pinned by their own
flake, so both are skipped.

Exit status, like uptrail's: 0 all current, 1 an update exists, 2 a lookup
failed. Needs `gh` (authenticated, for the API rate limit) and `git`.
"""

from __future__ import annotations

import json
import pathlib
import re
import subprocess
import sys
from typing import Callable, TextIO


def version_key(tag: str) -> tuple[int, ...]:
    """`v1.10.0` -> (1, 10, 0), so tags compare as numbers, not strings."""
    return tuple(int(n) for n in re.findall(r"\d+", tag))


# A ref that names a release, e.g. v2.5.0 or 1.13.0, not a branch like `master`.
TAG = re.compile(r"^v?\d+(\.\d+)*$")


def tag_pinned(lock: dict) -> dict[str, dict]:
    """This flake's own inputs that pin a GitHub release tag, by input name.

    Only the root node's inputs: a transitive input is pinned by the flake that
    declares it, and a list value is a `follows`, which pins nothing itself.
    """
    nodes = lock["nodes"]
    pinned = {}
    for name, node_name in nodes[lock["root"]]["inputs"].items():
        if not isinstance(node_name, str):
            continue
        o = nodes[node_name].get("original", {})
        if o.get("type") == "github" and TAG.match(o.get("ref", "")):
            pinned[name] = o
    return pinned


def run(lock: dict, latest: Callable[[str, str], str], out: TextIO) -> int:
    """Report each tag-pinned input. 0: all current. 1: an update exists.
    2: a lookup failed (it wins over 1, since that input's state is unknown)."""
    outdated = failed = False
    for name, o in tag_pinned(lock).items():
        pinned = o["ref"]
        try:
            newest = latest(o["owner"], o["repo"])
        except LookupError as e:
            out.write(f"{name}: {pinned}, latest unknown: {e}\n")
            failed = True
            continue
        if version_key(newest) > version_key(pinned):
            out.write(f"{name}: {pinned} -> {newest}  (github:{o['owner']}/{o['repo']})\n")
            outdated = True
        else:
            out.write(f"{name}: {pinned} is current\n")
    return 2 if failed else 1 if outdated else 0


def latest_release(owner: str, repo: str) -> str:
    """The repo's latest release tag; for a repo that tags without publishing
    GitHub releases, its highest version tag. Pre-releases are skipped either way
    (GitHub's `latest` excludes them; a tag with a suffix fails TAG)."""
    r = subprocess.run(
        ["gh", "api", f"repos/{owner}/{repo}/releases/latest", "--jq", ".tag_name"],
        capture_output=True,
        text=True,
    )
    if r.returncode == 0 and r.stdout.strip():
        return r.stdout.strip()
    r = subprocess.run(
        ["git", "ls-remote", "--tags", "--refs", f"https://github.com/{owner}/{repo}"],
        capture_output=True,
        text=True,
    )
    tags = [line.rsplit("refs/tags/", 1)[-1] for line in r.stdout.splitlines()]
    tags = [t for t in tags if TAG.match(t)]
    if r.returncode != 0 or not tags:
        raise LookupError(r.stderr.strip() or "no releases or version tags")
    return max(tags, key=version_key)


def main() -> int:
    repo = pathlib.Path(__file__).resolve().parent.parent
    path = pathlib.Path(sys.argv[1]) if len(sys.argv) > 1 else repo / "flake.lock"
    return run(json.loads(path.read_text()), latest_release, sys.stdout)


if __name__ == "__main__":
    sys.exit(main())
