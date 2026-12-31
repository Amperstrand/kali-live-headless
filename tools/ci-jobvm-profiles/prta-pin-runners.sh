#!/usr/bin/env bash
# prta-pin-runners.sh — write the three entrypoints' sha256 into the profile and the hook
# (PRTA_RUNNER_SHA256_LAB / _RECEIPT / _PREFLIGHT). Run after changing any of them;
# tests/test_prta_profile.py holds the pins to the files.
set -euo pipefail
cd "$(dirname "$0")"
for pair in prta-lab.sh:LAB prta-receipt.py:RECEIPT prta-preflight.py:PREFLIGHT; do
    f=${pair%%:*}; k=${pair#*:}; d=$(sha256sum "$f" | cut -d' ' -f1)
    for target in prta.sh hooks/prta.sh; do
        sed -i -E "s|^(PRTA_RUNNER_SHA256_$k=).*|\1$d|" "$target"
    done
    printf '%s %s\n' "$f" "$d"
done
