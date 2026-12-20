#!/bin/bash
# Copy PAM config from stdin to stdout, dropping any line whose module is an
# absolute path that does not exist (see darwin-sudo-local.nix).
#
# macOS's PAM refuses to start a service at all when one of its modules is
# missing ("sudo: unable to initialize PAM"), so a single absent .so breaks
# every sudo. That happens on a Mac's first switch with my.immurokCask on:
# the declared pam_immurok line is written before Homebrew has installed the
# module. Dropping the line lets that switch finish; the next one keeps it.
#
# Relative module names (pam_tid.so) are resolved by PAM itself and kept.
set -euo pipefail

while IFS= read -r line || [ -n "$line" ]; do
  if [[ $line =~ ^[[:space:]]*[a-z]+[[:space:]]+[^[:space:]]+[[:space:]]+(/[^[:space:]]+) ]] &&
    [ ! -e "${BASH_REMATCH[1]}" ]; then
    printf >&2 'warning: sudo_local: skipping a line until %s exists: %s\n' "${BASH_REMATCH[1]}" "$line"
    continue
  fi
  printf '%s\n' "$line"
done
