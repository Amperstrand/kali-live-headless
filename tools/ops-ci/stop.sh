#!/bin/sh
# /toolchain/ops-ci/stop.sh — the reverse of start.sh: the watcher first (it
# tears down the factories it started — VM, layer, runner registration — and
# waits for them), then the tunnel. BY HAND, as root. Leaves the binds.
OPS=/toolchain/ops-ci
say() { printf 'ops-ci: [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }
if "$OPS/enter.sh" /bin/sh -c ". $OPS/env.sh && bash $OPS/kali-live-headless/tools/ci-jobvm-watch.sh stop"; then
    say "watcher stopped, no factory running"
else
    say "the watcher did not stop cleanly — a factory may remain (see above); stop.sh did not touch the tunnel"
    exit 1
fi
"$OPS/enter.sh" /bin/sh -c ". $OPS/env.sh && bash \$CI_JOBVM net-down" || { say "the tunnel did not come down (a VM or the proxy still running?)"; exit 1; }
say "tunnel down; stopped"
