#!/usr/bin/env bash
# prta-qual.sh — the one deterministic command: a TollGate artifact in, a host-verified
# PRTA virtual-lab verdict out, no model call anywhere (amperstrand-ops #545 c8206714883).
#
#   tools/ci-jobvm-profiles/prta-qual.sh --job-dir DIR --out DIR [--smp 4] [--mem 8192] [--max-lifetime 2700]
#
# The job directory is a git repository holding the run's INPUT and nothing else:
#   job.json          amperstrand-prta-job/v1: run_id (prta-YYYYMMDDTHHMMSSZ-8hex), artifact
#                     {name, sha256}, prta_revision, required_tests — validated by
#                     prta-receipt.py (read_job), strict
#   inputs/<name>     the artifact under test (.ipk for the 24.10 era) — synthetic build,
#                     never a production package
#   inputs/SHA256SUMS  binding the artifact to the digest job.json names
# Every file must be one git ships (tracked, or untracked and not ignored): ci-jobvm's
# shell copies in exactly `git ls-files -co --exclude-standard`, so anything else
# silently would not arrive — refused here, before the VM boots.
#
# What it does, in order: validate the job input; boot one ci-jobvm guest of the prta
# image (--no-egress: nothing to connect to) with the job directory; inside, the image's
# one root entrypoint (/opt/prta/bin/prta-lab, via its one sudoers line) runs the nested
# lab against the artifact and hands /evidence out over the VM's data port; the host
# takes evidence.tgz (root, 600, sha256 said), unpacks it as untrusted bytes, and
# re-derives the verdict ON ITS OWN with prta-receipt.py verify — the guest's verdict is
# compared, never trusted. Writes <out>/<run_id>/{factory.log,evidence.tgz,evidence/,
# host-verdict.json,host-receipt.json}. Exit: 0 PASS, 1 FAIL, 2 BLOCKED, 3 NOT_RUN,
# 125 the VM ran but no evidence reached the host.
#
# Needs what ci-jobvm shell needs: root on the factory host, the CI namespace and the
# tunnel up (tools/ci-jobvm.sh install, net-up) and golden-prta.qcow2 built — and that is
# the whole of it: no token, no GitHub, no network use by this script itself.
set -euo pipefail
HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd -- "$HERE/../.." && pwd)
PROFILE=$HERE/prta.sh
FACTORY=$ROOT/tools/ci-jobvm.sh
SMP=4 MEM=8192 LIFE=2700 JOB= OUT=
while [ $# -gt 0 ]; do
    case "$1" in
        --job-dir) JOB=${2:?}; shift 2 ;;
        --out) OUT=${2:?}; shift 2 ;;
        --smp) SMP=${2:?}; shift 2 ;;
        --mem) MEM=${2:?}; shift 2 ;;
        --max-lifetime) LIFE=${2:?}; shift 2 ;;
        *) printf 'usage: %s --job-dir DIR --out DIR [--smp N] [--mem MB] [--max-lifetime S]\n' "${0##*/}" >&2; exit 4 ;;
    esac
done
[ -n "$JOB" ] && [ -n "$OUT" ] || { printf 'usage: %s --job-dir DIR --out DIR\n' "${0##*/}" >&2; exit 4; }
JOB=$(cd -- "$JOB" && pwd -P)
[ -d "$OUT" ] || mkdir -p -- "$OUT"
OUT=$(cd -- "$OUT" && pwd -P)
[ -x "$FACTORY" ] || { echo "prta-qual: $FACTORY is not here" >&2; exit 4; }
for tool in sha256sum tar python3 git; do command -v "$tool" >/dev/null || { echo "prta-qual: $tool missing" >&2; exit 4; }; done

say() { printf '[prta-qual %s] %s\n' "$(date -u +%H:%M:%S)" "$*"; }

# 1. the job input: validated, and every file one the seed disc will carry
git -C "$JOB" rev-parse --git-dir >/dev/null 2>&1 || { echo "prta-qual: --job-dir is not a git repository (ci-jobvm ships git's file list)" >&2; exit 2; }
if ! job_json=$(python3 "$HERE/prta-receipt.py" job --job-dir "$JOB" 2> /tmp/prta-qual-job.err$$); then
    say "BLOCKED: $(cat /tmp/prta-qual-job.err$$)"; rm -f "/tmp/prta-qual-job.err$$"; exit 2
fi
rm -f "/tmp/prta-qual-job.err$$"
RUN_ID=$(printf '%s' "$job_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["run_id"])')
ART_PATH=$(printf '%s' "$job_json" | python3 -c 'import json,sys; print(json.load(sys.stdin)["artifact"]["path"])')
shipped=$(cd -- "$JOB" && git ls-files -co --exclude-standard)
for f in job.json inputs/SHA256SUMS "$ART_PATH"; do
    printf '%s\n' "$shipped" | grep -qxF "$f" || { say "BLOCKED: $f is not a file git ships from the job dir (ignored?) — it would not reach the VM"; exit 2; }
done
RUN_OUT=$OUT/$RUN_ID
[ ! -e "$RUN_OUT" ] || { say "BLOCKED: $RUN_OUT exists — a run id is used once; move it aside"; exit 2; }
install -d -m 700 "$RUN_OUT"
say "job $RUN_ID: artifact $ART_PATH $(python3 -c 'import json,sys; a=json.load(sys.stdin)["artifact"]; print(a["sha256"][:12], a["name"])' <<< "$job_json")"

# 2. the VM: the factory's shell, the prta image, no egress, evidence out
T0=$(date -u +%s)
set +e
"$FACTORY" shell --profile "$PROFILE" --dir "$JOB" --smp "$SMP" --mem "$MEM" --max-lifetime "$LIFE" \
    --no-egress --evidence /evidence --evidence-out "$RUN_OUT/evidence.tgz" \
    -- sudo -n /opt/prta/bin/prta-lab > "$RUN_OUT/factory.log" 2>&1
FACTORY_RC=$?
set -e
T1=$(date -u +%s)
say "factory exit $FACTORY_RC after $((T1 - T0)) s wall (host)"
grep -E '^ci-jobvm: (evidence|the VM was ended|local mode|egress)' "$RUN_OUT/factory.log" | sed 's/^/  /' || true

# 3. the evidence, as untrusted bytes: digest, safe listing, then unpack
EV=$RUN_OUT/evidence
VERDICT=125
if [ -s "$RUN_OUT/evidence.tgz" ]; then
    EV_SHA=$(sha256sum "$RUN_OUT/evidence.tgz" | cut -d' ' -f1)
    EV_BYTES=$(stat -c %s "$RUN_OUT/evidence.tgz")
    if tar -tzf "$RUN_OUT/evidence.tgz" | grep -qE '(^/|(^|/)\.\.(/|$))' ; then
        say "BLOCKED: the evidence archive names a path outside itself — not unpacked"
        VERDICT=2
    else
        install -d -m 700 "$EV"
        tar --no-same-owner --no-same-permissions -xzf "$RUN_OUT/evidence.tgz" -C "$EV"
        python3 "$HERE/prta-receipt.py" verify --evidence "$EV/evidence" --job-dir "$JOB" --profile "$PROFILE" \
            --out "$RUN_OUT/host-verdict.json" > "$RUN_OUT/verify.log" 2>&1
        VERDICT=$?
        say "host verify: $(python3 -c 'import json,sys; v=json.load(open(sys.argv[1])); print(v["verdict"], "—", "; ".join(v["reasons"][:4]) or "no reasons")' "$RUN_OUT/host-verdict.json" 2>/dev/null || echo "no verdict file")"
        say "guest receipt: $(python3 -c 'import json,sys; r=json.load(open(sys.argv[1])); print(json.dumps(r.get("verdict")), "tests", r.get("timings_s",{}).get("total"), "s total")' "$EV/evidence/receipt.json" 2>/dev/null || echo "none")"
    fi
else
    say "no evidence reached the host (see factory.log)"
    printf '{"schema": "amperstrand-prta-receipt/v1", "side": "host", "verdict": "BLOCKED", "reasons": ["no evidence reached the host"]}\n' > "$RUN_OUT/host-verdict.json"
    VERDICT=125
fi

# 4. the host's own record
WALL=$(sed -n 's/.*VM gone; layer deleted (wall \([0-9]*\) s).*/\1/p' "$RUN_OUT/factory.log" | tail -1)
python3 - "$RUN_OUT/host-receipt.json" "$RUN_ID" "$FACTORY_RC" "$WALL" "$((T1 - T0))" "${EV_SHA:-}" "${EV_BYTES:-0}" "$VERDICT" "$PROFILE" "$FACTORY" "${CI_JOBVM_STORE:-/var/lib/ci-jobvm/store}/golden-prta.qcow2.manifest" <<'PY'
import hashlib, json, os, sys, time
out, run_id, frc, wall, host_wall, ev_sha, ev_bytes, verdict, profile, factory, manifest = sys.argv[1:]
def sha(p):
    try:
        h = hashlib.sha256()
        with open(p, "rb") as f:
            for c in iter(lambda: f.read(1 << 20), b""): h.update(c)
        return h.hexdigest()
    except OSError: return None
json.dump({"schema": "amperstrand-prta-host-receipt/v1", "run_id": run_id, "finished_utc": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
           "factory_exit": int(frc), "vm_wall_s": int(wall) if wall else None, "host_wall_s": int(host_wall),
           "evidence": {"sha256": ev_sha or None, "bytes": int(ev_bytes)},
           "verdict": {0: "PASS", 1: "FAIL", 2: "BLOCKED", 3: "NOT_RUN"}.get(int(verdict), "BLOCKED"),
           "pins": {"profile_sha256": sha(profile), "ci_jobvm_sh_sha256": sha(factory), "image_manifest_sha256": sha(manifest) if os.path.exists(manifest) else None},
           "model_calls": 0, "model_tokens": 0,
           "note": "unsigned (D-25 separate): digest consistency, not cryptographic authority"}, open(out, "w"), indent=1, sort_keys=True)
PY
say "done: $RUN_OUT — $(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["verdict"])' "$RUN_OUT/host-receipt.json")"
exit "$VERDICT"
