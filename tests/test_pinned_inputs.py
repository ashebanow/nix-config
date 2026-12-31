#!/usr/bin/env python3
"""Behavioural tests for scripts/pinned-inputs.py: which flake inputs pinned to a
release tag have a newer upstream release.

Tested at `run(lock, latest_fn, out)`, with the network lookup (`latest_fn`)
stubbed. The live lookup is covered by `just pinned-inputs` itself.

Run:  python3 -m unittest discover -s tests -v
"""

from __future__ import annotations

import importlib.util
import io
import pathlib
import unittest

_spec = importlib.util.spec_from_file_location(
    "pinned_inputs",
    pathlib.Path(__file__).resolve().parent.parent / "scripts" / "pinned-inputs.py",
)
pinned_inputs = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(pinned_inputs)


def lock(root_inputs: dict[str, dict], extra: dict[str, dict] | None = None) -> dict:
    """A flake.lock with these root inputs (name -> `original`) plus extra nodes."""
    nodes = {"root": {"inputs": {name: name for name in root_inputs}}}
    for name, original in root_inputs.items():
        nodes[name] = {"original": original}
    for name, original in (extra or {}).items():
        nodes[name] = {"original": original}
    return {"nodes": nodes, "root": "root", "version": 7}


def gh(owner: str, repo: str, ref: str | None = None) -> dict:
    o = {"type": "github", "owner": owner, "repo": repo}
    if ref is not None:
        o["ref"] = ref
    return o


def run(lock_data, latest):
    out = io.StringIO()
    code = pinned_inputs.run(lock_data, latest, out)
    return code, out.getvalue()


class PinnedInputsTest(unittest.TestCase):
    def test_up_to_date_pin_exits_zero(self):
        code, out = run(lock({"ncro": gh("manic-systems", "ncro", "v2.5.0")}), lambda o, r: "v2.5.0")
        self.assertEqual(code, 0)
        self.assertIn("ncro", out)

    def test_newer_release_exits_one_and_names_it(self):
        code, out = run(lock({"disko": gh("nix-community", "disko", "v1.9.0")}), lambda o, r: "v1.10.0")
        self.assertEqual(code, 1)
        self.assertRegex(out, r"disko.*v1\.9\.0.*v1\.10\.0")

    def test_only_direct_inputs_pinned_to_a_version_tag_are_looked_up(self):
        data = lock(
            {
                "nixpkgs": gh("nixos", "nixpkgs", "nixos-unstable"),
                "dms": gh("duxlabs-dev", "dux-shell", "master"),
                "llm-agents": gh("numtide", "llm-agents.nix"),
                "determinate": {"type": "tarball", "url": "https://flakehub.com/f/x/*"},
                "ncro": gh("manic-systems", "ncro", "v2.5.0"),
            },
            extra={"brew-src": gh("Homebrew", "brew", "7.0.15")},
        )
        data["nodes"]["root"]["inputs"]["dux-files-nixpkgs"] = ["dms", "nixpkgs"]  # a follows
        looked_up = []

        def latest(owner, repo):
            looked_up.append(repo)
            return "v2.5.0"

        code, _ = run(data, latest)
        self.assertEqual(code, 0)
        self.assertEqual(looked_up, ["ncro"])

    def test_failed_lookup_is_reported_and_the_rest_still_checked(self):
        data = lock(
            {
                "disko": gh("nix-community", "disko", "v1.13.0"),
                "ncro": gh("manic-systems", "ncro", "v2.5.0"),
            }
        )

        def latest(owner, repo):
            if repo == "disko":
                raise LookupError("no releases or tags")
            return "v2.6.0"

        code, out = run(data, latest)
        self.assertEqual(code, 2)
        self.assertRegex(out, r"disko.*no releases or tags")
        self.assertRegex(out, r"ncro.*v2\.6\.0")


if __name__ == "__main__":
    unittest.main()
