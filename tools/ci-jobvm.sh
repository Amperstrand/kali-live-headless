#!/usr/bin/env bash
# ci-jobvm.sh — one throwaway VM per CI job (GitHub's runner model) on a QEMU host.
#
# A job VM exists for exactly one job. It boots a copy-on-write layer of a
# golden image, registers itself with a one-time (just-in-time) runner
# configuration, runs the job, powers off — and the layer is deleted. Nothing
# a job writes outlives it. The layer and the seed live in tmpfs only.
#
# Four walls, each one measured:
#   1. The VM's network is QEMU user networking in RESTRICTED mode: it cannot
#      reach the host, the site LAN, or the internet (not even a public IP
#      address answers). Its one way out is tools/ci-jobvm-egress.py, wired in
#      with guestfwd: deny-by-default, allowlisted by host name, the name
#      resolved first and only public addresses connected to, every decision
#      logged.
#   2. Everything of the factory — the VM, the proxy, its own GitHub calls —
#      runs in a network namespace whose ONLY route is a WireGuard tunnel to
#      the hub. No tunnel, no network: the tool refuses to start a job unless,
#      from inside that namespace, the internet reports the hub's address.
#      The host's own firewall, routes and NAT are not touched.
#   3. The proxy and QEMU run as an unprivileged system user (group kvm), not
#      as root. The golden image is read-only to that user.
#   4. The runner user inside the VM has no sudo.
#
# Built for untrusted jobs; on the live stick the same pieces apply, see
# docs/ci-jobvm.md.
#
# Usage:
#   tools/ci-jobvm.sh install
#   tools/ci-jobvm.sh net-up | net-down | net-status
#   tools/ci-jobvm.sh image base
#   tools/ci-jobvm.sh image build --profile FILE [--smp N] [--mem MB]
#   tools/ci-jobvm.sh image verify [--image IMAGE]
#   tools/ci-jobvm.sh image info [--image IMAGE]
#   tools/ci-jobvm.sh dry-run [--image IMAGE] [--smp N] [--mem MB]
#   tools/ci-jobvm.sh run --repo OWNER/NAME [--jobs N] [--label L]...
#                      [--image IMAGE] [--smp N] [--mem MB] [--disk-gb N]
#                      [--idle-timeout S] [--job-timeout S]
#   tools/ci-jobvm.sh status --repo OWNER/NAME
#   tools/ci-jobvm.sh clean [--repo OWNER/NAME]
#   tools/ci-jobvm.sh --self-test
#
#   install        once, as root: the system user that runs the proxy and the
#                  VMs (member of the kvm group, nothing else), the proxy and
#                  the allowlist in /usr/local/lib/ci-jobvm (readable by that
#                  user), the store in /var/lib/ci-jobvm. Re-run after
#                  editing the proxy or the allowlist.
#   net-up        the CI network: a namespace whose only route is a WireGuard
#                  tunnel to the hub. By hand, per boot. The tunnel's own key
#                  is /etc/wireguard/wgci.key; the hub's key is pinned below.
#   net-down      remove it (nothing of the factory may be running).
#   net-status    handshake, routes, and the address the internet sees.
#   net-pin       pin the hub's public address on this machine (once).
#   image base    download the Debian cloud base and verify it against the
#                 SHA-512 pinned in this script (once; ~350 MB).
#   image build   build the golden image: boot a build VM from the base with
#                 the same restricted network and proxy as a job VM, install
#                 what the profile lists (packages, the runner — verified by
#                 its published digest —, the Rust toolchain, a crates cache),
#                 clean it, and capture it. Writes golden-<profile>.qcow2,
#                 points golden.qcow2 at it, and records a manifest.
#   image script  print the build VM's script for a profile — what `image
#                 build` runs in the guest. For reading, and for `sh -n`.
#   image verify  boot the golden image as a job does (layer in tmpfs, no
#                 network at all) and check what every job depends on: the
#                 runner's listener starts, rustc and targets, the runner user
#                 has no sudo. Every build ends with this; VERDICT: PASS/FAIL.
#   image info    what a golden image is made of (its manifest).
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
#   --image   golden image; default $CI_JOBVM_STORE/golden.qcow2 (the newest
#               build). dry-run also accepts the bare Debian cloud base.
#   --profile for image build: tools/ci-jobvm-profiles/<project>.sh
#   --label   extra runner label (repeatable). Jobs target the default:
#               runs-on: [self-hosted, Linux, X64, ci-jobvm]
#   --smp/--mem/--disk-gb   VM size; defaults 4 vCPU / 4096 MB / 24 GB.
#
# Environment (defaults):
#   CI_JOBVM_STORE    /var/lib/ci-jobvm/store   base/, golden*.qcow2, logs/
#   CI_JOBVM_RAM      /dev/shm/ci-jobvm          per-job layers and seeds (tmpfs only)
#   CI_JOBVM_LIB      /usr/local/lib/ci-jobvm    the proxy + allowlist the VM user runs
#   CI_JOBVM_NS       ci-jobvm                   the network namespace
#   CI_JOBVM_GH_TOKEN (or _FILE)  the registration credential for `run`: a token
#                     for ONE repository. Without it, whatever gh is logged in as.
#   CI_JOBVM_EXIT_IP  (else /etc/ci-jobvm/exit-ip) the hub's public address — the
#                     only address CI traffic may leave as. NOT in this file:
#                     the hub's address is not committed to a public repository.
#                     `tools/ci-jobvm.sh net-pin` resolves the hub's name,
#                     checks the result is a public address, and pins it.
#
# Needs: root (KVM, netns), qemu-system-x86_64, qemu-img, genisoimage, nc,
# socat, setpriv, python3, wireguard-tools, curl, gh (logged in as a
# repository admin — the JIT registration needs it).
#
# Exit codes: 0 ok; 1 a step or check failed; 2 usage; 3 prerequisite missing.
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'ci-jobvm: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
log() { printf 'ci-jobvm: %s\n' "$*"; }

STORE=${CI_JOBVM_STORE:-/var/lib/ci-jobvm/store}
RAM=${CI_JOBVM_RAM:-/dev/shm/ci-jobvm}
LIB=${CI_JOBVM_LIB:-/usr/local/lib/ci-jobvm}
VM_USER=ci-jobvm
VM_USER_CMD=(setpriv --reuid="$VM_USER" --regid="$VM_USER" --init-groups)
NS=${CI_JOBVM_NS:-ci-jobvm}
WG_IF=wgci
WG_KEY=/etc/wireguard/wgci.key
# The hub's CI tunnel. Its public key is PINNED: a different key is a
# different server, and the tunnel must not come up with it.
WG_HUB_PUB=${CI_JOBVM_WG_HUB_PUB:-3cleVsgwwwutvW9jS8sMU3efcHUrgyENLBS66TBb5gE=}
WG_HUB_ENDPOINT=${CI_JOBVM_WG_HUB_ENDPOINT:-inr2.cashu.exchange:51823}
WG_ADDR=10.99.2.2                 # this machine's /32 in the CI tunnel (the hub is 10.99.2.1)
EXIT_IP=${CI_JOBVM_EXIT_IP:-}               # the hub's public address; net-pin writes it down
EXIT_IP_FILE=/etc/ci-jobvm/exit-ip
WG_DNS=${CI_JOBVM_DNS:-9.9.9.9 149.112.112.112}
GOLDEN=${CI_JOBVM_IMAGE:-$STORE/golden.qcow2}
BASE_IMAGE=$STORE/base/debian-13-genericcloud-amd64.qcow2
BASE_NAME=debian-13-genericcloud-amd64.qcow2
BASE_DIR_URL=https://cloud.debian.org/images/cloud/trixie/latest
# Pinned 2026-12-05 from $BASE_DIR_URL/SHA512SUMS (fetched over TLS; the
# directory publishes no detached signature). The base is what every golden
# image is built from, so a different file must never be accepted silently.
BASE_SHA512=f5bb8e84eb2b99de53f38b2cfaad68364bdcebace3007235c367678f03b628d18b09fc20ee214c25c85a6f3e6eb4cdb68fce9978337e8939ca1f35d76ecf8407
PROFILE=
PROFILE_FILE=
IMAGE_CMD=
ARGS=("$@")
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
    mkdir -p "$RAM" && chmod 755 "$RAM"      # job dirs are 700 and belong to the VM user
    [ "$(findmnt -n -o FSTYPE -T "$RAM" 2>/dev/null)" = tmpfs ] \
        || die "$RAM is not tmpfs (CI_JOBVM_RAM): layers and seeds carry one-time secrets and must never reach a disk"
    local avail
    avail=$(df -BM --output=avail "$RAM" | awk 'NR==2{gsub(/M/,""); print $1}')
    [ "${avail:-0}" -ge $((MEM + 2048)) ] \
        || die "only ${avail:-?} MB free in $RAM; a ${MEM} MB job VM wants >= $((MEM + 2048)) MB"
}
free_port() { python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1", 0)); print(s.getsockname()[1])'; }
ns_running() { ip netns list 2>/dev/null | grep -qw "$NS"; }
vm_count() { ps -eo user,comm --no-headers | awk -v u="$VM_USER" '$1 == u && $2 ~ /^qemu-system/' | wc -l; }

allowlist_missing_entries() {
    # $1 = a candidate allowlist, $2 = the list it must contain in full.
    # Prints the entries of $2 that $1 lacks (entry = a non-comment line).
    grep -vE '^[[:space:]]*(#|$)' "$2" | grep -vxFf <(grep -vE '^[[:space:]]*(#|$)' "$1") || true
}

prepare_allowlist() {
    # A project may need hosts the default list has not (CI_JOBVM_ALLOWLIST).
    # Such a list may only ADD: every default entry must be in it, so the
    # boundary a job VM can rely on is the same everywhere. Widening egress is
    # a decision, so it is per factory run and never an edit of the installed
    # default: checked here, copied to where the unprivileged proxy can read
    # it (it could not read a file under an operator's home), removed on exit.
    local n_def n_new missing
    [ -n "${CI_JOBVM_ALLOWLIST:-}" ] || return 0
    rm -f "$LIB/ci-jobvm-allow.list.run"      # a copy left by an interrupted run
    [ -r "$CI_JOBVM_ALLOWLIST" ] || die "CI_JOBVM_ALLOWLIST is not readable: $CI_JOBVM_ALLOWLIST"
    missing=$(allowlist_missing_entries "$CI_JOBVM_ALLOWLIST" "$HERE/ci-jobvm-allow.list")
    [ -z "$missing" ] || die "CI_JOBVM_ALLOWLIST may add to the default list, not remove from it; missing: $(printf '%s' "$missing" | tr '\n' ' ')"
    ALLOWLIST=$LIB/ci-jobvm-allow.list.run
    install -m 644 "$CI_JOBVM_ALLOWLIST" "$ALLOWLIST"
    n_def=$(grep -cvE '^[[:space:]]*(#|$)' "$HERE/ci-jobvm-allow.list")
    n_new=$(grep -cvE '^[[:space:]]*(#|$)' "$ALLOWLIST")
    log "egress allowlist for this factory run: $CI_JOBVM_ALLOWLIST — $n_new entries (the default: $n_def); added: $(comm -13 <(grep -vE '^[[:space:]]*(#|$)' "$HERE/ci-jobvm-allow.list" | sort) <(grep -vE '^[[:space:]]*(#|$)' "$ALLOWLIST" | sort) | tr '\n' ' ')"
}

start_proxy() {
    # $1 = port, $2 = the decision log. Root opens it and hands it to the
    # proxy as its standard error: the proxy runs as the unprivileged VM user
    # and must neither open nor own it (no --log: that would re-open the path).
    # Inside the namespace its 127.0.0.1 is the namespace's own: nothing
    # outside can reach the proxy.
    [ -r "$LIB/ci-jobvm-egress.py" ] || { printf 'ci-jobvm: %s is missing — tools/ci-jobvm.sh install\n' "$LIB/ci-jobvm-egress.py" >&2; exit 3; }
    "${VM_USER_CMD[@]}" python3 "$LIB/ci-jobvm-egress.py" --listen "127.0.0.1:$1" \
        --allow "$LIB/ci-jobvm-allow.list" 2>>"$2" &
    PROXY_PID=$!
}

load_exit_ip() {
    # $1 = "required" makes a missing pin fatal.
    [ -n "$EXIT_IP" ] || EXIT_IP=$(head -n 1 "$EXIT_IP_FILE" 2>/dev/null || true)
    if [ -z "$EXIT_IP" ] && [ "${1:-}" = required ]; then
        die "no expected exit address pinned — tools/ci-jobvm.sh net-pin (or set CI_JOBVM_EXIT_IP)"
    fi
}

cmd_net_pin() {
    # Resolves the hub's name and pins the address as the only address CI
    # traffic may leave as. Check it out of band once (on the hub:
    # curl -s https://api.ipify.org): a wrong pin makes every job refuse to run.
    need_root
    need_cmds getent install python3
    local host=${1:-} ip
    [ -n "$host" ] || host=${WG_HUB_ENDPOINT%:*}
    ip=$(getent hosts "$host" | awk '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {print $1; exit}')
    [ -n "${ip:-}" ] || die "could not resolve $host"
    python3 -c 'import ipaddress, sys; a = ipaddress.ip_address(sys.argv[1]); sys.exit(0 if a.is_global else 1)' "$ip" \
        || die "$host resolves to $ip, which is not a public address — not pinning it"
    install -d -m 755 /etc/ci-jobvm
    printf '%s\n' "$ip" > "$EXIT_IP_FILE.tmp" && chmod 644 "$EXIT_IP_FILE.tmp" && mv -f "$EXIT_IP_FILE.tmp" "$EXIT_IP_FILE"
    log "exit address pinned: $ip (from $host) — the only address CI traffic may leave as"
}

need_tunnel() {
    # Fail closed: no job without the tunnel, and no job unless the internet
    # reports the hub's address for this namespace.
    ns_running || die "no CI network: the namespace $NS is not up (tools/ci-jobvm.sh net-up)"
    [ -n "${CI_JOBVM_IN_NS:-}" ] || die "this command must run inside the namespace $NS"
    load_exit_ip required
    local seen
    seen=$(curl -fsS -m 15 https://api.ipify.org 2>/dev/null) \
        || die "no egress through the tunnel (no handshake with the hub?) — not starting"
    [ "$seen" = "$EXIT_IP" ] || die "CI egress is $seen, not the hub's $EXIT_IP — refusing to run"
}

cmd_install() {
    need_root
    need_cmds install useradd usermod setpriv
    id "$VM_USER" >/dev/null 2>&1 || useradd --system --user-group --no-create-home --shell /usr/sbin/nologin "$VM_USER"
    getent group kvm >/dev/null || die "no kvm group on this host"
    usermod -a -G kvm "$VM_USER"
    install -d -m 755 "$LIB" "$STORE" "$STORE/logs" "$STORE/base" "$STORE/build"
    install -m 755 "$HERE/ci-jobvm-egress.py" "$LIB/ci-jobvm-egress.py"
    install -m 644 "$HERE/ci-jobvm-allow.list" "$LIB/ci-jobvm-allow.list"
    log "installed: user $VM_USER ($(id -nG "$VM_USER")), proxy + allowlist in $LIB, store $STORE"
}

cmd_net_up() {
    need_root
    need_cmds ip wg
    [ -r "$WG_KEY" ] || die "no client key at $WG_KEY — create it (wg genkey) and register its public key as a /32 peer on the hub's $WG_IF"
    if ns_running; then log "namespace $NS is already up"; cmd_net_status; return 0; fi
    ip link show "$WG_IF" >/dev/null 2>&1 && die "an interface $WG_IF exists outside the namespace — remove it first"
    ip netns add "$NS"
    # Created and brought up HERE so its UDP socket lives in the host's own
    # namespace and reaches the hub over the site uplink; then moved in. Inside,
    # the tunnel is the only route: if it is down, nothing gets out at all.
    ip link add "$WG_IF" type wireguard
    wg set "$WG_IF" private-key "$WG_KEY"
    wg set "$WG_IF" peer "$WG_HUB_PUB" endpoint "$WG_HUB_ENDPOINT" allowed-ips 0.0.0.0/0 persistent-keepalive 25
    ip link set dev "$WG_IF" mtu 1420 up
    ip link set "$WG_IF" netns "$NS"
    ip netns exec "$NS" ip link set lo up
    ip netns exec "$NS" ip addr add "$WG_ADDR/32" dev "$WG_IF"
    ip netns exec "$NS" ip link set "$WG_IF" up
    ip netns exec "$NS" ip route add default dev "$WG_IF"
    mkdir -p "/etc/netns/$NS"
    : > "/etc/netns/$NS/resolv.conf"
    local d
    for d in $WG_DNS; do printf 'nameserver %s\n' "$d" >> "/etc/netns/$NS/resolv.conf"; done
    log "namespace $NS is up: its only route is $WG_IF -> $WG_HUB_ENDPOINT"
    cmd_net_status
}

cmd_net_down() {
    need_root
    need_cmds ip
    ns_running || { log "namespace $NS is not up"; return 0; }
    if [ "$(vm_count)" != 0 ] || ps -eo user,args --no-headers | awk -v u="$VM_USER" '$1 == u && $3 ~ /ci-jobvm-egress/' | grep -q .; then
        die "a job VM or the egress proxy is running — stop the factory first"
    fi
    ip netns exec "$NS" ip link del "$WG_IF" 2>/dev/null || true
    ip netns del "$NS"
    log "namespace $NS removed (its interface went with it)"
}

cmd_net_status() {
    need_cmds ip wg curl
    if ! ns_running; then log "namespace $NS is not up"; return 1; fi
    local hs seen age
    load_exit_ip
    hs=$(ip netns exec "$NS" wg show "$WG_IF" latest-handshakes 2>/dev/null | awk '{print $2}')
    if [ -n "${hs:-}" ] && [ "$hs" != 0 ]; then
        age=$(( $(date +%s) - hs ))
        log "handshake with the hub: ${age} s ago"
    else
        log "handshake with the hub: NONE"
    fi
    log "routes: $(ip netns exec "$NS" ip -4 route | tr '\n' ';')"
    seen=$(ip netns exec "$NS" curl -fsS -m 12 https://api.ipify.org 2>/dev/null || true)
    log "address the internet sees for CI: ${seen:-none} (pinned: ${EXIT_IP:-none})"
    [ -n "$EXIT_IP" ] && [ "${seen:-}" = "$EXIT_IP" ]
}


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
# PATH: jobs call cargo/rustc/rustup unqualified (as on GitHub's runners), but
# rustup installed them into the runner user's home and the process inherits
# the system PATH — without this every job would fail with "cargo: not found".
runuser -u runner -- env PATH="/home/runner/.cargo/bin:\$PATH" https_proxy="\$https_proxy" http_proxy="\$http_proxy" \
    HTTPS_PROXY="\$HTTPS_PROXY" HTTP_PROXY="\$HTTP_PROXY" no_proxy="\$no_proxy" NO_PROXY="\$NO_PROXY" \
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
    # restrict=on: no host, no site LAN, no internet — only guestfwd (the proxy),
    # and nothing at all when no proxy port is given (verification boots).
    local nic="user,model=virtio-net-pci,restrict=on,ipv6=off"
    [ -n "${2:-}" ] && nic="$nic,guestfwd=tcp:$PROXY_IN_VM:$2-cmd:nc 127.0.0.1 $2"
    # As the unprivileged VM user, in its own job directory: a QEMU fault is a
    # fault in that account, not in root's.
    # One exec chain (setpriv -> env -> sh -> qemu): the PID taken here is QEMU's.
    # A new process sees nothing of this shell: every value is passed explicitly.
    "${VM_USER_CMD[@]}" env -C "$1" IMAGE="$IMAGE" DISK_GB="$DISK_GB" SMP="$SMP" MEM="$MEM" nic="$nic" \
        sh -c '
        set -e
        umask 022
        qemu-img create -q -f qcow2 -b "$IMAGE" -F qcow2 disk.qcow2 "${DISK_GB}G"
        : > serial.log
        exec qemu-system-x86_64 -machine q35,accel=kvm -cpu host -smp "$SMP" -m "$MEM" \
            -drive file=disk.qcow2,if=virtio,format=qcow2,discard=unmap \
            -drive file=seed.iso,if=virtio,media=cdrom,format=raw,readonly=on \
            -nic "$nic" \
            -display none -no-reboot -serial file:serial.log \
            -monitor unix:monitor.sock,server,nowait' &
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
        # the serial log appears once the VM process has started (it runs as
        # another user, in the background): not there yet simply means nothing
        [ -f "$dir/serial.log" ] && total=$(wc -l < "$dir/serial.log") || total=0
        if [ "$total" -gt "$seen" ]; then
            sed -n "$((seen + 1)),${total}p" "$dir/serial.log" \
                | grep -E 'CI_JOBVM(_IMAGE)?:|Running job:|completed with result|Job result|A session for this runner already exists|Cannot connect|note:|FAIL ' \
                | sed -E 's/^.*(CI_JOBVM(_IMAGE)?:|Running job:|completed with result|Job result|A session for this runner already exists|Cannot connect|note:|FAIL )/\1/' \
                | cut -c1-170 || true
            seen=$total
        fi
        now=$(date +%s)
        if [ "$stop_at" = 0 ]; then
            if ! grep -q 'Running job:' "$dir/serial.log" 2>/dev/null && [ $((now - start)) -ge "$IDLE_TIMEOUT" ]; then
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
    [ -n "${CI_JOBVM_ALLOWLIST:-}" ] && rm -f "$LIB/ci-jobvm-allow.list.run"
    [ -n "$REPO_SLUG" ] && [ -n "$CUR_ID" ] && deregister "$REPO_SLUG" "$CUR_ID"
    log "exit $rc"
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
    trap cleanup EXIT INT TERM
    prepare_allowlist
    start_proxy "$port" "$RAM/dry-egress.log"
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    name=dry-$(date +%s)
    dir=$RAM/$name
    CUR_ID=$name
    install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$dir"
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
    # The registration credential. A token limited to this one repository is
    # the right one (CI_JOBVM_GH_TOKEN, or _FILE: fine-grained, Administration
    # write, one repository). Without it the factory uses whatever gh is logged
    # in as — on a personal machine that is usually far more than a CI factory
    # needs. The credential stays with the factory: a job VM only ever gets its
    # one-time configuration, which is good for a single job.
    if [ -n "${CI_JOBVM_GH_TOKEN:-}" ]; then
        GH_TOKEN=$CI_JOBVM_GH_TOKEN
    elif [ -n "${CI_JOBVM_GH_TOKEN_FILE:-}" ]; then
        [ -r "$CI_JOBVM_GH_TOKEN_FILE" ] || { printf 'ci-jobvm: CI_JOBVM_GH_TOKEN_FILE is not readable: %s\n' "$CI_JOBVM_GH_TOKEN_FILE" >&2; exit 3; }
        GH_TOKEN=$(head -n 1 "$CI_JOBVM_GH_TOKEN_FILE")
    fi
    [ -n "${GH_TOKEN:-}" ] && export GH_TOKEN
    gh auth status >/dev/null 2>&1 || { printf 'ci-jobvm: no registration credential (gh is not logged in, CI_JOBVM_GH_TOKEN is not set)\n' >&2; exit 3; }
    need_tmpfs_ram
    local port done=0 id dir jit labels started
    port=$(free_port)
    mkdir -p "$RAM" "$STORE/logs"
    started=$(date +%Y%m%dT%H%M%SZ)
    : > "$RAM/egress.log"                      # one log per factory run (tmpfs)
    trap cleanup EXIT INT TERM
    prepare_allowlist
    start_proxy "$port" "$RAM/egress.log"
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    local labels="$LABEL"
    [ ${#EXTRA_LABELS[@]} -gt 0 ] && labels="$LABEL, ${EXTRA_LABELS[*]}"
    log "factory: up to $JOBS job(s) for $REPO_SLUG on [self-hosted, Linux, X64, $labels]; egress allowlist $ALLOWLIST"
    while [ "$done" -lt "$JOBS" ]; do
        id="$LABEL-$(date -u +%Y%m%dT%H%M%SZ)-$$"
        dir=$RAM/$id
        CUR_ID=$id
        install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$dir"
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
    cp -f "$RAM/egress.log" "$STORE/logs/egress-$started.log"
    log "factory finished: $done job(s). Egress decisions: $(grep -cE ' (ALLOW|DENY|FAIL) ' "$RAM/egress.log") — $STORE/logs/egress-$started.log"
}

cmd_status() {
    [ -n "$REPO_SLUG" ] || usage
    need_cmds gh
    gh api "repos/$REPO_SLUG/actions/runners?per_page=100" \
        --jq ".runners[] | select(.name | startswith(\"$LABEL-\")) | \"\(.name)  \(.status)  busy=\(.busy)  ephemeral=\(.ephemeral)\""
    log "layers in $RAM: $(find "$RAM" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l); job VMs running: $(vm_count)"
}

cmd_clean() {
    local d
    if [ "$(vm_count)" != 0 ]; then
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
                   ("sh.rustup.rs", 443), ("static.rustup.rs", 443),
                   ("results-receiver.actions.githubusercontent.com", 443),
                   ("productionresultssa10.blob.core.windows.net", 443)):
    assert m.allowed(host, port, e), (host, port)
for host, port in (("anyonesaccount.blob.core.windows.net", 443), ("codeload.github.com.evil.net", 443)):
    assert not m.allowed(host, port, e), host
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
    # Every shipped profile: its image script must parse under /bin/sh (the guest
    # runs dash). A quoting slip in the heredoc costs an image build otherwise.
    nprof=0
    for prof in "$HERE"/ci-jobvm-profiles/*.sh; do
        [ -r "$prof" ] || continue
        load_profile "$prof"
        guest_script_image 3128 > "$tmp/image"
        sh -n "$tmp/image" || die "self-test: $prof: the image script does not parse under /bin/sh"
        nprof=$((nprof + 1))
    done
    echo "ci-jobvm: self-test: $nprof profile(s): image scripts parse under $(readlink -f /bin/sh)"
    # A project allowlist may add to the default, never remove from it.
    [ -z "$(allowlist_missing_entries "$HERE/ci-jobvm-allow.list" "$HERE/ci-jobvm-allow.list")" ] \
        || die "self-test: the default allowlist is not contained in itself"
    grep -v 'github.com' "$HERE/ci-jobvm-allow.list" > "$tmp/narrow.list"
    [ -n "$(allowlist_missing_entries "$tmp/narrow.list" "$HERE/ci-jobvm-allow.list")" ] \
        || die "self-test: an allowlist that drops a default entry was accepted"
    echo "ci-jobvm: self-test: an allowlist override may add to the default, not remove from it"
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

# --- golden image -------------------------------------------------------------

load_profile() {
    # $1 = profile file. Every PROFILE_* variable is required: an image with an
    # unknown toolchain or an unpinned runner is not a reproducible image.
    local v
    # shellcheck source=/dev/null
    . "$1"
    # PROFILE_RUST_TARGETS may be empty (a host-only project); PROFILE_CARGO_INSTALL
    # is optional (cargo tools each job would otherwise compile from source).
    PROFILE_RUST_TARGETS=${PROFILE_RUST_TARGETS:-}
    PROFILE_CARGO_INSTALL=${PROFILE_CARGO_INSTALL:-}
    for v in NAME PACKAGES RUST_TOOLCHAIN RUST_COMPONENTS PROJECT_URL PROJECT_REF RUNNER_VERSION RUNNER_SHA256; do
        eval "val=\${PROFILE_$v:-}"
        [ -n "$val" ] || die "$1: PROFILE_$v is not set"
    done
    case "$PROFILE_RUNNER_SHA256" in
        *[!0-9a-f]*|'') die "$1: PROFILE_RUNNER_SHA256 must be a lowercase hex sha256" ;;
    esac
    [ ${#PROFILE_RUNNER_SHA256} -eq 64 ] || die "$1: PROFILE_RUNNER_SHA256 must be 64 hex digits"
    case "$PROFILE_RUST_TOOLCHAIN" in
        *[!0-9.]*|'') die "$1: PROFILE_RUST_TOOLCHAIN must be an exact stable version (e.g. 1.99.0)" ;;
    esac
    PROFILE=$(basename "$1" .sh)
}

cmd_image_script() {
    # Print the guest build script for a profile: for reading, and for `sh -n`
    # (the self-test parses every shipped profile's script this way).
    [ -n "$PROFILE_FILE" ] || { printf 'ci-jobvm: image script needs --profile FILE\n' >&2; exit 2; }
    load_profile "$PROFILE_FILE"
    guest_script_image 3128
}

ensure_base() {
    # The Debian cloud base, verified against the pinned SHA-512.
    local dir=$STORE/base
    [ -r "$BASE_IMAGE" ] && return 0
    need_cmds curl sha512sum
    mkdir -p "$dir"
    log "downloading the Debian cloud base (~350 MB) — once"
    curl -fsSL --retry 3 --max-time 900 -o "$BASE_IMAGE.part" "$BASE_DIR_URL/$BASE_NAME" \
        || die "could not download $BASE_DIR_URL/$BASE_NAME"
    printf '%s  %s\n' "$BASE_SHA512" "$BASE_IMAGE.part" | sha512sum -c - >/dev/null \
        || { rm -f "$BASE_IMAGE.part"; die "the downloaded base does not match the pinned SHA-512 — not accepted"; }
    mv "$BASE_IMAGE.part" "$BASE_IMAGE" && chmod 444 "$BASE_IMAGE"
    log "base image verified against the pinned SHA-512: ${BASE_SHA512:0:16}…"
}

guest_script_image() {
    # $1 = proxy port. Requires load_profile. POSIX sh for the guest.
    guest_common "$1"
    cat <<BUILD
export DEBIAN_FRONTEND=noninteractive
apt_conf=/etc/apt/apt.conf.d/95ci-jobvm-proxy
printf 'Acquire::http::Proxy "http://$PROXY_IN_VM:$1";\nAcquire::https::Proxy "http://$PROXY_IN_VM:$1";\n' > "\$apt_conf"
echo "CI_JOBVM_IMAGE: apt: $(echo $PROFILE_PACKAGES | wc -w) packages"
apt-get update -qq && apt-get install -y -qq --no-install-recommends $PROFILE_PACKAGES >/dev/null \\
    || { echo "CI_JOBVM_IMAGE: FAIL apt"; systemctl poweroff; }
id runner >/dev/null 2>&1 || useradd -m -s /bin/bash runner
echo "CI_JOBVM_IMAGE: runner $PROFILE_RUNNER_VERSION (digest-pinned)"
curl -fsSL --retry 3 -o /tmp/runner.tgz \\
    https://github.com/actions/runner/releases/download/v$PROFILE_RUNNER_VERSION/actions-runner-linux-x64-$PROFILE_RUNNER_VERSION.tar.gz \\
    || { echo "CI_JOBVM_IMAGE: FAIL runner download"; systemctl poweroff; }
echo "$PROFILE_RUNNER_SHA256  /tmp/runner.tgz" | sha256sum -c - >/dev/null \\
    || { echo "CI_JOBVM_IMAGE: FAIL runner digest"; systemctl poweroff; }
mkdir -p /opt/actions-runner && tar -xzf /tmp/runner.tgz -C /opt/actions-runner && rm -f /tmp/runner.tgz
chown -R runner:runner /opt/actions-runner
( cd /opt/actions-runner && ./bin/installdependencies.sh >/dev/null 2>&1 ) \\
    || echo "CI_JOBVM_IMAGE: note: installdependencies.sh did not succeed on \$(. /etc/os-release && echo \$PRETTY_NAME)"
echo "CI_JOBVM_IMAGE: rust $PROFILE_RUST_TOOLCHAIN (+ $PROFILE_RUST_COMPONENTS; target $PROFILE_RUST_TARGETS)"
# rustup-init takes one --component per flag (a space-separated list is
# "unexpected argument") and one --target per flag.
# (This heredoc is unquoted: the profile variables expand on the host, the
# loop variables must be escaped so they expand in the guest.)
set -- $PROFILE_RUST_COMPONENTS
comps=""
for c in "\$@"; do comps="\$comps --component \$c"; done
set -- $PROFILE_RUST_TARGETS
targets=""
for t in "\$@"; do targets="\$targets --target \$t"; done
runuser -u runner -- sh -c "curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain $PROFILE_RUST_TOOLCHAIN \$comps \$targets > /tmp/rustup.log 2>&1" \
    || { tail -5 /tmp/rustup.log; echo "CI_JOBVM_IMAGE: FAIL rustup"; systemctl poweroff; }
# shellcheck disable=SC2088  # the tilde expands in the guest's shell, as runner
echo "CI_JOBVM_IMAGE: rustc \$(runuser -u runner -- sh -c '~/.cargo/bin/rustc --version')"
echo "CI_JOBVM_IMAGE: crates cache for $PROFILE_PROJECT_URL@$PROFILE_PROJECT_REF"
runuser -u runner -- sh -c 'git clone -q --depth 1 --branch $PROFILE_PROJECT_REF $PROFILE_PROJECT_URL /home/runner/project-cache && cd /home/runner/project-cache && ~/.cargo/bin/cargo fetch --locked 2>&1 | tail -1; cd /home/runner && rm -rf /home/runner/project-cache' \\
    || echo "CI_JOBVM_IMAGE: note: the crates cache could not be filled (jobs will fetch crates themselves)"
# Optional: the project's cargo tools, compiled once here instead of by every
# job. (Same heredoc rules: profile variables expand on the host, the loop
# variable is escaped for the guest, no backticks.)
if [ -n "$PROFILE_CARGO_INSTALL" ]; then
    echo "CI_JOBVM_IMAGE: cargo install $PROFILE_CARGO_INSTALL (into the image)"
    runuser -u runner -- sh -c 'set -e; for t in $PROFILE_CARGO_INSTALL; do ~/.cargo/bin/cargo install --locked "\$t" >/tmp/cargo-install.log 2>&1 || { tail -3 /tmp/cargo-install.log; exit 1; }; done' \\
        || { echo "CI_JOBVM_IMAGE: FAIL cargo install"; systemctl poweroff; }
    echo "CI_JOBVM_IMAGE: cargo tools: \$(runuser -u runner -- sh -c 'for t in $PROFILE_CARGO_INSTALL; do ~/.cargo/bin/"\$t" --version 2>&1 | head -1; done' | tr '\n' ';')"
fi
# (No backticks in this heredoc: it is unquoted, so backticks would run on the
# host.) The listener's version print is the non-interactive sanity check: it
# loads the runner's runtime. config.sh is NOT used: in runner 2.338.2
# "config.sh --check" is not a check but the start of the interactive setup
# (2026-12-05: it looped on "What is the URL of your repository?").
# KNOWN, UNEXPLAINED (2026-12-05): in the build VM this check has aborted in
# every build so far, while the identical command in a fresh boot of the
# captured image answers with the version (image verify — the gate; every
# build ends with it). Refuted: the proxy variables, 4 vCPU / 4 GB, an
# account created in the same boot. So it prints the exit status and the
# listener's own first lines here — "last line only" hid them — and it
# decides nothing; the verification boot does.
( cd /opt/actions-runner && timeout 60 runuser -u runner -- ./bin/Runner.Listener --version </dev/null >/tmp/listener.out 2>&1 ); lrc=\$?
echo "CI_JOBVM_IMAGE: runner listener (build VM): rc=\$lrc, output: \$(head -4 /tmp/listener.out | tr '\n' '|')"
rm -f /tmp/listener.out
echo "CI_JOBVM_IMAGE: sizes: \$(du -sh /home/runner/.rustup /home/runner/.cargo /opt/actions-runner 2>/dev/null | tr '\n' ' ')"
rm -f "\$apt_conf"
apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* /home/runner/.cache
rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*.pub
cloud-init clean --logs --machine-id
fstrim -av 2>/dev/null | tail -1 || true
echo "CI_JOBVM_IMAGE: DONE"
systemctl poweroff
BUILD
}

cmd_image_build() {
    [ -n "$PROFILE_FILE" ] || usage
    load_profile "$PROFILE_FILE"
    need_root
    need_cmds qemu-system-x86_64 qemu-img genisoimage nc socat python3
    ensure_base
    local port bdir bid out tmp manifest
    mkdir -p "$STORE/build" "$STORE/logs" "$RAM"
    port=$(free_port)
    : > "$STORE/logs/image-build-egress.log"
    start_proxy "$port" "$STORE/logs/image-build-egress.log"
    trap cleanup EXIT INT TERM
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    bid=build-$PROFILE-$(date +%s)
    bdir=$STORE/build/$bid
    install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$bdir"
    IMAGE=$BASE_IMAGE
    VM_WATCHDOG=5400
    IDLE_TIMEOUT=$VM_WATCHDOG      # a build VM has no job to wait for
    guest_script_image "$port" > "$bdir/user-data"
    make_seed "$bdir"
    log "image build: $bid from $(basename "$BASE_IMAGE") — ${SMP} vCPU, ${MEM} MB; layer on disk in $STORE/build"
    start_vm "$bdir" "$port"
    wait_vm "$bdir"
    [ "${VM_RC:-1}" = 0 ] && grep -q 'CI_JOBVM_IMAGE: DONE' "$bdir/serial.log" \
        || { cp -f "$bdir/serial.log" "$STORE/logs/$bid-serial.log"; rm -rf "$bdir"; die "the build VM did not finish (log: $STORE/logs/$bid-serial.log)"; }
    cp -f "$bdir/serial.log" "$STORE/logs/$bid-serial.log"
    grep -a 'runner listener (build VM)' "$bdir/serial.log" | grep -aq 'rc=0, output: [0-9]' \
        || log "note: the runner's listener did not answer in the build VM — $(grep -a 'runner listener (build VM)' "$bdir/serial.log" | tail -1 | sed 's/^.*rc=/rc=/' | cut -c1-200); the verification boot decides"
    out=$STORE/golden-$PROFILE.qcow2
    tmp=$out.tmp.$$
    log "capturing the golden image (compressed qcow2)"
    qemu-img convert -c -O qcow2 "$bdir/disk.qcow2" "$tmp" && chmod 444 "$tmp" && mv -f "$tmp" "$out"
    rm -rf "$bdir"
    ln -sfn "$(basename "$out")" "$STORE/golden.qcow2"
    manifest=$STORE/golden-$PROFILE.manifest
    {
        printf 'profile=%s\n' "$PROFILE"
        printf 'built=%s\n' "$(date -u +%FT%TZ)"
        printf 'base=%s\n' "$BASE_NAME"
        printf 'base_sha512=%s\n' "$BASE_SHA512"
        printf 'runner_version=%s\n' "$PROFILE_RUNNER_VERSION"
        printf 'runner_sha256=%s\n' "$PROFILE_RUNNER_SHA256"
        printf 'rust_toolchain=%s\n' "$PROFILE_RUST_TOOLCHAIN"
        printf 'rust_components=%s\n' "$PROFILE_RUST_COMPONENTS"
        printf 'rust_targets=%s\n' "$PROFILE_RUST_TARGETS"
        printf 'project_cache=%s@%s\n' "$PROFILE_PROJECT_URL" "$PROFILE_PROJECT_REF"
        printf 'packages=%s\n' "$PROFILE_PACKAGES"
        printf 'golden_sha256=%s\n' "$(sha256sum "$out" | cut -d' ' -f1)"
        printf 'golden_bytes=%s\n' "$(stat -c %s "$out")"
        printf 'build_log=%s\n' "$STORE/logs/$bid-serial.log"
        printf 'egress_log=%s\n' "$STORE/logs/image-build-egress.log"
    } > "$manifest"
    kill "$PROXY_PID" 2>/dev/null; PROXY_PID=
    trap - EXIT INT TERM
    log "golden image: $out ($(du -h "$out" | cut -f1)), manifest: $manifest; golden.qcow2 -> $(basename "$out")"
    log "verifying the captured image, booted the way a job boots it"
    IMAGE=$out cmd_image_verify
}

guest_script_verify() {
    # POSIX sh; no network needed.
    cat <<VERIFY
#!/bin/sh
exec >/dev/console 2>&1
echo "CI_JOBVM_CHECK: listener \$(cd /opt/actions-runner && timeout 60 runuser -u runner -- ./bin/Runner.Listener --version </dev/null 2>&1 | tail -1)"
echo "CI_JOBVM_CHECK: rustc \$(runuser -u runner -- /home/runner/.cargo/bin/rustc --version 2>&1)"
echo "CI_JOBVM_CHECK: targets \$(runuser -u runner -- /home/runner/.cargo/bin/rustup target list --installed 2>/dev/null | tr '\n' ' ')"
echo "CI_JOBVM_CHECK: runner groups \$(id -nG runner 2>&1)"
echo "CI_JOBVM_CHECK: sudo group \$(id -nG runner 2>/dev/null | grep -cw sudo)"
echo "CI_JOBVM_CHECK: root fs \$(df -h / | awk 'NR==2{print \$2}')"
echo "CI_JOBVM_CHECK: DONE"
systemctl poweroff
VERIFY
}

cmd_image_verify() {
    # Boots the golden image as a job VM would (layer in tmpfs, no network at
    # all) and checks what every job depends on. Verdict from the VM's own output.
    need_root
    need_cmds qemu-system-x86_64 qemu-img genisoimage
    local img=${IMAGE:-$GOLDEN} port dir name line
    [ -r "$img" ] || { printf 'ci-jobvm: no image at %s\n' "$img" >&2; exit 3; }
    need_tmpfs_ram
    VM_WATCHDOG=240
    name=verify-$(date +%s)
    dir=$RAM/$name
    CUR_ID=$name
    trap cleanup EXIT INT TERM
    install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$dir"
    IMAGE=$img
    guest_script_verify > "$dir/user-data"
    make_seed "$dir"
    log "verify: booting $name from $(basename "$(readlink -f "$img")")"
    start_vm "$dir" ""
    wait_vm "$dir"
    teardown_vm "$dir"
    CUR_ID=
    line=$STORE/logs/$name-serial.log
    log "VM gone; wall ${VM_WALL:-?} s (qemu rc ${VM_RC:-?})"
    python3 - "$line" <<'PY'
import re, sys
text = open(sys.argv[1], errors="replace").read()
get = lambda key: (re.search(r"CI_JOBVM_CHECK: " + key + r" (.*)", text) or [None, ""])[1].strip()
bad = []
lis = get("listener")
if not re.fullmatch(r"\d+\.\d+\.\d+", lis): bad.append(f"runner listener: {lis!r}, want a version number")
if not get("rustc").startswith("rustc "): bad.append(f"rustc: {get('rustc')!r}")
if "thumbv7em" not in get("targets") and "x86_64" not in get("targets"): bad.append(f"targets: {get('targets')!r}")
if "sudo" in get("runner groups").split(): bad.append("the runner user is in the sudo group (jobs must not have root)")
if get("sudo group") != "0": bad.append("the runner user can sudo")
if "CI_JOBVM_CHECK: DONE" not in text: bad.append("the verification VM did not finish")
for l in text.splitlines():
    if "CI_JOBVM_CHECK:" in l:
        print("  " + re.sub(r"^.*(CI_JOBVM_CHECK:)", r"\1", l)[:160])
print("VERDICT: " + ("PASS" if not bad else "FAIL — " + "; ".join(bad)))
sys.exit(0 if not bad else 1)
PY
}

cmd_image_info() {
    local img m
    need_cmds qemu-img
    img=$(readlink -f "${IMAGE:-$GOLDEN}")      # golden.qcow2 is a symlink to the newest build
    [ -e "$img" ] || { printf 'ci-jobvm: no image at %s\n' "$img" >&2; exit 3; }
    qemu-img info "$img" | grep -E 'virtual size|disk size|backing file' | sed 's/^/  /'
    if [ -L "$img" ] || [ -f "${img%.qcow2}.manifest" ]; then
        m=${img%.qcow2}.manifest
        [ -f "$m" ] || { log "no manifest next to $img: its provenance is unknown"; return 0; }
        sed 's/^/  /' "$m"
        printf '  sha256 now: %s\n' "$(sha256sum "$img" | cut -d' ' -f1)"
    else
        log "no manifest for $img: its provenance is unknown"
    fi
}

# --- argument parsing ----------------------------------------------------------

cmd=${1:-}
[ -n "$cmd" ] || usage
shift
case "$cmd" in
    -h|--help) usage ;;
    --self-test) cmd_self_test; exit $? ;;
    dry-run|run|status|clean|install|net-up|net-down|net-status|net-pin) ;;
    image)
        IMAGE_CMD=${1:-}
        [ -n "$IMAGE_CMD" ] || usage
        shift
        case "$IMAGE_CMD" in
            base|build|verify|info|script) ;;
            *) printf 'ci-jobvm: unknown image command: %s\n\n' "$IMAGE_CMD" >&2; usage ;;
        esac
        cmd=image-$IMAGE_CMD ;;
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
        --profile) PROFILE_FILE=${2:?}; shift 2 ;;
        *) printf 'ci-jobvm: unknown option for %s: %s\n\n' "$cmd" "$1" >&2; usage ;;
    esac
done
# Everything that can carry job traffic runs inside the CI namespace, or not
# at all. This re-executes the same command there; inside, need_tunnel proves
# the egress address before any VM starts.
case "$cmd" in
    dry-run|run|image-build)
        if [ -z "${CI_JOBVM_IN_NS:-}" ]; then
            ns_running || die "no CI network: bring the tunnel up first (tools/ci-jobvm.sh net-up). Nothing runs without it."
            exec ip netns exec "$NS" env CI_JOBVM_IN_NS=1 "$0" "${ARGS[@]}"
        fi
        need_tunnel ;;
esac

case "$cmd" in
    install) cmd_install ;;
    net-up) cmd_net_up ;;
    net-down) cmd_net_down ;;
    net-status) cmd_net_status ;;
    net-pin) cmd_net_pin "${1:-}"; exit $? ;;
    dry-run) cmd_dry_run ;;
    run) cmd_run ;;
    status) cmd_status ;;
    clean) cmd_clean ;;
    image-base)
        need_cmds curl sha512sum
        ensure_base ;;
    image-build) cmd_image_build ;;
    image-verify) cmd_image_verify ;;
    image-info) cmd_image_info ;;
    image-script) cmd_image_script ;;
esac
