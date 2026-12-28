#!/usr/bin/env bash
# javacard-first-run — the first end-to-end run of a JavaCard slot, by hand, on
# a host with the factory (docs/ci-jobvm.md, "The JavaCard slot: a first
# end-to-end run, by hand").
#
#   tools/javacard-first-run.sh KIT_DIR SPECTE_RS_DIR [EVIDENCE_DIR]
#
# What it does, in this order, refusing at the first gate that is not met —
# nothing boots until everything is:
#
#   1. root, and KVM on the machine (/dev/kvm): the VMs need both;
#   2. the CI tunnel up (tools/ci-jobvm.sh net-status): no tunnel, no network
#      in any VM — net-up is the operator's, per boot, BY HAND;
#   3. the factory installed ($CI_JOBVM_LIB/ci-jobvm-egress.py): installed
#      here if it is not — with CI_JOBVM_LIB and CI_JOBVM_STORE as the
#      environment names them, so a shared host's own install is untouched;
#   4. the kit KIT_DIR is the one the image checks for: javacard-kit-check,
#      taken out of the javacard hook and run against it here, first — the
#      image's own gate runs again at the boot, and the slot service's a
#      third time; a kit that fails is not carried into any VM;
#   5. SPECTE_RS_DIR is a git repository with the consumer
#      (rust/board/tools/jcslot/jcslot.py): local mode carries a copy of what
#      git knows in it into the VM;
#   6. the image: built only if nothing is built ($CI_JOBVM_STORE/
#      golden-javacard.qcow2), never rebuilt over one that is;
#   7. the run: one local-mode VM, the kit on its seed disc as a licensed
#      input, the checkout carried in — inside it, as `runner`, the consumer
#      the lane workflow runs: what the image has, satochip-tool built from
#      the tree, the slot waited for, the card read, the journey, the result
#      printed between two markers;
#   8. the evidence: EVIDENCE_DIR (default javacard-first-run-<UTC timestamp>
#      under the current directory) holds console.log (everything the run
#      said, host and guest) and result.json (the consumer's result, taken
#      out between the markers, checked to be JSON); the run's exit code is
#      the script's.
#
# The kit is a licensed input (docs/ci-jobvm.md, "A licensed input: the Oracle
# kit"): it is never in an image, and the script only passes its path on, to
# --licensed jcdk=KIT_DIR — the name jcdk is the contract the image's slot
# service reads ($JAVACARD_KIT's basename). Nothing of Oracle is read, hashed
# here, or written by this script beyond that.
#
# The egress allowlist: the default list, and what CI_JOBVM_ALLOWLIST adds to
# it, as for every factory run. An image with the javacard profile installs
# pysatochip from PyPI by hash — a host whose default list does not name PyPI
# yet (kali-live-headless #111) gives the run a list that does:
#
#   { cat tools/ci-jobvm-allow.list; printf '%s\n' pypi.org files.pythonhosted.org; } > /tmp/jc.list
#   CI_JOBVM_ALLOWLIST=/tmp/jc.list tools/javacard-first-run.sh ...
set -u

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
JOBVM=$HERE/ci-jobvm.sh
PROFILE=$HERE/ci-jobvm-profiles/javacard.sh
HOOK=$HERE/ci-jobvm-profiles/hooks/javacard.sh
CONSUMER=rust/board/tools/jcslot/jcslot.py
# $STORE as tools/ci-jobvm.sh resolves it (its own definition is the truth;
# this mirror is for looking, not deciding: image build and shell read theirs)
STORE=${CI_JOBVM_STORE:-/var/lib/ci-jobvm/store}
LIB=${CI_JOBVM_LIB:-/usr/local/lib/ci-jobvm}
IMAGE=$STORE/golden-javacard.qcow2
RESULT_MARK=__JCSLOT_RESULT__

die() { printf 'javacard-first-run: FAIL %s\n' "$*" >&2; exit 1; }
log() { printf 'javacard-first-run: %s\n' "$*"; }

usage() {
    printf 'usage: tools/javacard-first-run.sh KIT_DIR SPECTE_RS_DIR [EVIDENCE_DIR]\n' >&2
    printf '  KIT_DIR        the Oracle kit, staged by sha256 as kit.json rules\n' >&2
    printf '  SPECTE_RS_DIR  the checkout of the consumer (a git repository)\n' >&2
    printf '  EVIDENCE_DIR   where the run is kept (default: javacard-first-run-<timestamp>)\n' >&2
    exit 2
}

# The consumer the lane workflow runs, as one script: what the image has,
# the client built from the tree, the slot waited for, the card, the journey,
# the result — printed between two markers this script is the only reader of.
# RUNNER_TEMP is the workflow's; the VM's /tmp is this one's.
consumer_script() {
    cat <<'CONSUMER'
set -eu
cd /home/runner/work
# what the image has (the workflow's first step: failing first where one is
# missing — nothing is installed: the job has no sudo)
command -v cargo rustc python3 cc pkg-config
cargo --version
rustc --version
python3 -c 'import cryptography, sys; print("python", sys.version.split()[0], "cryptography", cryptography.__version__)'
pkg-config --modversion libpcsclite
python3 -c 'import hashlib; hashlib.new("ripemd160"); print("ripemd160: yes")'
# the client: satochip-tool from this tree, the toolchain it pins
cd rust && cargo build --locked -p specte-satochip --features tool --bin satochip-tool
cd ..
export SATOCHIP_TOOL="$PWD/rust/target/debug/satochip-tool"
# the slot the VM lends (its status waited for, up to 120 s), the card as the
# client sees it, the journey (L1: SETUP, the PIN, the account key, one
# signature), then the result
if ! python3 rust/board/tools/jcslot/jcslot.py check; then
    echo "=== the slot service, as the job can see it (no root here: properties, listings, status.json)"
    ls -la /run/javacard/ /run/javacard/caps 2>&1 || true
    for f in /run/javacard/*/status.json; do [ -e "$f" ] && { echo "--- $f"; cat "$f"; }; done
    systemctl show javacard-slot.service -p ActiveState -p SubState -p Result -p ExecMainCode -p ExecMainStatus \
        -p ExecMainStartTimestamp -p ExecMainExitTimestamp 2>&1
    echo "=== end of the slot service's state"
    exit 99
fi
python3 rust/board/tools/jcslot/jcslot.py status
python3 rust/board/tools/jcslot/jcslot.py journey --record /tmp/jcslot-journey.jsonl
python3 rust/board/tools/jcslot/jcslot.py evidence runner-jcslot-result.json --record /tmp/jcslot-journey.jsonl
printf '%s\n' __JCSLOT_RESULT__
cat runner-jcslot-result.json
printf '%s\n' __JCSLOT_RESULT__
CONSUMER
}

# javacard-kit-check, taken out of the javacard hook whole (the hook bakes it
# between two markers; the same file runs in the image and in the slot
# service's gate — one source, no digest copied here).
kit_check_of_hook() {
    sed -n "/<<'JAVACARD_KIT_CHECK'$/,/^JAVACARD_KIT_CHECK$/p" "$HOOK" | sed '1d;$d'
}

main() {
    local kit repo evidence
    kit=$(cd -- "$1" 2>/dev/null && pwd -P) || die "KIT_DIR is not a directory: $1"
    repo=$(cd -- "$2" 2>/dev/null && pwd -P) || die "SPECTE_RS_DIR is not a directory: $2"
    evidence=$3
    mkdir -p "$evidence" || die "could not make $evidence"
    local LOG=$evidence/console.log

    # 1. root and KVM
    [ "$(id -u)" = 0 ] || die "this runs as root (KVM, the netns, the seed disc)"
    [ -c /dev/kvm ] && [ -w /dev/kvm ] || die "no usable /dev/kvm on this machine — a VM cannot boot here"

    # 2. the tunnel, up
    "$JOBVM" net-status || die "the CI tunnel is not up — tools/ci-jobvm.sh net-up, by hand, first (docs/ci-jobvm.md, section 3)"

    # 3. the factory
    if [ -r "$LIB/ci-jobvm-egress.py" ]; then
        log "factory: installed (proxy $LIB/ci-jobvm-egress.py)"
    else
        log "factory: not installed in $LIB — installing (CI_JOBVM_LIB, CI_JOBVM_STORE name where)"
        "$JOBVM" install || die "tools/ci-jobvm.sh install failed"
    fi

    # 4. the kit, verified first — by the image's own check
    local check
    check=$(mktemp) || die "could not make a temp file"
    trap 'rm -f "$check"' EXIT
    kit_check_of_hook > "$check"
    [ -s "$check" ] || die "javacard-kit-check is not in $HOOK as this script reads it — the hook changed; read it again"
    JAVACARD_KIT=$kit JAVACARD_KIT_REQUIRED=1 sh "$check" || die "the kit at $kit is not the one the image checks for — nothing of it runs"
    log "kit: $kit — the eleven digests, verified by the image's own check"

    # 5. the checkout, a git repository with the consumer — one git will list as
    #    root, as the tool does (a checkout owned by another user is refused by
    #    git as dubious ownership: it is root's, or named in safe.directory)
    [ -d "$repo/.git" ] || die "$repo is not a git repository — local mode carries what git knows, and nothing else"
    git -C "$repo" rev-parse --git-dir >/dev/null 2>&1 || die "git, as root, refuses $repo (dubious ownership of a checkout that is another user's? make it root's, or name it in git's safe.directory) — the tool lists it as root"
    [ -f "$repo/$CONSUMER" ] || die "no $CONSUMER in $repo — this is not the consumer's checkout"
    log "checkout: $repo (the consumer travels as the files git knows)"

    # 6. the image — built only if nothing is built
    if [ -r "$IMAGE" ]; then
        log "image: $IMAGE is built already — building nothing"
    else
        [ -r "$STORE/golden-core.qcow2" ] || die "no core image in $STORE — build it (tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/core.sh) or copy one in (golden-core.qcow2, golden-core.manifest, golden-core.packages)"
        log "image: none — building the javacard profile now"
        "$JOBVM" image build --profile "$PROFILE" || die "the image build failed (its log is above)"
    fi

    # 7. the run: one local-mode VM, the kit a licensed input on its seed disc
    local consumer
    consumer=$(consumer_script)
    log "run: one local-mode VM, the javacard image, kit jcdk=$kit, checkout $repo — console follows"
    "$JOBVM" shell --profile "$PROFILE" --licensed "jcdk=$kit" --dir "$repo" -- bash -c "$consumer"
}

# The run is kept as it happens: everything the script and the VM say, host
# notes and guest console, in EVIDENCE_DIR/console.log — and the result is
# taken out of that log only after the run has ended and tee has finished,
# not from inside it. The gates run once, before anything is made, so
# nothing boots that is not kept.
[ $# -ge 2 ] && [ $# -le 3 ] || usage
EVIDENCE=${3:-javacard-first-run-$(date -u +%Y%m%dT%H%M%SZ)}
mkdir -p "$EVIDENCE" || { printf 'javacard-first-run: FAIL could not make %s\n' "$EVIDENCE" >&2; exit 1; }
main "$1" "$2" "$EVIDENCE" 2>&1 | tee "$EVIDENCE/console.log"
rc=${PIPESTATUS[0]}
printf '%s\n' "$rc" > "$EVIDENCE/exit.code"
LOG=$EVIDENCE/console.log
if awk -v m="$RESULT_MARK" '$0 == m {n++} END {exit (n == 2 ? 0 : 1)}' "$LOG"; then
    awk -v m="$RESULT_MARK" '$0 == m {n++; next} n == 1 {print}' "$LOG" > "$EVIDENCE/result.json"
    if python3 -m json.tool "$EVIDENCE/result.json" >/dev/null 2>&1; then
        printf 'javacard-first-run: result: %s/result.json (exit %s)\n' "$EVIDENCE" "$rc"
    else
        printf 'javacard-first-run: result: what the markers held is not JSON — read %s\n' "$LOG"
        rm -f "$EVIDENCE/result.json"
    fi
else
    printf 'javacard-first-run: result: the run printed no result between the markers — read %s\n' "$LOG"
fi
printf 'javacard-first-run: kept: %s (console.log, exit.code%s)\n' "$EVIDENCE" "$( [ -f "$EVIDENCE/result.json" ] && printf ', result.json' )"
exit "$rc"
