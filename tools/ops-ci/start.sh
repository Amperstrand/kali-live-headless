#!/bin/sh
# /toolchain/ops-ci/start.sh — bring the CI runner host up after a boot of the
# HP TG01 (hp-tg01-01). Everything outside /toolchain and /scratch is lost at
# reboot, so BY HAND, as root, after every boot (no boot hook yet):
#     /toolchain/ops-ci/start.sh              binds, clock, tunnel, watcher
#     /toolchain/ops-ci/start.sh --no-watch   binds, clock, tunnel only
#     /toolchain/ops-ci/status.sh             everything at a glance
#     /toolchain/ops-ci/stop.sh               the watcher (and its factories), the tunnel
# Private Amperstrand repositories only (owner decision 2026-12-27); the
# repositories are CI_JOBVM_REPOS, space-separated, default Amperstrand/ops.
set -e
OPS=/toolchain/ops-ci
LABEL=${CI_JOBVM_LABEL:-hp-tg01}
REPOS=${CI_JOBVM_REPOS:-"Amperstrand/ops Amperstrand/amperstrand-ops Amperstrand/tollgate-s3-rs Amperstrand/cdk-walletd Amperstrand/signer OpenTollGate/tollgate-module-basic-go"}
# The scratch: every factory the watcher starts puts its job VMs' layers on a
# capped, disk-backed scratch (/scratch, btrfs) instead of the RAM mount — for
# jobs that build large things (Docker images, SDKs). Only the layers; the
# seed and logs stay in RAM. CI_JOBVM_SCRATCH_GB=0 disables it (layers on the
# RAM mount, 4 GiB on this host). The VM's own disk is raised with it.
SCRATCH_GB=${CI_JOBVM_SCRATCH_GB:-120}
SCRATCH_DIR=/scratch/ci-jobvm
DISK_GB=${CI_JOBVM_DISK_GB:-100}
LOG=$OPS/logs
WATCH=$OPS/kali-live-headless/tools/ci-jobvm-watch.sh
mkdir -p "$LOG"
say() { printf 'ops-ci: [%s] %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

# 1. The clock. The RTC keeps local time and the kernel reads it as UTC, so at
#    boot the clock is 8 h behind; GitHub refuses a token from a clock that is
#    off and TLS certificates look not-yet-valid. From an HTTP Date header —
#    this root has no NTP. (Inside the chroot the token check happens later.)
now=$(wget -q -O /dev/null --server-response --timeout=20 https://github.com/ 2>&1 | sed -n 's/^  *Date: //p' | head -n 1)
if [ -n "$now" ] && date -u -s "$now" >/dev/null 2>&1; then
    say "clock set from github.com's Date header: $now"
else
    say "WARNING: could not set the clock — it reads $(date -u +%FT%TZ); GitHub may refuse the token"
fi

# 2. The build root (/toolchain/vmhost) and its binds — NOT persistent across a
#    reboot: enter.sh guarantees them (dev, proc, sys, run, /scratch, and
#    /toolchain/ops-ci at the same path) and the self-bind of the chroot root
#    that `ip netns add` needs.
"$OPS/enter.sh" /bin/true

# 3. The tunnel: the CI namespace whose only route is the WireGuard tunnel to
#    the inr2 hub — this machine's own /32 in it, its key <the host's wgci.key path>
#    in the chroot (= the same file under the chroot root on the host, persistent).
#    net-status exits non-zero when the internet does not report the hub's
#    pinned address: nothing runs without that (the factory refuses).
if ! "$OPS/enter.sh" /bin/sh -c ". $OPS/env.sh && bash \$CI_JOBVM net-up && bash \$CI_JOBVM net-status"; then
    say "the tunnel did not come up or does not leave as the hub — the watcher would start factories that refuse at once; fix that first (README.md, 'the tunnel')"
    exit 1
fi

[ "${1:-}" = "--no-watch" ] && { say "tunnel up; no watcher (--no-watch)"; exit 0; }

# 4. The watcher: one per machine, detached, its log in logs/watch.log. It
#    polls GitHub for queued jobs naming the standing label and starts one
#    factory per repository, just in time. It does NOT bring the tunnel up;
#    a factory it starts refuses without it.
if "$OPS/enter.sh" /bin/sh -c ". $OPS/env.sh && bash $WATCH status ${REPOS:+$(printf -- '--repo %s ' $REPOS)}" 2>&1 | grep -q 'watcher: running'; then
    say "a watcher is already running — $OPS/status.sh"
    exit 0
fi
args=''
for r in $REPOS; do args="$args --repo $r"; done
if [ "$SCRATCH_GB" != 0 ]; then
    mkdir -p "$SCRATCH_DIR"
    args="$args --scratch-dir $SCRATCH_DIR --scratch-gb $SCRATCH_GB --disk-gb $DISK_GB"
# lane prta-overnight 2027-01-01 (owner: poll less, do not hammer the shared 5,000/h REST bucket): the
# watcher interval is a knob; 15 s was ~2,700 req/h per host. Default 90 s here; the klh repo carries the PR.
args="$args --interval ${CI_JOBVM_INTERVAL:-90}"
# ops #841 (the owner's word 2027-01-02 ~10:44Z — HP1: 3, HP2: 2): the most job VMs the watcher runs here; the default is HP2's 2, HP1 sets CI_JOBVM_MAX_VM=3
args="$args --max-vm ${CI_JOBVM_MAX_VM:-2}"
fi
nohup "$OPS/enter.sh" /bin/sh -c ". $OPS/env.sh && exec bash $WATCH $args --standing-label $LABEL" >> "$LOG/watch.log" 2>&1 < /dev/null &
say "watcher started for $REPOS (standing label $LABEL${SCRATCH_GB:+; layers on $SCRATCH_DIR capped at $SCRATCH_GB GiB, VM disk $DISK_GB GB}); log $LOG/watch.log; status: $OPS/status.sh"
