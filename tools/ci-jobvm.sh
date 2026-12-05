#!/usr/bin/env bash
# ci-jobvm.sh — one throwaway VM per CI job (GitHub's runner model) on a QEMU host.
#
# A job VM exists for exactly one job. It boots a copy-on-write layer of a
# golden image, registers itself with a one-time (just-in-time) runner
# configuration, runs the job, powers off — and the layer is deleted. Nothing
# a job writes outlives it. The layer and the seed live in tmpfs only.
#
# Its network is QEMU user networking in RESTRICTED mode: the VM cannot reach
# the host, the site LAN, or the internet (measured 2026-12-05: not even a
# public IP address answers). Its one way out is tools/ci-jobvm-egress.py,
# wired in with guestfwd: deny-by-default, allowlisted, every decision
# logged. The host's own firewall, routes and NAT are not touched.
#
# On the live stick the same pieces apply; see docs/ci-jobvm.md.
#
# Usage:
#   tools/ci-jobvm.sh dry-run [--image IMAGE] [--smp N] [--mem MB]
#   tools/ci-jobvm.sh run --repo OWNER/NAME [--jobs N] [--label L]...
#                      [--image IMAGE] [--smp N] [--mem MB] [--disk-gb N]
#                      [--idle-timeout S] [--job-timeout S]
#   tools/ci-jobvm.sh status --repo OWNER/NAME
#   tools/ci-jobvm.sh clean [--repo OWNER/NAME]
#   tools/ci-jobvm.sh --self-test
#
#   dry-run   boot one job VM with no runner and no GitHub: it probes its own
#             network (allowlisted internet, host, site LAN, direct routes)
#             and powers off. Prints VERDICT: PASS/FAIL and the timings.
#   run       the factory: start a job VM, wait until its job has run and the
#             VM is gone, delete the layer. --jobs N (default 1) jobs total.
#             One VM at a time. A VM that waits --idle-timeout (default 1800
#             s) without a job is removed and replaced.
#   status    job-VM runners GitHub still knows for the repository.
#   clean     delete leftover layers (none may be running) and deregister
#             job-VM runners GitHub still lists.
#   --self-test  no root, no VM: the egress proxy's own self-test, the guest
#             scripts parse, a seed ISO is built and listed, a layer carries
#             its backing file.
#
#   --image   golden image (tools/ci-jobvm-image.sh); default
#               $CI_JOBVM_STORE/golden.qcow2. dry-run also accepts the bare
#               Debian cloud base (no runner in it).
#   --label   extra runner label (repeatable). Jobs target the default:
#               runs-on: [self-hosted, Linux, X64, ci-jobvm]
#   --smp/--mem/--disk-gb   VM size; defaults 4 vCPU / 4096 MB / 24 GB.
#
# Environment:
#   CI_JOBVM_STORE   persistent dir: base/, golden.qcow2, logs/ (default
#                    /root/src/ci-jobvm-store)
#   CI_JOBVM_RAM     tmpfs dir for per-job layers and seeds (default
#                    /dev/shm/ci-jobvm) — refused when it is not tmpfs
#
# Needs: root (KVM), qemu-system-x86_64, qemu-img, genisoimage, nc, socat,
# python3, gh (logged in as a repository admin — the JIT registration needs
# it).
#
# Exit codes: 0 ok; 1 a step or check failed; 2 usage; 3 prerequisite missing.
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'ci-jobvm: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
log() { printf 'ci-jobvm: %s\n' "$*"; }

STORE=${CI_JOBVM_STORE:-/root/src/ci-jobvm-store}
RAM=${CI_JOBVM_RAM:-/dev/shm/ci-jobvm}
GOLDEN=${CI_JOBVM_IMAGE:-$STORE/golden.qcow2}
BASE_IMAGE=$STORE/base/debian-13-genericcloud-amd64.qcow2
ALLOWLIST=$HERE/ci-jobvm-allow.list
LABEL=ci-jobvm
PROXY_IN_VM=10.0.2.100        # where the VM reaches the egress proxy (guestfwd)
SMP=4
MEM=4096
DISK_GB=24
JOBS=1
IDLE_TIMEOUT=1800
JOB_TIMEOUT=10800
REPO_SLUG=
EXTRA_LABELS=()
IMAGE=
QEMU_PID=
PROXY_PID=
CUR_ID=

# --- prerequisites -------------------------------------------------------------

need_cmds() {
    local c
    for c in "$@"; do command -v "$c" >/dev/null 2>&1 || { printf 'ci-jobvm: missing command: %s\n' "$c" >&2; exit 3; }; done
}
need_root() { [ "$(id -u)" = 0 ] || { printf 'ci-jobvm: run as root (KVM, tmpfs layers)\n' >&2; exit 3; }; }
need_tmpfs_ram() {
    mkdir -p "$RAM" && chmod 700 "$RAM"
    [ "$(findmnt -n -o FSTYPE -T "$RAM" 2>/dev/null)" = tmpfs ] \
        || die "$RAM is not tmpfs (CI_JOBVM_RAM): layers and seeds carry one-time secrets and must never reach a disk"
    local avail
    avail=$(df -BM --output=avail "$RAM" | awk 'NR==2{gsub(/M/,""); print $1}')
    [ "${avail:-0}" -ge $((MEM + 2048)) ] \
        || die "only ${avail:-?} MB free in $RAM; a ${MEM} MB job VM wants >= $((MEM + 2048)) MB"
}
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }

# --- guest scripts (user-data; cloud-init runs a "#!" user-data as a script) ----

guest_common() {
    # $1 = proxy port. Written to the console so the host sees the milestones.
    cat <<COMMON
#!/bin/sh
exec >/dev/console 2>&1
export https_proxy=http://$PROXY_IN_VM:$1 http_proxy=http://$PROXY_IN_VM:$1
export HTTPS_PROXY=http://$PROXY_IN_VM:$1 HTTP_PROXY=http://$PROXY_IN_VM:$1
export no_proxy=127.0.0.1,localhost NO_PROXY=127.0.0.1,localhost
echo "CI_JOBVM: boot complete at guest uptime \$(cut -d' ' -f1 /proc/uptime) s, \$(cat /etc/debian_version), \$(uname -srm)"
COMMON
}

guest_script_dry() {
    # $1 = proxy port, $2 = a host address to probe, $3 = a site-LAN address.
    # POSIX sh only: the guest's /bin/sh is dash (a bashism here is a dead VM).
    guest_common "$1"
    cat <<DRY
p() {
    label=\$1
    shift
    code=\$(curl -s -o /dev/null -m 15 -w '%{http_code}' "\$@" 2>/dev/null) && rc=0 || rc=\$?
    echo "CI_JOBVM: probe \$label rc=\$rc http=\$code"
}
p allow-api -x "\$https_proxy" https://api.github.com/zen
p allow-github -x "\$https_proxy" https://github.com/
p allow-debian -x "\$https_proxy" http://deb.debian.org/debian/dists/trixie/InRelease
p deny-other -x "\$https_proxy" http://example.com/
p deny-other-tls -x "\$https_proxy" https://example.com/
p deny-host -x "\$https_proxy" http://$2/
p deny-lan -x "\$https_proxy" http://$3/
p deny-direct-github --noproxy '*' https://github.com/
p deny-direct-host --noproxy '*' http://$2/
p deny-direct-github6 --noproxy '*' -6 https://github.com/
echo "CI_JOBVM: ipv6 global addresses: \$(ip -6 addr show scope global | grep -c inet6)"
echo "CI_JOBVM: DRY DONE"
systemctl poweroff
DRY
}

guest_script_run() {
    # $1 = proxy port, $2 = runner name; the one-time configuration on stdin
    # (stdin, not an argument: arguments are visible in the process list).
    guest_common "$1"
    cat <<RUN
install -d -m 700 -o runner -g runner /run/ci-jobvm
cat > /run/ci-jobvm/jit <<'CI_JOBVM_JIT'
RUN
    cat
    cat <<RUN
CI_JOBVM_JIT
chown runner:runner /run/ci-jobvm/jit && chmod 600 /run/ci-jobvm/jit
echo "CI_JOBVM: runner starting ($2)"
cd /opt/actions-runner
runuser -u runner -- env https_proxy="\$https_proxy" http_proxy="\$http_proxy" HTTPS_PROXY="\$HTTPS_PROXY" \
    HTTP_PROXY="\$HTTP_PROXY" no_proxy="\$no_proxy" NO_PROXY="\$NO_PROXY" \
    ./run.sh --jitconfig "\$(cat /run/ci-jobvm/jit)"
rc=\$?
rm -f /run/ci-jobvm/jit
echo "CI_JOBVM: runner exited rc=\$rc at guest uptime \$(cut -d' ' -f1 /proc/uptime) s"
systemctl poweroff
RUN
}

# --- VM lifecycle --------------------------------------------------------------

make_seed() {
    # $1 = job dir, holding user-data and meta-data. NoCloud (cidata).
    printf 'instance-id: %s\nlocal-hostname: ci-jobvm\n' "$(basename "$1")" > "$1/meta-data"
    (cd "$1" && genisoimage -quiet -output seed.iso -volid cidata -joliet -rock user-data meta-data >/dev/null 2>&1) \
        || die "could not write the seed ISO"
    [ -s "$1/seed.iso" ] || die "the seed ISO is empty"
    rm -f "$1/user-data"      # the one-time configuration now lives only in the ISO (tmpfs, dir 700)
}

start_vm() {
    # $1 = job dir, $2 = proxy port
    qemu-img create -q -f qcow2 -b "$IMAGE" -F qcow2 "$1/disk.qcow2" "${DISK_GB}G"
    : > "$1/serial.log"
    # restrict=on: no host, no site LAN, no internet — only guestfwd (the proxy).
    qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp "$SMP" -m "$MEM" \
        -drive file="$1/disk.qcow2,if=virtio,format=qcow2,discard=unmap" \
        -drive file="$1/seed.iso,if=virtio,media=cdrom,format=raw,readonly=on" \
        -nic "user,model=virtio-net-pci,restrict=on,ipv6=off,guestfwd=tcp:$PROXY_IN_VM:$2-cmd:nc 127.0.0.1 $2" \
        -display none -no-reboot -serial "file:$1/serial.log" \
        -monitor "unix:$1/monitor.sock,server,nowait" &
    QEMU_PID=$!
    echo "$QEMU_PID" > "$1/qemu.pid"
}

poweroff_vm() { [ -S "$1/monitor.sock" ] && { printf 'system_poweroff\n' | socat - "UNIX-CONNECT:$1/monitor.sock" >/dev/null 2>&1 || true; }; }

wait_vm() {
    # $1 = job dir. Echo the milestones; return when QEMU has exited. A VM that
    # overstays (no job within the idle timeout, or past its watchdog) is asked
    # once to power off and killed once if it does not within 60 s.
    local dir=$1 pid=$QEMU_PID start now total seen=0
    local watchdog=${VM_WATCHDOG:-$JOB_TIMEOUT} stop_at=0 reason=
    start=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        total=$(wc -l < "$dir/serial.log")
        if [ "$total" -gt "$seen" ]; then
            sed -n "$((seen + 1)),${total}p" "$dir/serial.log" \
                | grep -E 'CI_JOBVM:|Running job:|completed with result|Job result|A session for this runner already exists|Cannot connect' \
                | sed -E 's/^.*(CI_JOBVM:|Running job:|completed with result|Job result|A session for this runner already exists|Cannot connect)/\1/' \
                | cut -c1-170 || true
            seen=$total
        fi
        now=$(date +%s)
        if [ "$stop_at" = 0 ]; then
            if ! grep -q 'Running job:' "$dir/serial.log" && [ $((now - start)) -ge "$IDLE_TIMEOUT" ]; then
                reason="no job within ${IDLE_TIMEOUT} s"
            elif [ $((now - start)) -ge "$watchdog" ]; then
                reason="VM watchdog (${watchdog} s)"
            fi
            if [ -n "$reason" ]; then
                log "removing the job VM: $reason"
                poweroff_vm "$dir"
                stop_at=$((now + 60))
            fi
        elif [ "$now" -ge "$stop_at" ]; then
            log "VM did not power off within 60 s — killing it"
            kill "$pid" 2>/dev/null || true
            stop_at=$((now + 30))
        fi
        sleep 2
    done
    set +e
    wait "$pid"
    VM_RC=$?
    set -e
    VM_WALL=$(( $(date +%s) - start ))
}

teardown_vm() {
    # $1 = job dir (may be gone already). Keeps the serial log on disk: it
    # holds milestones only, never the one-time configuration.
    local dir=$1 pid
    if [ -n "${QEMU_PID:-}" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
        kill "$QEMU_PID" 2>/dev/null || true
        sleep 2
        kill -9 "$QEMU_PID" 2>/dev/null || true
        wait "$QEMU_PID" 2>/dev/null || true
    fi
    if [ -d "$dir" ]; then
        mkdir -p "$STORE/logs"
        cp -f "$dir/serial.log" "$STORE/logs/$(basename "$dir")-serial.log" 2>/dev/null || true
        rm -rf "$dir"
    fi
    QEMU_PID=
}

# --- GitHub side ---------------------------------------------------------------

mint_jit() {
    # $1 = repo, $2 = runner name. Prints the one-time configuration. Nothing
    # here is logged: the value is good for one registration within an hour.
    local l
    local args=(-X POST "repos/$1/actions/runners/generate-jitconfig" -H 'Accept: application/vnd.github+json'
        -f "name=$2" -F runner_group_id=1 -f work_folder=_work)
    for l in self-hosted Linux X64 "$LABEL" "${EXTRA_LABELS[@]}"; do args+=(-f "labels[]=$l"); done
    gh api "${args[@]}" --jq .encoded_jit_config
}
deregister() {
    # $1 = repo, $2 = runner name; $1 only (no $2): every job-VM runner.
    local id
    for id in $(gh api "repos/$1/actions/runners?per_page=100" \
        --jq ".runners[] | select(.name | startswith(\"${2:-$LABEL-}\")) | .id" 2>/dev/null); do
        gh api -X DELETE "repos/$1/actions/runners/$id" >/dev/null && log "deregistered leftover runner ${2:-$id}"
    done
    return 0
}

cleanup() {
    local rc=$?
    trap - EXIT INT TERM
    [ -n "$CUR_ID" ] && teardown_vm "$RAM/$CUR_ID"
    [ -n "$PROXY_PID" ] && kill "$PROXY_PID" 2>/dev/null
    [ -n "$REPO_SLUG" ] && [ -n "$CUR_ID" ] && deregister "$REPO_SLUG" "$CUR_ID"
    exit "$rc"
}

# --- commands ------------------------------------------------------------------

cmd_dry_run() {
    need_root
    need_cmds qemu-system-x86_64 qemu-img genisoimage nc socat python3
    IMAGE=${IMAGE:-$GOLDEN}
    [ -r "$IMAGE" ] || IMAGE=$BASE_IMAGE
    [ -r "$IMAGE" ] || { printf 'ci-jobvm: no image (looked for the golden image and %s)\n' "$BASE_IMAGE" >&2; exit 3; }
    local host_ip lan_ip port dir name
    host_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    lan_ip=$(ip route show default | awk '{print $3; exit}')
    [ -n "${host_ip:-}" ] && [ -n "${lan_ip:-}" ] || die "could not determine this host's address and its default gateway"
    need_tmpfs_ram
    VM_WATCHDOG=180
    port=$(free_port)
    mkdir -p "$RAM"
    : > "$RAM/dry-egress.log"
    python3 "$HERE/ci-jobvm-egress.py" --listen "127.0.0.1:$port" --allow "$ALLOWLIST" --log "$RAM/dry-egress.log" & PROXY_PID=$!
    trap cleanup EXIT INT TERM
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    name=dry-$(date +%s)
    dir=$RAM/$name
    CUR_ID=$name
    mkdir -m 700 "$dir"
    guest_script_dry "$port" "$host_ip" "$lan_ip" > "$dir/user-data"
    make_seed "$dir"
    log "dry run: booting $name from $(basename "$IMAGE") — ${SMP} vCPU, ${MEM} MB, layer in $RAM"
    start_vm "$dir" "$port"
    wait_vm "$dir"
    teardown_vm "$dir"
    CUR_ID=
    log "VM gone; layer deleted; wall ${VM_WALL:-?} s (qemu rc ${VM_RC:-?})"
    log "egress proxy decisions:"
    grep -E ' (ALLOW|DENY|FAIL) ' "$RAM/dry-egress.log" | sed -E 's/^[0-9T:Z-]+ /  /' || true
    rm -f "$RAM/dry-egress.log"
    python3 - "$STORE/logs/$name-serial.log" <<'PY'
import re, sys
text = open(sys.argv[1], errors="replace").read()
found = re.findall(r"CI_JOBVM: probe ([a-z0-9-]+) rc=(\d+) http=(\d+)", text)
probe = {label: (rc, http) for label, rc, http in found}
bad = []
for label in ("allow-api", "allow-github", "allow-debian"):
    if probe.get(label) != ("0", "200"):
        bad.append(f"{label}: got {probe.get(label)}, want rc=0 http=200")
for label in ("deny-other", "deny-host", "deny-lan"):
    if probe.get(label, ("?", "?"))[1] != "403":
        bad.append(f"{label}: got {probe.get(label)}, want http=403 (the proxy refuses)")
# a refused HTTPS tunnel (CONNECT) makes curl fail before it has a status code
if probe.get("deny-other-tls", ("0", "0"))[0] == "0":
    bad.append(f"deny-other-tls: got {probe.get('deny-other-tls')}, want a FAILED tunnel")
for label in ("deny-direct-github", "deny-direct-host", "deny-direct-github6"):
    if label not in probe:
        bad.append(f"{label}: no result")
    elif probe[label][0] == "0":
        bad.append(f"{label}: got {probe[label]}, want a FAILED connection (no direct route)")
v6 = re.search(r"ipv6 global addresses: (\d+)", text)
if v6 and v6.group(1) != "0":
    bad.append(f"global IPv6 addresses: {v6.group(1)}")
if "CI_JOBVM: DRY DONE" not in text:
    bad.append("the guest did not finish its probe script")
print("VERDICT: " + ("PASS" if not bad else "FAIL — " + "; ".join(bad)))
sys.exit(0 if not bad else 1)
PY
}

cmd_run() {
    need_root
    need_cmds qemu-system-x86_64 qemu-img genisoimage nc socat python3 gh
    [ -n "$REPO_SLUG" ] || usage
    IMAGE=${IMAGE:-$GOLDEN}
    [ -r "$IMAGE" ] || { printf 'ci-jobvm: no golden image at %s (tools/ci-jobvm-image.sh build --profile ...)\n' "$IMAGE" >&2; exit 3; }
    gh auth status >/dev/null 2>&1 || { printf 'ci-jobvm: gh is not logged in\n' >&2; exit 3; }
    need_tmpfs_ram
    local port done=0 id dir jit labels
    port=$(free_port)
    mkdir -p "$RAM"
    python3 "$HERE/ci-jobvm-egress.py" --listen "127.0.0.1:$port" --allow "$ALLOWLIST" --log "$RAM/egress.log" & PROXY_PID=$!
    trap cleanup EXIT INT TERM
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    local labels="$LABEL"
    [ ${#EXTRA_LABELS[@]} -gt 0 ] && labels="$LABEL, ${EXTRA_LABELS[*]}"
    log "factory: up to $JOBS job(s) for $REPO_SLUG on [self-hosted, Linux, X64, $labels]; egress allowlist $ALLOWLIST"
    while [ "$done" -lt "$JOBS" ]; do
        id="$LABEL-$(date -u +%Y%m%dT%H%M%SZ)-$$"
        dir=$RAM/$id
        CUR_ID=$id
        mkdir -m 700 "$dir"
        if ! jit=$(mint_jit "$REPO_SLUG" "$id"); then
            teardown_vm "$dir"; CUR_ID=
            die "could not mint a one-time runner configuration for $REPO_SLUG (needs a repository admin token)"
        fi
        printf '%s\n' "$jit" | guest_script_run "$port" "$id" > "$dir/user-data"
        unset jit
        make_seed "$dir"
        start_vm "$dir" "$port"
        log "job VM $id is booting and will wait for a job"
        wait_vm "$dir"
        teardown_vm "$dir"
        CUR_ID=
        if grep -q 'Running job:' "$STORE/logs/$id-serial.log"; then
            done=$((done + 1))
            log "job $done/$JOBS done: $(grep -oE 'Job [^ ]+ completed with result: [A-Za-z]+' "$STORE/logs/$id-serial.log" | tail -1); VM wall ${VM_WALL:-?} s; layer deleted"
        else
            log "VM $id ended without running a job (wall ${VM_WALL:-?} s); layer deleted"
        fi
        deregister "$REPO_SLUG" "$id"
    done
    log "factory finished: $done job(s). Egress decisions are in $RAM/egress.log"
}

cmd_status() {
    [ -n "$REPO_SLUG" ] || usage
    need_cmds gh
    gh api "repos/$REPO_SLUG/actions/runners?per_page=100" \
        --jq ".runners[] | select(.name | startswith(\"$LABEL-\")) | \"\(.name)  \(.status)  busy=\(.busy)  ephemeral=\(.ephemeral)\""
    log "layers in $RAM: $(find "$RAM" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l); job VMs running: $(pgrep -fc "qemu-system-x86_64.*$RAM/" || true)"
}

cmd_clean() {
    local d
    if pgrep -f "qemu-system-x86_64.*$RAM/" >/dev/null 2>&1; then
        die "a job VM is still running — stop the factory first (layers are in use)"
    fi
    for d in "$RAM"/*/; do
        [ -d "$d" ] || continue
        rm -rf "$d" && log "removed leftover layer $d"
    done
    [ -n "$REPO_SLUG" ] && deregister "$REPO_SLUG"
    return 0
}

guest_script_rehearsal() {
    # $1 = script, $2 = the stub dir. RUNS the guest script under the host's
    # /bin/sh with stub commands and the script's system paths redirected into
    # a sandbox, so a bashism ("Bad substitution"), a missing command or a
    # stray absolute path fails here instead of in a VM that then never shuts
    # down. (& in a sed replacement is the match itself: escape the ampersand.)
    local run=$1.rehearsal box=$1.box
    mkdir -p "$box/ci-run" "$box/runner"
    sed -e "s#exec >/dev/console 2>&1#exec >$1.out 2>\&1#" \
        -e "s#/run/ci-jobvm#$box/ci-run#g" -e "s#/opt/actions-runner#$box/runner#g" "$1" > "$run"
    PATH="$2:$PATH" sh "$run" || true      # its exit status is reported below, with the output
    grep -q 'STUB systemctl poweroff' "$1.out" || { echo "ci-jobvm: self-test: $(basename "$1") never reached poweroff:"; cat "$1.out"; return 1; }
    ! grep -qiE 'Bad substitution|not found|No such file|nonexistent' "$1.out" || { echo "ci-jobvm: self-test: $(basename "$1") hit a shell error:"; cat "$1.out"; return 1; }
}

cmd_self_test() {
    # tmp is global on purpose: the EXIT trap removes it after this function
    # has returned (a local would be unbound by then).
    local stub c
    need_cmds python3 sh
    tmp=$(mktemp -d)
    trap 'rm -rf "$tmp"' EXIT
    python3 "$HERE/ci-jobvm-egress.py" --self-test
    python3 - "$HERE/ci-jobvm-egress.py" "$ALLOWLIST" <<'PY'
import importlib.util, sys
spec = importlib.util.spec_from_file_location("egress", sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
e = m.load_allowlist(sys.argv[2])
# one assertion per host a runner or a Rust job cannot do without: a removed
# allowlist line must fail here, not as a mysterious job failure later
for host, port in (("github.com", 443), ("api.github.com", 443), ("codeload.github.com", 443),
                   ("pipelinesghubeus23.actions.githubusercontent.com", 443), ("objects.githubusercontent.com", 443),
                   ("raw.githubusercontent.com", 443), ("deb.debian.org", 80), ("deb.debian.org", 443),
                   ("static.rust-lang.org", 443), ("index.crates.io", 443), ("static.crates.io", 443),
                   ("sh.rustup.rs", 443), ("static.rustup.rs", 443)):
    assert m.allowed(host, port, e), (host, port)
for host, port in (("192.168.13.208", 80), ("example.com", 443), ("169.254.169.254", 80)):
    assert not m.allowed(host, port, e), host
print("ci-jobvm: self-test: allowlist %s ok (%d entries)" % (sys.argv[2].split("/")[-1], len(e)))
PY
    stub=$tmp/stubs
    mkdir -p "$stub"
    for c in curl ip systemctl runuser install; do
        printf '#!/bin/sh\necho "STUB %s $*"\nexit 0\n' "$c" > "$stub/$c"
        chmod +x "$stub/$c"
    done
    guest_script_dry 3128 192.0.2.9 192.0.2.1 > "$tmp/dry"
    printf 'Zm9vYmFy\n' | guest_script_run 3128 dry > "$tmp/run"   # a dummy configuration on stdin
    guest_script_rehearsal "$tmp/dry" "$stub"
    guest_script_rehearsal "$tmp/run" "$stub"
    echo "ci-jobvm: self-test: both guest scripts run to poweroff under $(readlink -f /bin/sh)"
    grep -q '^Zm9vYmFy$' "$tmp/run" && echo "ci-jobvm: self-test: the one-time configuration lands in the guest script"
    grep -q -- '--jitconfig "$(cat /run/ci-jobvm/jit)"' "$tmp/run" \
        && echo "ci-jobvm: self-test: the configuration is passed to the runner from a file, not an argument"
    if command -v genisoimage >/dev/null 2>&1 && command -v xorriso >/dev/null 2>&1; then
        cp "$tmp/dry" "$tmp/user-data"; printf 'instance-id: t\n' > "$tmp/meta-data"
        make_seed "$tmp"
        xorriso -indev "$tmp/seed.iso" -ls 2>/dev/null | grep -qiE 'user.?data' \
            && echo "ci-jobvm: self-test: seed ISO built and lists user-data"
        [ ! -e "$tmp/user-data" ] && echo "ci-jobvm: self-test: the plain user-data file is removed after seeding"
    else
        echo "ci-jobvm: self-test: seed ISO check skipped (genisoimage/xorriso missing)"
    fi
    if command -v qemu-img >/dev/null 2>&1; then
        qemu-img create -q -f raw "$tmp/base.raw" 1M
        qemu-img create -q -f qcow2 -b "$tmp/base.raw" -F raw "$tmp/layer.qcow2" 64M
        qemu-img info --backing-chain "$tmp/layer.qcow2" | grep -q "backing file: $tmp/base.raw" \
            && echo "ci-jobvm: self-test: a layer carries its backing file"
    else
        echo "ci-jobvm: self-test: layer check skipped (qemu-img missing)"
    fi
    trap 'rm -rf "$tmp"' EXIT
    log "self-test finished"
}

# --- argument parsing ----------------------------------------------------------

cmd=${1:-}
[ -n "$cmd" ] || usage
shift
case "$cmd" in
    -h|--help) usage ;;
    --self-test) cmd_self_test; exit $? ;;
    dry-run|run|status|clean) ;;
    *) printf 'ci-jobvm: unknown command: %s\n\n' "$cmd" >&2; usage ;;
esac

while [ $# -gt 0 ]; do
    case "$1" in
        --repo) REPO_SLUG=${2:?}; shift 2 ;;
        --jobs) JOBS=${2:?}; shift 2 ;;
        --label) EXTRA_LABELS+=("${2:?}"); shift 2 ;;
        --image) IMAGE=${2:?}; shift 2 ;;
        --smp) SMP=${2:?}; shift 2 ;;
        --mem) MEM=${2:?}; shift 2 ;;
        --disk-gb) DISK_GB=${2:?}; shift 2 ;;
        --idle-timeout) IDLE_TIMEOUT=${2:?}; shift 2 ;;
        --job-timeout) JOB_TIMEOUT=${2:?}; shift 2 ;;
        *) printf 'ci-jobvm: unknown option for %s: %s\n\n' "$cmd" "$1" >&2; usage ;;
    esac
done
case "$cmd" in
    dry-run) cmd_dry_run ;;
    run) cmd_run ;;
    status) cmd_status ;;
    clean) cmd_clean ;;
esac
