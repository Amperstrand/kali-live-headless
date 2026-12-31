#!/usr/bin/env bash
# prta-lab — the PRTA virtual lab inside one ci-jobvm guest, with no model in the loop.
#
# Runs as root in the outer guest (the one sudoers line the image carries:
# `runner ALL=(root) NOPASSWD: /opt/prta/bin/prta-lab`, no arguments, no environment).
# Everything it executes is pinned and digest-checked in the image; the one input it
# reads is the job directory ci-jobvm shipped (/home/runner/work: job.json, inputs/),
# which the job user owns — so it is validated, never executed, and the artifact it
# names is copied to a root-owned place and hashed before anything installs it.
#
# Phases, each marked on a timeline: job → preflight → prepare → start-poc → install
# → isolation sentinels → tests (the pinned run-local-tests.sh plan) → stop-poc →
# teardown check → receipt. Every exit path goes through the receipt stage, so the
# evidence is complete whatever happened. It lands in /evidence (receipt.json, junit/,
# logs/, metrics, timeline, SHA256SUMS); the factory ships it out over its data port.
#
# Exit = the receipt's overall verdict: 0 PASS, 1 FAIL, 2 BLOCKED, 3 NOT_RUN.
# Mutable lab state (lab home, PRTA copy with its .env/credentials, overlays, mint DB)
# lives under /opt/prta/run/<run-id> and is removed at the end — the image's
# /opt/prta/home.golden, /opt/prta/prta and /opt/prta/images are never written.
set -euo pipefail
export LC_ALL=C.UTF-8
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
OPT=/opt/prta
BIN=$OPT/bin
JOB=/home/runner/work
EV=/evidence
LAN_GW=192.168.13.1    # the site LAN's gateway: a sentinel this guest must not reach
PUB=1.1.1.1            # a public address: a sentinel this guest must not reach

mark() { printf '%s %s\n' "$1" "$(date -u +%s.%N)" >> "$EV/timeline.txt"; }
say() { printf '[prta-lab %s] %s\n' "$(date -u +%H:%M:%S)" "$*" | tee -a "$EV/logs/lab.log"; }

rm -rf "$EV"
install -d -m 700 "$EV" "$EV/logs" "$EV/junit"
: > "$EV/blockers.txt"
: > "$EV/metrics.csv"
mark begin
say "prta-lab: start $(date -u +%FT%TZ), image record $(sha256sum /etc/ci-jobvm/prta | cut -c1-12)"

RUN= LAB= LAB_STATE=none ISO=NOT_RUN ART_NAME= ART_SHA= RUN_ID=

sampler() {   # every 2 s: the lab's QEMU RSS, the guest's MemAvailable, the guest's CPU ticks
    local rss avail cpu
    while sleep 2; do
        rss=$(ps -o rss= -C qemu-system-x86_64 2>/dev/null | awk '{ s += $1 } END { print s + 0 }')
        avail=$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)
        cpu=$(awk 'NR == 1 { t = 0; for (i = 2; i <= NF; i++) t += $i; print t, $5 + $6 }' /proc/stat)
        printf '%s,%s,%s,%s\n' "$(date -u +%s)" "$rss" "$avail" "$cpu" >> "$EV/metrics.csv"
    done
}
sampler & SAMPLER=$!

stop_lab() {
    [ -n "$LAB" ] && [ "$LAB_STATE" = dirty ] || return 0
    ( cd "$RUN/prta" && timeout 240 python3 scripts/virtual-lab.py stop-poc --host localhost --workdir "$LAB" ) \
        >> "$EV/logs/stop-poc.log" 2>&1 || true
    LAB_STATE=clean
    mark stop_poc_done
}
teardown_check() {
    local q t m clean
    q=$(pgrep -c qemu-system-x86_64 || true); t=$(ip -o link show | grep -c -E 'tg-poc-(br|tap)' || true); m=$(pgrep -fc cdk-mintd || true)
    clean=false; [ "$q$t$m" = 000 ] && clean=true
    printf '{"qemu": %s, "tap_links": %s, "mint": %s, "clean": %s}\n' "$q" "$t" "$m" "$clean" > "$EV/teardown.json"
    mark teardown_done
}
summarize() {   # timings.json (every phase + total) and metrics.json (peaks, cpu, scratch, teardown)
    python3 - "$EV" <<'PY'
import csv, json, os, sys
ev = sys.argv[1]
tl = {}
for line in open(os.path.join(ev, "timeline.txt")):
    k, v = line.split(); tl.setdefault(k, float(v))
def d(a, b): return round(tl[b] - tl[a], 3) if a in tl and b in tl else None
phases = {"job": ("begin", "job_done"), "preflight": ("job_done", "preflight_done"), "prepare": ("preflight_done", "prepare_done"),
          "start_poc": ("prepare_done", "start_poc_done"), "install": ("start_poc_done", "install_done"),
          "isolation": ("install_done", "isolation_done"), "tests": ("install_done", "tests_done"),
          "stop_poc": ("tests_done", "stop_poc_done"), "teardown": ("stop_poc_done", "teardown_done")}
t = {k: d(*v) for k, v in phases.items()}
t["cold_to_tests"] = d("begin", "tests_done"); t["total"] = round(tl["receipt"] - tl["begin"], 3)
json.dump(t, open(os.path.join(ev, "timings.json"), "w"), indent=1)
rows = [r for r in csv.reader(open(os.path.join(ev, "metrics.csv"))) if len(r) == 4]
m = {"samples": len(rows)}
if rows:
    rss = [int(r[1]) for r in rows]; av = [int(r[2]) for r in rows]
    c0, c1 = rows[0][3].split(), rows[-1][3].split()
    tot, idle = int(c1[0]) - int(c0[0]), int(c1[1]) - int(c0[1])
    m.update(peak_qemu_rss_mb=round(max(rss) / 1024), min_mem_available_mb=round(min(av) / 1024),
             cpu_seconds=round(tot / os.sysconf("SC_CLK_TCK"), 1), cpu_busy_fraction=round(1 - idle / max(1, tot), 3))
for name in ("scratch.json", "teardown.json"):
    try: m.update(json.load(open(os.path.join(ev, name))))
    except Exception: m[name[:-5]] = None
json.dump(m, open(os.path.join(ev, "metrics.json"), "w"), indent=1)
PY
}
receipt_stage() {   # $1 = the exit code so far (the lab's verdict before the tests' own)
    stop_lab
    [ -s "$EV/blockers.txt" ] || teardown_check
    if [ -n "$LAB" ] && [ -d "$LAB" ]; then du -sb "$LAB" | awk '{ printf "{\"scratch_bytes\": %s}\n", $1 }' > "$EV/scratch.json"; fi
    kill "$SAMPLER" 2>/dev/null || true; wait "$SAMPLER" 2>/dev/null || true
    [ -n "$RUN" ] && rm -rf "$RUN"
    mark receipt
    summarize
    local bl; bl=$(tr '\n' '|' < "$EV/blockers.txt")
    python3 "$BIN/prta-receipt.py" build --job-dir "$JOB" --evidence "$EV" --junit-dir "$EV/junit" \
        --metrics "$EV/metrics.json" --timings "$EV/timings.json" --blockers "${bl%|}" --isolation "$ISO" \
        > "$EV/logs/receipt-build.log" 2>&1 || true
    if [ -f "$EV/receipt.json" ]; then
        say "verdict: $(jq -c .verdict "$EV/receipt.json"); evidence: $(find "$EV" -type f | wc -l) files, $(du -sb "$EV" | cut -f1) bytes"
        exit "$(jq -r '.verdict.overall' "$EV/receipt.json" | awk '{ if ($1=="PASS") print 0; else if ($1=="FAIL") print 1; else if ($1=="NOT_RUN") print 3; else print 2 }')"
    fi
    say "BLOCKED: no receipt could be built: $(tail -c 300 "$EV/logs/receipt-build.log")"
    exit 2
}
bail() {   # $1 = BLOCKED|NOT_RUN, rest = the reason; the receipt says it, the exit code carries it
    echo "$2" >> "$EV/blockers.txt"; say "$1: $2"; receipt_stage "$1"
}
trap 'stop_lab; kill "$SAMPLER" 2>/dev/null || true; [ -n "$RUN" ] && rm -rf "$RUN"' EXIT

# ---- 1. the job input: validated, then the artifact copied and hashed ----
if ! job_json=$(python3 "$BIN/prta-receipt.py" job --job-dir "$JOB" 2> "$EV/logs/job.err"); then
    mark job_done; bail BLOCKED "job input invalid: $(head -c 300 "$EV/logs/job.err" | tr '\n' ' ')"
fi
mark job_done
RUN_ID=$(printf '%s' "$job_json" | jq -r .run_id)
ART_NAME=$(printf '%s' "$job_json" | jq -r .artifact.name)
ART_SHA=$(printf '%s' "$job_json" | jq -r .artifact.sha256)
ART_PATH=$(printf '%s' "$job_json" | jq -r .artifact.path)
RUN=$OPT/run/$RUN_ID
install -d -m 700 "$RUN"
install -m 0644 "$JOB/$ART_PATH" "$RUN/$ART_NAME"
got=$(sha256sum "$RUN/$ART_NAME" | cut -d' ' -f1)
[ "$got" = "$ART_SHA" ] || bail BLOCKED "artifact digest $got is not the job's $ART_SHA"
say "job $RUN_ID: artifact $ART_NAME sha256 $ART_SHA ($(stat -c %s "$RUN/$ART_NAME") bytes)"
printf '{"run_id": "%s", "artifact": {"name": "%s", "sha256": "%s", "size": %s}}\n' "$RUN_ID" "$ART_NAME" "$ART_SHA" "$(stat -c %s "$RUN/$ART_NAME")" > "$EV/job-bound.json"

# ---- 2. preflight: pins, digests, nested KVM, memory, the client's packages ----
python3 "$BIN/prta-preflight.py" --mode guest --format json > "$EV/preflight.json" 2> "$EV/logs/preflight.err" || true
if [ "$(jq -r .verdict "$EV/preflight.json" 2>/dev/null)" != READY ]; then
    jq -r '.reasons[]?' "$EV/preflight.json" 2>/dev/null | sed 's/^/preflight: /' >> "$EV/blockers.txt" || echo "preflight: no verdict ($(head -c 200 "$EV/logs/preflight.err"))" >> "$EV/blockers.txt"
    bail NOT_RUN "preflight $(jq -r .verdict "$EV/preflight.json" 2>/dev/null || echo none)"
fi
mark preflight_done

# ---- 3. a pristine lab: a fresh home, a fresh copy of PRTA (its import-time writes land there) ----
export HOME=$RUN/home
cp -a "$OPT/home.golden" "$HOME" && chown -R root:root "$HOME"
cp -a "$OPT/prta" "$RUN/prta"
LAB=$HOME/tollgate-virtual-lab
install -d "$LAB/images" "$LAB/overlays"
ln "$OPT/images/$(jq -r .pins.PRTA_OPENWRT_IMAGE "$EV/preflight.json")" "$LAB/images/"
ln "$OPT/images/$(jq -r .pins.PRTA_DEBIAN_IMAGE "$EV/preflight.json")" "$LAB/images/"
cp --sparse=always "$OPT/images/client-provisioned.qcow2" "$LAB/overlays/debian-client.qcow2"
# prepare-image names the pinned version explicitly: PRTA's DEFAULT_OPENWRT_VERSION is 24.10.1
# (D-110: 25.12.7 is the floor), and the image file name derives from it.
( cd "$RUN/prta" && python3 scripts/virtual-lab.py prepare-image --openwrt-version "$(jq -r .pins.PRTA_OPENWRT_VERSION "$EV/preflight.json")" --host localhost --workdir "$LAB" ) > "$EV/logs/prepare-image.log" 2>&1 \
    || bail BLOCKED "prepare-image failed (logs/prepare-image.log: $(tail -1 "$EV/logs/prepare-image.log" | head -c 160))"
( cd "$RUN/prta" && python3 scripts/virtual-lab.py prepare-debian --host localhost --workdir "$LAB" ) > "$EV/logs/prepare-debian.log" 2>&1 \
    || bail BLOCKED "prepare-debian failed (logs/prepare-debian.log: $(tail -1 "$EV/logs/prepare-debian.log" | head -c 160))"
mark prepare_done

# ---- 4. cold start: the router fresh, the client ephemeral on the provisioned overlay ----
LAB_STATE=dirty
( cd "$RUN/prta" && timeout 900 python3 scripts/virtual-lab.py start-poc --host localhost --workdir "$LAB" --fresh --ephemeral-client ) > "$EV/logs/start-poc.log" 2>&1 \
    || bail BLOCKED "start-poc failed (logs/start-poc.log: $(tail -1 "$EV/logs/start-poc.log" | head -c 160))"
mark start_poc_done

# ---- 5. the artifact under test, installed into the inner router ----
( cd "$RUN/prta" && timeout 300 python3 scripts/virtual-lab.py install-package --package "$RUN/$ART_NAME" --host localhost --workdir "$LAB" ) > "$EV/logs/install-package.log" 2>&1 \
    || bail BLOCKED "install-package failed (logs/install-package.log: $(tail -1 "$EV/logs/install-package.log" | head -c 160))"
mark install_done

# ---- 6. isolation sentinels: the denied must fail, the lab's own path must work ----
PW=$(jq -r .password "$RUN/prta/credentials/virtual-lab-credentials.json")
cssh() { sshpass -p "$PW" ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=8 root@10.99.99.100 "$@"; }
denied() { local n=$1; shift; if "$@" > "$EV/logs/sentinel-$n.log" 2>&1; then echo 1; else echo 0; fi; }
o_pub=$(denied guest_public curl -sS --max-time 8 -o /dev/null "http://$PUB/")
o_lan=$(denied guest_lan curl -sS --max-time 8 -o /dev/null "http://$LAN_GW/")
o_dns=$(denied guest_dns getent hosts github.com)
c_pub=$(denied client_public cssh "curl -sS --max-time 10 -o /dev/null http://$PUB/")
c_lan=$(denied client_lan cssh "curl -sS --max-time 10 -o /dev/null http://$LAN_GW/")
c_dns=$(denied client_dns cssh "getent hosts example.com")
o_router=$(curl -sf --max-time 8 -o /dev/null http://10.99.99.1/ && echo 1 || echo 0)
c_router=$(cssh "curl -sf --max-time 8 -o /dev/null http://10.99.99.1/" > /dev/null 2>&1 && echo 1 || echo 0)
printf '{"guest_public_denied": %s, "guest_lan_denied": %s, "guest_dns_denied": %s, "client_public_denied": %s, "client_lan_denied": %s, "client_dns_denied": %s, "guest_router_reachable": %s, "client_router_reachable": %s}\n' \
    "$o_pub" "$o_lan" "$o_dns" "$c_pub" "$c_lan" "$c_dns" "$o_router" "$c_router" > "$EV/isolation.json"
ISO=FAIL; [ "$o_pub$o_lan$o_dns$c_pub$c_lan$c_dns" = 111111 ] && [ "$o_router$c_router" = 11 ] && ISO=PASS
say "isolation sentinels: $ISO"
mark isolation_done

# ---- 7. the pinned plan through PRTA's own runner (it starts the FakeWallet mint, configures the DUT, runs pytest per file) ----
set +e
( cd "$RUN/prta" && LOCAL_TEST_FILE_BUDGET="${LOCAL_TEST_FILE_BUDGET:-300}" timeout 2000 scripts/run-local-tests.sh $(jq -r .plan[] "$EV/preflight.json") ) > "$EV/logs/run-local-tests.log" 2>&1
TESTS_RC=$?
set -e
say "run-local-tests.sh exit $TESTS_RC"
mkdir -p /tmp/local-suite-junit; cp /tmp/local-suite-junit/*.xml "$EV/junit/" 2>/dev/null || true
[ -f /tmp/local-suite-junit.xml ] && cp /tmp/local-suite-junit.xml "$EV/junit/" || true
cp /tmp/cdk-mintd-local.log "$EV/logs/" 2>/dev/null || true
mark tests_done
[ -n "$(ls "$EV/junit" 2>/dev/null)" ] || echo "no junit was written: the tests did not run to a report (see logs/run-local-tests.log)" >> "$EV/blockers.txt"

# ---- 8. receipt (it stops the lab, checks the teardown, summarizes, and exits with the verdict) ----
receipt_stage 0
