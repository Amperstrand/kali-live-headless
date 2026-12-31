#!/usr/bin/env bash
# ci-jobvm.sh — one throwaway VM per CI job (GitHub's runner model) on a QEMU host.
#
# A job VM exists for exactly one job. It boots a copy-on-write layer of a
# golden image, registers itself with a one-time (just-in-time) runner
# configuration, runs the job, powers off — and the layer is deleted. Nothing
# a job writes outlives it. The layer and the seed live in tmpfs only — on a
# tmpfs of the run's own, bounded in size (--ram-limit-gb) and mounted
# noswap: a job can write until the host's room for its disk is full — its
# writes then fail — never until the host's memory is, and never onto a swap
# device. What a job wrote is said when its layer is deleted, and what the
# heaviest job of a profile wrote is in tools/ci-jobvm-need.tsv: a factory
# whose default limit cannot hold it refuses to start.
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
#   tools/ci-jobvm.sh image verify [--image IMAGE] [--ram-limit-gb N]
#   tools/ci-jobvm.sh image info [--image IMAGE]
#   tools/ci-jobvm.sh dry-run [--image IMAGE] [--smp N] [--mem MB] [--ram-limit-gb N]
#                      [--scratch-dir DIR --scratch-gb N]
#   tools/ci-jobvm.sh run --repo OWNER/NAME [--session-label L] [--jobs N]
#                      [--kind K] [--label L]... [--standing-label L] [--image IMAGE]
#                      [--smp N] [--mem MB] [--disk-gb N] [--idle-timeout S]
#                      [--job-timeout S] [--max-lifetime S] [--ram-limit-gb N]
#                      [--scratch-dir DIR --scratch-gb N]
#   tools/ci-jobvm.sh status --repo OWNER/NAME
#   tools/ci-jobvm.sh clean [--repo OWNER/NAME]
#   tools/ci-jobvm.sh shell --profile FILE [--dir CHECKOUT] [--smp N] [--mem MB]
#                       [--max-lifetime S] [--layer-tmpfs] [--import NAME=FILE]...
#                       [--ram-limit-gb N] [--scratch-dir DIR --scratch-gb N]
#                       [-- COMMAND…]
#   tools/ci-jobvm.sh fuzz [SECONDS] [--seed N] [--min-cases N]
#   tools/ci-jobvm.sh --self-test
#
#   install        once, as root: the system user that runs the proxy and the
#                  VMs (member of the kvm group, nothing else), the proxy and
#                  the allowlist in /usr/local/lib/ci-jobvm (readable by that
#                  user), the store in /var/lib/ci-jobvm. Re-run after
#                  editing the proxy or the allowlist.
#   net-up        the CI network: a namespace whose only route is a WireGuard
#                  tunnel to the hub. By hand, per boot. The tunnel's own key
#                  is /etc/wireguard/wgci.key and this machine's address in
#                  the tunnel 10.99.2.2 (CI_JOBVM_WG_KEY, CI_JOBVM_WG_ADDR):
#                  one address per CI machine, its public key a peer on the
#                  hub; the hub's key is pinned below.
#   net-down      remove it (nothing of the factory may be running).
#   net-status    handshake, routes, and the address the internet sees.
#   net-pin       pin the hub's public address on this machine (once).
#   image base    download the Debian cloud base and verify it against the
#                 SHA-512 pinned in this script (once; ~350 MB).
#   image build   build what a profile declares, in a build VM with the same
#                 restricted network and proxy as a job VM, and record a
#                 manifest. The core profile (PROFILE_LAYER=core) is built
#                 once from the base: the system, the runner (verified by its
#                 published digest), the fleet's toolchain. A project profile
#                 is a small layer on the core holding only what differs — a
#                 version of its own, extra packages, cargo tools — and it
#                 runs only on the core it was built on. Writes
#                 golden-<profile>.qcow2; a project image becomes golden.qcow2.
#                 `run --repo` picks the image built for that repository.
#   image script  print the build VM's script for a profile — what `image
#                 build` runs in the guest. For reading, and for `sh -n`.
#   image verify  boot the golden image as a job does (layer on the bounded
#                 tmpfs a run mounts for itself, no network at all) and check
#                 what every job depends on: the runner's listener starts,
#                 rustc and targets, the runner user has no sudo. Every build
#                 ends with this; VERDICT: PASS/FAIL.
#   image info    what a golden image is made of (its manifest).
#   dry-run   boot one job VM with no runner and no GitHub: it probes its own
#             network (allowlisted internet, host, site LAN, direct routes),
#             fills its disk on purpose until a write fails (the layer is
#             bounded: what was written and synced by then must stay under
#             the limit, and so must the mount as the host sees it) and
#             powers off.
#             Prints VERDICT: PASS/FAIL and the timings.
#   run       the factory: start a job VM, wait until its job has run and the
#             VM is gone, delete the layer. --jobs N (default 1) jobs total.
#             One VM at a time. A VM that waits --idle-timeout (default 1800
#             s) without a job is removed and replaced. Every VM of the run
#             carries a one-time session label (ci- and 8 hex digits: given
#             with --session-label, else made here) and the factory prints it
#             before the first VM boots: dispatch the lane workflow with it
#             as the input 'lane'. No run without one. The factory stops by
#             itself after --max-lifetime (default 4 hours): a run nobody
#             dispatches to would otherwise replace its idle VM — and mint
#             a one-time configuration — forever.
#             What a job wrote: one line when a job VM's layer is deleted —
#             how much it held as the host saw it, and the job's name — and,
#             at the end of the run, the most the layer mount held.
#             A job VM hands its runner's own logs (_diag) to the host as
#             data, through a second serial port, once the runner has
#             exited: after the VM is gone the host keeps them — checked,
#             mode 600, root's — as $CI_JOBVM_STORE/logs/<vm id>-diag.tgz,
#             or deletes them and says why (never from the network; the
#             tmpfs layer still dies with the VM).
#   status    job-VM runners GitHub still knows for the repository, the layer
#             mounts held below CI_JOBVM_RAM_MOUNT (wherever a run mounted
#             them: in its own mount namespace) and their limits, leftover
#             layers in the old place (CI_JOBVM_RAM), and which runner-log
#             archives are kept in the store's logs/.
#   clean     delete leftover layers (none may be running): the layer mounts
#             of runs that are gone (what still holds one is that run's own —
#             the proxy, a VM — and is killed), and what a crash left in the
#             old place (CI_JOBVM_RAM); and deregister job-VM runners GitHub
#             still lists. A mount whose run is still going is left alone.
#   shell     local mode: the project's own image on this machine, with a
#             COPY of a checkout — no GitHub, no runner. The VM boots
#             golden-<profile>.qcow2 (refused, pointing at `image build`,
#             when there is none) inside the CI namespace, behind the same
#             egress proxy and allowlist as a job, and unpacks the files git
#             knows in --dir (default .): tracked and untracked-but-not-
#             ignored, as they are now. One way: nothing of the directory is
#             shared and nothing comes back — what changes inside the VM is
#             lost with it. Its layer is on disk, under
#             $CI_JOBVM_STORE/run/, and removed afterwards — or in memory,
#             as a job VM's is, with --layer-tmpfs or with an --import.
#             With -- COMMAND…: the command runs as runner in
#             /home/runner/work with the job's proxy environment; the
#             console is streamed to stdout and the tool exits with the
#             command's status (125: the VM ended without reporting one).
#             Without: a shell on this terminal — runner logged in on the
#             serial console, in the work directory; leave it and the VM
#             ends. For code you trust: your own tree (docs/ci-jobvm.md,
#             "Local mode").
#   fuzz      the egress proxy's randomised test, on this tree's proxy: no
#             root, no network, no VM. Random requests, in random fragments,
#             through the real proxy with a stub origin and a stub resolver;
#             eight invariants against a reference parser and a tripwire on
#             every socket. SECONDS (default 20) and at least --min-cases
#             cases (default 200000), whichever is longer. One line, 0 when
#             every case kept every invariant; the first case that breaks one
#             is printed with its seed and number, 1. Not part of --self-test:
#             run it after touching the proxy's parser or handler.
#   --self-test  no root, no VM: the egress proxy's own self-test, the guest
#             scripts parse, a seed ISO is built and listed, a layer carries
#             its backing file.
#
#   --image   golden image; default $CI_JOBVM_STORE/golden.qcow2 (the newest
#               build). dry-run also accepts the bare Debian cloud base.
#   --profile for image build and for shell: tools/ci-jobvm-profiles/<project>.sh
#             (a project's own build steps, if it has them, are its
#             PROFILE_BUILD_HOOK: tools/ci-jobvm-profiles/hooks/<project>.sh —
#             never in the profiles' directory, where a glob would load a
#             list of build steps as a profile, on the host)
#   --dir     for shell: the checkout that is copied in (default: .)
#   --layer-tmpfs  for shell: the VM's layer in host memory, not on a disk —
#               a tmpfs of the run's own, bounded (--ram-limit-gb, else the
#               default: the smaller of 12 and a third of what is available,
#               never below 2 GiB), noswap, unmounted when the VM is gone.
#               What the VM writes never reaches a disk. An --import asks
#               for the same by itself: where a credential is written in the
#               VM is no place on a disk.
#   --import NAME=FILE  for shell (repeatable): a file this session sends
#               into the VM after it has booted — a credential or a config,
#               at most 4 MiB, root's to read. The guest says it reads a
#               port of its own; then, and only then, does the host write the
#               bytes to that port's socket: never an argument, never the
#               seed disc, never a log. The file arrives as
#               /home/runner/.ci-jobvm-import/NAME (runner's, 600), the
#               image's /usr/local/bin/ci-jobvm-import, if it has one, acts
#               on what arrived (gh's login, opencode's), and the directory
#               goes. The VM's layer is in memory for it, as with --layer-tmpfs.
#               An image holds no credential: every session imports what it
#               needs, every time it boots.
#   --        for shell: what follows is the command the VM runs
#   --label   extra runner label (repeatable). Jobs target ONE run: its
#               session label is part of the address:
#               runs-on: [self-hosted, Linux, X64, ci-jobvm, <session label>]
#   --kind K   the kind of VM this run's jobs ask for — a runner label, one
#               of tools/ci-jobvm-kinds.tsv (rust, python, go) — registered
#               right after the session label, and what picks the image: the
#               repository's own layer when it serves the kind (its exact
#               cargo tools, its crates cache), else the kind's own image.
#               A job asks with runs-on: [self-hosted, ci-jobvm, K] — a KIND
#               of VM, never a machine (owner decision 2026-12-27). (run only.)
#   --standing-label L   the machine's own runner label, so a job can ask for
#               the machine by name — runs-on: [self-hosted, Linux, X64,
#               ci-jobvm, hp-tg01] — while the session label still names one
#               run. Every VM of the run registers with it right after the
#               session label. [a-z0-9][a-z0-9-]{1,39}]: a lower-case letter
#               or a digit first, 2–40 characters; never ci- and 8 hex digits
#               (a session label's shape), never one of the five labels every
#               VM carries. Refused before anything else happens. (run only.)
#               This is what a watcher keys on (tools/ci-jobvm-watch.sh).
#   --session-label L   the run's session label: ci- and 8 lower-case hex
#               digits, anything else is refused. (run only.)
#   --ram-limit-gb N   how much the layers of one run may hold, in whole
#               GiB — the size of the tmpfs the run mounts for itself (noswap:
#               its pages never reach a swap device) and unmounts when it
#               ends (run, dry-run, image verify). A job that writes past it
#               gets an I/O error from its disk (not "no space left on
#               device": its own filesystem still has room — its writeback
#               meets the full mount); the host loses at most the limit. A
#               whole number, at least 1: no fraction, no unit. Default: the
#               smaller of 12 and a third of the memory available when the run
#               starts, never below 2. `run` holds its limit against what is
#               known — tools/ci-jobvm-need.tsv, the heaviest job measured on
#               the image's profile — one job VM at a time, so that row
#               alone, whatever --jobs says: a default below that need
#               refuses to start, before anything is mounted, minted or
#               registered; an explicit --ram-limit-gb below it starts, and
#               says so; a profile with no row is said to be unmeasured.
#               Where the layers live and the limit are printed at start.
#               `shell` and `image build` keep their layers on disk and take
#               no limit.
#   --scratch-dir DIR, --scratch-gb N   the job VMs' copy-on-write layers
#               on a disk instead of the run's RAM mount: a sparse file of
#               N GiB (a whole number, at least 1) under DIR, ext4 on a loop
#               device, mounted for the run and deleted at its end. For jobs
#               that build large things — Docker images, SDKs — that the RAM
#               mount's cap cannot hold. The cap is the filesystem's size: a
#               job that fills it gets an I/O error, never a full host disk;
#               DIR must have the cap free and 2 GiB to spare, or the run
#               refuses to start. ONLY the layers go there — what a job
#               writes, which is data; the seed (the one-time configuration)
#               and the logs stay on the RAM mount, noswap. The profile's
#               measured need (ci-jobvm-need.tsv) is held against N, not
#               against --ram-limit-gb. Raise --disk-gb with it: the VM's own
#               disk stays 24 GB by default, whatever the cap allows. (run,
#               dry-run, shell.) Without a scratch, local mode keeps its layer
#               on disk, uncapped, as before. With a layer in memory
#               (--layer-tmpfs, or an --import) a scratch is refused: the
#               layer is one, in memory or on a disk.
#   --max-lifetime S   how long the factory may run: a whole number of
#               seconds, at least 60 (default 14400 = 4 hours). Once it has
#               elapsed no new VM is started and no one-time configuration is
#               minted: an idle VM is removed at once, a VM that is running
#               a job may finish it; then the factory tears down, deregisters,
#               says why and exits 0 — the same teardown a SIGTERM starts. (run only.)
#               For shell the same limit is how long the VM may live — default
#               3600 = 1 hour — and the VM is ended when it has elapsed.
#   --smp/--mem/--disk-gb   VM size; defaults 4 vCPU / 4096 MB / 24 GB.
#   --seed N, --min-cases N   the fuzz's seed (default 1) and fewest cases
#               (default 200000). (fuzz only.)
#
# Environment (defaults):
#   CI_JOBVM_STORE    /var/lib/ci-jobvm/store   base/, golden*.qcow2, logs/
#   CI_JOBVM_RAM      /dev/shm/ci-jobvm          where layers lived before the bounded mount (2026-12-06):
#                                            `status` reports and `clean` removes what a crash left there
#   CI_JOBVM_RAM_MOUNT  /run/ci-jobvm            each run mounts its own bounded tmpfs (its layers and
#                                            seeds; size = the limit) below this, and unmounts it at exit
#   CI_JOBVM_LIB      /usr/local/lib/ci-jobvm    the proxy + allowlist the VM user runs
#   CI_JOBVM_NS       ci-jobvm                   the network namespace
#   CI_JOBVM_WG_KEY   /etc/wireguard/wgci.key    this machine's tunnel key (wg genkey)
#   CI_JOBVM_WG_ADDR  10.99.2.2                  this machine's /32 in the CI
#                     tunnel — one per CI machine; the hub holds this
#                     machine's public key as the peer for it
#   CI_JOBVM_NETNS_DIR  /etc/netns               where ip netns exec reads the
#                     namespace's resolv.conf
#   CI_JOBVM_WG_HUB_PUB, CI_JOBVM_WG_HUB_ENDPOINT, CI_JOBVM_DNS
#                     the hub's key (pinned), the hub's endpoint, the
#                     namespace's resolvers (defaults in this file)
#   CI_JOBVM_GH_TOKEN (or _FILE)  the registration credential for run, status
#                     and clean: a token for ONE repository (_FILE: the same,
#                     one line in a file). Without it, whatever gh is logged
#                     in as. It is never exported: it goes to each gh call in
#                     that call's environment and to no other process.
#   CI_JOBVM_GUARD_LANE  ci-jobvm-factory   the lane name this tool's own gh
#                     calls carry for a host's gh budget guard (GH_GUARD_LANE):
#                     a factory's calls are charged to it, not to the terminal
#                     or the agent that started the factory — neither can
#                     starve the other. Ignored where no guard is installed.
#   CI_JOBVM_PATH     the PATH of the proxy and of a job VM's launch chain
#                     (everything else in their environment is passed
#                     explicitly); the standard root PATH by default.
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
# Exit codes: 0 ok; 1 a step or check failed; 2 usage; 3 prerequisite missing;
# shell: the command's own status, or 125 when the VM ended without one.
set -euo pipefail

HERE=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
die() { printf 'ci-jobvm: %s\n' "$*" >&2; exit 1; }
usage() { sed -n '2,/^# Exit codes/p' "$0" | sed 's/^# \{0,1\}//'; exit 2; }
log() { printf 'ci-jobvm: %s\n' "$*"; }

STORE=${CI_JOBVM_STORE:-/var/lib/ci-jobvm/store}
RAM=${CI_JOBVM_RAM:-/dev/shm/ci-jobvm}                  # where layers lived before the bounded mount (2026-12-06): `status` reports, `clean` removes what a crash left there
RAM_MOUNT_PARENT=$(readlink -m -- "${CI_JOBVM_RAM_MOUNT:-/run/ci-jobvm}")   # every run mounts its own bounded tmpfs below this (the parent is a plain directory on /run)
RAM_MOUNT=                # this run's layer mount (ram_mount): empty until it is made, and again once it is gone
RAM_LIMIT_GIVEN=          # --ram-limit-gb, validated (whole GiB); empty: the default
RAM_LIMIT_MB=             # the size of this run's layer mount (MiB)
RAM_LIMIT_WHY=            # where the limit comes from, in a log line
RAM_PEAK_MB=0             # the most this run's layer mount held while a VM ran, as the host saw it (MiB)
RAM_PEAK_SAID=            # set once the run's line about that most was printed (the end of a factory, or its exit path)
RAM_AVAIL_MB=             # the memory available when this run chose its limit (MiB)
NEED_TSV=$HERE/ci-jobvm-need.tsv   # what the heaviest measured job of a profile wrote into its layer (MiB) — in the repository, not in the image
VM_LAYER_MIN_MB=512       # the room a VM needs on the layer mount to start
PROBE_STEP_MB=256         # dry-run: the disk-fill probe writes this much at a time
PROBE_CAP_MB=2048         # ... and at most this much, so the dry run stays short; a smaller limit is reached first
LIB=${CI_JOBVM_LIB:-/usr/local/lib/ci-jobvm}
VM_USER=ci-jobvm
NS=${CI_JOBVM_NS:-ci-jobvm}
WG_IF=wgci
WG_KEY=${CI_JOBVM_WG_KEY:-/etc/wireguard/wgci.key}
# The hub's CI tunnel. Its public key is PINNED: a different key is a
# different server, and the tunnel must not come up with it.
WG_HUB_PUB=${CI_JOBVM_WG_HUB_PUB:-3cleVsgwwwutvW9jS8sMU3efcHUrgyENLBS66TBb5gE=}
WG_HUB_ENDPOINT=${CI_JOBVM_WG_HUB_ENDPOINT:-inr2.cashu.exchange:51823}
# This machine's /32 in the CI tunnel (the hub is 10.99.2.1; the first machine
# is 10.99.2.2). One address per CI machine: a second machine sets
# CI_JOBVM_WG_ADDR, and the hub holds that machine's public key as the peer
# for that address (docs/ci-jobvm.md, section 4, "A second CI machine").
WG_ADDR=${CI_JOBVM_WG_ADDR:-10.99.2.2}
NETNS_DIR=${CI_JOBVM_NETNS_DIR:-/etc/netns}   # where `ip netns exec` reads the namespace's resolv.conf
EXIT_IP=${CI_JOBVM_EXIT_IP:-}               # the hub's public address; net-pin writes it down
EXIT_IP_FILE=/etc/ci-jobvm/exit-ip
WG_DNS=${CI_JOBVM_DNS:-9.9.9.9 149.112.112.112}
GOLDEN=${CI_JOBVM_IMAGE:-$STORE/golden.qcow2}
BASE_IMAGE=$STORE/base/debian-13-genericcloud-amd64.qcow2   # what it is called here
BASE_NAME=debian-13-genericcloud-amd64-20261130-2678.qcow2  # what it is called there
# The DATED build the pin below names — never `latest`: that symlink moves
# with every Debian point release, and on 2026-12-08 it moved to
# 20261208-2686, so `image base` refused the download on a fresh machine
# (2026-12-27, the HP TG01). The dated file was fetched from this directory
# and verified byte for byte against the unchanged pin; nothing in the pin
# moved, only the URL now names what it always meant. To bump the base is a
# deliberate act: change the directory, the name AND the pin together.
BASE_DIR_URL=https://cloud.debian.org/images/cloud/trixie/20261130-2678
# Pinned 2026-12-05 from the trixie directory's SHA512SUMS (fetched over TLS;
# the directory publishes no detached signature). The base is what every
# golden image is built from, so a different file must never be accepted silently.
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
FUZZ_SECS=20
FUZZ_SEED=1
FUZZ_MIN=200000
JOB_TIMEOUT=10800
MAX_LIFETIME=14400              # `run`: the factory stops by itself after this (seconds)
FACTORY_STARTED=                # when `run` began (epoch seconds); empty where there is no factory
FACTORY_STOP=                   # why the factory starts no further VM; empty while it may
LIFETIME_REASON=
PACKAGES_SHA256=                # the installed package list of the image just built
CACHE_COMMIT=                   # what the crates-cache clone of that build resolved to
REPO_SLUG=
EXTRA_LABELS=()
STANDING_LABEL=               # --standing-label: the machine's own label, after the session label; empty on a hand-started run
SESSION_LABEL=                # empty until `run` resolves it (given, or made)
IMAGE=
QEMU_PID=
PROXY_PID=
CUR_ID=
DIAG_PORT=ci-jobvm-diag                # the serial port a job VM's runner logs leave by (its name, host and guest)
DIAG_LIMIT=$((64 * 1024 * 1024))       # a kept runner-log archive is at most this big, on disk (bytes)
DIAG_INFLATE=$((128 * 1024 * 1024))    # ... and inflates to at most this (bytes): a small file that inflates without end is refused
SHELL_DIR=                # `shell`: the checkout that is copied in (default: the current directory)
SHELL_CMD=()              # `shell`: the command after `--` — none: a shell on this terminal
SHELL_LIFETIME=3600       # `shell`: how long the VM may live unless --max-lifetime says (seconds)
LIFETIME_GIVEN=           # set when --max-lifetime was given (run and shell have different defaults)
SHELL_RUNS=$STORE/run     # `shell`: where a local-mode VM's layer lives — on the disk, not in tmpfs
SCRATCH_DIR=${CI_JOBVM_SCRATCH_DIR:-}   # --scratch-dir: where a run's job VMs keep their copy-on-write layers — on a disk, capped by --scratch-gb; empty: on the run's RAM mount, as ever
SCRATCH_GB=               # --scratch-gb: the cap of layer space on the scratch, in whole GiB
SCRATCH_MOUNT=            # this run's scratch mount (scratch_mount): empty until it is made, and again once it is gone
SCRATCH_IMG=              # the sparse file the scratch mount is a loop of; deleted with the mount
SCRATCH_PEAK_MB=0         # the most this run's scratch held while a VM ran, as the host saw it (MiB)
SCRATCH_PEAK_SAID=        # set once the run's line about that most was printed
ARTIFACTS=                # `shell --artifacts FILE`: a second serial port; the VM writes one tar.gz stream to it and the host reads the file back as bytes — how a local-mode VM hands build outputs out
ARTIFACTS_MB=${CI_JOBVM_ARTIFACTS_MB:-4096}   # the most a VM may hand out (MiB): more is not sent
KIND=                     # --kind: the kind of VM a run's jobs ask for (tools/ci-jobvm-kinds.tsv); a label beside the session label, and what picks the image
KINDS_TSV=$HERE/ci-jobvm-kinds.tsv
SHELL_TARBALL=checkout.tar
SHELL_TARBALL_MAX=2147483647     # bytes: a file over 2 GiB does not go onto the ISO 9660 seed disc whole (genisoimage's own account) # `shell`: the checkout, as one file on the seed disc
BOOT_TIMEOUT=120          # `shell`: a VM that has not reached its start-up script by then is ended
IMPORTS=()                # `shell --import NAME=FILE`: what the session sends in after boot
IMPORT_MAX_BYTES=4194304  # an import is a credential or a config, not a checkout: at most 4 MiB
IMPORT_PORT=ci-jobvm-import   # the virtio-serial port the guest reads its imports from
SHELL_TMPFS=              # `shell --layer-tmpfs`: the VM's layer on a bounded, noswap tmpfs of this run's, as a job VM's is
CONSOLE_SEEN=0            # `shell`: console lines already streamed
CONSOLE_ON=''             # `shell`: set once the guest's first CI_JOBVM: line was seen
CONSOLE_STOP=''           # `shell`: a command's exit line — the console is shown up to it
CONSOLE_DONE=''           # `shell`: set once that line was shown

VM_PATH=${CI_JOBVM_PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}
ORGS_FILE=$HERE/ci-jobvm-orgs.txt   # the organisations a job VM may be booted for (owner's ruling 2026-12-27)

# --- where automated verdicts may go (owner's ruling 2026-12-27) ----------------
#
# "we only do automated verdicts on opentollgate and amperstrand projects.
# never other repos": `run --repo` is held to tools/ci-jobvm-orgs.txt in the
# argument parsing, before anything is made — the same list ci-manual.sh and
# ci-jobvm-watch.sh read.

org_allowed() {
    # $1 = OWNER/NAME. Status 0 when OWNER is in tools/ci-jobvm-orgs.txt
    # (one organisation per line, compared without case); the list must be
    # readable — without it nothing may run.
    local owner=${1%%/*} o
    [ -r "$ORGS_FILE" ] || die "no list of organisations at $ORGS_FILE — nothing may run or post without it"
    while IFS= read -r o || [ -n "$o" ]; do
        case "$o" in ''|'#'*) continue ;; esac
        [ "${o,,}" = "${owner,,}" ] && return 0
    done < "$ORGS_FILE"
    return 1
}

org_refusal() {
    # $1 = OWNER/NAME. The one-line refusal: the repository, and the list.
    printf '%s is outside the organisations automated verdicts may touch — %s names: %s (owner ruling 2026-12-27) — nothing is made, registered or posted\n' \
        "$1" "$ORGS_FILE" "$(grep -vE '^[[:space:]]*(#|$)' "$ORGS_FILE" 2>/dev/null | tr '\n' ' ' | sed 's/ *$//')"
}


as_vm_user() {
    # Sets VM_LAUNCH: the prefix of both launch chains (the proxy, a job VM
    # with every nc QEMU spawns for guestfwd). It begins with `env -i`: a
    # process running as the VM user sees nothing of this shell's
    # environment, so nothing of it can be read from inside a VM (the
    # registration credential in particular; 2026-12-06: they inherited it
    # whole). env comes BEFORE setpriv: the environment is dropped while the
    # process is still root's, not once it has become the VM user's.
    # Everything a chain needs is passed explicitly; --self-test runs both
    # chains with stubs and reads back what they saw.
    VM_LAUNCH=(env -i "PATH=$VM_PATH" setpriv --reuid="$VM_USER" --regid="$VM_USER" --init-groups)
}

# --- the registration credential -----------------------------------------------
# CI_JOBVM_GH_TOKEN (or _FILE) is a token for ONE repository. It lives in
# REG_TOKEN, a plain shell variable, and goes to gh per call (reg_gh): in that
# one call's environment and in no other process. It is never put into this
# shell's environment, so no child of this tool inherits it. A token given as
# a variable is taken out of the environment before anything else runs; across
# the re-exec into the CI namespace it travels on a file descriptor.
REG_TOKEN=
if [ -n "${CI_JOBVM_GH_TOKEN:-}" ]; then
    REG_TOKEN=$CI_JOBVM_GH_TOKEN
    unset CI_JOBVM_GH_TOKEN
fi
if [ "${CI_JOBVM_TOKEN_FD:-}" = 1 ]; then
    t=
    { IFS= read -r t <&3; } 2>/dev/null || t=
    { exec 3<&-; } 2>/dev/null || true
    unset CI_JOBVM_TOKEN_FD
    [ -n "$t" ] || { printf 'ci-jobvm: the registration credential did not survive the entry into the namespace\n' >&2; exit 3; }
    REG_TOKEN=$t
fi

# --- prerequisites -------------------------------------------------------------

need_cmds() {
    local c
    for c in "$@"; do command -v "$c" >/dev/null 2>&1 || { printf 'ci-jobvm: missing command: %s\n' "$c" >&2; exit 3; }; done
}
need_root() { [ "$(id -u)" = 0 ] || { printf 'ci-jobvm: run as root (KVM, tmpfs layers)\n' >&2; exit 3; }; }

# --- the layers of a run: a tmpfs of the run's own, bounded ---------------------

ram_limit_ok() {
    # $1 = the value of --ram-limit-gb. A whole number of GiB, at least 1, and
    # nothing else: no fraction (a mount's size is not rounded up behind the
    # operator's back), no unit, no sign. Prints it in plain decimal (a
    # leading zero would be octal to the shell's arithmetic) or, with status
    # 1, why the value is refused.
    local why=
    case "$1" in
        '') why='it is empty' ;;
        *[!0-9]*) why='it is not a whole number' ;;
        ???????*) why='it has more than six digits' ;;
    esac
    [ -z "$why" ] || { printf 'ci-jobvm: --ram-limit-gb must be a whole number of GiB, at least 1 — %s: %q\n' "$why" "$1"; return 1; }
    [ "$((10#$1))" -ge 1 ] || { printf 'ci-jobvm: --ram-limit-gb must be at least 1 — not %q\n' "$1"; return 1; }
    printf '%s\n' "$((10#$1))"
}

ram_limit_default() {
    # $1 = the memory available (MiB). The limit nobody chose, in GiB: the
    # smaller of 12 and a third of it, never below 2.
    local gib=$(( $1 / 3072 ))
    [ "$gib" -le 12 ] || gib=12
    [ "$gib" -ge 2 ] || gib=2
    printf '%s\n' "$gib"
}

ram_limit_resolve() {
    # Sets RAM_LIMIT_MB and RAM_LIMIT_WHY: --ram-limit-gb, else the default.
    # A limit over half of the memory available is the operator's choice, and
    # is said: a job that fills it leaves the host little.
    local avail gib
    avail=$(awk '/^MemAvailable:/ { print int($2 / 1024) }' /proc/meminfo 2>/dev/null)
    case "${avail:-}" in ''|*[!0-9]*) die "could not read the memory available (/proc/meminfo) — not choosing a limit for the layers blindly" ;; esac
    RAM_AVAIL_MB=$avail
    if [ -n "$RAM_LIMIT_GIVEN" ]; then
        RAM_LIMIT_MB=$((RAM_LIMIT_GIVEN * 1024))
        RAM_LIMIT_WHY="--ram-limit-gb $RAM_LIMIT_GIVEN"
    else
        gib=$(ram_limit_default "$avail")
        RAM_LIMIT_MB=$((gib * 1024))
        RAM_LIMIT_WHY="the default: the smaller of 12 and a third of the ${avail} MiB available"
    fi
    [ "$((RAM_LIMIT_MB / 2))" -le "$avail" ] \
        || log "note: the layer limit of $((RAM_LIMIT_MB / 1024)) GiB is over half of the ${avail} MiB of memory available — a job that fills it leaves the host little"
}

ram_mount() {
    # $1 = this run's name for its mount. Mounts the tmpfs the layers of this
    # run live on — a mount point of this run's own below RAM_MOUNT_PARENT
    # (not a directory in /dev/shm, which every other process on the host
    # shares and nothing bounds), size= the limit, the VM user's, mode 700 —
    # and sets RAM_MOUNT to it. No VM runs without it: a mount that cannot be
    # made is refused, never replaced by /dev/shm. Call it with cleanup armed
    # (the EXIT trap), so that a signal on the way in still takes it away.
    local name=$1 opts
    case "$name" in ''|*[!A-Za-z0-9._-]*) die "internal: not a name for a layer mount: $name" ;; esac
    [ -z "${RAM_MOUNT:-}" ] || die "internal: this run's layer mount is already made ($RAM_MOUNT)"
    [ -n "${RAM_LIMIT_MB:-}" ] || die "internal: no limit for the layer mount (ram_limit_resolve comes first)"
    install -d -m 755 "$RAM_MOUNT_PARENT" || die "could not make $RAM_MOUNT_PARENT"
    RAM_MOUNT=$RAM_MOUNT_PARENT/$name
    mkdir "$RAM_MOUNT" || { RAM_MOUNT=; die "the mount point $RAM_MOUNT_PARENT/$name is already there — a run still going, or one that was killed (tools/ci-jobvm.sh status, then clean)"; }
    opts="size=${RAM_LIMIT_MB}m,mode=700,uid=$VM_USER,gid=$VM_USER,noswap"
    if ! mount -t tmpfs -o "$opts" ci-jobvm "$RAM_MOUNT"; then
        rmdir "$RAM_MOUNT" 2>/dev/null || true
        RAM_MOUNT=
        die "could not mount a tmpfs ($opts) at $RAM_MOUNT_PARENT/$name — not starting without it (no fall back to $RAM)"
    fi
    # noswap is read back from the mount as the kernel renders it, never
    # assumed from the option that was asked for: a tmpfs without it can put
    # a layer's pages on a swap device — a disk. Such a mount is not kept.
    if ! mount_noswap "$RAM_MOUNT"; then
        umount "$RAM_MOUNT" 2>/dev/null || true
        rmdir "$RAM_MOUNT" 2>/dev/null || true
        RAM_MOUNT=
        die "the layer mount $RAM_MOUNT_PARENT/$name was made, but the kernel does not render noswap among its options — its pages could reach a swap device; not starting"
    fi
    printf '%s\n' "$$" > "$RAM_MOUNT/owner.pid" 2>/dev/null || true    # who made it: `clean` leaves a mount whose run is alive alone
    log "layers of this run: $RAM_MOUNT — a tmpfs of at most $((RAM_LIMIT_MB / 1024)) GiB, noswap ($RAM_LIMIT_WHY); unmounted when this run ends"
}

mount_noswap() {
    # $1 = a mount point. Status 0 when the mount's options, as the kernel
    # renders them in a mount table (/proc/self/mountinfo: the superblock's
    # options come after the separator, the file system type and the source),
    # carry noswap — and the mount is a tmpfs at exactly that point.
    # CI_JOBVM_MOUNTINFO: another such table (the self-test).
    awk -v m="$1" '
        {
            sep = 0
            for (i = 1; i <= NF; i++) if ($i == "-") { sep = i; break }
            if (!sep || $5 != m || $(sep + 1) != "tmpfs") next
            n = split($(sep + 3), o, ",")
            for (j = 1; j <= n; j++) if (o[j] == "noswap") found = 1
        }
        END { exit found ? 0 : 1 }' "${CI_JOBVM_MOUNTINFO:-/proc/self/mountinfo}" 2>/dev/null
}

ram_peak_line() {
    # The one line a run that had a factory ends with about its layer mount:
    # the most it held, as the host saw it. Printed once — at the end of the
    # factory, or on its exit path (cleanup) when it did not get there. The
    # scratch gets its own line, when the run has one (scratch_peak_line).
    if [ -z "${RAM_PEAK_SAID:-}" ] && [ -n "${RAM_MOUNT:-}" ]; then
        ram_peak_sample
        RAM_PEAK_SAID=1
        log "layer mount: at its most $RAM_PEAK_MB MiB of the $RAM_LIMIT_MB MiB limit ($RAM_LIMIT_WHY), as the host saw it"
    fi
    scratch_peak_line
    return 0
}

# --- the scratch of a run: a disk-backed, capped place for the layers ---------

layer_limit_mb() {
    # The cap of the place a VM's layer of this run lives on: the scratch's,
    # when the run has one; else the RAM mount's.
    if [ -n "${SCRATCH_MOUNT:-}" ]; then printf '%s\n' "$((SCRATCH_GB * 1024))"; else printf '%s\n' "${RAM_LIMIT_MB:-0}"; fi
}

layer_peak_mb() {
    # The most that place held, as the host saw it (ram_peak_sample).
    if [ -n "${SCRATCH_MOUNT:-}" ]; then printf '%s\n' "${SCRATCH_PEAK_MB:-0}"; else printf '%s\n' "${RAM_PEAK_MB:-0}"; fi
}

layer_disk_path() {
    # $1 = a VM's job directory. The path of its copy-on-write layer as the
    # host names it: in the directory (the RAM mount, or local mode's disk)
    # — or, with a scratch, in a directory of the VM's own on the scratch.
    if [ -n "${SCRATCH_MOUNT:-}" ]; then printf '%s/%s/disk.qcow2\n' "$SCRATCH_MOUNT" "$(basename "$1")"; else printf '%s/disk.qcow2\n' "$1"; fi
}

scratch_gb_ok() {
    # $1 = the value of --scratch-gb. A whole number of GiB, at least 1, and
    # nothing else — as --ram-limit-gb. Prints it in plain decimal, or with
    # status 1 why the value is refused.
    local why=
    case "$1" in
        '') why='it is empty' ;;
        *[!0-9]*) why='it is not a whole number' ;;
        ???????*) why='it has more than six digits' ;;
    esac
    [ -z "$why" ] || { printf 'ci-jobvm: --scratch-gb must be a whole number of GiB, at least 1 — %s: %q\n' "$why" "$1"; return 1; }
    [ "$((10#$1))" -ge 1 ] || { printf 'ci-jobvm: --scratch-gb must be at least 1 — not %q\n' "$1"; return 1; }
    printf '%s\n' "$((10#$1))"
}

scratch_mount() {
    # $1 = this run's name (its RAM mount's, where it has one; it ends in the
    # maker's pid, so `clean` can tell a live run from a dead one's leftover).
    # With --scratch-dir and --scratch-gb: a sparse file of SCRATCH_GB GiB
    # under the directory, ext4 on a loop device, mounted at <dir>/<name> —
    # the VM user's, mode 700 — and SCRATCH_MOUNT set to it. Only the job
    # VMs' copy-on-write layers go there: what a job writes, which is data
    # and never a secret. The seed (the one-time configuration) and the
    # logs stay on the RAM mount. The cap is a filesystem's size: a job that
    # fills it gets an I/O error from its disk, as on the RAM mount — never
    # a full host disk. Without --scratch-dir: nothing is made.
    local name=$1 img mnt fs avail
    [ -n "${SCRATCH_DIR:-}" ] || return 0
    [ -n "${SCRATCH_GB:-}" ] || die "--scratch-dir needs --scratch-gb — the cap of layer space on it, in whole GiB"
    [ -z "${SCRATCH_MOUNT:-}" ] || die "internal: this run's scratch mount is already made ($SCRATCH_MOUNT)"
    case "$name" in ''|*[!A-Za-z0-9._-]*) die "internal: not a name for a scratch mount: $name" ;; esac
    need_cmds truncate mkfs.ext4 losetup
    [ -d "$SCRATCH_DIR" ] || die "--scratch-dir is not a directory: $SCRATCH_DIR"
    [ -e /dev/loop-control ] || [ -e /dev/loop0 ] || die "no loop device on this host (/dev/loop-control): load the loop module on the host — the scratch is an ext4 on a loop device"
    install -d -m 755 "$SCRATCH_DIR"
    fs=$(findmnt -n -o FSTYPE -T "$SCRATCH_DIR" 2>/dev/null)
    case "${fs:-}" in tmpfs|devtmpfs|proc|sysfs|overlay|ramfs) die "--scratch-dir is on a ${fs:-filesystem of no kind this tool knows} — the scratch must be on a disk: $SCRATCH_DIR" ;; esac
    # The cap must fit the disk with room to spare: a sparse file only takes
    # what is written, but a run whose cap is over the free space would fill
    # the disk itself — everyone's — before its own cap says stop.
    avail=$(df -BM --output=avail "$SCRATCH_DIR" | awk 'NR==2{gsub(/M/,""); print $1}')
    [ "${avail:-0}" -ge "$((SCRATCH_GB * 1024 + 2048))" ] \
        || die "only ${avail:-?} MiB free on $SCRATCH_DIR: a scratch of $SCRATCH_GB GiB wants that much and 2 GiB to spare — a run must hit its own cap, never a full disk"
    img=$SCRATCH_DIR/$name.img
    mnt=$SCRATCH_DIR/$name
    [ ! -e "$img" ] && [ ! -e "$mnt" ] || die "$img or $mnt is already there — a run still going, or one that was killed (tools/ci-jobvm.sh status, then clean)"
    truncate -s "${SCRATCH_GB}G" "$img" || die "could not make the scratch file $img"
    chattr +C "$img" 2>/dev/null || true      # btrfs: no copy-on-write for an image file; elsewhere nothing, ignored
    if ! mkfs.ext4 -q -F -O ^has_journal -m 0 "$img"; then
        rm -f "$img"
        die "could not make an ext4 filesystem on $img"
    fi
    mkdir "$mnt" || { rm -f "$img"; die "could not make the mount point $mnt"; }
    if ! mount -o loop "$img" "$mnt"; then
        rmdir "$mnt" 2>/dev/null || true
        rm -f "$img"
        die "could not mount $img at $mnt on a loop device — not starting without the scratch"
    fi
    chown "$VM_USER:$VM_USER" "$mnt" && chmod 700 "$mnt"
    SCRATCH_MOUNT=$mnt SCRATCH_IMG=$img
    log "scratch of this run: $SCRATCH_MOUNT — at most $SCRATCH_GB GiB on $SCRATCH_DIR ($fs), an ext4 on the sparse file $(basename "$img") over a loop device; only the job VMs' layers go there; unmounted and the file deleted when this run ends"
}

scratch_unmount() {
    # Takes this run's scratch away — unmounted, its loop device freed with
    # the unmount, the sparse file deleted (what a job wrote is gone with
    # it) — and removes the mount point. On every way out (cleanup); never a
    # failure here: a scratch that will not go is said, with what is left.
    [ -n "${SCRATCH_MOUNT:-}" ] || return 0
    local m=$SCRATCH_MOUNT img=${SCRATCH_IMG:-} loop
    SCRATCH_MOUNT='' SCRATCH_IMG=''
    [ -d "$m" ] || return 0
    if [ "$(findmnt -n -o TARGET -T "$m" 2>/dev/null)" = "$(readlink -f "$m")" ]; then
        loop=$(findmnt -n -o SOURCE -T "$m" 2>/dev/null)
        umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null \
            || { log "NOTE: the scratch $m did not unmount — tools/ci-jobvm.sh clean; $img stays on the disk until it does"; return 0; }
        case "${loop:-}" in /dev/loop*) losetup -d "$loop" 2>/dev/null || true ;; esac
    fi
    rm -f "$img"
    rmdir "$m" 2>/dev/null || log "NOTE: could not remove the scratch mount point $m"
    return 0
}

scratch_mounts() {
    # Every scratch mount that exists on this host: target and options, one
    # per line — a loop device with ext4 on it, mounted at a path beside
    # which this tool's sparse image (<path>.img) lies. Read from every
    # process's mount table, as ram_mounts reads the tmpfs ones (a run's
    # mounts live in its own namespace). CI_JOBVM_MOUNTS: a table written by
    # hand, as /proc/<pid>/mounts has its lines (the self-test).
    local line t o
    if [ -n "${CI_JOBVM_MOUNTS:-}" ]; then line=$(cat "$CI_JOBVM_MOUNTS" 2>/dev/null); else line=$({ grep -sh '^/dev/loop[0-9]* ' /proc/[0-9]*/mounts 2>/dev/null || true; }); fi
    printf '%s\n' "$line" | awk 'NF >= 4 && $1 ~ /^\/dev\/loop[0-9]+$/ && $3 == "ext4" { print $2, $4 }' | sort -u \
        | while read -r t o; do [ -n "$t" ] && [ -e "$t.img" ] && printf '%s %s\n' "$t" "$o"; done
    return 0
}

scratch_peak_sample() {
    # Records the most this run's scratch holds (MiB) as the HOST sees it.
    [ -n "${SCRATCH_MOUNT:-}" ] || return 0
    local used
    used=$(df -BM --output=used "$SCRATCH_MOUNT" 2>/dev/null | awk 'NR==2{gsub(/M/,""); print $1}')
    case "${used:-}" in
        ''|*[!0-9]*) ;;
        *) [ "$used" -le "${SCRATCH_PEAK_MB:-0}" ] || SCRATCH_PEAK_MB=$used ;;
    esac
    return 0
}

scratch_peak_line() {
    # The one line a run with a scratch ends with about it. Printed once.
    [ -n "${SCRATCH_MOUNT:-}" ] || return 0
    [ -z "${SCRATCH_PEAK_SAID:-}" ] || return 0
    scratch_peak_sample
    SCRATCH_PEAK_SAID=1
    log "scratch: at its most $SCRATCH_PEAK_MB MiB of the $((SCRATCH_GB * 1024)) MiB cap (--scratch-gb $SCRATCH_GB, on $SCRATCH_DIR), as the host saw it"
    return 0
}

layer_size_line() {
    # $1 = a VM's directory on the layer mount, just before it is deleted.
    # One line per job VM: how much its layer held as the HOST saw it — du
    # -sm (MiB) of the directory, which is the copy-on-write layer
    # (disk.qcow2) and what lies beside it (the seed ISO, the serial log) —
    # and the job the VM ran, read from that serial log. Never a failure
    # here: a size or a name that cannot be read is said as "?".
    local dir=$1 total disk job result dpath
    dpath=$(layer_disk_path "$dir")
    total=$(du -sm "$dir" 2>/dev/null | cut -f1) || true
    disk=$(du -sm "$dpath" 2>/dev/null | cut -f1) || true
    # on a scratch the layer is beside the directory, not in it: counted too
    [ "$dpath" = "$dir/disk.qcow2" ] || total=$(( ${total:-0} + ${disk:-0} ))
    # (the serial log may not exist yet — a VM that ended before its first
    # line; its absence is not an error to print)
    job=$(tr -d '\r' 2>/dev/null < "$dir/serial.log" | grep -a -oE 'Running job: .*' | head -1 | sed 's/^Running job: //') || true
    result=$(tr -d '\r' 2>/dev/null < "$dir/serial.log" | grep -a -oE 'completed with result: [A-Za-z]+' | tail -1 | sed 's/^completed with result: //') || true
    [ -n "$job" ] || job='none (the VM ended without running a job)'
    log "layer of $(basename "$dir") deleted: ${total:-?} MiB as the host saw it — du -sm of the VM's directory on the layer mount just before it was deleted (its copy-on-write layer disk.qcow2${SCRATCH_MOUNT:+, on the scratch}: ${disk:-?} MiB; the seed ISO and the serial log are the rest); job: $job${result:+, $result}"
    return 0
}

ram_unmount() {
    # Takes this run's layer mount away — the memory it held is the host's
    # again — and removes the mount point. On every way out (cleanup); never
    # a failure here: a mount that will not go is said, with what is left.
    [ -n "${RAM_MOUNT:-}" ] || return 0
    local m=$RAM_MOUNT
    RAM_MOUNT=
    [ -d "$m" ] || return 0
    if [ "$(findmnt -n -o TARGET -T "$m" 2>/dev/null)" = "$(readlink -f "$m")" ]; then
        umount "$m" 2>/dev/null || umount -l "$m" 2>/dev/null \
            || { log "NOTE: the layer mount $m did not unmount — the memory it holds stays used until it does: umount $m"; return 0; }
    fi
    rmdir "$m" 2>/dev/null || log "NOTE: could not remove the mount point $m"
    return 0
}

ram_peak_sample() {
    # Records the most this run's layer mount holds (MiB) as the HOST sees
    # it. Called while a VM runs and once more when it has exited: a layer
    # file does not shrink, so the last reading is the high-water mark.
    [ -n "${RAM_MOUNT:-}" ] || return 0
    local used
    used=$(df -BM --output=used "$RAM_MOUNT" 2>/dev/null | awk 'NR==2{gsub(/M/,""); print $1}')
    case "${used:-}" in
        ''|*[!0-9]*) ;;
        *) [ "$used" -le "${RAM_PEAK_MB:-0}" ] || RAM_PEAK_MB=$used ;;
    esac
    # ... and the scratch of the run, when it has one: the same reading there.
    scratch_peak_sample
    return 0
}

need_tmpfs_ram() {
    # The layers of this run are on the mount ram_mount made: it is there, it
    # is a tmpfs mounted AT the mount point (not /run, which is a tmpfs too
    # and would pass for it once the mount is gone), and it has the room a
    # VM needs. Asked before every VM: a mount taken away under a running
    # factory (`clean`) ends it here — nothing falls back to another place.
    local fs at avail
    [ -n "${RAM_MOUNT:-}" ] || die "no layer mount for this run (ram_mount makes it before any VM)"
    fs=$(findmnt -n -o FSTYPE -T "$RAM_MOUNT" 2>/dev/null)
    at=$(findmnt -n -o TARGET -T "$RAM_MOUNT" 2>/dev/null)
    { [ "$fs" = tmpfs ] && [ "$at" = "$(readlink -f "$RAM_MOUNT")" ]; } \
        || die "$RAM_MOUNT is not a tmpfs of this run's own (found: ${fs:-nothing}, mounted at ${at:-nothing}) — layers and seeds carry one-time secrets and must never reach a disk; not starting"
    avail=$(df -BM --output=avail "$RAM_MOUNT" | awk 'NR==2{gsub(/M/,""); print $1}')
    [ "${avail:-0}" -ge "$VM_LAYER_MIN_MB" ] \
        || die "only ${avail:-?} MiB free on $RAM_MOUNT (its limit is $RAM_LIMIT_MB MiB): a VM wants at least $VM_LAYER_MIN_MB MiB to start"
    # With a scratch, the layer's place is this run's scratch — an ext4
    # mounted AT the mount point (not the directory it shadows) — with the
    # room a VM needs.
    if [ -n "${SCRATCH_MOUNT:-}" ]; then
        local sfs sat savail
        sfs=$(findmnt -n -o FSTYPE -T "$SCRATCH_MOUNT" 2>/dev/null)
        sat=$(findmnt -n -o TARGET -T "$SCRATCH_MOUNT" 2>/dev/null)
        { [ "$sfs" = ext4 ] && [ "$sat" = "$(readlink -f "$SCRATCH_MOUNT")" ]; } \
            || die "$SCRATCH_MOUNT is not the scratch of this run's own (found: ${sfs:-nothing}, mounted at ${sat:-nothing}) — not starting"
        savail=$(df -BM --output=avail "$SCRATCH_MOUNT" | awk 'NR==2{gsub(/M/,""); print $1}')
        [ "${savail:-0}" -ge "$VM_LAYER_MIN_MB" ] \
            || die "only ${savail:-?} MiB free on the scratch $SCRATCH_MOUNT (its cap is $((SCRATCH_GB * 1024)) MiB): a VM wants at least $VM_LAYER_MIN_MB MiB to start"
    fi
}

ram_mounts() {
    # Every layer mount that exists on this host: its target and its options,
    # one per line. A run mounts its tmpfs inside the mount namespace `ip
    # netns exec` gives it, which the root namespace never sees (measured
    # 2026-12-06: `mount | grep ci-jobvm` shows nothing while a factory
    # runs) — so every process's mount table is read, not only this one's.
    # CI_JOBVM_MOUNTS: a table written by hand, as /proc/<pid>/mounts has
    # its lines (the self-test).
    if [ -n "${CI_JOBVM_MOUNTS:-}" ]; then
        awk 'NF >= 4 && $1 == "ci-jobvm" && $3 == "tmpfs" { print $2, $4 }' "$CI_JOBVM_MOUNTS" 2>/dev/null | sort -u
        return 0
    fi
    # (a process that exits while its table is read is an error to grep — not
    # to this: the lines there are, are the mounts there are)
    { grep -sh '^ci-jobvm ' /proc/[0-9]*/mounts 2>/dev/null || true; } | awk 'NF >= 4 && $1 == "ci-jobvm" && $3 == "tmpfs" { print $2, $4 }' | sort -u
    return 0
}

ram_mount_holders() {
    # $1 = a layer mount, $2 = its filesystem type (tmpfs: a RAM mount; ext4:
    # a scratch). The pids whose mount table has it: the processes still in
    # the namespace it was made in — its run, and whatever the run started
    # (the proxy, a VM).
    local f p fs=${2:-tmpfs}
    for f in /proc/[0-9]*/mounts; do
        p=${f#/proc/}; p=${p%/mounts}
        grep -qs -F " $1 $fs " "$f" && printf '%s\n' "$p"
    done
    return 0
}

ram_limit_of() {
    # $1 = a mount's options as findmnt prints them. Its size in MiB.
    local size=${1#*size=} rest
    [ "$size" != "$1" ] || { printf '?\n'; return 0; }
    size=${size%%,*}
    rest=${size%[kMGT]}
    case "$size" in
        *k) printf '%s\n' "$(( ${rest:-0} / 1024 ))" ;;
        *M) printf '%s\n' "$rest" ;;
        *G) printf '%s\n' "$(( ${rest:-0} * 1024 ))" ;;
        *T) printf '%s\n' "$(( ${rest:-0} * 1024 * 1024 ))" ;;
        *) printf '?\n' ;;
    esac
}

ram_mount_owner() {
    # $1 = a layer mount. Prints the pid that made it and is still running
    # one of this tool's commands, or nothing: a dead one, or a pid that now
    # belongs to something else. The pid is the last part of the mount's
    # name (run-<pid>, dry-<time>-<pid>, verify-<time>-<pid>), which every
    # namespace can read — a file inside the mount, only its own can.
    local pid=${1##*-}
    case "${pid:-}" in
        ''|*[!0-9]*) return 0 ;;
    esac
    kill -0 "$pid" 2>/dev/null && ps -o args= -p "$pid" 2>/dev/null | grep -q 'ci-jobvm[.]sh' && printf '%s\n' "$pid"
    return 0
}

# --- what the jobs of a run write: measured, per profile ------------------------

jobs_ok() {
    # $1 = the value of --jobs. A whole number, at least 1, and nothing else
    # (how many job VMs the factory boots in all — one at a time). Prints it
    # in plain decimal or, with status 1, why the value is refused.
    local why=
    case "$1" in
        '') why='it is empty' ;;
        *[!0-9]*) why='it is not a whole number' ;;
        ???????*) why='it has more than six digits' ;;
    esac
    [ -z "$why" ] || { printf 'ci-jobvm: --jobs must be a whole number, at least 1 — %s: %q\n' "$why" "$1"; return 1; }
    [ "$((10#$1))" -ge 1 ] || { printf 'ci-jobvm: --jobs must be at least 1 — not %q\n' "$1"; return 1; }
    printf '%s\n' "$((10#$1))"
}

need_row() {
    # $1 = the table (tools/ci-jobvm-need.tsv), $2 = a profile. Prints the
    # profile's row — what its heaviest measured job wrote into its layer
    # (MiB), that job's name, the GitHub run id, the date — tab-separated,
    # as in the table; nothing when there is no row for the profile, or no
    # table. Status 1, and the reason, for a malformed table — any row of
    # it, asked for or not: a number nobody can read must not pass for
    # "not measured". A row is
    #   profile <TAB> MiB <TAB> job <TAB> run id <TAB> date
    # Blank lines and #-lines are skipped.
    [ -r "$1" ] || return 0
    awk -F'\t' -v p="$2" -v f="$1" '
        function bad(why) { printf "%s line %d: %s\n", f, NR, why; failed = 1; exit 1 }
        /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
        NF != 5 { bad("a row has " NF " field(s), want 5: profile, MiB, job, run id, date") }
        $1 !~ /^[A-Za-z0-9._-]+$/ { bad("its profile name is not a plain token") }
        $2 !~ /^[0-9]+$/ || $2 + 0 < 1 { bad("its MiB is not a whole number of at least 1") }
        $3 == "" { bad("it names no job") }
        $4 !~ /^[0-9]+$/ { bad("its run id is not a number") }
        $5 !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ { bad("its date is not YYYY-MM-DD") }
        $1 == p         {
            if (found) bad("a second row for profile " p)
            row = $0; found = 1
        }
        END { if (!failed && found) print row }
    ' "$1" || return 1
    return 0
}

need_verdict() {
    # $1 = what the heaviest measured job of a profile wrote into its layer
    # (MiB), $2 = that job's name, $3 = the GitHub run id, $4 = the date,
    # $5 = the profile. With RAM_LIMIT_MB, RAM_LIMIT_WHY, RAM_AVAIL_MB and
    # RAM_LIMIT_GIVEN: the need of this run is $1 — the heaviest job's layer.
    # NOT that times --jobs: the factory runs one job VM at a time and
    # deletes each layer before the next VM boots, so its mount never holds
    # more than one job's layer (measured 2026-12-07: the most a five-job run
    # held was one job's 1846 MiB). A pool holding several layers at once
    # would need their sum; this is not one. A limit below the need is
    # refused when nobody chose it (die: status 1, and nothing else runs);
    # chosen with --ram-limit-gb, it is kept and said. A limit that holds
    # the need is said too.
    local need=$(( 10#$1 )) gib=$(( (10#$1 + 1023) / 1024 )) known limit=$RAM_LIMIT_MB why=$RAM_LIMIT_WHY chosen=$RAM_LIMIT_GIVEN flag=--ram-limit-gb
    known="the heaviest job measured on profile $5 wrote $1 MiB into its layer ($2, run $3, $4; $(basename "$NEED_TSV"))"
    # With a scratch the layers live there, so its cap — not the RAM mount's
    # — is what holds the need; a cap chosen with --scratch-gb is the
    # operator's, like one chosen with --ram-limit-gb.
    if [ -n "${SCRATCH_GB:-}" ]; then
        limit=$((SCRATCH_GB * 1024)) why="--scratch-gb $SCRATCH_GB (the layers on $SCRATCH_DIR; the seed and the logs on the RAM mount)"
        chosen=$SCRATCH_GB flag=--scratch-gb
    fi
    if [ "$limit" -lt "$need" ]; then
        if [ -n "$chosen" ]; then
            log "note: $flag $chosen ($limit MiB) is below what the jobs of this run are known to need — about $need MiB ($known). Starting, as chosen: a job that writes past the limit dies of an I/O error"
            return 0
        fi
        die "not starting: the layer limit of this run is $limit MiB ($why), below what its jobs are known to need — about $need MiB ($known; one job VM at a time, so the mount never holds more than this). Memory available: ${RAM_AVAIL_MB:-?} MiB. Start anyway with --ram-limit-gb $gib ($(( gib * 1024 )) MiB) — a job that writes past it dies of an I/O error. Nothing was mounted, minted or registered."
    fi
    log "what the jobs of this run write: about $need MiB is known ($known) and the limit of $limit MiB ($why) holds it"
    return 0
}

ram_need_check() {
    # `run`, before anything is made: holds this run's limit (ram_limit_resolve
    # first) against what is known about the jobs it will run — the row of
    # the image's profile (its manifest names it; tools/ci-jobvm-need.tsv
    # holds the row), as the need of the run (need_verdict). An image this tool did
    # not build, a missing table, a profile without a row: nothing is
    # measured, and that is said — the run starts as it did before, bounded
    # by its limit. A malformed table is refused. Needs IMAGE.
    local img m profile row need_mib job run_id date
    img=$(readlink -f "$IMAGE")
    m=${img%.qcow2}.manifest
    profile=
    [ ! -r "$m" ] || profile=$(man_get "$m" profile)
    if [ -z "$profile" ]; then
        log "note: what the jobs of this run write is not measured — $(basename "$img") was not built by this tool, or its manifest names no profile: no row to hold the limit against"
        return 0
    fi
    if [ ! -r "$NEED_TSV" ]; then
        log "note: what the jobs of this run write is not measured — there is no table at $NEED_TSV"
        return 0
    fi
    if ! row=$(need_row "$NEED_TSV" "$profile"); then
        die "not starting: the table of what jobs write cannot be read — $row. Fix it; a number nobody can check is neither a need nor 'not measured'. Nothing was mounted, minted or registered."
    fi
    if [ -z "$row" ]; then
        log "note: what the jobs of this run write is not measured — no row for profile $profile in $NEED_TSV"
        return 0
    fi
    IFS=$'\t' read -r _ need_mib job run_id date <<< "$row"
    need_verdict "$need_mib" "$job" "$run_id" "$date" "$profile"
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
    # The allowlist: the installed default — unless this run installed its
    # own (CI_JOBVM_ALLOWLIST, prepare_allowlist's .run copy), which is the
    # list the run's log line already announced. (Found 2026-12-27 on the
    # HP: start_proxy read the installed list even when prepare_allowlist
    # had installed a run list — the env var was announced and then not
    # used; the first agent-dev guest had its model endpoint refused while
    # the log said 17 entries. The .run file exists only while such a run
    # is live, so this changes nothing for a run without the env var.)
    [ -r "$LIB/ci-jobvm-egress.py" ] || { printf 'ci-jobvm: %s is missing — tools/ci-jobvm.sh install\n' "$LIB/ci-jobvm-egress.py" >&2; exit 3; }
    # The list in force is the run's: the installed default, or — when
    # prepare_allowlist made one — its copy with the run's additions. (Until
    # 2026-12-27 this handed the proxy the default whatever the run had
    # prepared, and a run's additions never took effect: the note said one
    # list, the proxy held another.)
    local list=$LIB/ci-jobvm-allow.list
    [ "$ALLOWLIST" = "$LIB/ci-jobvm-allow.list.run" ] && list=$ALLOWLIST
    as_vm_user
    "${VM_LAUNCH[@]}" python3 "$LIB/ci-jobvm-egress.py" --listen "127.0.0.1:$1" \
        --allow "$list" 2>>"$2" &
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
    need_cmds ip wg python3
    python3 -c 'import ipaddress, sys; sys.exit(0 if ipaddress.ip_address(sys.argv[1]).version == 4 else 1)' "$WG_ADDR" 2>/dev/null \
        || die "CI_JOBVM_WG_ADDR is not an IPv4 address: '$WG_ADDR' — nothing was made"
    [ -r "$WG_KEY" ] || die "no client key at $WG_KEY — create it (wg genkey) and register its public key as a /32 peer for $WG_ADDR on the hub's $WG_IF (one address per CI machine)"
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
    mkdir -p "$NETNS_DIR/$NS"
    : > "$NETNS_DIR/$NS/resolv.conf"
    local d
    for d in $WG_DNS; do printf 'nameserver %s\n' "$d" >> "$NETNS_DIR/$NS/resolv.conf"; done
    log "namespace $NS is up: its only route is $WG_IF -> $WG_HUB_ENDPOINT, as $WG_ADDR"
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

guest_probe_fill() {
    # $1 = how much the probe writes at most (MiB), $2 = the limit of the
    # mount the VM's layer is on (MiB). Fills the disk on purpose, in steps
    # of PROBE_STEP_MB MiB, each one written and synced before the next, until
    # a write fails or the probe's cap is reached — then says how much was
    # written and what the failure was. Written and synced: a write the guest
    # has only cached has not met the limit yet, and the step that fails is
    # not counted: the guest's own cache had accepted its data, the host had
    # not. The guest does NOT see "no space left on device" (measured
    # 2026-12-06, Debian 13, 6.12): its filesystem still has room, its
    # writeback meets the full mount and the fsync fails with Input/output
    # error (ext4 logs "failed to convert unwritten extents", and stays
    # mounted read-write). The message is whatever dd got.
    # After the package export: that one needs a disk that still writes. The
    # file stays until the VM is gone (its layer goes with it): the host reads
    # the mount once more after the VM has exited, and must find the file.
    # Every step APPENDS — oflag=append alone truncates (measured 2026-12-06:
    # eight steps left a file of one), conv=notrunc says what is meant.
    cat <<FILL
fill=/ci-jobvm-probe-fill
rm -rf "\$fill"
if ! mkdir "\$fill"; then
    echo "CI_JOBVM: probe fill: could not make \$fill"
else
    written=0
    msg=
    while [ "\$written" -lt $1 ]; do
        if out=\$(dd if=/dev/zero of="\$fill/block" bs=1M count=$PROBE_STEP_MB oflag=append conv=notrunc,fsync 2>&1); then
            written=\$((written + $PROBE_STEP_MB))
        else
            msg=\${out##*: }
            break
        fi
    done
    dmesg -n 1 2>/dev/null || true
    if [ -n "\$msg" ]; then
        echo "CI_JOBVM: probe fill: \$written MiB written, then \$msg"
    else
        echo "CI_JOBVM: probe fill: \$written MiB written, then no failure — the probe stops at $1 MiB (the limit is $2 MiB)"
    fi
fi
FILL
}

guest_script_dry() {
    # $1 = proxy port, $2 = a host address to probe, $3 = a site-LAN address,
    # $4 = how much the fill probe writes at most (MiB), $5 = the limit of the
    # mount the VM's layer is on (MiB).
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
DRY
    guest_package_export                 # rehearsed on every dry run (the verdict reads it back)
    guest_probe_fill "$4" "$5"           # then the disk is filled on purpose, until a write fails
    cat <<DRY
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
RUN
    image_has_docker && guest_docker_proxy "$1"
    cat <<RUN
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
RUN
    guest_diag_export
    cat <<RUN
systemctl poweroff
RUN
}

guest_diag_export() {
    # The runner's own logs (_diag) — the only place that says why a
    # registration, download or upload step failed — leave the VM as data,
    # through its second serial port, into a file on the host's disk. The
    # host keeps what arrives only after checking it (diag_keep), so this is
    # called once the runner has exited and the one-time configuration is
    # gone: nothing that leaves the VM is written to make sense of a token.
    # A _diag over 64 MB is not sent — said on the console, with the size.
    # One line says what was sent and how many bytes.
    cat <<DIAG
diag_port=/dev/serial/by-id/virtio-ports/$DIAG_PORT
diag_wait=0
while [ ! -e "\$diag_port" ] && [ "\$diag_wait" -lt 100 ]; do sleep 0.1; diag_wait=\$((diag_wait + 1)); done
if [ ! -e "\$diag_port" ]; then
    # no by-id link: the port may still be there under its own name
    for diag_dev in /sys/class/virtio-ports/*; do
        [ -r "\$diag_dev/name" ] && [ "\$(cat "\$diag_dev/name")" = "$DIAG_PORT" ] && diag_port=/dev/\$(basename "\$diag_dev")
    done
fi
if [ ! -e "\$diag_port" ]; then
    echo "CI_JOBVM: runner logs not sent: no serial port for $DIAG_PORT"
elif [ ! -d /opt/actions-runner/_diag ]; then
    echo "CI_JOBVM: runner logs not sent: /opt/actions-runner/_diag does not exist"
else
    diag_mb=\$(du -sm /opt/actions-runner/_diag | cut -f1)
    if [ "\${diag_mb:-0}" -gt 64 ]; then
        echo "CI_JOBVM: runner logs not sent: \${diag_mb} MB in _diag, over 64 MB"
    else
        # (tar exits 1 when a file changes under it; the archive is still taken)
        diag_tar=ok
        tar -C /opt/actions-runner -czf /tmp/ci-jobvm-diag.tgz _diag 2>/tmp/ci-jobvm-diag.err || [ \$? = 1 ] || diag_tar=failed
        if [ "\$diag_tar" = failed ]; then
            echo "CI_JOBVM: runner logs not sent: tar failed (\$(head -1 /tmp/ci-jobvm-diag.err))"
        else
            diag_bytes=\$(wc -c < /tmp/ci-jobvm-diag.tgz)
            if cat /tmp/ci-jobvm-diag.tgz > "\$diag_port"; then
                echo "CI_JOBVM: runner logs sent: \$diag_bytes bytes of _diag (\${diag_mb} MB) to \$diag_port"
            else
                echo "CI_JOBVM: runner logs not sent: writing to \$diag_port failed"
            fi
        fi
        rm -f /tmp/ci-jobvm-diag.tgz
    fi
fi
rm -f /tmp/ci-jobvm-diag.err
DIAG
}

sh_word() {
    # $1 = a word. The word quoted for any POSIX sh: exactly this word, whatever
    # it holds (' becomes '"'"'). One place, so a command reaches the guest as
    # the words that were given.
    local q=\'\"\'\"\' sq="'"
    printf " '%s'" "${1//"$sq"/$q}"
}

guest_script_shell() {
    # $1 = proxy port, $2 = command | shell. A command's words follow, each one
    # quoted (sh_word): the guest runs exactly those. Local mode: no runner, no
    # one-time configuration — the script takes the checkout off the seed disc,
    # then hands the VM to the command or to a shell. POSIX sh only.
    guest_common "$1"
    cat <<'SHELL'
work=/home/runner/work
seed=/run/ci-jobvm-seed
# the seed disc: the one with cloud-init's label
seed_dev=$(lsblk -rno NAME,LABEL 2>/dev/null | awk '$2 == "cidata" { print "/dev/" $1; exit }')
checkout=no
if [ -n "$seed_dev" ] && mkdir -p "$seed" && mount -o ro "$seed_dev" "$seed" 2>/dev/null; then
    install -d -m 755 -o runner -g runner "$work"
    tar --no-same-owner -xf "$seed/checkout.tar" -C "$work" && checkout=yes
    umount "$seed"
    chown -R runner:runner "$work"
fi
if [ "$checkout" != yes ]; then
    echo "CI_JOBVM: FAIL the checkout did not reach the VM (seed disc: ${seed_dev:-none found})"
    systemctl poweroff
    exit 1
fi
echo "CI_JOBVM: checkout: $(find "$work" -mindepth 1 ! -type d | wc -l) entries unpacked in $work, runner's"
SHELL
    image_has_docker && guest_docker_proxy "$1"
    if [ -n "${ARTIFACTS:-}" ]; then
        cat <<ARTIFACTS
# An artifacts file was given (--artifacts): the second serial port, the way
# a job VM's runner logs leave. If the command left an output directory, it
# goes out as ONE gzip'd tar stream — raw bytes into a file the host reads
# back — and nothing comes back any other way. Bounded: over the cap, not sent.
hand_out() {
    port=/dev/serial/by-id/virtio-ports/$DIAG_PORT
    w=0; while [ ! -e "\$port" ] && [ "\$w" -lt 100 ]; do sleep 0.1; w=\$((w + 1)); done
    if [ ! -e "\$port" ]; then
        for p_dev in /sys/class/virtio-ports/*; do
            [ -r "\$p_dev/name" ] && [ "\$(cat "\$p_dev/name")" = "$DIAG_PORT" ] && port=/dev/\$(basename "\$p_dev")
        done
    fi
    [ -e "\$port" ] || { echo "CI_JOBVM: artifacts not sent: no serial port for $DIAG_PORT"; return 1; }
    [ -d "\$work/.ci-out" ] || { echo "CI_JOBVM: no .ci-out directory — nothing to hand out"; return 0; }
    mb=\$(du -sm "\$work/.ci-out" | cut -f1)
    if [ "\${mb:-0}" -gt "$ARTIFACTS_MB" ]; then
        echo "CI_JOBVM: artifacts not sent: \${mb} MB in .ci-out, over the cap of $ARTIFACTS_MB MB"
        return 1
    fi
    if tar -C "\$work" -czf - .ci-out > "\$port" 2>/tmp/ci-jobvm-artifacts.err; then
        echo "CI_JOBVM: artifacts handed out: \$(find "\$work/.ci-out" -type f | wc -l) file(s), \${mb} MB uncompressed, to \$port"
    else
        echo "CI_JOBVM: artifacts not sent: \$(head -1 /tmp/ci-jobvm-artifacts.err)"
        return 1
    fi
}
ARTIFACTS
    fi
    # the session's imports, between the checkout and what the VM is for
    [ ${#IMPORTS[@]} -eq 0 ] || guest_import_block ${#IMPORTS[@]}
    if [ "$2" = command ]; then
        shift 2
        printf 'set --%s\n' "$(for arg; do sh_word "$arg"; done)"
        cat <<'SHELL'
cd "$work"
# the console is the command's while it runs: the kernel's own messages
# would land between the command's lines, and the serial getty would offer
# its login and probe the terminal
dmesg -n 1 2>/dev/null || true
systemctl mask serial-getty@ttyS0.service 2>/dev/null || true
systemctl stop serial-getty@ttyS0.service 2>/dev/null || true
echo "CI_JOBVM: command starts — as runner, in $work, through the egress proxy"
# stdout and stderr through a pipe: the command sees what a job's step sees,
# not the console terminal (no colour, no progress lines rolled back on it)
( runuser -u runner -- env HOME=/home/runner USER=runner LOGNAME=runner PWD="$work" TERM=dumb \
    PATH="/home/runner/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
    https_proxy="$https_proxy" http_proxy="$http_proxy" HTTPS_PROXY="$HTTPS_PROXY" HTTP_PROXY="$HTTP_PROXY" no_proxy="$no_proxy" NO_PROXY="$NO_PROXY" \
    "$@"
  echo $? >/run/ci-jobvm-shell.rc ) 2>&1 | cat
rc=$(cat /run/ci-jobvm-shell.rc 2>/dev/null) || rc=125
case "$rc" in ''|*[!0-9]*) rc=125 ;; esac
rm -f /run/ci-jobvm-shell.rc
if type hand_out >/dev/null 2>&1; then hand_out; fi
echo
echo "CI_JOBVM_SHELL: exit $rc"
systemctl poweroff
SHELL
    else
        # The login shell is started by the getty, not by this script: the
        # proxy is written into it as values, here and now.
        # $4 = the host terminal's size, "rows cols", if known: the serial
        # line does not carry it over, and a shell on a 24x80 screen that is
        # not there misdraws. A later resize of the host terminal does not
        # reach the guest (stty inside it does).
        local term=${3:-linux} proxy=http://$PROXY_IN_VM:$1 size='' stty_line=
        case "$term" in *[!A-Za-z0-9._-]*|'') term=linux ;; esac    # a plain terminfo name, or the console's own
        size=${4:-}
        case "$size" in
            ''|*[!0-9\ ]*) ;;                                       # not known, or not a size: nothing to set
            *) set -- $size; [ $# -eq 2 ] && [ $1 -gt 0 ] && [ $2 -gt 0 ] && stty_line="stty rows $1 cols $2 2>/dev/null" ;;
        esac
        cat <<SHELL
# the shell: runner logged in on the serial console, in the work directory.
# The system's own getty is out of the way (masked, stopped); the login is a
# process this script starts and waits for, in a session of its own on the
# console — and once it is left, the VM powers off. (Not a drop-in on the
# getty's unit with ExecStopPost: the restart that installs it stops the
# unit's old instance under the new definition, and that ended the VM before
# the shell came up. Not a wrapper as the unit's ExecStart either: systemd
# makes that process the session leader on the tty, and agetty its child
# cannot get the controlling tty. Both seen in real runs.)
agetty=/usr/sbin/agetty
[ -x "\$agetty" ] || agetty=/sbin/agetty
mkdir -p /etc/profile.d
cat > /etc/profile.d/ci-jobvm-shell.sh <<EOF
# ci-jobvm local mode: this VM exists for one shell session.
export PATH="/home/runner/.cargo/bin:\$PATH"
export https_proxy="$proxy" http_proxy="$proxy" HTTPS_PROXY="$proxy" HTTP_PROXY="$proxy" no_proxy=127.0.0.1,localhost NO_PROXY=127.0.0.1,localhost
cd /home/runner/work
${stty_line}
EOF
systemctl mask serial-getty@ttyS0.service 2>/dev/null || true
systemctl stop serial-getty@ttyS0.service 2>/dev/null || true
echo "CI_JOBVM: shell — runner is logged in on ttyS0, in \$work; leave the shell and the VM ends"
login_started=\$(date +%s)
setsid "\$agetty" --autologin runner --noclear --keep-baud 115200,38400,9600 ttyS0 $term </dev/null >/dev/null 2>&1
rc=\$?
echo "CI_JOBVM: the login on ttyS0 ended (status \$rc) — the VM powers off"
echo "CI_JOBVM_LOGIN: exit \$rc" >/dev/ttyS1 2>/dev/null || true
if [ "\$rc" != 0 ] && [ \$(( \$(date +%s) - login_started )) -lt 5 ]; then
    # it ended by itself, not by a hand leaving the shell: say what the system logged
    journalctl --no-pager -n 12 2>/dev/null | sed 's/^/CI_JOBVM: journal: /'
fi
sleep 1
systemctl poweroff
SHELL
    fi
}

# --- imports: what a session sends into its VM after the VM has booted ---------
# A development VM works with credentials (a model key, a GitHub login). They
# are never an image property and never ride on the seed disc: the session
# names them (--import NAME=FILE), the guest says on its second serial line
# that it is reading a port of its own, and only then does the host read each
# file — root's — and write its bytes to that port's Unix socket. Never an
# argument (every user's to read in ps), never a log line, never the layer's
# seed: a guest that is not listening gets nothing.

import_name_ok() {
    # $1 = the NAME of --import NAME=FILE. A plain token: it becomes a file
    # name in the VM user's home, and nothing else — not a directory of it.
    case "$1" in ''|.|..|*[!A-Za-z0-9._+-]*) return 1 ;; esac
}

import_ok() {
    # $1 = NAME=FILE. Status 0 when it may go in: a plain name, and a regular
    # file root can read of at most IMPORT_MAX_BYTES — an import is a
    # credential or a config, never a checkout (the seed disc carries that).
    local spec=$1 name path size
    name=${spec%%=*} path=${spec#*=}
    import_name_ok "$name" || { printf 'ci-jobvm: --import NAME=FILE: not a name: %q (letters, digits, dot, underscore, plus, minus)\n' "$name" >&2; return 1; }
    [ -n "$path" ] && [ "$path" != "$spec" ] || { printf 'ci-jobvm: --import NAME=FILE: no file in %q\n' "$spec" >&2; return 1; }
    # the sender hands its list to python as lines: a path that is two lines
    # would be two files
    case "$path" in *$'\n'*) printf 'ci-jobvm: --import NAME=FILE: a path with a line break in it: %q\n' "$path" >&2; return 1 ;; esac
    { [ -f "$path" ] && [ -r "$path" ]; } || { printf 'ci-jobvm: --import NAME=FILE: not a readable regular file: %q\n' "$path" >&2; return 1; }
    size=$(stat -c %s "$path" 2>/dev/null) || size=
    case "${size:-}" in ''|*[!0-9]*) size= ;; esac
    { [ -n "${size:-}" ] && [ "$size" -le "$IMPORT_MAX_BYTES" ]; } \
        || { printf 'ci-jobvm: --import NAME=FILE: %s is %s bytes — an import is a credential or a config, at most %s bytes\n' "$path" "${size:-?}" "$IMPORT_MAX_BYTES" >&2; return 1; }
}

import_names_unique() {
    # Status 1 when a name is given twice.
    local seen=' ' spec
    for spec in "$@"; do
        case "$seen" in *" ${spec%%=*} "*) return 1 ;; esac
        seen="$seen${spec%%=*} "
    done
}

send_imports() {
    # $1 = the VM's directory. The guest has said it reads its import port.
    # Each file goes now: name, length, bytes — END at the last — to the
    # socket of a virtio-serial port in that directory (the VM user's, mode
    # 700: root and the VM, nobody else). Said: which files, by name and size.
    # Never said or written anywhere else: what they hold.
    local dir=$1 said=
    [ ${#IMPORTS[@]} -gt 0 ] || return 0
    for _ in 1 2 3 4 5 6 7 8 9 10; do [ -S "$dir/import.sock" ] && break; sleep 1; done
    [ -S "$dir/import.sock" ] || { note "imports: nothing to send through — no $dir/import.sock"; return 1; }
    said=$(python3 - "$dir/import.sock" 3<<LIST <<'PY'
$(printf '%s\n' "${IMPORTS[@]}")
LIST
import os, socket, sys
sock = sys.argv[1]
specs = [line.rstrip("\n") for line in os.fdopen(3, "r") if line.strip()]     # the list on descriptor 3: the program has stdin
s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
s.settimeout(60)
s.connect(sock)
sent = []
f = s.makefile("rb")
for spec in specs:
    name, path = spec.split("=", 1)
    with open(path, "rb") as fh:
        data = fh.read()
    # One file at a time, and the guest's word that it has it before the
    # next: what the guest has not taken yet is dropped when the host hangs
    # up (seen 2026-12-27: three files of four, the fourth lost with the close).
    s.sendall(("%s\n%d\n" % (name, len(data))).encode() + data)
    ack = f.readline().strip()
    if ack != ("OK %s" % name).encode():
        sys.exit("no word from the guest that it has %s: %r" % (name, ack[:60]))
    sent.append("%s (%d bytes)" % (name, len(data)))
s.sendall(b"END\n")
if f.readline().strip() != b"BYE":
    sys.exit("no word from the guest that it is done")
s.close()
print("; ".join(sent))
PY
    ) || { note "imports: the guest's port did not take them"; return 1; }
    [ -n "$said" ] || { note "imports: the port took nothing — no file reached the list"; return 1; }
    note "imports sent after boot: ${#IMPORTS[@]} file(s) — $said"
}

guest_import_block() {
    # What the guest does between its checkout and the session's command:
    # read its import port into the VM user's home, then let the image act on
    # what arrived (its /usr/local/bin/ci-jobvm-import, if it has one). POSIX
    # sh; the receiver is Python 3 (the cloud image has it: cloud-init needs
    # it) and is written here, not carried in any image. $1 = how many files.
    local count=$1
    cat <<IMPORT
mkdir -m 700 /run/ci-jobvm-import
cat > /run/ci-jobvm-import/receive.py <<'PY'
import os, re, select, sys, time
port, out, timeout = sys.argv[1], sys.argv[2], float(sys.argv[3])
MAX = $IMPORT_MAX_BYTES
os.makedirs(out, mode=0o700, exist_ok=True)
fd = os.open(port, os.O_RDWR | os.O_NONBLOCK)
buf = bytearray()
deadline = time.monotonic() + timeout

def say(text):
    # to the host, on the same port: that a file is written — the host sends
    # the next only once this is read. Room may have to be waited for.
    data = text.encode()
    for _ in range(200):
        try:
            data = data[os.write(fd, data):]
        except BlockingIOError:
            pass
        if not data:
            return True
        time.sleep(0.01)
    return False

def fill():
    # more bytes into buf; False when the host has closed its end
    remain = deadline - time.monotonic()
    if remain <= 0:
        raise OSError("nothing more arrived within %d s" % int(timeout))
    ready, _, _ = select.select([fd], [], [], min(remain, 5))
    if not ready:
        return True
    try:
        chunk = os.read(fd, 65536)
    except BlockingIOError:
        return True
    if not chunk:
        # No bytes and no error: on this port that is what a read answers
        # while the host has not connected yet — seen 2026-12-27, at once,
        # before the host's first byte — not an end. The end is the END line;
        # a host that never comes is the deadline's to say.
        time.sleep(0.05)
        return True
    buf.extend(chunk)
    return True

def line():
    while b"\\n" not in buf:
        if not fill():
            raise OSError("the host closed the port before the end marker")
    i = buf.index(b"\\n")
    text = bytes(buf[:i]).decode("utf-8", "replace")
    del buf[:i + 1]
    return text

def take(n):
    while len(buf) < n:
        if not fill():
            raise OSError("the host closed the port inside a file")
    data = bytes(buf[:n])
    del buf[:n]
    return data

names, total = set(), 0
while True:
    head = line()
    if head == "END":
        break
    if head in (".", "..") or not re.fullmatch(r"[A-Za-z0-9._+-]+", head) or head in names:
        sys.exit("not a name, or one given twice: %r" % head)
    try:
        n = int(line())
    except ValueError:
        sys.exit("not a length for %s" % head)
    if n < 0 or n > MAX:
        sys.exit("%s: %d bytes is over the %d an import may be" % (head, n, MAX))
    data = take(n)
    path = os.path.join(out, head)
    f = os.fdopen(os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "wb")
    try:
        f.write(data)
    finally:
        f.close()
    names.add(head)
    total += 1
    print("CI_JOBVM: import %s: %d bytes" % (head, n), flush=True)
    if not say("OK %s\\n" % head):
        sys.exit("could not tell the host that %s is written" % head)
print("CI_JOBVM: imports received: %d file(s)" % total, flush=True)
say("BYE\\n")
PY
import_dir=/home/runner/.ci-jobvm-import
rm -rf "\$import_dir"
command -v python3 >/dev/null 2>&1 || { echo "CI_JOBVM: FAIL import: no python3 in the guest"; systemctl poweroff; exit 1; }
i=0
while [ ! -e /dev/virtio-ports/$IMPORT_PORT ] && [ \$i -lt 60 ]; do sleep 0.5; i=\$((i + 1)); done
[ -e /dev/virtio-ports/$IMPORT_PORT ] || { echo "CI_JOBVM: FAIL import: no /dev/virtio-ports/$IMPORT_PORT in the guest"; systemctl poweroff; exit 1; }
echo "CI_JOBVM: imports wanted: $count file(s); asking"
echo "CI_JOBVM_IMPORT: ready" >/dev/ttyS1 2>/dev/null || true
python3 /run/ci-jobvm-import/receive.py /dev/virtio-ports/$IMPORT_PORT "\$import_dir" 60; irc=\$?
if [ "\$irc" != 0 ]; then echo "CI_JOBVM: FAIL import: the receiver ended with \$irc"; systemctl poweroff; exit 1; fi
chown -R runner:runner "\$import_dir"
if [ -x /usr/local/bin/ci-jobvm-import ]; then
    runuser -u runner -- env HOME=/home/runner USER=runner LOGNAME=runner PATH="/home/runner/.cargo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \\
        /usr/local/bin/ci-jobvm-import "\$import_dir" || { echo "CI_JOBVM: FAIL import: the image's ci-jobvm-import ended with \$?"; systemctl poweroff; exit 1; }
    echo "CI_JOBVM: imports handled by the image's ci-jobvm-import"
else
    echo "CI_JOBVM: note: this image has no ci-jobvm-import — the $count file(s) are in \$import_dir for the command"
fi
rm -rf /run/ci-jobvm-import
echo "CI_JOBVM_IMPORT: done" >/dev/ttyS1 2>/dev/null || true
IMPORT
}

# --- VM lifecycle --------------------------------------------------------------

make_seed() {
    # $1 = job dir, holding user-data and meta-data. NoCloud (cidata).
    # A directory that also holds the checkout tarball (local mode) puts it
    # on the same disc: NoCloud reads its two files, the guest script reads
    # the third itself.
    local seed_extra=()
    [ ! -e "$1/$SHELL_TARBALL" ] || seed_extra=("$SHELL_TARBALL")
    printf 'instance-id: %s\nlocal-hostname: ci-jobvm\n' "$(basename "$1")" > "$1/meta-data"
    (cd "$1" && genisoimage -quiet -output seed.iso -volid cidata -joliet -rock user-data meta-data ${seed_extra[@]+"${seed_extra[@]}"} >/dev/null 2>&1) \
        || die "could not write the seed ISO"
    [ -s "$1/seed.iso" ] || die "the seed ISO is empty"
    rm -f "$1/user-data" "$1/$SHELL_TARBALL"      # the one-time configuration now lives only in the ISO (tmpfs, dir 700)
}

start_vm() {
    # $1 = job dir, $2 = proxy port, $3 = on disk: the file the VM's runner
    # logs go to — a job VM only; build, verification and dry-run VMs give none.
    # $4 = "tty": the serial console on this terminal, with the monitor
    # multiplexed on it (local mode's shell) — every other VM writes its
    # console to serial.log in its directory.
    # $5 = "import": a local-mode VM with imports — a virtio-serial port of
    # its own, on a Unix socket in its directory, and always a second serial
    # line to a file: the guest says there that it reads the port.
    # restrict=on: no host, no site LAN, no internet — only guestfwd (the proxy),
    # and nothing at all when no proxy port is given (verification boots).
    # (Local mode's --artifacts uses the second serial port — $3 — the way a
    # job VM's runner logs leave: a raw file the host reads back as bytes.)
    local nic="user,model=virtio-net-pci,restrict=on,ipv6=off" tail tty='' imp=''
    [ -n "${2:-}" ] && nic="$nic,guestfwd=tcp:$PROXY_IN_VM:$2-cmd:nc 127.0.0.1 $2"
    if [ "${4:-}" = tty ]; then
        # and a second serial line, to a file: the shell's end is told on it
        # (ttyS1) — the console itself is the user's terminal, not ours to read
        tail="-serial mon:stdio -serial file:$1/shell-status.log"
        tty=1
    elif [ "${5:-}" = import ]; then
        # the console to its file, and the second line for the import protocol
        tail="-serial file:serial.log -serial file:shell-status.log -monitor unix:monitor.sock,server,nowait"
    else
        tail="-serial file:serial.log -monitor unix:monitor.sock,server,nowait"
    fi
    [ "${5:-}" = import ] && imp=$IMPORT_PORT
    local diag=
    if [ -n "${3:-}" ]; then
        # A second serial port, for data the VM hands out as it ends: its
        # runner's own logs (guest_diag_export). QEMU — unprivileged — writes
        # what the guest sends into this file, on the disk, never into the
        # tmpfs layer that dies with the VM: so root makes the file here and
        # leaves it to the VM user while the VM runs, and takes it back — or
        # deletes it — once the VM is gone (diag_keep). What the guest sends
        # is untrusted: nothing reads it as anything but bytes to be checked.
        : > "$3" && chown "$VM_USER:$VM_USER" "$3" && chmod 600 "$3" \
            || { rm -f "$3"; die "could not make $3 for the VM's runner logs"; }
        diag=$3
    fi
    # As the unprivileged VM user, in its own job directory: a QEMU fault is a
    # fault in that account, not in root's.
    # One exec chain (env -> setpriv -> env -> sh -> qemu): the PID taken here
    # is QEMU's. A new process sees nothing of this shell: every value is
    # passed explicitly. A tty VM gets this terminal's input on its standard
    # input; every other VM gets none (a background command's would be
    # /dev/null or this terminal — said here, not left to the shell).
    if [ -n "$tty" ]; then exec 3<&0; else exec 3</dev/null; fi
    as_vm_user
    # Where the copy-on-write layer lives: in the VM's directory (the RAM
    # mount — bounded, noswap; or local mode's disk) — or, with a scratch
    # (--scratch-dir), in a directory of the VM's own on the run's scratch
    # (disk-backed, capped by --scratch-gb): made here by root and left to
    # the VM user. The seed and the logs stay in the VM's directory.
    local disk=disk.qcow2
    if [ -n "${SCRATCH_MOUNT:-}" ]; then
        disk=$SCRATCH_MOUNT/$(basename "$1")/disk.qcow2
        mkdir -p "${disk%/*}" && chown "$VM_USER:$VM_USER" "${disk%/*}" && chmod 700 "${disk%/*}" \
            || die "could not make the layer's directory on the scratch: ${disk%/*}"
    fi
    # werr: a VM whose layer is on a bounded place — the RAM mount, or a
    # scratch — reports write errors to the guest. QEMU's default
    # (werror=enospc) PAUSES a VM whose host disk is full: a job that hit the
    # limit would hang until the watchdog, and the dry run's fill probe would
    # never report. Reported, the guest's kernel fails the write and the job
    # ends. Empty on an uncapped disk-backed layer (a build, local mode
    # without a scratch): unchanged there.
    "${VM_LAUNCH[@]}" env -C "$1" IMAGE="$IMAGE" DISK_GB="$DISK_GB" SMP="$SMP" MEM="$MEM" nic="$nic" diag="$diag" disk="$disk" \
        diag_name="$DIAG_PORT" tail="$tail" "werr=$([ -n "${RAM_MOUNT:-}${SCRATCH_MOUNT:-}" ] && printf ',werror=report')" \
        imp="$imp" imp_name="$IMPORT_PORT" \
        sh -c '
        set -e
        umask 022
        qemu-img create -q -f qcow2 -b "$IMAGE" -F qcow2 "$disk" "${DISK_GB}G"
        : > serial.log
        # A job VM has a second serial port; what the guest writes to it
        # lands in the file on the host. Every other VM has no such device.
        if [ -n "$diag" ]; then
            set -- -device virtio-serial-pci -chardev "file,id=diag,path=$diag" -device "virtserialport,chardev=diag,name=$diag_name"
        else
            set --
        fi
        # A local-mode VM with imports has a port of its own, on a socket in
        # its directory: what root writes to the socket is what the guest
        # reads, and nothing else reaches the port.
        if [ -n "$imp" ]; then
            set -- "$@" -device virtio-serial-pci -chardev "socket,id=imp,path=import.sock,server=on,wait=off" -device "virtserialport,chardev=imp,name=$imp_name"
        fi
        # The guest is untrusted: no memory merging with other VMs, no guest
        # memory in a core dump, and a seccomp filter on the system calls QEMU
        # makes itself (spawning the guestfwd helper stays allowed). NOT used:
        # -nodefaults and -vga none — with either the cloud image does not
        # come up (bisected 2026-12-05 on diagnostic boots; cause not
        # investigated), so the default display device stays.
        # $tail is unquoted on purpose: it holds two arguments of this
        # tool'"'"'s own making, neither with a space in it (a serial spec,
        # and a monitor socket or nothing).
        exec qemu-system-x86_64 -machine q35,accel=kvm,mem-merge=off,dump-guest-core=off -cpu host -smp "$SMP" -m "$MEM" \
            -drive "file=$disk,if=virtio,format=qcow2,discard=unmap$werr" \
            -drive file=seed.iso,if=virtio,media=cdrom,format=raw,readonly=on \
            -nic "$nic" "$@" \
            -sandbox on \
            -display none -no-reboot $tail' <&3 3<&- &
    exec 3<&-
    QEMU_PID=$!
    echo "$QEMU_PID" > "$1/qemu.pid"
}

factory_lifetime_over() {
    # $1 = now (epoch seconds). Has the factory's maximum lifetime elapsed?
    # Status 0 and LIFETIME_REASON says so; status 1 while it may go on — and
    # always when there is no factory (a build, the dry run: one VM, bounded
    # by their own watchdog).
    LIFETIME_REASON=
    [ -n "${FACTORY_STARTED:-}" ] || return 1
    [ $(( $1 - FACTORY_STARTED )) -ge "$MAX_LIFETIME" ] || return 1
    LIFETIME_REASON="the factory's maximum lifetime has elapsed ($MAX_LIFETIME s)"
}

wait_vm() {
    # $1 = job dir. Echo the milestones; return when QEMU has exited. A VM that
    # overstays (no job within the idle timeout, or past its watchdog) is
    # terminated, and killed if it has not exited 30 s later. The factory's
    # maximum lifetime ends an idle VM the same way; a VM that is running a
    # job is left to finish it (FACTORY_STOP then says why no VM follows).
    local dir=$1 pid=$QEMU_PID start now total seen=0 running
    local watchdog=${VM_WATCHDOG:-$JOB_TIMEOUT} stop_at=0 reason=
    start=$(date +%s)
    while kill -0 "$pid" 2>/dev/null; do
        ram_peak_sample
        # the serial log appears once the VM process has started (it runs as
        # another user, in the background): not there yet simply means nothing
        [ -f "$dir/serial.log" ] && total=$(wc -l < "$dir/serial.log") || total=0
        if [ "$total" -gt "$seen" ]; then
            # The package list's bulk is not echoed — its sha256 and count
            # line is (the host reads the whole list from the log). A serial
            # line ends in \r: grep's \r is the letter r, hence $'…'.
            sed -n "$((seen + 1)),${total}p" "$dir/serial.log" \
                | grep -E 'CI_JOBVM(_IMAGE)?:|Running job:|completed with result|Job result|A session for this runner already exists|Cannot connect|note:|FAIL ' \
                | grep -vE $'^CI_JOBVM_IMAGE: packages [A-Za-z0-9+/=]+\r?$' \
                | sed -E 's/^.*(CI_JOBVM(_IMAGE)?:|Running job:|completed with result|Job result|A session for this runner already exists|Cannot connect|note:|FAIL )/\1/' \
                | cut -c1-170 || true
            seen=$total
        fi
        now=$(date +%s)
        if [ "$stop_at" = 0 ]; then
            if factory_lifetime_over "$now"; then
                if [ -z "$FACTORY_STOP" ]; then
                    FACTORY_STOP=$LIFETIME_REASON
                    running=
                    grep -q 'Running job:' "$dir/serial.log" 2>/dev/null && running=" — this one may finish its job"
                    log "note: $FACTORY_STOP: no new VM will be started$running"
                fi
                grep -q 'Running job:' "$dir/serial.log" 2>/dev/null || reason=$LIFETIME_REASON
            fi
            if [ -z "$reason" ]; then
                if ! grep -q 'Running job:' "$dir/serial.log" 2>/dev/null && [ $((now - start)) -ge "$IDLE_TIMEOUT" ]; then
                    reason="no job within ${IDLE_TIMEOUT} s"
                elif [ $((now - start)) -ge "$watchdog" ]; then
                    reason="VM watchdog (${watchdog} s)"
                fi
            fi
            if [ -n "$reason" ]; then
                # Terminated, not asked. Its disk is a tmpfs layer that is
                # deleted either way, and an idle guest that is asked through
                # the monitor does not shut down within a minute (2026-12-05,
                # measured: the request reaches QEMU, the guest starts to shut
                # down and stalls while its start-up script is still running).
                # A VM that has run its job powers off by itself.
                log "removing the job VM: $reason"
                kill "$pid" 2>/dev/null || true
                stop_at=$((now + 30))
            fi
        elif [ "$now" -ge "$stop_at" ]; then
            log "VM did not exit within 30 s of being terminated — killing it"
            kill -9 "$pid" 2>/dev/null || true
            stop_at=$((now + 30))
        fi
        sleep 2
    done
    set +e
    wait "$pid"
    VM_RC=$?
    set -e
    VM_WALL=$(( $(date +%s) - start ))
    ram_peak_sample                     # the layer at its fullest: the VM is gone, its file is still there
}

teardown_vm() {
    # $1 = job dir (may be gone already). Keeps the serial log on disk: it
    # holds milestones only, never the one-time configuration. $2 = no-log:
    # keeps nothing (a local-mode VM's console is its user's output, already
    # on the user's own terminal).
    local dir=$1 pid
    if [ -n "${QEMU_PID:-}" ] && kill -0 "$QEMU_PID" 2>/dev/null; then
        # The pid file names this job's QEMU, or it names nothing we may signal:
        # a stale file whose PID the kernel has reused points at someone else's
        # process (measured 2026-12-28: a stand-in process was killed; REUSE-20
        # R4A, amperstrand-ops reports/reuse20-r4a-vmspawn-vs-libvirt). QEMU
        # runs in the job dir under the process name qemu-system-x86: both must
        # match. A mismatch is a leak, never a wrong kill; the caller's teardown
        # of the directory goes on below.
        local cwd; cwd=$(readlink "/proc/$QEMU_PID/cwd" 2>/dev/null)
        if [ "$(cat "/proc/$QEMU_PID/comm" 2>/dev/null)" = qemu-system-x86 ] && \
           { [ "$cwd" = "$(readlink -f "$dir" 2>/dev/null)" ] || [ "$cwd" = "$dir (deleted)" ]; }; then
            kill "$QEMU_PID" 2>/dev/null || true
            # QEMU leaves within milliseconds of SIGTERM (measured: 5 ms). Wait
            # for that, bounded, instead of the fixed 2 s every stop used to pay
            # (4 s for two VMs stopped one after the other).
            local i; for i in $(seq 40); do kill -0 "$QEMU_PID" 2>/dev/null || break; sleep 0.05; done
            kill -9 "$QEMU_PID" 2>/dev/null || true
            wait "$QEMU_PID" 2>/dev/null || true
        fi
    fi
    if [ -d "$dir" ]; then
        if [ "${2:-}" != no-log ]; then
            mkdir -p "$STORE/logs"
            cp -f "$dir/serial.log" "$STORE/logs/$(basename "$dir")-serial.log" 2>/dev/null || true
            # what the layer held, said before it is gone (a VM on the layer mount: a job, a dry run, a verification)
            [ -z "${RAM_MOUNT:-}" ] || layer_size_line "$dir"
        fi
        rm -rf "$dir"
        # ... and the VM's directory on the scratch, when the run has one
        [ -z "${SCRATCH_MOUNT:-}" ] || rm -rf "${SCRATCH_MOUNT:?}/$(basename "$dir")"
    fi
        QEMU_PID=
}

# --- the runner's own logs ------------------------------------------------------

diag_check() {
    # $1 = the file a job VM wrote its runner logs to, $2 = the most it may be
    # on disk (bytes), $3 = the most it may inflate to; then what must not be
    # in it — the one-time configuration the VM ran with (and, as it is base64
    # of JSON, every credential it holds). They reach the program on a file
    # descriptor: not on standard input (the program itself comes from there),
    # never as an argument. Status 0 and one line of summary when it is a
    # runner-log archive this tool keeps; status 1 and the reason otherwise.
    # The file was written by an untrusted guest: it is read as bytes, with a
    # bound on how far it inflates, and never extracted to the disk.
    local FILE=$1 LIMIT=$2 INFLATE=$3
    shift 3
    python3 - "$FILE" "$LIMIT" "$INFLATE" 3<<NEEDLES <<'PY'
$(printf '%s\n' "$@")
NEEDLES
import base64, io, json, os, re, sys, tarfile, zlib

path, limit, inflate_limit = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
needles = [n for n in re.split(rb"[\0\n]", os.fdopen(3, "rb").read()) if n]


def refuse(msg):
    print(f"ci-jobvm: the runner logs the VM sent are not kept: {msg}")
    sys.exit(1)


def with_what_it_holds(needle):
    # the configuration itself, and the credentials inside it: the runner
    # would log the token, not the base64 blob it came in
    out = [needle]
    try:
        doc = json.loads(base64.b64decode(needle, validate=True))
    except ValueError:
        return out

    def walk(o):
        if isinstance(o, dict):
            for k, v in o.items():
                if isinstance(v, str):
                    if re.search(r"token|authoriz|secret|password|credential", k, re.I) and len(v) >= 16:
                        out.append(v.encode())
                else:
                    walk(v)
        elif isinstance(o, list):
            for v in o:
                walk(v)

    walk(doc)
    return out


needles = [n for needle in needles for n in with_what_it_holds(needle)]

try:
    with open(path, "rb") as f:
        raw = f.read(limit + 1)
except OSError as e:
    refuse(f"it cannot be read ({e.strerror})")
if len(raw) > limit:
    refuse(f"{os.path.getsize(path)} bytes, over the {limit} bytes kept at most")

# inflate with a bound: a few KB can hold GBs
d = zlib.decompressobj(16 + zlib.MAX_WBITS)
out = bytearray()
pos = 0
try:
    while pos < len(raw) and not d.eof:
        chunk = raw[pos:pos + 65536]
        pos += len(chunk)
        while True:
            out += d.decompress(chunk, inflate_limit + 1 - len(out))
            if len(out) > inflate_limit:
                refuse(f"it inflates to more than {inflate_limit} bytes")
            if d.eof or not d.unconsumed_tail:
                break
            chunk = d.unconsumed_tail
except zlib.error as e:
    refuse(f"it is not gzip data ({e})")
if not d.eof:
    refuse("truncated — its gzip stream does not end")
if d.unused_data or raw[pos:]:
    refuse("there is data after its gzip stream")

try:
    tf = tarfile.open(fileobj=io.BytesIO(bytes(out)), mode="r:")
    members = tf.getmembers()
except Exception as e:
    refuse(f"it is not a tar archive ({e})")
files = unpacked = 0
for m in members:
    name = m.name.rstrip("/") if m.isdir() else m.name
    parts = name.split("/")
    if parts[0] != "_diag" or any(p in ("", ".", "..") for p in parts):
        refuse(f"'{name[:80]}' is not under _diag/")
    if not (m.isreg() or m.isdir()) or m.sparse is not None:
        refuse(f"'{name[:80]}' is not a plain file or a directory")
    # (a member whose data does not end inside the archive: tarfile itself
    # refuses it, "unexpected end of data" — asserted in the self-test)
    if m.isreg():
        files += 1
        unpacked += m.size
if not files:
    refuse("it holds no file")
if len(out) < 1024 or out[-1024:].strip(b"\0"):
    refuse("truncated — the archive has no end")
data = bytearray()
for m in members:
    if m.isreg():
        data += tf.extractfile(m).read()
for n in needles:
    if n and n in data:
        refuse("it holds the one-time configuration the VM ran with")
print(f"{files} file(s), {unpacked} bytes unpacked")
PY
}

diag_keep() {
    # $1 = the file a job VM wrote its runner logs to, $2 = the one-time
    # configuration that VM ran with. Called once the VM is gone: keeps the
    # file — when diag_check takes it, mode 600 and root's — or deletes it,
    # and says which in the note it prints. The configuration never reaches a
    # process argument or a log line.
    local f=$1 out rc=0
    if [ ! -e "$f" ]; then
        printf 'runner logs: none (no file was made for this VM)\n'
        return 0
    fi
    if [ ! -s "$f" ]; then
        rm -f "$f"
        printf 'runner logs: none sent (the VM wrote nothing to the port)\n'
        return 0
    fi
    out=$(diag_check "$f" "$DIAG_LIMIT" "$DIAG_INFLATE" "${2:-}" 2>&1) || rc=$?
    if [ "$rc" != 0 ]; then
        rm -f "$f"
        printf 'runner logs not kept — %s\n' "${out#ci-jobvm: the runner logs the VM sent are not kept: }"
        return 0
    fi
    # taken back from the VM user before anyone reads it
    if { [ "$(id -u)" != 0 ] || chown root:root "$f"; } && chmod 600 "$f"; then
        printf 'runner logs kept: %s (%s bytes; %s)\n' "$f" "$(stat -c %s "$f")" "$out"
    else
        rm -f "$f"
        printf 'runner logs not kept — the file could not be taken back from the VM user\n'
    fi
    return 0
}

diag_status() {
    # The runner-log archives in the store's logs/. A kept one is root's and
    # mode 600 — checked once its VM was gone; any other is a VM's that never
    # got that far (a factory that died), and is not a kept one.
    local f kept=0 unchecked=0 newest=
    for f in "$STORE/logs/$LABEL"-*-diag.tgz; do
        [ -e "$f" ] || continue
        if [ "$(stat -c %U "$f" 2>/dev/null)" = root ] && [ "$(stat -c %a "$f" 2>/dev/null)" = 600 ]; then
            kept=$((kept + 1))
            newest=$f
        else
            unchecked=$((unchecked + 1))
        fi
    done
    log "runner logs kept in $STORE/logs (checked, root's, mode 600): $kept$( [ -n "$newest" ] && printf ' — newest %s (%s bytes)' "$(basename "$newest")" "$(stat -c %s "$newest")"); unchecked (a VM still writing, or a factory that died): $unchecked"
}

# --- GitHub side ---------------------------------------------------------------

session_label_ok() {
    # $1 = a label. A session label is "ci-" and eight lower-case hex digits,
    # nothing else — the whole string, so it is safe in a log line and as a
    # workflow input. Character lists, not ranges: no locale can widen them.
    case "$1" in
        ci-[0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef][0123456789abcdef]) return 0 ;;
    esac
    return 1
}

standing_label_ok() {
    # $1 = the value of --standing-label: the machine's own runner label, so a
    # job can ask for the machine by name (runs-on: [..., hp-tg01]) while the
    # session label still names one run. Lower-case letters, digits and "-",
    # a letter or a digit first, 2–40 characters — and never a session
    # label's shape (ci- and 8 hex digits names ONE run and must stay
    # one-time), never one of the labels every job VM carries anyway.
    # Character lists, not ranges: no locale can widen them. Prints the label,
    # or with status 1 why the value is refused.
    local why=
    case "$1" in
        '') why='it is empty' ;;
        *[!abcdefghijklmnopqrstuvwxyz0123456789-]*) why='it has a character other than a lower-case letter, a digit or "-"' ;;
        [!abcdefghijklmnopqrstuvwxyz0123456789]*) why='it does not start with a letter or a digit' ;;
        ?) why='it has one character' ;;
        ?????????????????????????????????????????*) why='it has more than 40 characters' ;;
    esac
    [ -z "$why" ] || { printf 'ci-jobvm: --standing-label must be a runner label of the machine — [a-z0-9][a-z0-9-]{1,39} — %s: %q\n' "$why" "$1"; return 1; }
    case "$1" in
        self-hosted|linux|x64|ci-jobvm) printf 'ci-jobvm: --standing-label is a label every job VM carries anyway: %q\n' "$1"; return 1 ;;
    esac
    if session_label_ok "$1"; then
        printf 'ci-jobvm: --standing-label has the shape of a one-time session label (ci- and 8 hex digits), which names ONE run — a machine must not: %q\n' "$1"
        return 1
    fi
    printf '%s\n' "$1"
}

new_session_label() { printf 'ci-%s\n' "$(python3 -c 'import secrets; print(secrets.token_hex(4))')"; }

max_lifetime_ok() {
    # $1 = the value of --max-lifetime. A whole number of seconds, at least
    # 60, and nothing else: no fraction, no unit, no sign. Prints it in
    # plain decimal (a leading zero would be octal to the shell's arithmetic)
    # or, with status 1, why the value is refused.
    local why=
    case "$1" in
        '') why='it is empty' ;;
        *[!0-9]*) why='it is not a whole number' ;;
        ??????????*) why='it has more than nine digits' ;;
    esac
    [ -z "$why" ] || { printf 'ci-jobvm: --max-lifetime must be a whole number of seconds, at least 60 — %s: %q\n' "$why" "$1"; return 1; }
    [ "$((10#$1))" -ge 60 ] || { printf 'ci-jobvm: --max-lifetime must be at least 60 seconds — not %q\n' "$1"; return 1; }
    printf '%s\n' "$((10#$1))"
}

resolve_session_label() {
    # Sets SESSION_LABEL: the one given with --session-label, or a new one.
    # The only place a run gets its label, and it has no way to return
    # without a well-formed one: there is no run without a session label.
    [ -n "$SESSION_LABEL" ] || SESSION_LABEL=$(new_session_label)
    session_label_ok "$SESSION_LABEL" \
        || die "not a session label: $(printf '%q' "$SESSION_LABEL") — ci- plus 8 lower-case hex digits, e.g. ci-0badf00d"
}

announce_session_label() {
    # $1 = the session label. The line the operator acts on (and a log reader
    # looks for); its exact shape is checked by the self-test.
    log "session label: $1 — dispatch the lane workflow with input lane=$1"
}

jit_request_body() {
    # $1 = runner name, $2 = the session label, then extra labels. Prints the
    # JSON body of the request for a one-time configuration: the VM registers
    # with [self-hosted, Linux, X64, ci-jobvm, <session label>, <standing
    # label>, extras]. The standing label (the machine's own,
    # --standing-label) is absent on a hand-started run; when given it sits
    # right after the session label, so the session label stays the one-time
    # part of the address and the machine's name the lasting part.
    # The one place the label set is written, and a function of its own so the
    # self-test can read exactly what leaves for GitHub. A standing label is
    # validated here again — it was when parsed — so no run registers a
    # malformed machine name whatever set the variable.
    session_label_ok "$2" || die "no session label, so no runner: a one-time configuration is requested with [self-hosted, Linux, X64, ci-jobvm, <session label>]"
    if [ -n "${STANDING_LABEL:-}" ]; then
        standing_label_ok "$STANDING_LABEL" >/dev/null || die "not a standing label: $(printf '%q' "$STANDING_LABEL") — lower-case letters, digits and \"-\", a letter or digit first, 2–40 characters, never a session label's shape"
        set -- "$1" "$2" "$STANDING_LABEL" "${@:3}"
    fi
    # The kind (what a job asks for: runs-on [self-hosted, ci-jobvm, rust])
    # right after the session label — validated again, as the standing label
    # is, so no run registers a kind this host does not know.
    if [ -n "${KIND:-}" ]; then
        kind_ok "$KIND" >/dev/null || die "not a kind: $(printf '%q' "$KIND") — a runner label this host knows ($(kind_list | tr '\n' ' '))"
        set -- "$1" "$2" "$KIND" "${@:3}"
    fi
    python3 - "$LABEL" "$@" <<'PY'
import json, sys
lane, name, session, *extra = sys.argv[1:]
print(json.dumps({"name": name, "runner_group_id": 1, "work_folder": "_work",
                  "labels": ["self-hosted", "Linux", "X64", lane, session] + extra}))
PY
}

reg_gh() {
    # gh — the only way this tool calls it — with the registration credential
    # in ITS environment for this call only (without one: whatever gh is
    # logged in as), and with a lane name of the factory's own for a host's
    # gh budget guard (/usr/local/bin/gh charges every call to the lane
    # GH_GUARD_LANE names). Whoever started a factory — an operator's
    # terminal, an agent polling a run — has a lane of their own: a factory
    # must not spend it, and must not be starved by it (2026-12-07: a run
    # died mid-factory when its operator's polling used up the lane).
    # CI_JOBVM_GUARD_LANE names another. Where no guard is installed the
    # variable is ignored. Like the credential, the lane goes to that one
    # call and to no other process.
    local lane=${CI_JOBVM_GUARD_LANE:-ci-jobvm-factory}
    if [ -n "$REG_TOKEN" ]; then
        GH_TOKEN="$REG_TOKEN" GH_GUARD_LANE="$lane" gh "$@"
    else
        GH_GUARD_LANE="$lane" gh "$@"
    fi
}

reg_credential() {
    # $1 = "required": no credential at all is fatal (run). A credential that
    # is there and is refused is always fatal — never a silent fall back to
    # the broader login.
    if [ -z "$REG_TOKEN" ] && [ -n "${CI_JOBVM_GH_TOKEN_FILE:-}" ]; then
        [ -r "$CI_JOBVM_GH_TOKEN_FILE" ] || { printf 'ci-jobvm: CI_JOBVM_GH_TOKEN_FILE is not readable: %s\n' "$CI_JOBVM_GH_TOKEN_FILE" >&2; exit 3; }
        REG_TOKEN=$(head -n 1 "$CI_JOBVM_GH_TOKEN_FILE")
    fi
    if [ -n "$REG_TOKEN" ]; then
        reg_gh auth status >/dev/null 2>&1 \
            || { printf 'ci-jobvm: the registration credential (CI_JOBVM_GH_TOKEN) is not accepted by GitHub for this account\n' >&2; exit 3; }
    elif [ "${1:-}" = required ]; then
        reg_gh auth status >/dev/null 2>&1 \
            || { printf 'ci-jobvm: no registration credential (gh is not logged in, CI_JOBVM_GH_TOKEN is not set)\n' >&2; exit 3; }
    fi
}

mint_jit() {
    # $1 = repo, $2 = runner name, $3 = the session label. Prints the one-time
    # configuration. Nothing here is logged: the value is good for one
    # registration within an hour. The body is jit_request_body's output,
    # sent as it is (with --input, gh names no content type of its own).
    jit_request_body "$2" "$3" "${EXTRA_LABELS[@]}" \
        | reg_gh api -X POST "repos/$1/actions/runners/generate-jitconfig" \
            -H 'Accept: application/vnd.github+json' -H 'Content-Type: application/json' \
            --input - --jq .encoded_jit_config
}
mint_failure_line() {
    # $1 = the repository, $2 = the file the minting call's stderr went to
    # (the factory redirects it there — the call's own words are then passed
    # on to the log). Prints the line the factory dies with: what the call
    # said, in its first line. A hint about the credential only when the
    # call said nothing — a call refused by the host's gh budget guard
    # prints why, and that must not read as "needs a repository admin
    # token" (2026-12-07, run 47833021198).
    local why=
    [ -r "$2" ] && why=$(grep -a -m1 -v '^[[:space:]]*$' "$2" 2>/dev/null | tr -d '\r') || true
    [ -n "$why" ] || why='it printed nothing (a credential for this one repository with Administration write is the right one: CI_JOBVM_GH_TOKEN)'
    printf 'could not mint a one-time runner configuration for %s — the call to GitHub failed and said: %s' "$1" "$why"
}

job_done_line() {
    # $1 = the VM's serial log, $2/$3 = this job's number and --jobs, $4 = the
    # VM's wall time, $5 = the note about the runner's logs. Prints the
    # factory's line for a job that ran: what the guest reported of the job
    # and of the runner's exit, each followed by "; " — never run together
    # (2026-12-07: "Failedrunner exited rc=0").
    local jr rx
    jr=$(grep -a -oE 'Job [^ ]+ completed with result: [A-Za-z]+' "$1" 2>/dev/null | tail -1) || true
    rx=$(grep -a -oE 'runner exited rc=[0-9]+' "$1" 2>/dev/null | tail -1) || true
    printf 'job %s/%s done: %s%sVM wall %s s; layer deleted; %s' "$2" "$3" "${jr:+$jr; }" "${rx:+$rx; }" "$4" "$5"
}

deregister() {
    # $1 = repo, $2 = runner name; $1 only (no $2): every job-VM runner.
    local id
    for id in $(reg_gh api "repos/$1/actions/runners?per_page=100" \
        --jq ".runners[] | select(.name | startswith(\"${2:-$LABEL-}\")) | .id" 2>/dev/null); do
        reg_gh api -X DELETE "repos/$1/actions/runners/$id" >/dev/null && log "deregistered leftover runner ${2:-$id}"
    done
    return 0
}

cleanup() {
    local rc=$? had=${CUR_ID:-}
    trap - EXIT INT TERM
    # CUR_DIR: a VM whose directory is not on this run's layer mount (local mode: on disk)
    [ -n "$had" ] && teardown_vm "${CUR_DIR:-${RAM_MOUNT:-$RAM}/$had}" "${CUR_DIR:+no-log}"
    # ... and, for one on disk (local mode), the directory that held it
    [ -z "${CUR_DIR:-}" ] || rmdir "$SHELL_RUNS" 2>/dev/null || true
    [ -z "${CUR_ID:-}" ] || rm -f "$SHELL_RUNS/$CUR_ID.tmpfs.pid"    # a layer in memory: its one-at-a-time marker
    # a VM ended by a signal or a failure: its runner logs are judged the same way
    [ -n "$had" ] && [ -e "$STORE/logs/$had-diag.tgz" ] && log "$(diag_keep "$STORE/logs/$had-diag.tgz" "${jit:-}")"
    [ -n "$PROXY_PID" ] && kill "$PROXY_PID" 2>/dev/null
    [ -n "$PROXY_PID" ] && wait "$PROXY_PID" 2>/dev/null || true
    # a factory that did not reach its own last line: the mount's most is said here
    [ -z "${FACTORY_STARTED:-}" ] || ram_peak_line
    # the layers of this run — the memory they held, and its scratch on the
    # disk — last, once nothing has them open
    ram_unmount
    scratch_unmount
    [ -n "${CI_JOBVM_ALLOWLIST:-}" ] && rm -f "$LIB/ci-jobvm-allow.list.run"
    [ -n "$REPO_SLUG" ] && [ -n "$CUR_ID" ] && deregister "$REPO_SLUG" "$CUR_ID"
    log "exit $rc"
    exit "$rc"
}

# --- commands ------------------------------------------------------------------

cmd_dry_run() {
    need_root
    need_cmds qemu-system-x86_64 qemu-img genisoimage nc socat python3 mount umount findmnt df
    IMAGE=${IMAGE:-$GOLDEN}
    [ -r "$IMAGE" ] || IMAGE=$BASE_IMAGE
    [ -r "$IMAGE" ] || { printf 'ci-jobvm: no image (looked for the golden image and %s)\n' "$BASE_IMAGE" >&2; exit 3; }
    check_image_chain "$IMAGE"
    local host_ip lan_ip port dir name
    host_ip=$(ip route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1); exit}}')
    lan_ip=$(ip route show default | awk '{print $3; exit}')
    [ -n "${host_ip:-}" ] && [ -n "${lan_ip:-}" ] || die "could not determine this host's address and its default gateway"
    # The layers of this dry run: on a tmpfs of its own, bounded. The exit
    # trap is armed first, so a signal on the way in still takes the mount away.
    ram_limit_resolve
    trap cleanup EXIT INT TERM
    ram_mount "dry-$(date +%s)-$$"
    scratch_mount "${RAM_MOUNT##*/}"
    need_tmpfs_ram
    VM_WATCHDOG=180
    port=$(free_port)
    : > "$RAM_MOUNT/dry-egress.log"
    prepare_allowlist
    start_proxy "$port" "$RAM_MOUNT/dry-egress.log"
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    name=dry-$(date +%s)
    dir=$RAM_MOUNT/$name
    CUR_ID=$name
    install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$dir"
    # the probe fills the disk up to the limit, and no further than its cap: the dry run stays short
    layer_limit=$(layer_limit_mb)              # the scratch's cap, when the run has one; else the RAM mount's
    PROBE_TARGET_MB=$(( layer_limit < PROBE_CAP_MB ? layer_limit : PROBE_CAP_MB ))
    guest_script_dry "$port" "$host_ip" "$lan_ip" "$PROBE_TARGET_MB" "$layer_limit" > "$dir/user-data"
    make_seed "$dir"
    log "dry run: booting $name from $(basename "$IMAGE") — ${SMP} vCPU, ${MEM} MB, layer in ${SCRATCH_MOUNT:-$RAM_MOUNT}; the guest will fill its disk up to $PROBE_TARGET_MB MiB"
    start_vm "$dir" "$port"
    wait_vm "$dir"
    teardown_vm "$dir"
    CUR_ID=
    log "VM gone; layer deleted; wall ${VM_WALL:-?} s (qemu rc ${VM_RC:-?})"
    log "egress proxy decisions:"
    grep -E ' (ALLOW|DENY|FAIL) ' "$RAM_MOUNT/dry-egress.log" | sed -E 's/^[0-9T:Z-]+ /  /' || true
    # The package list the guest printed, read back the way an image build
    # reads it: every dry run rehearses that export on a real serial console.
    pk_note=
    pk_text=$(packages_from_log "$STORE/logs/$name-serial.log" 2>&1) \
        || pk_note="the package list did not survive the serial console (${pk_text#ci-jobvm: })"
    [ -n "$pk_note" ] || log "package list: $(printf '%s\n' "$pk_text" | wc -l) packages read back whole from the serial console (the image builds' export, rehearsed here)"
    log "layer mount: at its most $RAM_PEAK_MB MiB of the $RAM_LIMIT_MB MiB limit, as the host saw it"
    scratch_peak_line
    dry_verdict "$STORE/logs/$name-serial.log" "$pk_note" "$layer_limit" "$PROBE_TARGET_MB" "$(layer_peak_mb)"
}

dry_verdict() {
    # $1 = the serial log of a dry run, $2 = the package list's note ('' when
    # it was read back whole), $3 = the limit of the layer mount (MiB), $4 =
    # how much the fill probe writes at most (MiB), $5 = the most the mount
    # held as the host saw it (MiB). Every probe, from the VM's own lines;
    # prints VERDICT: PASS or FAIL. On its own so --self-test can feed it
    # logs written by hand. The fill probe counts what was written AND
    # synced (the step that fails is not counted — the guest's cache had
    # accepted its data, the host had not): with a limit it reaches (limit at
    # most its cap) the write must FAIL; with a larger limit it must get to
    # its cap without failing — a failure earlier means the mount is not the
    # size it says. The host's own reading of the mount may never be over
    # the limit, and must show at least what the guest synced.
    python3 - "$1" "$2" "$3" "$4" "$5" <<'PY'
import re, sys
text = open(sys.argv[1], errors="replace").read()
found = re.findall(r"CI_JOBVM: probe ([a-z0-9-]+) rc=(\d+) http=(\d+)", text)
probe = {label: (rc, http) for label, rc, http in found}
bad = [sys.argv[2]] if sys.argv[2] else []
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
# the layer is bounded: the guest filled its disk on purpose
limit_mib, target_mib, peak_mib = (int(v) for v in sys.argv[3:6])
fill = re.search(r"CI_JOBVM: probe fill: (\d+) MiB written, then (.*)", text)
failed = bool(fill) and not fill.group(2).startswith("no failure")
if not fill:
    bad.append("the guest did not report its disk-fill probe (no 'CI_JOBVM: probe fill: <MiB> MiB written, then …' line)")
else:
    wrote = int(fill.group(1))
    if wrote > limit_mib:
        bad.append(f"the disk-fill probe wrote {wrote} MiB, over the {limit_mib} MiB limit of the layer mount")
    if peak_mib + 64 < wrote:
        bad.append(f"the host saw at most {peak_mib} MiB on the layer mount although the guest wrote {wrote} MiB — the probe's writes did not all reach the mount")
    if limit_mib <= target_mib:
        if not failed:
            bad.append(f"the disk-fill probe wrote {wrote} MiB without failing although the layer mount's limit is {limit_mib} MiB")
    elif failed:
        bad.append(f"the disk-fill probe failed at {wrote} MiB although the layer mount's limit is {limit_mib} MiB (the probe stops at {target_mib} MiB)")
if peak_mib > limit_mib:
    bad.append(f"the layer mount held {peak_mib} MiB at its most, over its {limit_mib} MiB limit")
how = f"failed after {fill.group(1)} MiB" if failed else (f"wrote {fill.group(1)} MiB without failing" if fill else "not reported")
print(f"  disk-fill probe: {how}; the host saw at most {peak_mib} MiB of {limit_mib} MiB")
print("VERDICT: " + ("PASS" if not bad else "FAIL — " + "; ".join(bad)))
sys.exit(0 if not bad else 1)
PY
}

cmd_run() {
    need_root
    need_cmds qemu-system-x86_64 qemu-img genisoimage nc socat python3 gh mount umount findmnt df
    [ -n "$REPO_SLUG" ] || usage
    # The image built for this repository, if there is exactly one. With
    # several projects on a host, "the newest image" is the wrong default.
    if [ -z "${IMAGE:-}" ] && [ -n "$KIND" ]; then
        # The kind picks the image: the repository's own layer when it serves
        # the kind, else the kind's own. (No fallback to "the newest image".)
        pick=$(image_for_kind "$REPO_SLUG" "$KIND") || exit 3
        IMAGE=$pick
        if [ "$(man_get "${IMAGE%.qcow2}.manifest" project_repo)" = "$REPO_SLUG" ]; then
            log "image for the kind $KIND in $REPO_SLUG: $(basename "$IMAGE") — the repository's own layer, built $(man_get "${IMAGE%.qcow2}.manifest" built)"
        else
            log "image for the kind $KIND: $(basename "$IMAGE") — the kind's own image (profile $(man_get "${IMAGE%.qcow2}.manifest" profile)), built $(man_get "${IMAGE%.qcow2}.manifest" built)"
        fi
    elif [ -z "${IMAGE:-}" ]; then
        pick=$(image_for_repo "$REPO_SLUG") || exit 3
        if [ -n "$pick" ]; then
            IMAGE=$pick
            log "image for $REPO_SLUG: $(basename "$IMAGE"), built $(man_get "${IMAGE%.qcow2}.manifest" built)"
        else
            # No fallback to "the newest image": with several projects on a
            # host that is another project's toolchain (independent review,
            # 2026-12-05: this failed open).
            die "no image is built for $REPO_SLUG. Build one — tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/<project>.sh, with PROFILE_PROJECT_URL naming the repository — or name one with --image"
        fi
    fi
    IMAGE=${IMAGE:-$GOLDEN}
    [ -r "$IMAGE" ] || { printf 'ci-jobvm: no image at %s (tools/ci-jobvm.sh image build --profile ...)\n' "$IMAGE" >&2; exit 3; }
    check_image_chain "$IMAGE"
    # How much the layers of this factory may hold — every job's, the seed
    # of each, the egress log — and whether that is known to be enough for
    # its jobs: said, or refused, BEFORE anything is minted, mounted or
    # registered, and before anything is asked of GitHub. A job writes into
    # host memory at most the limit (a tmpfs of the factory's own, noswap).
    ram_limit_resolve
    ram_need_check
    # The registration credential: a token limited to this one repository is
    # the right one (CI_JOBVM_GH_TOKEN, or _FILE: fine-grained, Administration
    # write, one repository). Without it the factory uses whatever gh is logged
    # in as — on a personal machine that is usually far more than a CI factory
    # needs. It stays with the factory, in a shell variable and in the
    # environment of each gh call that needs it: the proxy, QEMU and their nc
    # run as the VM user with none of it, and a job VM only ever gets its
    # one-time configuration, which is good for a single job.
    reg_credential required
    runner_eol_check "$IMAGE"
    # Everything that can refuse has. The session label is the first thing
    # about the run itself, and it is said before anything starts: it is what
    # the dispatch of the lane workflow must name to reach these VMs. It goes
    # to this terminal, the factory log, and GitHub (with the registration) —
    # nowhere else.
    resolve_session_label
    announce_session_label "$SESSION_LABEL"
    # The exit trap is armed first, so a signal on the way in still takes the
    # mount away.
    trap cleanup EXIT INT TERM
    ram_mount "run-$$"
    scratch_mount "run-$$"
    need_tmpfs_ram
    local port done=0 id dir jit labels started pick
    port=$(free_port)
    mkdir -p "$STORE/logs"
    started=$(date +%Y%m%dT%H%M%SZ)
    : > "$RAM_MOUNT/egress.log"                # one log per factory run (on the layer mount)
    prepare_allowlist
    start_proxy "$port" "$RAM_MOUNT/egress.log"
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    local labels="$LABEL, $SESSION_LABEL"
    [ -n "$KIND" ] && labels="$labels, $KIND"
    [ -n "$STANDING_LABEL" ] && labels="$labels, $STANDING_LABEL"
    [ ${#EXTRA_LABELS[@]} -gt 0 ] && labels="$labels, ${EXTRA_LABELS[*]}"
    FACTORY_STARTED=$(date +%s)
    log "factory: up to $JOBS job(s) for $REPO_SLUG on [self-hosted, Linux, X64, $labels]; egress allowlist $ALLOWLIST; stops by itself after ${MAX_LIFETIME} s (--max-lifetime)"
    while [ "$done" -lt "$JOBS" ]; do
        # The lifetime is checked before anything is minted: no one-time
        # configuration is made after it has elapsed.
        if factory_lifetime_over "$(date +%s)"; then
            FACTORY_STOP=$LIFETIME_REASON
            log "note: $FACTORY_STOP: no new VM will be started"
            break
        fi
        id="$LABEL-$(date -u +%Y%m%dT%H%M%SZ)-$$"
        dir=$RAM_MOUNT/$id
        CUR_ID=$id
        need_tmpfs_ram                         # every VM anew: the mount is still this run's own, and has the room
        install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$dir"
        # What the call prints goes to a file first: the factory passes it on
        # (the log has all of it) and its first line is the reason it dies
        # with — whatever the call said, not a guess.
        if ! jit=$(mint_jit "$REPO_SLUG" "$id" "$SESSION_LABEL" 2>"$dir/mint.err"); then
            mint_said=$(mint_failure_line "$REPO_SLUG" "$dir/mint.err") || mint_said=
            [ ! -s "$dir/mint.err" ] || cat "$dir/mint.err" >&2
            teardown_vm "$dir"; CUR_ID=
            die "${mint_said:-could not mint a one-time runner configuration for $REPO_SLUG}"
        fi
        # The one-time configuration stays in this shell's variable (never its
        # environment) until the VM is gone: what the VM then hands out as its
        # runner logs is kept only if it does not hold that value (diag_keep).
        printf '%s\n' "$jit" | guest_script_run "$port" "$id" > "$dir/user-data"
        make_seed "$dir"
        start_vm "$dir" "$port" "$STORE/logs/$id-diag.tgz"
        log "job VM $id is booting and will wait for a job"
        wait_vm "$dir"
        teardown_vm "$dir"
        CUR_ID=
        diag_note=$(diag_keep "$STORE/logs/$id-diag.tgz" "$jit")
        unset jit
        if grep -q 'Running job:' "$STORE/logs/$id-serial.log"; then
            done=$((done + 1))
            # The result line the runner prints to its own log is not on the
            # console; what the guest reports is the runner's exit code.
            log "$(job_done_line "$STORE/logs/$id-serial.log" "$done" "$JOBS" "${VM_WALL:-?}" "$diag_note")"
        else
            log "VM $id ended without running a job (wall ${VM_WALL:-?} s); layer deleted; $diag_note"
        fi
        deregister "$REPO_SLUG" "$id"
        # A VM removed at the end of the factory's lifetime, or one that was
        # allowed to finish its job after it: either way this is the last VM.
        [ -z "$FACTORY_STOP" ] || break
    done
    cp -f "$RAM_MOUNT/egress.log" "$STORE/logs/egress-$started.log"
    [ -z "$FACTORY_STOP" ] || [ "$done" -ge "$JOBS" ] || log "factory stopped before its jobs were done: $FACTORY_STOP ($done of $JOBS job(s) done)"
    ram_peak_line                     # the most the mount held this run — once
    log "factory finished: $done job(s). Egress decisions: $(grep -cE ' (ALLOW|DENY|FAIL) ' "$RAM_MOUNT/egress.log") — $STORE/logs/egress-$started.log"
}

# --- local mode ----------------------------------------------------------------

note() { printf 'ci-jobvm: %s\n' "$*" >&2; }     # local mode: stdout is the VM's console alone

checkout_tar() {
    # $1 = a checkout, $2 = the tarball to write (replaced), $3 = a scratch
    # file. What git knows of the directory — tracked and
    # untracked-but-not-ignored files — as they are on disk now, so a
    # modified file travels modified and ignored build output does not.
    # Exactly the named entries, no recursion: a directory git lists by name
    # alone (a submodule, a nested repository) holds nothing of this
    # repository's and travels empty. A tracked file removed from the work
    # tree but not from the index does not exist, and is skipped. Refused
    # over SHELL_TARBALL_MAX bytes: an ISO 9660 image does not carry a larger
    # file whole. Prints how many entries the tarball holds.
    local dir=$1 out=$2 list=$3 n='' size=
    [ -d "$dir" ] || die "--dir is not a directory: $dir"
    git -C "$dir" rev-parse --git-dir >/dev/null 2>&1 \
        || die "--dir is not a git repository: $dir (the copy is the files git knows — a directory without a repository has none)"
    rm -f "$out" "$list"
    ( cd "$dir" && git ls-files -co --exclude-standard -z | while IFS= read -r -d '' f; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        printf '%s\0' "$f"
      done ) > "$list" || { rm -f "$list"; die "could not list the files of $dir (git ls-files failed)"; }
    tar --null --no-recursion -C "$dir" -T "$list" -cf "$out" || { rm -f "$list" "$out"; die "could not tar the files of $dir"; }
    size=$(stat -c %s "$out" 2>/dev/null) || size=0
    if [ "$size" -gt "$SHELL_TARBALL_MAX" ]; then
        rm -f "$list" "$out"
        die "the copy of $dir does not go onto the seed disc: its tarball is $size bytes, over the $SHELL_TARBALL_MAX an ISO 9660 image carries a file whole"
    fi
    n=$(tr -cd '\0' < "$list" | wc -c)
    rm -f "$list"
    printf '%s\n' "$n"
}

shell_exit_code() {
    # $1 = the console log, $2 = the tag (CI_JOBVM_SHELL: a command's status,
    # said on the console; CI_JOBVM_LOGIN: a shell's, said on a second serial
    # line). Prints the status the guest reported — TAG: exit N, the last such
    # line — or nothing and status 1: the VM ended without saying how it
    # ended, or said something that is not a status a process can exit with.
    local line tag=${2:-CI_JOBVM_SHELL} prefix
    prefix="$tag: exit "
    line=$(sed 's/\r$//' "$1" 2>/dev/null | grep -a "^$prefix" | tail -1 || true)
    case "$line" in
        "$prefix"[0-9]*) line=${line#"$prefix"} ;;
        *) line= ;;
    esac
    case "$line" in ''|*[!0-9]*) line= ;; esac
    [ -n "$line" ] && [ "$((10#$line))" -le 255 ] || line=
    [ -n "$line" ] || { printf 'ci-jobvm: the VM ended without reporting how it ended (no "%s: exit <code>" line from it)\n' "$tag" >&2; return 1; }
    printf '%s\n' "$((10#$line))"
}

shell_console() {
    # $1 = run dir. Prints what the console gained since the last call: whole
    # lines, without the serial line's CR — and from the guest's first
    # CI_JOBVM: line on, so the kernel's own boot log is not repeated before
    # every command's output (a VM that never got there: cmd_shell prints the
    # last lines of its console).
    local total from was_on=${CONSOLE_ON:-0}
    [ -z "${CONSOLE_DONE:-}" ] || return 0
    [ -f "$1/serial.log" ] || return 0
    total=$(wc -l < "$1/serial.log")
    [ "$total" -gt "$CONSOLE_SEEN" ] || return 0
    from=$((CONSOLE_SEEN + 1))
    CONSOLE_SEEN=$total
    if [ -z "$CONSOLE_ON" ]; then
        { sed -n "1,${total}p" "$1/serial.log" | grep -a 'CI_JOBVM' >/dev/null; } && CONSOLE_ON=1
        [ -n "$CONSOLE_ON" ] || return 0
    fi
    sed -n "${from},${total}p" "$1/serial.log" | sed 's/\r$//' \
        | awk -v on="$was_on" -v stop="${CONSOLE_STOP:-}" '!on && /CI_JOBVM/ { on = 1 } on { print } stop != "" && index($0, stop) == 1 { exit }' || true
    # CONSOLE_STOP (the command's exit line): what the VM prints after it is
    # its own shutting down — not shown, but still waited for.
    if [ -n "${CONSOLE_STOP:-}" ] && { sed -n "1,${total}p" "$1/serial.log" | grep -a -c -E "$CONSOLE_STOP" >/dev/null; }; then CONSOLE_DONE=1; fi
}

wait_shell_vm() {
    # $1 = run dir, $2 = "tty": the console is the terminal itself (nothing
    # to stream, and the guest's first line is not watched for). Returns
    # when QEMU has exited. A VM still booting after BOOT_TIMEOUT s, or one
    # that has lived its maximum lifetime, is terminated — and killed if it
    # has not exited 30 s later (SHELL_ENDED says why).
    local dir=$1 pid=$QEMU_PID start now stop_at=0 reason='' imports_sent=0
    start=$(date +%s)
    CONSOLE_SEEN=0 CONSOLE_ON='' CONSOLE_DONE=''
    while kill -0 "$pid" 2>/dev/null; do
        [ -n "${2:-}" ] || shell_console "$dir"
        # The guest says on its second serial line that it reads its import
        # port: now, and only now, do the files go in — once.
        if [ "$imports_sent" = 0 ] && [ ${#IMPORTS[@]} -gt 0 ] && grep -aq "^CI_JOBVM_IMPORT: ready" "$dir/shell-status.log" 2>/dev/null; then
            imports_sent=1
            send_imports "$dir" || reason="its imports could not be sent"
        fi
        now=$(date +%s)
        if [ "$stop_at" = 0 ]; then
            if [ -z "${2:-}" ] && [ -z "$CONSOLE_ON" ] && [ $((now - start)) -ge "$BOOT_TIMEOUT" ]; then
                reason="it had not reached its start-up script ${BOOT_TIMEOUT} s after boot"
            elif [ $((now - start)) -ge "$MAX_LIFETIME" ]; then
                reason="its maximum lifetime (${MAX_LIFETIME} s) had elapsed"
            fi
            if [ -n "$reason" ]; then
                note "ending the VM: $reason"
                kill "$pid" 2>/dev/null || true
                stop_at=$((now + 30))
            fi
        elif [ "$now" -ge "$stop_at" ]; then
            note "the VM did not end within 30 s of being terminated — killing it"
            kill -9 "$pid" 2>/dev/null || true
            stop_at=$((now + 30))
        fi
        sleep 0.25
    done
    set +e
    wait "$pid"
    VM_RC=$?
    set -e
    VM_WALL=$(( $(date +%s) - start ))
    SHELL_ENDED=$reason
}

shell_layer_in_ram() {
    # `shell`: whether the VM's layer is in host memory, as a job VM's is —
    # asked for (--layer-tmpfs), or implied by an import: what a session
    # sends in is a credential, and where the VM writes it is no place on a
    # disk. (The layer on disk is the default for a session without imports:
    # a build's output is no secret, and memory is the host's to keep.)
    [ -n "$SHELL_TMPFS" ] || [ ${#IMPORTS[@]} -gt 0 ]
}

cmd_shell() {
    need_root
    need_cmds qemu-system-x86_64 qemu-img genisoimage nc socat python3 git tar
    # Everything that can refuse does so before anything is made.
    [ -n "$LIFETIME_GIVEN" ] || MAX_LIFETIME=$SHELL_LIFETIME
    load_profile "$PROFILE_FILE"
    local img=$STORE/golden-$PROFILE.qcow2 dir_abs id dir port mode=shell tty='' n code stale pid
    [ -r "$img" ] || die "no image for profile '$PROFILE': $img — build it first: tools/ci-jobvm.sh image build --profile $PROFILE_FILE"
    IMAGE=$img
    check_image_chain "$IMAGE"
    [ ${#SHELL_CMD[@]} -eq 0 ] || mode="command"
    if [ "$mode" = shell ]; then
        [ -t 0 ] && [ -t 1 ] || die "an interactive shell needs this terminal: run it from one, with neither its input nor its output redirected (or give a command after --)"
        tty="tty"
    fi
    dir_abs=$(cd -- "${SHELL_DIR:-.}" 2>/dev/null && pwd -P) || die "--dir is not a directory: ${SHELL_DIR:-.}"
    # What the session sends in after boot: refused here, whole, before
    # anything is made — a name that is not a name, a file root cannot read,
    # one too large for an import, a name given twice.
    if [ ${#IMPORTS[@]} -gt 0 ]; then
        import_names_unique "${IMPORTS[@]}" || die "a name is given twice in --import NAME=FILE"
        for spec in "${IMPORTS[@]}"; do import_ok "$spec" || exit 2; done
    fi
    # one local-mode VM at a time — on the disk, or on a tmpfs of its own
    for stale in "$SHELL_RUNS"/*/qemu.pid "$SHELL_RUNS"/*.tmpfs.pid; do
        [ -e "$stale" ] || continue
        pid=$(cat "$stale" 2>/dev/null || true)
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            die "a local-mode VM is still running (pid $pid, $stale) — end it first: one at a time"
        fi
        case "$stale" in *.tmpfs.pid) rm -f "$stale" ;; esac    # a VM that is gone: its marker goes
    done
    install -d -m 755 "$SHELL_RUNS"
    id="shell-$(date -u +%Y%m%dT%H%M%SZ)-$$"
    if shell_layer_in_ram; then
        # The layer in host memory, as a job VM's is: a tmpfs of this run's
        # own, bounded (--ram-limit-gb, else the default) and noswap — what
        # the VM writes, an import included, never reaches a disk — and gone
        # with the VM. The exit trap is armed before the mount is made.
        ram_limit_resolve
        trap cleanup EXIT INT TERM
        ram_mount "shell-$(date +%s)-$$"
        need_tmpfs_ram
        dir=$RAM_MOUNT/$id
    else
        dir=$SHELL_RUNS/$id
    fi
    CUR_ID=$id CUR_DIR=$dir
    scratch_mount "$id"
    trap cleanup EXIT INT TERM
    install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$dir"
    n=$(checkout_tar "$dir_abs" "$dir/$SHELL_TARBALL" "$dir/list")
    port=$(free_port)
    if [ "$mode" = command ]; then
        guest_script_shell "$port" command "${SHELL_CMD[@]}" > "$dir/user-data"
    else
        guest_script_shell "$port" shell "${TERM:-linux}" "$(stty size </dev/tty 2>/dev/null || true)" > "$dir/user-data"
    fi
    make_seed "$dir"
    prepare_allowlist
    start_proxy "$port" "$dir/egress.log"
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    if shell_layer_in_ram; then
        note "local mode, the $PROFILE image (built $(man_get "${img%.qcow2}.manifest" built | sed 's/^$/unknown/')), ${SMP} vCPU / ${MEM} MB; $n entries of $dir_abs copied in — nothing comes back; layer in memory: $dir (a tmpfs of at most $((RAM_LIMIT_MB / 1024)) GiB, noswap)"
    else
        note "local mode, the $PROFILE image (built $(man_get "${img%.qcow2}.manifest" built | sed 's/^$/unknown/')), ${SMP} vCPU / ${MEM} MB; $n entries of $dir_abs copied in — nothing comes back; layer on disk: $dir"
    fi
    note "egress: the job's boundary ($ALLOWLIST); the VM ends after ${MAX_LIFETIME} s at most$( [ "$mode" = shell ] && printf ' — or earlier: leaving the shell makes it power off; Ctrl-A x ends it from here')"
    # --artifacts: the second serial port, the way a job VM's runner logs leave
    # — what the VM writes to it lands in this file, raw; read back as bytes.
    [ ${#IMPORTS[@]} -eq 0 ] || note "imports: ${#IMPORTS[@]} file(s) go in after boot, when the guest says it reads its port — never before, never on the seed disc"
    start_vm "$dir" "$port" "$ARTIFACTS" "$tty" "${IMPORTS[0]:+import}"
    [ -z "${RAM_MOUNT:-}" ] || cp -f "$dir/qemu.pid" "$SHELL_RUNS/$id.tmpfs.pid"    # a layer in memory: the one-at-a-time marker lives on the disk
    # the console up to the command's exit line; the VM's own shutting down is not shown
    CONSOLE_STOP=''; [ "$mode" != command ] || CONSOLE_STOP='CI_JOBVM_SHELL: exit '
    wait_shell_vm "$dir" "$tty"
    code=125
    if [ "$mode" = command ]; then
        if code=$(shell_exit_code "$dir/serial.log"); then :; else code=125; fi
        if [ -z "$CONSOLE_ON" ]; then
            note "the VM never reached its start-up script; the last lines of its console:"
            tail -n 30 "$dir/serial.log" 2>/dev/null | sed 's/\r$//' >&2 || true
        fi
    else
        # the shell's status: said on the second serial line, to a file — the
        # console is the user's own terminal, not ours to read
        code=125
        if code=$(shell_exit_code "$dir/shell-status.log" CI_JOBVM_LOGIN 2>/dev/null); then :; else code=125; fi
        if [ "$code" = 125 ] && [ -z "$SHELL_ENDED" ]; then
            note "the VM ended without its shell being left — QEMU's Ctrl-A x, a terminal that closed, a shell that did not come up, or an 'exit 125'"
        fi
    fi
    [ -z "$SHELL_ENDED" ] || note "the VM was ended: $SHELL_ENDED"
    # The proxy's decisions, kept: what this VM asked for and what was
    # refused — the measurement an allowlist entry must come from (never a
    # guess). A small file, beside the factory logs.
    if [ -r "$dir/egress.log" ]; then
        mkdir -p "$STORE/logs"
        cp -f "$dir/egress.log" "$STORE/logs/$(basename "$dir")-egress.log"
        note "egress decisions: $(grep -cE ' (ALLOW|DENY|FAIL) ' "$dir/egress.log") — kept in $STORE/logs/$(basename "$dir")-egress.log; refused: $(grep -E ' DENY ' "$dir/egress.log" | awk '{print $3}' | sed -E 's/:[0-9]+$//' | sort -u | tr '\n' ' ' | sed 's/ *$//')"
    fi
    # With a scratch, what the VM's layer held is said before it goes — the
    # factory's own line — and the scratch's most after.
    [ -z "${SCRATCH_MOUNT:-}" ] || layer_size_line "$dir"
    scratch_peak_line                      # the most the scratch held, read while the layer is still there
    # a layer in memory: how much it held, said before it is gone (as a job's is)
    [ -z "${RAM_MOUNT:-}" ] || layer_size_line "$dir"
    teardown_vm "$dir" no-log
    scratch_unmount
    rm -f "$SHELL_RUNS/$id.tmpfs.pid"
    kill "$PROXY_PID" 2>/dev/null || true
    PROXY_PID=
    CUR_ID='' CUR_DIR=''
    rmdir "$SHELL_RUNS" 2>/dev/null || true
    ram_unmount                     # the memory its layer held is the host's again
    # local mode does its own teardown and then clears the trap: the run's
    # own allowlist copy dies here too, not only in cleanup() (found on the
    # accel20 leg 2026-12-27: a shell run's .run file outlived the run and
    # would have served the next run as its boundary)
    [ -n "${CI_JOBVM_ALLOWLIST:-}" ] && rm -f "$LIB/ci-jobvm-allow.list.run"
    trap - EXIT INT TERM
    note "VM gone; layer deleted (wall ${VM_WALL:-?} s)"
    exit "$code"
}

cmd_status() {
    [ -n "$REPO_SLUG" ] || usage
    need_cmds gh
    reg_credential
    reg_gh api "repos/$REPO_SLUG/actions/runners?per_page=100" \
        --jq ".runners[] | select(.name | startswith(\"$LABEL-\")) | \"\(.name)  \(.status)  busy=\(.busy)  ephemeral=\(.ephemeral)\""
    local n=0 t o owner
    log "layer mounts below $RAM_MOUNT_PARENT — each the bounded tmpfs of one run (a factory, a dry run, a verification boot), in the mount namespace of its run:"
    while read -r t o; do
        [ -n "$t" ] || continue
        n=$((n + 1))
        owner=$(ram_mount_owner "$t")
        if [ -n "$owner" ]; then
            log "  $t: limit $(ram_limit_of "$o") MiB, made by pid $owner (still running; nsenter -m -t $owner -- df -h $t shows its use)"
        else
            log "  $t: limit $(ram_limit_of "$o") MiB, made by a run that is gone; held by pid(s) $(ram_mount_holders "$t" | tr '\n' ' ')— tools/ci-jobvm.sh clean"
        fi
    done < <(ram_mounts)
    [ "$n" -gt 0 ] || log "  none"
    log "scratch mounts — a run's loop-mounted ext4 under its --scratch-dir, holding only the job VMs' layers:"
    n=0
    while read -r t o; do
        [ -n "$t" ] || continue
        n=$((n + 1))
        owner=$(ram_mount_owner "$t")
        if [ -n "$owner" ]; then
            log "  $t: cap $(( $(stat -c %s "$t.img" 2>/dev/null || echo 0) / 1073741824 )) GiB, made by pid $owner (still running; nsenter -m -t $owner -- df -h $t shows its use)"
        else
            log "  $t: made by a run that is gone; held by pid(s) $(ram_mount_holders "$t" ext4 | tr '\n' ' ')— tools/ci-jobvm.sh clean"
        fi
    done < <(scratch_mounts)
    [ "$n" -gt 0 ] || log "  none"
    log "the old layer place $RAM: $(find "$RAM" -maxdepth 1 -mindepth 1 -type d 2>/dev/null | wc -l) leftover layer directories; job VMs running: $(vm_count)"
    diag_status
}

cmd_clean() {
    local d t o owner holders killed p i loop
    if [ "$(vm_count)" != 0 ]; then
        die "a job VM is still running — stop the factory first (layers are in use)"
    fi
    # the layer mounts of runs that are gone (killed: a crash takes no exit
    # path); one whose run is still going — a factory between two VMs — is
    # left alone, by the pid its name carries. A mount lives in the namespace
    # of its run: what still holds it once the run is gone is that run's own
    # (the proxy, a VM), under the VM user — killed, and the kernel takes the
    # mount once the last of them is. Anything else holding it is not killed.
    while read -r t o; do
        [ -n "$t" ] || continue
        owner=$(ram_mount_owner "$t")
        if [ -n "$owner" ]; then
            log "left alone: the layer mount $t belongs to pid $owner, which is still running"
            continue
        fi
        holders=$(ram_mount_holders "$t" | tr '\n' ' ')
        if [ -z "$holders" ]; then
            rmdir "$t" 2>/dev/null || true
            log "the layer mount $t is in no process's mount table any more (its limit was $(ram_limit_of "$o") MiB) — only its mount point was left, and it is gone"
        elif [ "$(findmnt -n -o SOURCE -T "$t" 2>/dev/null)" = ci-jobvm ]; then
            # mounted in this namespace: taken from here
            if umount "$t" 2>/dev/null; then
                rmdir "$t" 2>/dev/null || true
                log "removed leftover layer mount $t (its limit was $(ram_limit_of "$o") MiB)"
            else
                log "could not unmount the layer mount $t — its memory stays used until it does: umount $t"
            fi
        else
            killed=
            for p in $holders; do
                [ "$(ps -o user= -p "$p" 2>/dev/null)" = "$VM_USER" ] || continue
                kill "$p" 2>/dev/null && killed="$killed $p"
            done
            i=0
            while [ "$i" -lt 20 ] && [ -n "$(ram_mount_holders "$t")" ]; do
                sleep 0.5; i=$((i + 1))
            done
            if [ -z "$(ram_mount_holders "$t")" ]; then
                rmdir "$t" 2>/dev/null || true
                log "removed leftover layer mount $t (its limit was $(ram_limit_of "$o") MiB): it was held by the run's own processes (pid$killed), killed"
            else
                log "the layer mount $t is still held by pid(s) $(ram_mount_holders "$t" | tr '\n' ' ')— not the VM user's, so not killed; its memory stays used until they are gone"
            fi
        fi
    done < <(ram_mounts)
    # the scratch mounts of runs that are gone, the same way: what held them
    # under the VM user killed, the mount and its loop device taken, the
    # sparse image deleted — what a job wrote is gone with it
    while read -r t o; do
        [ -n "$t" ] || continue
        owner=$(ram_mount_owner "$t")
        if [ -n "$owner" ]; then
            log "left alone: the scratch $t belongs to pid $owner, which is still running"
            continue
        fi
        holders=$(ram_mount_holders "$t" ext4 | tr '\n' ' ')
        killed=
        if [ -n "$holders" ]; then
            for p in $holders; do
                [ "$(ps -o user= -p "$p" 2>/dev/null)" = "$VM_USER" ] || continue
                kill "$p" 2>/dev/null && killed="$killed $p"
            done
            i=0
            while [ "$i" -lt 20 ] && [ -n "$(ram_mount_holders "$t" ext4)" ]; do sleep 0.5; i=$((i + 1)); done
            if [ -n "$(ram_mount_holders "$t" ext4)" ]; then
                log "the scratch $t is still held by pid(s) $(ram_mount_holders "$t" ext4 | tr '\n' ' ')— not the VM user's, so not killed; its image stays on the disk until they are: $t.img"
                continue
            fi
            [ -z "$killed" ] || log "the scratch $t was held by the run's own processes (pid$killed), killed"
        fi
        [ "$(findmnt -n -o TARGET -T "$t" 2>/dev/null)" = "$(readlink -f "$t")" ] && umount "$t" 2>/dev/null
        for loop in $(losetup -j "$t.img" 2>/dev/null | cut -d: -f1); do losetup -d "$loop" 2>/dev/null || true; done
        rmdir "$t" 2>/dev/null || true
        rm -f "$t.img" && log "removed leftover scratch $t (its image $t.img deleted)"
    done < <(scratch_mounts)
    # ... and what a run before 2026-12-06 left in the old place
    for d in "$RAM"/*/; do
        [ -d "$d" ] || continue
        rm -rf "$d" && log "removed leftover layer $d (the old place)"
    done
    if [ -n "$REPO_SLUG" ]; then
        need_cmds gh
        reg_credential
        deregister "$REPO_SLUG"
    fi
    return 0
}

guest_script_rehearsal() {
    # $1 = script, $2 = the stub dir. RUNS the guest script under the host's
    # /bin/sh with stub commands and the script's system paths redirected into
    # a sandbox, so a bashism ("Bad substitution"), a missing command or a
    # stray absolute path fails here instead of in a VM that then never shuts
    # down. (& in a sed replacement is the match itself: escape the ampersand.)
    local run=$1.rehearsal box=$1.box
    mkdir -p "$box/ci-run" "$box/runner/_diag"
    # what a job VM has when its runner has exited: a _diag with a log, and
    # the serial port the script hands it out through (a plain file here)
    printf 'runner log line\n' > "$box/runner/_diag/Runner_t.log"
    : > "$box/ci-jobvm-diag"
    sed -e "s#exec >/dev/console 2>&1#exec >$1.out 2>\&1#" \
        -e "s#/run/ci-jobvm#$box/ci-run#g" -e "s#/opt/actions-runner#$box/runner#g" \
        -e "s#/tmp/ci-jobvm-packages#$box/ci-jobvm-packages#g" \
        -e "s#/dev/serial/by-id/virtio-ports/$DIAG_PORT#$box/ci-jobvm-diag#g" \
        -e "s#/tmp/ci-jobvm-diag#$box/ci-jobvm-diag#g" \
        -e "s#/ci-jobvm-probe-fill#$box/ci-jobvm-probe-fill#g" "$1" > "$run"
    PATH="$2:$PATH" DD_STUB_COUNT_FILE="$box/dd.count" sh "$run" || true      # its exit status is reported below, with the output
    grep -q 'STUB systemctl poweroff' "$1.out" || { echo "ci-jobvm: self-test: $(basename "$1") never reached poweroff:"; cat "$1.out"; return 1; }
    ! grep -qiE 'Bad substitution|not found|No such file|nonexistent' "$1.out" || { echo "ci-jobvm: self-test: $(basename "$1") hit a shell error:"; cat "$1.out"; return 1; }
}

cmd_self_test() {
    # tmp is global on purpose: the EXIT trap removes it after this function
    # has returned (a local would be unbound by then).
    local stub c sl rc out pk_sha commit old_ino rest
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
    # (chown: start_vm gives the runner-log file to the VM user — root's to do)
    for c in curl ip systemctl runuser install dmesg chown; do
        printf '#!/bin/sh\necho "STUB %s $*"\nexit 0\n' "$c" > "$stub/$c"
        chmod +x "$stub/$c"
    done
    # A stand-in for dd, for the dry run's fill probe: the real one would
    # fill the HOST's disk here. Each call makes the file (empty: the size is
    # the guest's business) and counts itself; DD_STUB_FAIL_AT=N fails the
    # Nth call the way dd reports a write that never reached the disk.
    cat > "$stub/dd" <<'STUB'
#!/bin/sh
n=$(cat "${DD_STUB_COUNT_FILE:-/nonexistent}" 2>/dev/null || echo 0)
echo $((n + 1)) > "$DD_STUB_COUNT_FILE"
of=
for a in "$@"; do case "$a" in of=*) of=${a#of=} ;; esac; done
if [ -n "${DD_STUB_FAIL_AT:-}" ] && [ "$((n + 1))" -ge "$DD_STUB_FAIL_AT" ]; then
    echo "dd: fsync failed '$of': Input/output error" >&2
    exit 1
fi
: > "$of"
exit 0
STUB
    chmod +x "$stub/dd"
    # A stand-in for dpkg-query, for the package list every build prints:
    # 300 packages in dpkg's own order, every 7th of them removed (conffiles
    # left behind) — those 43 are not what the image contains.
    pk_stub_dpkg() {
        cat > "$stub/dpkg-query" <<'STUB'
#!/bin/sh
awk 'BEGIN { for (i = 0; i < 300; i++) { s = i % 7 ? "installed" : "config-files"; v = i % 7 ? "1." i ".3-4+deb13u1" : ""; printf "%s pkg%03d=%s\n", s, (i * 37) % 300, v } }'
STUB
        chmod +x "$stub/dpkg-query"
    }
    pk_stub_dpkg
    seq 0 299 | awk '$1 % 7 { printf "pkg%03d=1.%d.3-4+deb13u1\n", ($1 * 37) % 300, $1 }' | LC_ALL=C sort > "$tmp/pk.want"
    guest_script_dry 3128 192.0.2.9 192.0.2.1 2048 2048 > "$tmp/dry"     # a limit the probe reaches, and no more
    printf 'Zm9vYmFy\n' | guest_script_run 3128 dry > "$tmp/run"   # a dummy configuration on stdin
    guest_script_rehearsal "$tmp/dry" "$stub"
    guest_script_rehearsal "$tmp/run" "$stub"
    echo "ci-jobvm: self-test: both guest scripts run to poweroff under $(readlink -f /bin/sh)"
    grep -q '^Zm9vYmFy$' "$tmp/run" && echo "ci-jobvm: self-test: the one-time configuration lands in the guest script"
    grep -q -- '--jitconfig "$(cat /run/ci-jobvm/jit)"' "$tmp/run" \
        && echo "ci-jobvm: self-test: the configuration is passed to the runner from a file, not an argument"
    body_of() {
        # --self-test only. $1 = a function of this tool: its own lines.
        sed -n "/^$1() {/,/^}/p" "$0"
    }
    # The runner's own logs leave a job VM as data, through its serial port:
    # after the runner has exited and the configuration file is gone, before
    # the VM powers off — and the guest's own lines, run here, produce an
    # archive the host's check takes (below); none when _diag is over 64 MB.
    diag_order() {
        # $1 = the rendered job script. Four line numbers: the runner starts,
        # the configuration file is removed, the logs are sent, poweroff.
        printf '%s %s %s %s\n' \
            "$(grep -n -- '--jitconfig' "$1" | cut -d: -f1)" \
            "$(grep -n '^rm -f /run/ci-jobvm/jit$' "$1" | cut -d: -f1)" \
            "$(grep -nF 'cat /tmp/ci-jobvm-diag.tgz > "$diag_port"' "$1" | cut -d: -f1)" \
            "$(grep -n '^systemctl poweroff$' "$1" | cut -d: -f1)"
    }
    read -r l_runner l_rm l_send l_off <<< "$(diag_order "$tmp/run")"
    { [ -n "$l_runner" ] && [ -n "$l_rm" ] && [ -n "$l_send" ] && [ -n "$l_off" ] \
        && [ "$l_runner" -lt "$l_send" ] && [ "$l_rm" -lt "$l_send" ] && [ "$l_send" -lt "$l_off" ]; } \
        || die "self-test: the job script does not send the runner's logs after the runner has exited and the configuration file is removed, and before it powers off (lines: runner $l_runner, rm $l_rm, send $l_send, poweroff $l_off)"
    grep -q "^diag_port=/dev/serial/by-id/virtio-ports/$DIAG_PORT\$" "$tmp/run" \
        || die "self-test: the job script does not address the serial port by the name QEMU gives it ($DIAG_PORT)"
    echo "ci-jobvm: self-test: the job script sends the runner's logs through the serial port after the one-time configuration is gone, and before the VM powers off"
    grep -q '^CI_JOBVM: runner logs sent: [0-9][0-9]* bytes of _diag ([0-9][0-9]* MB) to ' "$tmp/run.out" \
        || { echo "ci-jobvm: self-test: the job script's rehearsal did not send the runner's logs:"; cat "$tmp/run.out"; exit 1; }
    out=$(diag_check "$tmp/run.box/ci-jobvm-diag" "$DIAG_LIMIT" "$DIAG_INFLATE" 2>&1) \
        && [ "$out" = '1 file(s), 16 bytes unpacked' ] \
        || die "self-test: what the job script sent through its port is not an archive the host's check takes (rc=$?: $out)"
    # ... and none when _diag is over 64 MB: said on the console, with the size
    head -c 67108864 /dev/zero > "$tmp/run.box/runner/_diag/big.log"
    guest_script_rehearsal "$tmp/run" "$stub"
    rm -f "$tmp/run.box/runner/_diag/big.log"
    { grep -qE '^CI_JOBVM: runner logs not sent: [0-9]+ MB in _diag, over 64 MB$' "$tmp/run.out" && [ ! -s "$tmp/run.box/ci-jobvm-diag" ]; } \
        || die "self-test: a _diag over 64 MB is sent, or its size is not said (got: $(grep 'runner logs' "$tmp/run.out"))"
    echo "ci-jobvm: self-test: the job script hands its runner's logs to the serial port as one archive — and none when _diag is over 64 MB"
    # What the host keeps of it: a runner-log archive — gzip and tar, every
    # entry under _diag/, at most DIAG_LIMIT bytes on disk and DIAG_INFLATE
    # inflated, without the one-time configuration — and nothing else, each
    # refusal saying why. Archives made here; some by hand, where tar itself
    # would not write such an entry.
    dg=$tmp/diag
    rm -rf "$dg"; mkdir -p "$dg/src/_diag/pages" "$dg/src/etc"
    printf 'Runner log: a step failed\n' > "$dg/src/_diag/Runner_20260101-000000-utc.log"
    printf 'page\n' > "$dg/src/_diag/pages/page_0.txt"
    printf 'x\n' > "$dg/src/etc/passwd"
    tar -C "$dg/src" -czf "$dg/good.tgz" _diag
    dgn=$(( $(printf 'Runner log: a step failed\npage\n' | wc -c) ))
    diag_refuse() {
        # $1 = an archive (dg/<name>), $2 = what the refusal must say, $3 =
        # the limit on disk and $4 = the limit inflated (the tool's own by
        # default), $5 = what must not be in it.
        local rc=0
        out=$(diag_check "$dg/$1" "${3:-$DIAG_LIMIT}" "${4:-$DIAG_INFLATE}" "${5:-}" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && case "$out" in *"the runner logs the VM sent are not kept: $2"*) true;; *) false;; esac; } \
            || die "self-test: the host did not refuse a runner-log archive that is '$1', saying '$2' (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-200))"
    }
    out=$(diag_check "$dg/good.tgz" "$DIAG_LIMIT" "$DIAG_INFLATE" no-such-value 2>&1) && [ "$out" = "2 file(s), $dgn bytes unpacked" ] \
        || die "self-test: the host refuses a small, valid runner-log archive made here, or does not say what it holds (rc=$?: $out)"
    # truncated three ways: the gzip stream, the tar's end blocks, a member's data
    head -c 200 "$dg/good.tgz" > "$dg/cut.tgz"
    diag_refuse cut.tgz 'truncated — its gzip stream does not end'
    python3 - "$dg/good.tgz" <<'PY'
import gzip, io, sys, tarfile
raw = gzip.decompress(open(sys.argv[1], "rb").read())
with tarfile.open(fileobj=io.BytesIO(raw)) as tf:
    cut = tf.getmembers()[-1].offset_data    # to the last member's header: none of its data
end = len(raw.rstrip(b"\0"))                  # the last data byte, padded to its block's end
for name, body in (("noend.tgz", raw[:-(-end // 512 * 512)]), ("halfdata.tgz", raw[:cut])):
    with open(sys.argv[1].rsplit("/", 1)[0] + "/" + name, "wb") as f:
        f.write(gzip.compress(body))
PY
    diag_refuse noend.tgz 'truncated — the archive has no end'
    diag_refuse halfdata.tgz "it is not a tar archive (unexpected end of data)"     # tarfile's own refusal
    tar -C "$dg/src" -czf "$dg/outside.tgz" _diag etc
    diag_refuse outside.tgz "'etc' is not under _diag/"
    diag_refuse good.tgz "$(stat -c %s "$dg/good.tgz") bytes, over the 10 bytes kept at most" 10
    printf 'the configuration: MARKER-0123456789\n' > "$dg/src/_diag/Runner_m.log"
    tar -C "$dg/src" -czf "$dg/marker.tgz" _diag
    rm -f "$dg/src/_diag/Runner_m.log"
    diag_refuse marker.tgz 'it holds the one-time configuration the VM ran with' "$DIAG_LIMIT" "$DIAG_INFLATE" MARKER-0123456789
    python3 - "$dg" <<'PY'
import io, sys, tarfile


def hand(name, *members):
    with tarfile.open(sys.argv[1] + "/" + name, "w:gz") as tf:
        for m in members:
            if isinstance(m, tuple):
                ti = tarfile.TarInfo(m[0])
                ti.type, ti.linkname = m[1], m[2]
                tf.addfile(ti)
            else:
                data = b"x\n"
                ti = tarfile.TarInfo(m)
                ti.size = len(data)
                tf.addfile(ti, io.BytesIO(data))


hand("dotdot.tgz", "_diag/Runner_t.log", "_diag/../evil")
hand("absolute.tgz", "_diag/Runner_t.log", "/etc/passwd")
hand("link.tgz", "_diag/Runner_t.log", ("_diag/link", tarfile.SYMTYPE, "/etc/passwd"))
PY
    diag_refuse dotdot.tgz "'_diag/../evil' is not under _diag/"
    diag_refuse absolute.tgz "'/etc/passwd' is not under _diag/"
    diag_refuse link.tgz "'_diag/link' is not a plain file or a directory"
    head -c 2000000 /dev/zero | gzip > "$dg/bomb.tgz"
    diag_refuse bomb.tgz 'it inflates to more than 1000 bytes' "$DIAG_LIMIT" 1000
    printf 'not gzip at all\n' > "$dg/plain.tgz"
    diag_refuse plain.tgz 'it is not gzip data'
    : > "$dg/empty.tgz"
    diag_refuse empty.tgz 'truncated'
    # ... and what the configuration holds is searched for as well: it is
    # base64 of JSON, and the runner would log the credential inside it.
    inner=inner_value_0123456789abcdef
    printf 'session %s\n' "$inner" > "$dg/src/_diag/Runner_i.log"
    tar -C "$dg/src" -czf "$dg/inner.tgz" _diag
    rm -f "$dg/src/_diag/Runner_i.log"
    blob=$(python3 -c 'import base64, json, sys; print(base64.b64encode(json.dumps({"agentName": "x", "credential": sys.argv[1]}).encode()).decode())' "$inner")
    out=$(diag_check "$dg/good.tgz" "$DIAG_LIMIT" "$DIAG_INFLATE" "$blob" 2>&1) \
        || die "self-test: the host refuses a runner-log archive over a configuration that is not in it (rc=$?: $out)"
    diag_refuse inner.tgz 'it holds the one-time configuration the VM ran with' "$DIAG_LIMIT" "$DIAG_INFLATE" "$blob"
    cp "$dg/good.tgz" "$dg/keep.tgz"
    out=$(diag_keep "$dg/keep.tgz" "$inner")
    rest=${out#"runner logs kept: $dg/keep.tgz ("}
    { [ "$rest" != "$out" ] && [ -n "${rest%% bytes; *}" ] && [ "${rest#* bytes; }" = "2 file(s), $dgn bytes unpacked)" ]; } \
        || die "self-test: the host does not keep a runner-log archive that passed its check, or does not say so (got: $out)"
    { [ -f "$dg/keep.tgz" ] && [ "$(stat -c %a "$dg/keep.tgz")" = 600 ] && { [ "$(id -u)" != 0 ] || [ "$(stat -c %U "$dg/keep.tgz")" = root ]; }; } \
        || die "self-test: a kept runner-log archive is not there, mode 600 and root's"
    cp "$dg/marker.tgz" "$dg/gone.tgz"
    out=$(diag_keep "$dg/gone.tgz" MARKER-0123456789)
    [ "$out" = 'runner logs not kept — it holds the one-time configuration the VM ran with' ] \
        || die "self-test: a runner-log archive holding the configuration is kept, or its refusal is not said (got: $out)"
    [ ! -e "$dg/gone.tgz" ] || die "self-test: a runner-log archive that was refused is left on the disk"
    : > "$dg/none.tgz"
    out=$(diag_keep "$dg/none.tgz" x)
    [ "$out" = 'runner logs: none sent (the VM wrote nothing to the port)' ] && [ ! -e "$dg/none.tgz" ] \
        || die "self-test: an empty runner-log file is kept, or not called none sent (got: $out)"
    out=$(diag_keep "$dg/absent.tgz" x)
    [ "$out" = 'runner logs: none (no file was made for this VM)' ] || die "self-test: a VM without a runner-log file is reported otherwise (got: $out)"
    echo "ci-jobvm: self-test: the host keeps a runner-log archive that is whole, under _diag/, within the limit and without the configuration — mode 600, root's — and deletes every other, saying why"
    # What the factory does with it needs a tunnel, so this is read from the
    # source: a job VM alone gets the file, its logs are judged once the VM is
    # gone, and the end-of-job lines say what became of them.
    body_of cmd_run | grep -F 'start_vm "$dir" "$port" "$STORE/logs/$id-diag.tgz"' >/dev/null \
        || die "self-test: the factory no longer gives a job VM a file on disk for its runner logs"
    body_of cmd_run | grep -F 'diag_note=$(diag_keep "$STORE/logs/$id-diag.tgz" "$jit")' >/dev/null \
        || die "self-test: the factory no longer judges a job VM's runner logs once the VM is gone"
    { [ "$(body_of cmd_run | grep -Fc 'layer deleted; $diag_note"')" = 1 ] \
        && [ "$(body_of job_done_line | grep -Fc "VM wall %s s; layer deleted; %s'")" = 1 ] \
        && [ "$(body_of cmd_run | grep -c 'job_done_line "$STORE/logs/$id-serial.log" "$done" "$JOBS" "${VM_WALL:-?}" "$diag_note"')" = 1 ]; } \
        || die "self-test: the factory's end-of-job lines no longer say what became of the runner logs"
    body_of cleanup | grep -F 'log "$(diag_keep "$STORE/logs/$had-diag.tgz" "${jit:-}")"' >/dev/null \
        || die "self-test: a VM ended by a signal or a failure leaves its runner logs unjudged"
    while read -r fn call; do
        body_of "$fn" | sed 's/^[[:space:]]*//' | grep -xF -- "$call" >/dev/null \
            || die "self-test: $fn starts its VM with a file for runner logs, or no longer as written ($call)"
    done <<'CALLS'
cmd_image_build start_vm "$bdir" "$port"
cmd_dry_run start_vm "$dir" "$port"
cmd_image_verify start_vm "$dir" ""
CALLS
    echo "ci-jobvm: self-test: the factory gives the file to a job VM alone, judges the logs once the VM is gone and says what became of them (read from the source — the factory itself is not run here)"
    # The package list: what the guest prints (guest_package_export, at the end
    # of every build script) and what the host reads back (packages_from_log),
    # run here end to end — the guest lines under /bin/sh with the stand-in
    # for dpkg-query, then the host's reading of what they printed.
    pk_export() {
        # $1 = where the guest lines' file goes. Runs guest_package_export's
        # lines the way the dry run and the builds carry them.
        rm -rf "$1"; mkdir -p "$1"
        guest_package_export | sed "s#/tmp/ci-jobvm-packages#$1/ci-jobvm-packages#g" > "$tmp/pk.sh"
        PATH="$stub:$PATH" sh "$tmp/pk.sh" > "$tmp/pk.log" 2>&1 || die "self-test: the package export fails under $(readlink -f /bin/sh): $(tail -1 "$tmp/pk.log" | cut -c1-160)"
    }
    pk_export "$tmp/pkbox"
    sh -n "$tmp/pk.sh" || die "self-test: the package export does not parse under $(readlink -f /bin/sh)"
    out=$(awk 'length($0) > 200' "$tmp/pk.log" | wc -l)
    [ "$out" = 0 ] || die "self-test: the package export prints a line over 200 characters ($out of them)"
    grep -qx "CI_JOBVM_IMAGE: packages sha256 $(sha256sum "$tmp/pk.want" | cut -d' ' -f1) lines $(wc -l < "$tmp/pk.want" | tr -d ' ')" "$tmp/pk.log" \
        || die "self-test: the package export does not say its list's sha256 and line count"
    grep -qx 'STUB dmesg -n 1' "$tmp/pk.log" || die "self-test: the package export does not quiet the kernel console while it prints"
    [ "$(tail -1 "$tmp/pk.log")" = "STUB dmesg -n $(cut -d' ' -f1 /proc/sys/kernel/printk)" ] \
        || die "self-test: the package export does not give the kernel console its level back"
    packages_from_log "$tmp/pk.log" > "$tmp/pk.got" || die "self-test: the host cannot read back the package list the guest script printed"
    cmp -s "$tmp/pk.want" "$tmp/pk.got" || die "self-test: the package list read back is not the installed set: the installed packages of the 300, name=version, sorted"
    packages_from_log "$tmp/dry.out" | cmp -s - "$tmp/pk.want" || die "self-test: the dry run's guest script does not print the package list whole"
    [ "$(grep -n 'CI_JOBVM_IMAGE: packages sha256' "$tmp/dry" | cut -d: -f1)" -lt "$(grep -n '^systemctl poweroff' "$tmp/dry" | head -1 | cut -d: -f1)" ] \
        || die "self-test: the dry run's guest script powers off before it prints the package list"
    # ... as a serial console carries it: lines end in \r\n, and a kernel
    # message lands between two lines.
    { printf '[    3.873037] audit: type=1400 apparmor="STATUS"\r\n'; sed 's/$/\r/' "$tmp/pk.log" | awk '{ print } NR == 4 { print "[   12.3] usb 1-1: USB disconnect\r\n" }'; } > "$tmp/pk.console"
    packages_from_log "$tmp/pk.console" | cmp -s - "$tmp/pk.want" || die "self-test: a package list as a serial console carries it (\\r\\n, kernel messages between lines) was not read back"
    echo "ci-jobvm: self-test: the package list is printed by the guest script and read back whole by the host ($(wc -l < "$tmp/pk.want" | tr -d ' ') packages on $(grep -c '^CI_JOBVM_IMAGE: packages [A-Za-z0-9+/=]' "$tmp/pk.log") lines)"
    # ... and anything less is refused, saying what is wrong with it.
    pk_refuse() {
        # $1 = a variant of the guest's output (pk.<name>), $2 = an extended regex the refusal must match
        local rc=0
        out=$(packages_from_log "$tmp/pk.$1" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && printf '%s\n' "$out" | grep -qE -- "$2"; } \
            || die "self-test: the host did not refuse a package list that is '$1', saying '$2' (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-200))"
    }
    grep -v ' packages end' "$tmp/pk.log" > "$tmp/pk.without-end"
    pk_refuse without-end "truncated — it has no 'packages end' line"
    awk 'NR == FNR { if ($0 ~ /^CI_JOBVM_IMAGE: packages [A-Za-z0-9+\/=]{20,}$/) last = FNR; next } FNR != last' "$tmp/pk.log" "$tmp/pk.log" > "$tmp/pk.without-last"
    pk_refuse without-last "does not decode|sha256 is not the one"
    awk 'NR == FNR { if ($0 ~ /^CI_JOBVM_IMAGE: packages [A-Za-z0-9+\/=]{20,}$/) { n++; if (n == 5) drop = FNR } next } FNR != drop' "$tmp/pk.log" "$tmp/pk.log" > "$tmp/pk.without-fifth"
    pk_refuse without-fifth "does not decode|sha256 is not the one"
    grep -v ' packages sha256' "$tmp/pk.log" > "$tmp/pk.without-sha"
    pk_refuse without-sha "0 'packages sha256' line"
    grep -vE ' packages [A-Za-z0-9+/=]{20,}' "$tmp/pk.log" > "$tmp/pk.without-data"
    pk_refuse without-data "it has no package data line"
    : > "$tmp/pk.empty"
    pk_refuse empty "0 'packages sha256' line"
    awk '/ packages sha256 / { c = substr($0, index($0, "sha256 ") + 7, 1); sub(/sha256 [0-9a-f]/, "sha256 " (c == "0" ? "1" : "0")) } { print }' "$tmp/pk.log" > "$tmp/pk.other-sha"
    pk_refuse other-sha "its sha256 is not the one the VM printed"
    sed "s/ lines $(wc -l < "$tmp/pk.want" | tr -d ' ')\$/ lines 300/" "$tmp/pk.log" > "$tmp/pk.other-count"
    pk_refuse other-count "lines; the VM said 300"
    { sed -n '/ packages sha256/p;/ packages end/p' "$tmp/pk.log"; sed -n -E '/^CI_JOBVM_IMAGE: packages [A-Za-z0-9+\/=]{20,}$/p' "$tmp/pk.log"; } > "$tmp/pk.end-first"
    pk_refuse end-first "package data comes after its 'packages end' line"
    # whole and as announced, yet nothing, or not text
    printf 'CI_JOBVM_IMAGE: packages sha256 %s lines 0\nCI_JOBVM_IMAGE: packages %s\nCI_JOBVM_IMAGE: packages end\n' \
        "$(printf '' | sha256sum | cut -d' ' -f1)" "$(printf '' | gzip -9c | base64 -w 0)" > "$tmp/pk.hollow"
    pk_refuse hollow "it is empty"
    printf 'CI_JOBVM_IMAGE: packages sha256 %s lines 0\nCI_JOBVM_IMAGE: packages %s\nCI_JOBVM_IMAGE: packages end\n' \
        "$(printf '\377\376\200\201' | sha256sum | cut -d' ' -f1)" "$(printf '\377\376\200\201' | gzip -9c | base64 -w 0)" > "$tmp/pk.binary"
    pk_refuse binary "it is not text"
    # a kernel message that lands in the middle of a data line
    awk 'length($0) > 60 && $0 ~ /^CI_JOBVM_IMAGE: packages [A-Za-z0-9+\/=]+$/ && !cut { half = int(length($0) / 2); print substr($0, 1, half) "\r[   12.3] usb 1-1: USB disconnect\r"; print substr($0, half + 1); cut = 1; next } { print }' "$tmp/pk.log" > "$tmp/pk.split"
    pk_refuse split "does not decode|sha256 is not the one"
    # A VM whose package list is empty says so and powers off — and is not read as a list.
    printf '#!/bin/sh\nexit 0\n' > "$stub/dpkg-query"; chmod +x "$stub/dpkg-query"
    rc=0; PATH="$stub:$PATH" sh "$tmp/pk.sh" > "$tmp/pk.nothing" 2>&1 || rc=$?
    { [ "$rc" = 1 ] && grep -qx 'CI_JOBVM_IMAGE: FAIL packages: dpkg-query printed nothing' "$tmp/pk.nothing" && grep -qx 'STUB systemctl poweroff' "$tmp/pk.nothing"; } \
        || die "self-test: a build VM whose package list is empty does not say so and power off (rc=$rc)"
    pk_refuse nothing "0 'packages sha256' line"
    pk_stub_dpkg
    echo "ci-jobvm: self-test: a package list that is empty, truncated, damaged or not what the VM said it sent is refused, saying which"
    # What image build does with it. The build itself needs a VM, so this is
    # read from the source — the function's own lines, nowhere else: the list
    # is read back before anything is captured (a build that cannot be
    # recorded is not kept), then kept beside the manifest.
    body_of cmd_image_build | grep -F 'packages_from_log "$bdir/serial.log" > "$pk_staged"' >/dev/null \
        || die "self-test: image build no longer reads the package list back from the build VM's serial log"
    body_of cmd_image_build | grep -F 'mv -f "$pk_staged" "$STORE/golden-$PROFILE.packages"' >/dev/null \
        || die "self-test: image build no longer keeps the package list beside the manifest"
    body_of cmd_image_build | grep -F 'write_manifest "$manifest" || die' >/dev/null || die "self-test: image build no longer writes its manifest whole or not at all"
    echo "ci-jobvm: self-test: image build reads the package list back before it captures anything, and keeps it beside the manifest (read from the source — the build itself is not run here)"
    # Profiles, features, and what a project layer adds on the core — against
    # a core described by hand, so the expectations are explicit.
    core_fake() {
        # $1 = a directory. A stand-in store for these checks: a core manifest
        # written by hand and a 1 MiB file standing in for the core image.
        local d=$1/store
        rm -rf "$d"
        mkdir -p "$d"
        qemu-img create -q -f qcow2 "$d/golden-core.qcow2" 1M
        printf 'profile=core\nlayer=core\nbuilt=2026-01-01T00:00:00Z\nfeatures=rust\nrust_toolchain=1.99.0\nrust_components=rustfmt clippy\nrust_targets=thumbv7em-none-eabihf\nrunner_version=2.338.2\nrunner_sha256=%s\ngolden_sha256=%s\n' \
            "$(printf '%064d' 0)" "$(sha256sum "$d/golden-core.qcow2" | cut -d' ' -f1)" > "$d/golden-core.manifest"
        STORE=$d
        load_core
    }
    store_real=$STORE
    nprof=0
    if command -v qemu-img >/dev/null 2>&1; then
        for prof in "$HERE"/ci-jobvm-profiles/*.sh; do
            [ -r "$prof" ] || continue
            load_profile "$prof"
            resolve_rust_toolchain
            core_fake "$tmp"
            if [ "$PROFILE_LAYER" = core ]; then guest_core_script 3128 > "$tmp/image"; else guest_project_script 3128 > "$tmp/image"; fi
            sh -n "$tmp/image" || die "self-test: $prof: its build script does not parse under /bin/sh"
            # a milestone must be an echo: a bare one is a command, in the guest
            ! grep -q '^CI_JOBVM_IMAGE:' "$tmp/image" || die "self-test: $prof: a milestone line of its build script is not an echo — the guest would run it as a command"
            # ... and its package list is said last, before the cleanup
            grep -q '^ *echo "CI_JOBVM_IMAGE: packages sha256 ' "$tmp/image" || die "self-test: $prof: its build script does not print the image's package list"
            [ "$(grep -n '^echo "CI_JOBVM_IMAGE: DONE"' "$tmp/image" | cut -d: -f1)" -gt "$(grep -n 'CI_JOBVM_IMAGE: packages end' "$tmp/image" | cut -d: -f1)" ] \
                || die "self-test: $prof: its build script cleans up before it prints the package list"
            case "${prof##*/}" in
                cdk-walletd.sh)
                    # its aarch64 target does not link without it (report U11, run 47652479381)
                    grep -q '^apt_install .*libc6-dev-arm64-cross' "$tmp/image" \
                        || die "self-test: cdk-walletd's build script does not install libc6-dev-arm64-cross"
                    ;;
            esac
            nprof=$((nprof + 1))
        done
        echo "ci-jobvm: self-test: $nprof profile(s): build scripts parse under $(readlink -f /bin/sh)"
        # A build hook is the guest's, and never the host's: not a profile,
        # and never loaded as one. A file that does not begin with
        # PROFILE_NAME is refused before any of its lines runs (seen
        # 2026-12-27: this loop's own glob took specte-rs's hook for a
        # profile, and the host ran its first step). The marker says whether
        # anything of the file ran — and PROFILE_NAME, set late, saves it not.
        printf '#!/bin/sh\ntouch %s\nPROFILE_NAME=late\n' "$tmp/hook-ran" > "$tmp/not-a-profile.sh"
        rc=0; out=$( load_profile "$tmp/not-a-profile.sh" 2>&1 ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *'not a profile: '"$tmp"'/not-a-profile.sh does not begin with PROFILE_NAME'*) true;; *) false;; esac && [ ! -e "$tmp/hook-ran" ]; } \
            || die "self-test: a file that is not a profile is not refused before any of it runs (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160); ran: $([ -e "$tmp/hook-ran" ] && echo yes || echo no))"
        rc=0; out=$( load_profile "$tmp/no-such-profile.sh" 2>&1 ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *'no profile at '"$tmp"'/no-such-profile.sh'*) true;; *) false;; esac; } \
            || die "self-test: a profile that is not there is not refused as such (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160))"
        # A hook is a project's, a readable file, and sh: each refusal says which.
        hprof() { printf '%s\n' 'PROFILE_NAME=h' "PROFILE_LAYER=$1" 'PROFILE_FEATURES="rust"' "PROFILE_BUILD_HOOK=$2" > "$tmp/h.sh"; }
        hprof project /no/such/hook.sh
        rc=0; out=$( load_profile "$tmp/h.sh" 2>&1 ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *'PROFILE_BUILD_HOOK is not a readable file: /no/such/hook.sh'*) true;; *) false;; esac; } \
            || die "self-test: a hook that is not there is not refused as such (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160))"
        printf '#!/bin/sh\nif [ ; then\n' > "$tmp/hook-broken.sh"
        hprof project "$tmp/hook-broken.sh"
        rc=0; out=$( load_profile "$tmp/h.sh" 2>&1 ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *'PROFILE_BUILD_HOOK does not parse as sh: '"$tmp"'/hook-broken.sh'*) true;; *) false;; esac; } \
            || die "self-test: a hook that is not sh is not refused as such (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160))"
        hprof core "$HERE/ci-jobvm-profiles/hooks/specte-rs.sh"
        rc=0; out=$( load_profile "$tmp/h.sh" 2>&1 ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *'PROFILE_BUILD_HOOK is for a project image'*) true;; *) false;; esac; } \
            || die "self-test: a hook on a core is not refused (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160))"
        # ... and it is rendered into the project's build script verbatim,
        # whole: every line of it, in its order, right after the line that
        # names it, and before the package list — the prelude's run_step,
        # as_runner and apt_install are its to use, as they are the features'.
        hook_check() {
            # --self-test only. $1 = a profile, $2 = its hook: the build script is rendered.
            local n l_hook l_pkg
            ( load_profile "$1"; resolve_rust_toolchain; core_fake "$tmp"; guest_project_script 3128 ) > "$tmp/p" \
                || die "self-test: $(basename "$1"): its build script was not rendered"
            n=$(wc -l < "$2")
            l_hook=$(grep -n -F -e '"CI_JOBVM_IMAGE: build hook: '"$(basename "$2")"'"' "$tmp/p" | cut -d: -f1)
            l_pkg=$(grep -n 'CI_JOBVM_IMAGE: packages sha256 ' "$tmp/p" | cut -d: -f1)
            { [ -n "$l_hook" ] && [ -n "$l_pkg" ] && [ "$l_hook" -lt "$l_pkg" ]; } \
                || die "self-test: $(basename "$1"): its build script does not name its build hook before its package list (hook line ${l_hook:-none}, packages line ${l_pkg:-none})"
            sed -n "$((l_hook + 1)),$((l_hook + n))p" "$tmp/p" | cmp -s - "$2" \
                || die "self-test: $(basename "$1"): its build script does not carry its hook whole and in order, right after the line that names it"
            [ $((l_hook + n)) -lt "$l_pkg" ]
        }
        printf '#!/bin/sh\nrun_step "fixture: a public file" true\napt_install nothing-fixture\n' > "$tmp/hook-fixture.sh"
        hprof project "$tmp/hook-fixture.sh"
        hook_check "$tmp/h.sh" "$tmp/hook-fixture.sh" || die "self-test: a profile's hook is not rendered whole into its build script, before the package list"
        hook_check "$HERE/ci-jobvm-profiles/specte-rs.sh" "$HERE/ci-jobvm-profiles/hooks/specte-rs.sh" \
            || die "self-test: the specte-rs profile does not carry its hook whole in its build script, before the package list"
        rc=0; out=$( load_profile "$HERE/ci-jobvm-profiles/hooks/specte-rs.sh" 2>&1 ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *'not a profile: '"$HERE"'/ci-jobvm-profiles/hooks/specte-rs.sh does not begin with PROFILE_NAME'*) true;; *) false;; esac; } \
            || die "self-test: specte-rs's build hook is loaded as a profile (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160))"
        echo "ci-jobvm: self-test: a build hook is not a profile — a file that does not begin with PROFILE_NAME is refused before any of it runs, the shipped hook included; a hook is a project's, a readable file, sh; and it is rendered whole and in order into the project's build script, before the package list"
        load_profile "$HERE/ci-jobvm-profiles/core.sh"
        resolve_rust_toolchain
        guest_core_script 3128 > "$tmp/image"
        grep -q '^run_step rustup as_runner sh -c "curl.*[0-9] \$comps \$targets"$' "$tmp/image" \
            || die "self-test: the rust installer does not pass its flags to the shell that knows them"
        echo "ci-jobvm: self-test: the rust installer passes its flags where the guest expands them"
        grep -Fqx "printf '%s\\n' '1.99.0' > /etc/ci-jobvm/toolchain" "$tmp/image" || die "self-test: the core's build script does not record the core's toolchain in /etc/ci-jobvm/toolchain"
        load_profile "$HERE/ci-jobvm-profiles/tollgate-s3-rs.sh"
        core_fake "$tmp"
        guest_project_script 3128 > "$tmp/p"
        grep -q 'sh[.]rustup[.]rs\|rustup toolchain install\|rustup target add' "$tmp/p" && die "self-test: tollgate-s3-rs needs no rust beyond the core, but its layer installs rust"
        grep -q 'apt_install libpcsclite-dev' "$tmp/p" && grep -qF "run_step 'cargo install cargo-deny@0.22.3' as_runner sh -c 'cargo install --locked --version 0.22.3 cargo-deny'" "$tmp/p" \
            && grep -qF "run_step 'cargo install cargo-audit@0.23.0' as_runner sh -c 'cargo install --locked --version 0.23.0 cargo-audit'" "$tmp/p" \
            || die "self-test: the tollgate-s3-rs layer lacks its feature or its cargo tools at their exact versions"
        # PROFILE_CARGO_INSTALL is name@MAJOR.MINOR.PATCH, and nothing else: a
        # bare name builds whatever is latest, and the manifest could not say
        # what the image contains.
        cargo_profile() { printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="rust cargo-tools"' "PROFILE_CARGO_INSTALL=$1" > "$tmp/t.sh"; }
        cargo_profile '"cargo-deny@1.2.3"'
        ( load_profile "$tmp/t.sh" ) || die "self-test: PROFILE_CARGO_INSTALL refused name@1.2.3"
        for bad in 'cargo-deny' 'cargo-deny@latest' 'cargo-deny@1.2' 'cargo-deny@0.2.3.4' 'cargo-deny@v1.2.3' 'cargo-deny@a.b.c' '@1.2.3' '-deny@1.2.3' 'cargo-deny@'; do
            cargo_profile "\"$bad\""
            rc=0; out=$( load_profile "$tmp/t.sh" 2>&1 >/dev/null ) || rc=$?
            { [ "$rc" != 0 ] && case "$out" in *"PROFILE_CARGO_INSTALL"*"$bad"*) true;; *) false;; esac; } \
                || die "self-test: PROFILE_CARGO_INSTALL accepted '$bad', or refused it without naming it (rc=$rc: $out)"
        done
        cargo_profile '"cargo-deny@0.9.1"'
        core_fake "$tmp"
        ( load_profile "$tmp/t.sh"; guest_project_script 3128 ) > "$tmp/p"
        grep -qF "run_step 'cargo install cargo-deny@0.9.1' as_runner sh -c 'cargo install --locked --version 0.9.1 cargo-deny'" "$tmp/p" \
            || die "self-test: the rendered cargo install line does not pin the profile's version"
        grep -qF 'for t in cargo-deny@0.9.1; do ~/.cargo/bin/${t%%@*} --version' "$tmp/p" \
            || die "self-test: the build does not report the version of the tool's binary (the entry is name@version)"
        # The opencode feature: the profile's pin drives the download URL, the
        # release's own SHA256SUMS and the binary's digest are both checked,
        # and /etc/ci-jobvm/opencode records both. A malformed pin is refused
        # before anything is built; the pin without the feature is refused too.
        oc_profile() { printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' "PROFILE_FEATURES=$1" \
            "PROFILE_OPENCODE_VERSION=${2:-}" "PROFILE_OPENCODE_SHA256=${3:-}" > "$tmp/t.sh"; }
        oc_profile "opencode" "2.6.7" "$(printf 'e%.0s' $(seq 64))"
        ( load_profile "$tmp/t.sh"; core_fake "$tmp"; guest_project_script 3128 ) > "$tmp/p"
        grep -qF 'releases/download/v2.6.7/opencode-linux-x64.tar.gz' "$tmp/p" \
            || die "self-test: the rendered opencode download does not name the pinned release"
        grep -qF 'got=$(sha256sum opencode.tar.gz | cut -d" " -f1) && want=$(grep " opencode-linux-x64.tar.gz\$" opencode-sums | cut -d" " -f1)' "$tmp/p" \
            || die "self-test: the build does not check the tarball's digest against the release's own SHA256SUMS"
        grep -qF "$(printf 'e%.0s' $(seq 64))  /tmp/opencode-unpack/opencode'" "$tmp/p" \
            || die "self-test: the unpacked binary is not checked against the profile's sha256"
        grep -qF "printf '%s\\n' '2.6.7 $(printf 'e%.0s' $(seq 64))' > /etc/ci-jobvm/opencode" "$tmp/p" \
            || die "self-test: /etc/ci-jobvm/opencode does not record the version and the digest"
        oc_profile "opencode" "" "$(printf 'e%.0s' $(seq 64))"
        rc=0; out=$( load_profile "$tmp/t.sh" 2>&1 >/dev/null ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *opencode*) true;; *) false;; esac; } \
            || die "self-test: the opencode feature was accepted without a version"
        oc_profile "opencode" "2.6.7" "nothex"
        rc=0; out=$( load_profile "$tmp/t.sh" 2>&1 >/dev/null ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *PROFILE_OPENCODE_SHA256*) true;; *) false;; esac; } \
            || die "self-test: PROFILE_OPENCODE_SHA256 accepted a non-hex digest"
        oc_profile "rust" "2.6.7" "$(printf 'e%.0s' $(seq 64))"
        rc=0; out=$( load_profile "$tmp/t.sh" 2>&1 >/dev/null ) || rc=$?
        { [ "$rc" != 0 ] && case "$out" in *"the opencode feature is not"*) true;; *) false;; esac; } \
            || die "self-test: PROFILE_OPENCODE_* was accepted without the opencode feature"
        echo "ci-jobvm: self-test: the opencode feature pins the release, checks both digests, records /etc/ci-jobvm/opencode, and refuses a malformed pin"
        ( load_profile "$HERE/ci-jobvm-profiles/micronuts.sh"; resolve_rust_toolchain; guest_project_script 3128 ) > "$tmp/p"
        grep -qF 'CI_JOBVM_IMAGE: cache-commit $(printf' "$tmp/p" || die "self-test: the crates-cache step does not say which commit it resolved to"
        grep -qF '&& git rev-parse HEAD && cd /home/runner && rm -rf /home/runner/project-cache' "$tmp/p" \
            || die "self-test: the crates-cache step prints something other than the clone's commit"
        # the commit is the step's LAST line — cargo fetch and git speak first
        grep -F 'CI_JOBVM_IMAGE: cache-commit' "$tmp/p" | grep -F '| tail -1)' >/dev/null \
            || die "self-test: the crates-cache step prints the first line of its output, not the commit"
        grep -q "CI_JOBVM_IMAGE: note: the crates cache could not be filled (jobs will fetch crates themselves): " "$tmp/p" \
            || die "self-test: the crates-cache step does not say when it could not be filled"
        echo "ci-jobvm: self-test: cargo tools are installed at the exact version the profile names — a bare name is refused"
        # image verify holds each cargo tool to exactly that.
        cat > "$tmp/m.cargo" <<'M'
profile=t
layer=project
rust_toolchain=1.99.0
cargo_tools=cargo-deny@0.22.3 cargo-audit@0.23.0
M
        cat > "$tmp/v.cargo" <<'V'
CI_JOBVM_CHECK: listener 2.338.2 (rc=0)
CI_JOBVM_CHECK: rustc rustc 1.99.0 (0000000 2026-01-01)
CI_JOBVM_CHECK: toolchains 1.99.0-x86_64-unknown-linux-gnu (default)
CI_JOBVM_CHECK: targets thumbv7em-none-eabihf
CI_JOBVM_CHECK: components clippy-x86_64-unknown-linux-gnu rustfmt-x86_64-unknown-linux-gnu
CI_JOBVM_CHECK: tools cargo-audit=cargo-audit 0.23.0; cargo-deny=cargo-deny 0.22.3; rust-gdb=/home/runner/.rustup/toolchains/1.99.0-x86_64-unknown-linux-gnu/bin/rust-gdb: 39: exec: gdb: not found;
CI_JOBVM_CHECK: runner groups runner
CI_JOBVM_CHECK: sudo group 0
CI_JOBVM_CHECK: toolchain-file 1.99.0
CI_JOBVM_CHECK: check-equal rc=0 ci-jobvm: the active toolchain is 1.99.0 — the one this image was built for
CI_JOBVM_CHECK: check-missing rc=1 ci-jobvm: this repository pins 1.23.45; the image was built for 1.99.0 — rebuild the image before trusting this job
CI_JOBVM_CHECK: DONE
V
        verify_verdict "$tmp/m.cargo" "$tmp/v.cargo" >/dev/null || die "self-test: image verify refuses a log whose cargo tools report exactly the manifest's versions"
        cargo_fail() {
            # $1 = what the tools line reports, $2 = what the verdict must say
            local rc=0
            sed "s#^CI_JOBVM_CHECK: tools .*#CI_JOBVM_CHECK: tools $1#" "$tmp/v.cargo" > "$tmp/v.bad"
            out=$(verify_verdict "$tmp/m.cargo" "$tmp/v.bad" 2>&1) || rc=$?
            { [ "$rc" = 1 ] && case "$out" in *"VERDICT: FAIL"*"$2"*) true;; *) false;; esac; } \
                || die "self-test: image verify did not refuse a log where the tools are '$1', saying '$2' (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-200))"
        }
        cargo_fail 'cargo-audit=cargo-audit 0.23.0; cargo-deny=cargo-deny 0.22.4;' "it reports 'cargo-deny 0.22.4', want exactly 0.22.3"
        cargo_fail 'cargo-audit=cargo-audit 0.23.0; cargo-deny=cargo-deny 0.22.30;' "want exactly 0.22.3"
        cargo_fail 'cargo-audit=cargo-audit 0.23.0; cargo-deny=cargo-deny v0.22.3;' "want exactly 0.22.3"
        cargo_fail 'cargo-audit=cargo-audit 0.23.1; cargo-deny=cargo-deny 0.22.3;' "want exactly 0.23.0"
        cargo_fail 'cargo-audit=cargo-audit 0.23.0;' 'cargo tool cargo-deny: no such binary'
        cargo_fail '' 'no such binary'
        printf 'profile=t\nlayer=project\nrust_toolchain=1.99.0\ncargo_tools=cargo-deny\n' > "$tmp/m.bare"
        rc=0; out=$(verify_verdict "$tmp/m.bare" "$tmp/v.cargo" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && case "$out" in *"VERDICT: FAIL"*"'cargo-deny' names no exact version"*) true;; *) false;; esac; } \
            || die "self-test: image verify accepted a manifest entry that names no version (rc=$rc)"
        echo "ci-jobvm: self-test: image verify holds every cargo tool to the manifest's exact version — another version, a prefix of it, or a missing binary fails"
        printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="rust"' 'PROFILE_RUST_TOOLCHAIN=1.94.1' 'PROFILE_RUST_TARGETS="riscv32imac-unknown-none-elf"' > "$tmp/t.sh"
        ( load_profile "$tmp/t.sh"; guest_project_script 3128 ) > "$tmp/p"
        grep -q 'rustup toolchain install 1.94.1' "$tmp/p" && grep -q 'rustup default 1.94.1' "$tmp/p" || die "self-test: a project's own toolchain version was not installed and made the default"
        grep -q 'riscv32imac-unknown-none-elf' "$tmp/p" || die "self-test: a target the core lacks was not given to the project's toolchain"
        printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="rust"' 'PROFILE_RUST_TARGETS="riscv32imac-unknown-none-elf"' 'PROFILE_RUST_EXTRA_TOOLCHAINS="1.94.1"' > "$tmp/t.sh"
        ( load_profile "$tmp/t.sh"; guest_project_script 3128 ) > "$tmp/p"
        grep -q 'rustup target add riscv32imac-unknown-none-elf' "$tmp/p" || die "self-test: a target the core lacks was not added"
        grep -q 'rustup toolchain install 1.94.1' "$tmp/p" && ! grep -q 'rustup default' "$tmp/p" || die "self-test: an extra toolchain was not installed beside the default"
        grep -q 'sh[.]rustup[.]rs' "$tmp/p" && die "self-test: the layer installs rustup although the core has it"
        echo "ci-jobvm: self-test: a project layer holds only its difference from the core"
        printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="rust pcsc-lite"' > "$tmp/t.sh"
        ( load_profile "$tmp/t.sh" ) >/dev/null 2>&1 && die "self-test: an unknown feature was accepted"
        printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="rust"' 'PROFILE_RUST_TOOLCHAIN="latest"' > "$tmp/t.sh"
        ( load_profile "$tmp/t.sh" ) >/dev/null 2>&1 && die "self-test: a moving toolchain was accepted"
        echo "ci-jobvm: self-test: an unknown feature and a moving toolchain are refused"
        # go and docker (2026-12-27): the pinned Go — exact, with the digest the
        # repository's manifest names, never a moving name, never without a
        # digest, never on a profile that lacks the feature; the build script
        # fetches exactly that tarball and checks exactly that digest; the
        # docker feature installs docker.io and buildx, puts the runner user in
        # the docker group and enables the daemon — and grants no sudo.
        gosha=ccfe7ae822d2c2f41f4fe7c956199967a4dac22d0ee0d2b2bfdb440aab3b20c5
        go_prof() { printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="go"' "PROFILE_GO_VERSION=${1:-}" "PROFILE_GO_SHA256=${2:-}" > "$tmp/t.sh"; }
        go_prof; ( load_profile "$tmp/t.sh" ) >/dev/null 2>&1 && die "self-test: the go feature was accepted without a version and a digest"
        go_prof latest "$gosha"; ( load_profile "$tmp/t.sh" ) >/dev/null 2>&1 && die "self-test: a moving Go version was accepted"
        go_prof 1.26 "$gosha"; ( load_profile "$tmp/t.sh" ) >/dev/null 2>&1 && die "self-test: a Go version that is not MAJOR.MINOR.PATCH was accepted"
        go_prof 1.26.10 abc; ( load_profile "$tmp/t.sh" ) >/dev/null 2>&1 && die "self-test: a Go digest that is not 64 hex digits was accepted"
        go_prof 1.26.10 "$(printf '%063dg' 0)"; ( load_profile "$tmp/t.sh" ) >/dev/null 2>&1 && die "self-test: a Go digest with a letter beyond f was accepted"
        printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="docker"' 'PROFILE_GO_VERSION=1.26.10' "PROFILE_GO_SHA256=$gosha" > "$tmp/t.sh"
        ( load_profile "$tmp/t.sh" ) >/dev/null 2>&1 && die "self-test: PROFILE_GO_* was accepted on a profile without the go feature"
        core_fake "$tmp"
        printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="go docker"' 'PROFILE_GO_VERSION=1.26.10' "PROFILE_GO_SHA256=$gosha" > "$tmp/t.sh"
        ( load_profile "$tmp/t.sh"; load_core; EFF_RUST_TOOLCHAIN='' EFF_RUST_COMPONENTS='' EFF_RUST_TARGETS=''; guest_project_script 3128 ) > "$tmp/p" 2>/dev/null
        grep -q 'curl -fsSL --retry 3 -o /tmp/go.tgz https://go.dev/dl/go1.26.10.linux-amd64.tar.gz' "$tmp/p" && grep -q "^ *echo '$gosha  /tmp/go.tgz' | sha256sum -c" "$tmp/p" \
            || die "self-test: the go feature does not fetch the pinned tarball and check the pinned digest"
        grep -q '^apt_install docker.io docker-cli docker-buildx$' "$tmp/p" || die "self-test: the docker feature does not install the daemon (docker.io), the CLI (docker-cli) and buildx"
        grep -q "usermod -aG docker runner" "$tmp/p" && grep -q "systemctl enable docker" "$tmp/p" \
            || die "self-test: the docker feature does not put the runner in the docker group and enable the daemon"
        grep -qE 'usermod [^|]*sudo|adduser [^|]*sudo|chmod [^|]*docker[.]sock|sudoers|NOPASSWD' "$tmp/p" && die "self-test: the docker feature grants sudo or loosens the socket"
        grep -q 'rustup' "$tmp/p" && die "self-test: a go+docker layer touches rustup — it holds only its difference from the core"
        echo "ci-jobvm: self-test: go is the repository's pinned toolchain — exact, digest-checked from go.dev/dl; docker is docker.io + buildx, the runner in the docker group and the daemon at boot, no sudo"
        printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="go docker opencode"' \
            'PROFILE_GO_VERSION=1.26.10' "PROFILE_GO_SHA256=$gosha" \
            'PROFILE_OPENCODE_VERSION=2.6.7' "PROFILE_OPENCODE_SHA256=$(printf 'e%.0s' $(seq 64))" > "$tmp/t.sh"
        ( load_profile "$tmp/t.sh"; guest_project_script 3128 ) > "$tmp/p"
        grep -qF 'go1.26.10.linux-amd64.tar.gz' "$tmp/p" &&
            grep -qF "usermod -aG docker runner" "$tmp/p" &&
            grep -qF 'releases/download/v2.6.7/opencode-linux-x64.tar.gz' "$tmp/p" \
            || die "self-test: a go+docker+opencode project does not install every feature"
        sed -i 's/PROFILE_LAYER=project/PROFILE_LAYER=core/' "$tmp/t.sh"
        printf '%s\n' 'PROFILE_PACKAGES=curl' 'PROFILE_RUNNER_VERSION=2.338.2' "PROFILE_RUNNER_SHA256=$(printf '0%.0s' $(seq 64))" >> "$tmp/t.sh"
        ( load_profile "$tmp/t.sh"; guest_core_script 3128 ) > "$tmp/p"
        grep -qF 'go1.26.10.linux-amd64.tar.gz' "$tmp/p" &&
            grep -qF "usermod -aG docker runner" "$tmp/p" &&
            grep -qF 'releases/download/v2.6.7/opencode-linux-x64.tar.gz' "$tmp/p" \
            || die "self-test: a go+docker+opencode core does not install every feature"
        echo "ci-jobvm: self-test: go, docker and opencode can be installed together in either layer"
        # image verify by feature: with docker, the docker group is allowed and the daemon must answer; without it, a runner in the docker group fails; sudo, never.
        printf 'profile=t\nlayer=project\nfeatures=go docker\ngo_version=1.26.10\n' > "$tmp/m.gd"
        cat > "$tmp/v.gd" <<'V'
CI_JOBVM_CHECK: listener 2.338.2 (rc=0)
CI_JOBVM_CHECK: runner groups runner docker
CI_JOBVM_CHECK: sudo group 0
CI_JOBVM_CHECK: go go version go1.26.10 linux/amd64
CI_JOBVM_CHECK: go-file 1.26.10
CI_JOBVM_CHECK: go-env GOPATH=/home/runner/go GOCACHE=/home/runner/.cache/go-build CGO_ENABLED=1 GOTOOLCHAIN=auto
CI_JOBVM_CHECK: go-build rc=0
CI_JOBVM_CHECK: docker 26.1.5
CI_JOBVM_CHECK: DONE
V
        verify_verdict "$tmp/m.gd" "$tmp/v.gd" >/dev/null || die "self-test: image verify refuses a go+docker image whose every check passes"
        gd_fail() {
            # $1 = a sed expression applied to the log, $2 = what the verdict must say
            local rc=0
            sed "$1" "$tmp/v.gd" > "$tmp/v.bad"
            out=$(verify_verdict "$tmp/m.gd" "$tmp/v.bad" 2>&1) || rc=$?
            { [ "$rc" = 1 ] && case "$out" in *"VERDICT: FAIL"*"$2"*) true;; *) false;; esac; } \
                || die "self-test: image verify did not refuse ($1), saying '$2' (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-200))"
        }
        gd_fail 's/^CI_JOBVM_CHECK: go .*/CI_JOBVM_CHECK: go go version go1.26.9 linux\/amd64/' "want 'go version go1.26.10'"
        gd_fail 's/^CI_JOBVM_CHECK: go-file .*/CI_JOBVM_CHECK: go-file 1.26.9/' "/etc/ci-jobvm/go is '1.26.9'"
        gd_fail 's/^CI_JOBVM_CHECK: go-env .*/CI_JOBVM_CHECK: go-env GOPATH=\/home\/runner\/go GOCACHE=x CGO_ENABLED=0 GOTOOLCHAIN=auto/' "CGO_ENABLED is '0'"
        gd_fail 's/^CI_JOBVM_CHECK: go-build .*/CI_JOBVM_CHECK: go-build rc=1 permission denied/' 'did not succeed'
        gd_fail 's/^CI_JOBVM_CHECK: docker .*/CI_JOBVM_CHECK: docker Cannot connect to the Docker daemon/' 'does not answer the runner user'
        gd_fail 's/^CI_JOBVM_CHECK: sudo group .*/CI_JOBVM_CHECK: sudo group 1/' 'can sudo'
        gd_fail 's/^CI_JOBVM_CHECK: runner groups .*/CI_JOBVM_CHECK: runner groups runner docker sudo/' 'in the sudo group'
        gd_fail 's/^CI_JOBVM_CHECK: runner groups .*/CI_JOBVM_CHECK: runner groups runner docker lpd/' "in group(s) ['lpd']"
        printf 'profile=t\nlayer=project\nfeatures=go\ngo_version=1.26.10\n' > "$tmp/m.g"
        rc=0; out=$(verify_verdict "$tmp/m.g" "$tmp/v.gd" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && case "$out" in *"VERDICT: FAIL"*"in group(s) ['docker'], beyond ['runner']"*) true;; *) false;; esac; } \
            || die "self-test: image verify accepted a runner in the docker group on an image without the docker feature (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-200))"
        sed '/^CI_JOBVM_CHECK: docker /d' "$tmp/v.gd" | sed 's/^CI_JOBVM_CHECK: runner groups .*/CI_JOBVM_CHECK: runner groups runner/' > "$tmp/v.g"
        verify_verdict "$tmp/m.g" "$tmp/v.g" >/dev/null || die "self-test: image verify refuses a go-only image whose every check passes"
        echo "ci-jobvm: self-test: image verify holds the runner user to its groups by feature — the docker group only with docker, no other, sudo never — and holds Go to the manifest's version, file, cgo and a hello-world build"
        core_fake "$tmp"
        qemu-img create -q -f qcow2 -b "$STORE/golden-core.qcow2" -F qcow2 "$STORE/golden-t.qcow2" 1M
        printf 'profile=t\nlayer=project\ncore_sha256=%s\n' "$(sha256sum "$STORE/golden-core.qcow2" | cut -d' ' -f1)" > "$STORE/golden-t.manifest"
        ( check_image_chain "$STORE/golden-t.qcow2" ) || die "self-test: a layer on the right core was refused"
        printf 'profile=t\nlayer=project\ncore_sha256=%s\n' "$(printf '%064d' 1)" > "$STORE/golden-t.manifest"
        ( check_image_chain "$STORE/golden-t.qcow2" ) >/dev/null 2>&1 && die "self-test: a layer built on another core was accepted"
        echo "ci-jobvm: self-test: a project layer runs only on the core it was built on"
        printf 'profile=a\nlayer=project\nproject_repo=Amperstrand/x\n' > "$STORE/golden-a.manifest"
        [ "$(image_for_repo Amperstrand/x)" = "$STORE/golden-a.qcow2" ] || die "self-test: the image for a repository was not found"
        [ -z "$(image_for_repo Amperstrand/y)" ] || die "self-test: an image was found for a repository that has none"
        echo "ci-jobvm: self-test: the image for a repository is found by its manifest"
        # The repository's own pin (PROFILE_RUST_TOOLCHAIN=repo): the version
        # is read from the repository's rust-toolchain.toml — here, by gh —
        # and anything but an exact version is refused, saying what was
        # found. A stand-in for gh answers with canned content; one for
        # rustup plays the toolchain the check script compares against.
        stub2=$tmp/stubs-pin
        mkdir -p "$stub2"
        blob=0123456789abcdef0123456789abcdef01234567
        canned() { python3 -c 'import base64, json, sys; print(json.dumps({"type": "file", "encoding": "base64", "sha": sys.argv[2], "content": base64.b64encode(sys.argv[1].encode()).decode()}))' "$1" "${2:-$blob}"; }
        cat > "$stub2/gh" <<STUB
#!/bin/sh
[ "\${GH_STUB_MODE:-}" != missing ] || { echo 'gh: Not Found (HTTP 404)' >&2; exit 1; }
printf '%s\n' "\$*" > "$tmp/pin.args"
cat "$tmp/pin.json"
STUB
        cat > "$stub2/rustup" <<STUB
#!/bin/sh
printf '%s\n' "\$*" >> "$tmp/rustup.args"
env > "$tmp/rustup.env"
[ "\$1" = show ] || exit 99
[ -z "\${2:-}" ] && { echo 'Default host: x86_64-unknown-linux-gnu'; exit 0; }
printf '%s\n' "\${RUSTUP_STUB_LINE}"
exit "\${RUSTUP_STUB_RC:-0}"
STUB
        chmod +x "$stub2/gh" "$stub2/rustup"
        pin_profile() { printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="rust"' 'PROFILE_RUST_TOOLCHAIN=repo' 'PROFILE_PROJECT_URL=https://github.com/Amperstrand/x.git' "PROFILE_PROJECT_REF=$1" > "$tmp/repo.sh"; }
        pin_resolve() { ( load_profile "$tmp/repo.sh"; resolve_rust_toolchain; printf '%s %s %s\n' "$PROFILE_RUST_TOOLCHAIN" "$RUST_TOOLCHAIN_SOURCE" "$RUST_TOOLCHAIN_BLOB" ); }
        pin_profile main
        canned $'[toolchain]\nchannel = "1.99.0"\ncomponents = ["rustfmt"]\n' > "$tmp/pin.json"
        out=$(PATH="$stub2:$PATH" pin_resolve)
        [ "$out" = "1.99.0 repo $blob" ] || die "self-test: an exact version in the repository's rust-toolchain.toml was not taken as the toolchain (got: $out)"
        grep -qx 'api repos/Amperstrand/x/contents/rust-toolchain.toml?ref=main' "$tmp/pin.args" || die "self-test: rust-toolchain.toml was not asked for at the profile's ref"
        echo "ci-jobvm: self-test: PROFILE_RUST_TOOLCHAIN=repo takes the version from the repository's rust-toolchain.toml at PROFILE_PROJECT_REF, and the file's blob sha"
        pin_refuse() {
            # $1 = the text of rust-toolchain.toml, or "missing"; $2 = what
            # the refusal must say. Prints the refusal.
            local err mode=
            [ "$1" != missing ] || mode=missing
            canned "$1" > "$tmp/pin.json"
            err=$(GH_STUB_MODE=$mode PATH="$stub2:$PATH" pin_resolve 2>&1) && die "self-test: PROFILE_RUST_TOOLCHAIN=repo accepted a rust-toolchain.toml that is: ${1//$'\n'/ }"
            case "$err" in
                *"ci-jobvm: PROFILE_RUST_TOOLCHAIN=repo"*"$2"*) echo "ci-jobvm: self-test: refused (${2}): ${err#ci-jobvm: }" | cut -c1-220 ;;
                *) die "self-test: a rust-toolchain.toml that is '${1//$'\n'/ }' was refused without saying what was found: $err" ;;
            esac
        }
        pin_refuse missing 'has no rust-toolchain.toml at main'
        pin_refuse $'[toolchain]\nchannel = "stable"\n' "names the channel 'stable'"
        pin_refuse $'[toolchain]\nchannel = "nightly"\n' "names the channel 'nightly'"
        pin_refuse $'[toolchain]\nchannel = "beta"\n' "names the channel 'beta'"
        pin_refuse $'[toolchain]\nchannel = "1.99"\n' "not an exact version"
        pin_refuse $'[toolchain]\nchannel = ">=1.98"\n' "not an exact version"
        pin_refuse $'[toolchain]\nchannel = \n' 'is malformed'
        pin_refuse $'[build]\njobs = 2\n' 'has no [toolchain] table'
        pin_refuse $'[toolchain]\nprofile = "minimal"\n' 'names no channel'
        printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=project' 'PROFILE_FEATURES="rust"' 'PROFILE_RUST_TOOLCHAIN=repo' > "$tmp/repo.sh"
        ( load_profile "$tmp/repo.sh" ) >/dev/null 2>&1 && die "self-test: PROFILE_RUST_TOOLCHAIN=repo was accepted without a repository and a ref"
        sha64=$(printf '%s%s' "$blob" "$blob" | cut -c1-64)
        core_repo() { printf '%s\n' 'PROFILE_NAME=t' 'PROFILE_LAYER=core' 'PROFILE_FEATURES="rust"' "PROFILE_RUST_TOOLCHAIN=$1" 'PROFILE_PACKAGES=x' 'PROFILE_RUNNER_VERSION=1.2.3' "PROFILE_RUNNER_SHA256=$sha64" 'PROFILE_PROJECT_URL=https://github.com/Amperstrand/x.git' 'PROFILE_PROJECT_REF=main' > "$tmp/repo.sh"; }
        core_repo 1.99.0
        ( load_profile "$tmp/repo.sh" ) >/dev/null 2>&1 || die "self-test: the core fixture of the next check does not load (that check would pass for the wrong reason)"
        core_repo repo
        err=$( (load_profile "$tmp/repo.sh") 2>&1) && die "self-test: a core was allowed to take its toolchain from a repository"
        case "$err" in *'a core names its own exact version'*) ;; *) die "self-test: a core with PROFILE_RUST_TOOLCHAIN=repo was refused for another reason: $err" ;; esac
        pin_profile main
        canned $'[toolchain]\nchannel = "1.99.0"\n' not-a-blob-sha > "$tmp/pin.json"
        err=$(PATH="$stub2:$PATH" pin_resolve 2>&1) && die "self-test: PROFILE_RUST_TOOLCHAIN=repo accepted an answer that names no git blob sha"
        case "$err" in *'names no git blob sha'*) ;; *) die "self-test: an answer without a blob sha was refused without saying so: $err" ;; esac
        # ... so the pin exists in one place: the build script and the manifest
        # say where the version came from, and record it where a job reads it.
        pin_profile main
        canned $'[toolchain]\nchannel = "1.99.0"\n' > "$tmp/pin.json"
        # ... and `image script` renders it, the lookup included.
        ( PROFILE_FILE=$tmp/repo.sh PATH="$stub2:$PATH" cmd_image_script ) > "$tmp/p"
        sh -n "$tmp/p" || die "self-test: a repo profile's build script does not parse under /bin/sh"
        head -1 "$tmp/p" | grep -q '^#!' || die "self-test: image script prints something before the script: $(head -1 "$tmp/p" | cut -c1-120)"
        grep -Fqx "printf '%s\\n' '1.99.0' > /etc/ci-jobvm/toolchain" "$tmp/p" || die "self-test: the build script does not record the toolchain in /etc/ci-jobvm/toolchain"
        grep -q "the repository's own pin: rust-toolchain.toml at main, blob 0123456789ab" "$tmp/p" || die "self-test: the build script does not say the version came from the repository"
        cmp -s <(sed -n "/^cat > \/usr\/local\/bin\/ci-jobvm-check-toolchain <<'CI_JOBVM_CHECK_TOOLCHAIN'$/,/^CI_JOBVM_CHECK_TOOLCHAIN$/p" "$tmp/p" | sed '1d;$d') "$HERE/ci-jobvm-check-toolchain.sh" \
            || die "self-test: the build script does not carry ci-jobvm-check-toolchain, whole"
        grep -qx 'chmod 755 /usr/local/bin/ci-jobvm-check-toolchain' "$tmp/p" || die "self-test: the build script does not make ci-jobvm-check-toolchain executable"
        echo "ci-jobvm: self-test: a repo profile's build script records /etc/ci-jobvm/toolchain and bakes in ci-jobvm-check-toolchain"
        ( PATH="$stub2:$PATH"; load_profile "$tmp/repo.sh"; resolve_rust_toolchain; guest_project_script 3128 >/dev/null; OUT_IMAGE=$STORE/golden-t.qcow2 BUILD_ID=build-t-1 image_manifest ) > "$tmp/m"
        grep -qx 'rust_toolchain=1.99.0' "$tmp/m" && grep -qx 'rust_toolchain_source=repo' "$tmp/m" && grep -qx "rust_toolchain_file_sha=$blob" "$tmp/m" \
            || die "self-test: the manifest does not record that the toolchain is the repository's pin, by the file's blob sha"
        grep -qx "golden_sha256=$(sha256sum "$STORE/golden-t.qcow2" | cut -d' ' -f1)" "$tmp/m" || die "self-test: the manifest no longer carries the image's own sha256"
        ( load_profile "$HERE/ci-jobvm-profiles/micronuts.sh"; resolve_rust_toolchain; guest_project_script 3128 >/dev/null; OUT_IMAGE=$STORE/golden-t.qcow2 BUILD_ID=build-t-1 image_manifest ) > "$tmp/m"
        { grep -qx 'rust_toolchain_source=core' "$tmp/m" && ! grep -q '^rust_toolchain_file_sha=' "$tmp/m"; } || die "self-test: the manifest does not say the toolchain is the core's"
        echo "ci-jobvm: self-test: the manifest says where the toolchain came from — repo, with the file's blob sha; or core"
        # The check script itself, both outcomes, against temporary files.
        check_toolchain() {
            # $1 = the image's record, $2 = what rustup answers, $3 = its exit status
            env CI_JOBVM_TOOLCHAIN_FILE="$1" PATH="$stub2:$PATH" RUSTUP_STUB_LINE="$2" RUSTUP_STUB_RC="${3:-0}" "$HERE/ci-jobvm-check-toolchain.sh" 2>&1
        }
        : > "$tmp/rustup.args"
        printf '1.99.0\n' > "$tmp/rec"
        line="ci-jobvm: this repository pins X; the image was built for 1.99.0 — rebuild the image before trusting this job"
        rc=0; out=$(check_toolchain "$tmp/rec" "1.99.0-x86_64-unknown-linux-gnu (overridden by '/w/repo/rust-toolchain.toml')") || rc=$?
        { [ "$rc" = 0 ] && [ "$out" = 'ci-jobvm: the active toolchain is 1.99.0 — the one this image was built for' ]; } || die "self-test: the toolchain check does not pass a repository that pins the image's version (rc=$rc: $out)"
        rc=0; out=$(check_toolchain "$tmp/rec" "1.98.0-x86_64-unknown-linux-gnu (overridden by '/w/repo/rust-toolchain.toml')") || rc=$?
        { [ "$rc" = 1 ] && [ "$out" = "${line/X/1.98.0}" ]; } || die "self-test: the toolchain check does not refuse a repository that pins another version (rc=$rc: $out)"
        rc=0; out=$(check_toolchain "$tmp/rec" "error: override toolchain '1.23.45-x86_64-unknown-linux-gnu' is not installed: the toolchain file at '/w/repo/rust-toolchain.toml' specifies an uninstalled toolchain" 1) || rc=$?
        { [ "$rc" = 1 ] && [ "$out" = "${line/X/1.23.45}" ]; } || die "self-test: the toolchain check does not refuse a pin the image does not have (rc=$rc: $out)"
        rc=0; out=$(check_toolchain "$tmp/rec" "1.98.0-x86_64-unknown-linux-gnu (default)") || rc=$?
        { [ "$rc" = 1 ] && [ "$out" = 'ci-jobvm: the active toolchain is 1.98.0, not the one the image was built for (1.99.0) — rebuild the image before trusting this job' ]; } || die "self-test: the toolchain check does not refuse a default toolchain other than the image's (rc=$rc: $out)"
        rc=0; out=$(check_toolchain "$tmp/no-such-record" "1.99.0-x86_64-unknown-linux-gnu (default)") || rc=$?
        { [ "$rc" = 1 ] && case "$out" in *'does not record the toolchain it was built with'*'rebuild the image before trusting this job'*) true;; *) false;; esac; } \
            || die "self-test: the toolchain check passes on an image that records no toolchain (rc=$rc: $out)"
        grep -qx 'RUSTUP_AUTO_INSTALL=0' "$tmp/rustup.env" || die "self-test: the toolchain check lets rustup install a missing toolchain (RUSTUP_AUTO_INSTALL is not 0)"
        grep -qx 'RUSTUP_DIST_SERVER=http://127.0.0.1:9/' "$tmp/rustup.env" || die "self-test: the toolchain check leaves rustup a real download host"
        ! grep -v '^show' "$tmp/rustup.args" | grep -q . || die "self-test: the toolchain check runs a rustup command other than show: $(grep -v '^show' "$tmp/rustup.args" | head -1)"
        echo "ci-jobvm: self-test: ci-jobvm-check-toolchain passes the image's own toolchain and refuses any other, a pin it lacks, and an image without a record — with rustup told to install nothing"
        # The verification script asks for all three — and parses under /bin/sh.
        guest_script_verify > "$tmp/v"
        sh -n "$tmp/v" || die "self-test: the verification script does not parse under /bin/sh"
        for key in toolchain-file check-equal check-missing; do
            grep -q "^echo \"CI_JOBVM_CHECK: $key " "$tmp/v" || die "self-test: the verification script does not report '$key'"
        done
        echo "ci-jobvm: self-test: the verification script reads /etc/ci-jobvm/toolchain and runs ci-jobvm-check-toolchain both ways"
        # What image verify makes of a verification boot: a log with every
        # check passes; one that lacks the record, or where the check script
        # did not do its two things, fails.
        cat > "$tmp/v.log" <<'VLOG'
CI_JOBVM_CHECK: listener 2.338.2 (rc=0)
CI_JOBVM_CHECK: rustc rustc 1.99.0 (0000000 2026-01-01)
CI_JOBVM_CHECK: toolchains 1.99.0-x86_64-unknown-linux-gnu (default)
CI_JOBVM_CHECK: targets thumbv7em-none-eabihf
CI_JOBVM_CHECK: components clippy-x86_64-unknown-linux-gnu rustfmt-x86_64-unknown-linux-gnu
CI_JOBVM_CHECK: tools
CI_JOBVM_CHECK: runner groups runner
CI_JOBVM_CHECK: sudo group 0
CI_JOBVM_CHECK: toolchain-file 1.99.0
CI_JOBVM_CHECK: check-equal rc=0 ci-jobvm: the active toolchain is 1.99.0 — the one this image was built for
CI_JOBVM_CHECK: check-missing rc=1 ci-jobvm: this repository pins 1.23.45; the image was built for 1.99.0 — rebuild the image before trusting this job
CI_JOBVM_CHECK: DONE
VLOG
        verify_verdict "$STORE/golden-core.manifest" "$tmp/v.log" >/dev/null || die "self-test: image verify refuses a log that has everything the manifest requires"
        v_fail() {
            # $1 = the check, $2 = what the verdict must say, $3 = what
            # replaces its line (none: the line is gone).
            local rc=0 out
            awk -v k="CI_JOBVM_CHECK: $1 " -v r="$3" 'index($0, k) == 1 { if (r != "none") print k r; next } { print }' "$tmp/v.log" > "$tmp/v.bad"
            out=$(verify_verdict "$STORE/golden-core.manifest" "$tmp/v.bad" 2>&1) || rc=$?
            { [ "$rc" = 1 ] && case "$out" in *"VERDICT: FAIL"*"$2"*) true;; *) false;; esac; } \
                || die "self-test: image verify did not refuse a log where '$1' is '$3' (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-200))"
        }
        v_fail toolchain-file '/etc/ci-jobvm/toolchain is' '1.98.0'
        v_fail toolchain-file '/etc/ci-jobvm/toolchain is' 'cat: /etc/ci-jobvm/toolchain: No such file or directory'
        v_fail toolchain-file '/etc/ci-jobvm/toolchain is' none
        v_fail check-equal 'where nothing is pinned' 'rc=1 ci-jobvm: the active toolchain is stable, not the one'
        v_fail check-missing 'under a pin this image cannot have' 'rc=0 ci-jobvm: the active toolchain is 1.23.45 — the one this image was built for'
        echo "ci-jobvm: self-test: image verify refuses an image whose toolchain record is not the manifest's, or whose check script does not pass and refuse as it should"
        # The opencode check of a verification boot: an agent-dev layer's log
        # with the pinned version, the recorded pair and a matching digest
        # passes; a moved version, a wrong record or a digest that no longer
        # matches fails.
        cat > "$tmp/v.oc" <<'VLOG'
CI_JOBVM_CHECK: listener 2.338.2 (rc=0)
CI_JOBVM_CHECK: rustc rustc 1.99.0 (0000000 2026-01-01)
CI_JOBVM_CHECK: toolchains 1.99.0-x86_64-unknown-linux-gnu (default)
CI_JOBVM_CHECK: targets thumbv7em-none-eabihf
CI_JOBVM_CHECK: components clippy-x86_64-unknown-linux-gnu rustfmt-x86_64-unknown-linux-gnu
CI_JOBVM_CHECK: tools
CI_JOBVM_CHECK: runner groups runner
CI_JOBVM_CHECK: sudo group 0
CI_JOBVM_CHECK: toolchain-file 1.99.0
CI_JOBVM_CHECK: check-equal rc=0 ci-jobvm: the active toolchain is 1.99.0 — the one this image was built for
CI_JOBVM_CHECK: check-missing rc=1 ci-jobvm: this repository pins 1.23.45; the image was built for 1.99.0 — rebuild the image before trusting this job
CI_JOBVM_CHECK: opencode opencode v2.6.7
CI_JOBVM_CHECK: opencode-file 2.6.7 e92f7128630d206bd32ae5a8e9adfed106b1c97082ffdc591e742ae6a396d34f
CI_JOBVM_CHECK: opencode-digest rc=0
CI_JOBVM_CHECK: DONE
VLOG
        printf 'profile=agent-dev\nlayer=project\nfeatures=opencode\nopencode_version=2.6.7\nopencode_sha256=e92f7128630d206bd32ae5a8e9adfed106b1c97082ffdc591e742ae6a396d34f\ncore_sha256=%s\n' "$(printf '%064d' 0)" > "$tmp/m.oc"
        verify_verdict "$tmp/m.oc" "$tmp/v.oc" >/dev/null || die "self-test: image verify refuses an agent-dev log that has everything the manifest requires"
        v_oc_fail() {
            local rc=0 out
            awk -v k="CI_JOBVM_CHECK: $1 " -v r="$3" 'index($0, k) == 1 { if (r != "none") print k r; next } { print }' "$tmp/v.oc" > "$tmp/v.oc.bad"
            out=$(verify_verdict "$tmp/m.oc" "$tmp/v.oc.bad" 2>&1) || rc=$?
            { [ "$rc" = 1 ] && case "$out" in *"VERDICT: FAIL"*"$2"*) true;; *) false;; esac; } \
                || die "self-test: image verify did not refuse an agent-dev log where '$1' is '$3' (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-200))"
        }
        v_oc_fail opencode 'want the pinned release' 'opencode v2.6.8'
        v_oc_fail opencode-file "/etc/ci-jobvm/opencode is" '2.6.7 0000000000000000000000000000000000000000000000000000000000000000'
        v_oc_fail opencode-digest 'does not digest to the recorded pin' 'rc=1'
        # The manifest carries what the build VM said the image contains — the
        # package list by file and sha256, the cargo tools by version, the
        # commit the crates cache was filled from — and is written whole or
        # not at all.
        commit=0123456789abcdef0123456789abcdef01234567
        pk_sha=$(sha256sum "$tmp/pk.want" | cut -d' ' -f1)
        core_fake "$tmp"
        qemu-img create -q -f qcow2 -b "$STORE/golden-core.qcow2" -F qcow2 "$STORE/golden-t.qcow2" 1M
        manifest_of() {
            # $1 = the package list's sha256, $2 = the cache commit (empty: none), $3 = the image (default: the stand-in store's layer).
            ( load_profile "$HERE/ci-jobvm-profiles/tollgate-s3-rs.sh"; resolve_rust_toolchain; guest_project_script 3128 >/dev/null
              OUT_IMAGE=${3:-$STORE/golden-t.qcow2} BUILD_ID=build-t-1 PACKAGES_SHA256=$1 CACHE_COMMIT=$2 write_manifest "$tmp/m" ) 2>/dev/null
        }
        printf 'profile=old\n' > "$tmp/m"; old_ino=$(stat -c %i "$tmp/m")
        manifest_of "$pk_sha" "$commit" || die "self-test: write_manifest fails for a finished build"
        # by one rename: a new file replaces the old — nobody reads half of either
        { [ -n "$old_ino" ] && [ "$(stat -c %i "$tmp/m")" != "$old_ino" ]; } \
            || die "self-test: write_manifest overwrites the manifest in place — a reader can see half of it"
        for kv in "packages_file=$STORE/golden-tollgate-s3-rs.packages" "packages_sha256=$pk_sha" "cargo_tools=cargo-deny@0.22.3 cargo-audit@0.23.0" "project_cache_commit=$commit"; do
            grep -qxF "$kv" "$tmp/m" || die "self-test: the manifest does not say '$kv'"
        done
        ! ls "$tmp"/m.tmp.* >/dev/null 2>&1 || die "self-test: write_manifest leaves a temporary file behind"
        ( load_profile "$HERE/ci-jobvm-profiles/core.sh"; resolve_rust_toolchain; guest_core_script 3128 >/dev/null
          OUT_IMAGE=$STORE/golden-core.qcow2 BUILD_ID=build-c-1 PACKAGES_SHA256=$pk_sha write_manifest "$tmp/m" ) 2>/dev/null \
            || die "self-test: write_manifest fails for a finished core build"
        for kv in "profile=core" "packages_file=$STORE/golden-core.packages" "packages_sha256=$pk_sha" "cargo_tools=" "project_cache_commit="; do
            grep -qxF "$kv" "$tmp/m" || die "self-test: the core's manifest does not say '$kv'"
        done
        manifest_of "$pk_sha" '' || die "self-test: write_manifest fails for a build with no cache commit"
        grep -qxF 'project_cache_commit=' "$tmp/m" || die "self-test: a build whose cache was not filled records a commit, or not the (empty) key"
        # ... or not at all: a value that cannot be read leaves the old manifest as it was.
        # a directory: its size reads, its sha256 does not — and a path that is not there
        for bad_image in "$STORE" "$STORE/no-such-image.qcow2"; do
            printf 'profile=old\n' > "$tmp/m"; old_ino=$(stat -c %i "$tmp/m")
            manifest_of "$pk_sha" '' "$bad_image" && die "self-test: a manifest was written although $bad_image could not be hashed"
            { [ "$(cat "$tmp/m")" = 'profile=old' ] && [ "$(stat -c %i "$tmp/m")" = "$old_ino" ]; } \
                || die "self-test: a manifest that could not be written whole touched the old one ($bad_image)"
        done
        ! ls "$tmp"/m.tmp.* >/dev/null 2>&1 || die "self-test: a failed write_manifest leaves a temporary file behind"
        echo "ci-jobvm: self-test: the manifest records the package list (file and sha256), the cargo tools by version and the cache commit — whole or not at all"
        # The cache commit, from the build log: the commit the clone resolved to; nothing when the cache was not filled.
        printf 'CI_JOBVM_IMAGE: crates cache for https://github.com/Amperstrand/x.git@main\r\n[   12.3] audit: type=1400\r\nCI_JOBVM_IMAGE: cache-commit %s\r\nCI_JOBVM_IMAGE: DONE\r\n' "$commit" > "$tmp/c.log"
        [ "$(cache_commit_from_log "$tmp/c.log")" = "$commit" ] || die "self-test: the commit the crates cache was filled from was not read from the build log"
        printf 'CI_JOBVM_IMAGE: note: the crates cache could not be filled (jobs will fetch crates themselves): fatal: unable to access\r\n' > "$tmp/c.log"
        [ -z "$(cache_commit_from_log "$tmp/c.log")" ] || die "self-test: a cache that was not filled is recorded as a commit"
        : > "$tmp/c.log"
        [ -z "$(cache_commit_from_log "$tmp/c.log")" ] || die "self-test: a build with no crates cache is recorded as one"
        printf 'CI_JOBVM_IMAGE: cache-commit main\r\n' > "$tmp/c.log"
        rc=0; out=$(cache_commit_from_log "$tmp/c.log" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && case "$out" in *'names no commit'*) true;; *) false;; esac; } || die "self-test: a cache-commit line that is not a commit was accepted (rc=$rc: $out)"
        echo "ci-jobvm: self-test: the cache commit is read from the build log — and only when the cache was filled"
        # The listener note is a core build's: a project layer's script never asks the listener.
        printf 'CI_JOBVM_IMAGE: apt: 4 packages beyond the core\r\nCI_JOBVM_IMAGE: DONE\r\n' > "$tmp/l.log"
        out=$(listener_note project "$tmp/l.log"); [ -z "$out" ] || die "self-test: a project build is noted for a listener check its script does not make: $out"
        out=$(listener_note core "$tmp/l.log"); case "$out" in *"note: the runner's listener did not answer in the build VM"*) true;; *) die "self-test: a core build whose listener did not answer is not noted (got: $out)";; esac
        printf 'CI_JOBVM_IMAGE: runner listener (build VM): rc=0, output: 2.338.2|\r\n' > "$tmp/l.log"
        out=$(listener_note core "$tmp/l.log"); [ -z "$out" ] || die "self-test: a core build whose listener answered is noted anyway: $out"
        body_of cmd_image_build | grep -F 'listener_note "$PROFILE_LAYER" "$bdir/serial.log"' >/dev/null || die "self-test: image build no longer asks the listener question by layer"
        echo "ci-jobvm: self-test: the listener note is a core build's — a project build has no listener line to be noted for"
    else
        echo "ci-jobvm: self-test: profile and layer checks skipped (qemu-img missing)"
    fi
    STORE=$store_real
    # A project allowlist may add to the default, never remove from it.
    [ -z "$(allowlist_missing_entries "$HERE/ci-jobvm-allow.list" "$HERE/ci-jobvm-allow.list")" ] \
        || die "self-test: the default allowlist is not contained in itself"
    grep -v 'github.com' "$HERE/ci-jobvm-allow.list" > "$tmp/narrow.list"
    [ -n "$(allowlist_missing_entries "$tmp/narrow.list" "$HERE/ci-jobvm-allow.list")" ] \
        || die "self-test: an allowlist that drops a default entry was accepted"
    echo "ci-jobvm: self-test: an allowlist override may add to the default, not remove from it"
    # The session label: what every VM of a run registers with, and what the
    # dispatch of the lane workflow must name to reach them.
    session_label_ok ci-0badf00d || die "self-test: a well-formed session label was refused"
    for sl in '' ci-ABC ci-123 x-12345678 'ci-12345678/../../etc' ci-1234567 ci-123456789 \
              ci-ABCDEF01 CI-12345678 ci-0badf00dg ci--badf00d 'ci-0badf00d ' ' ci-0badf00d'; do
        session_label_ok "$sl" && die "self-test: '$sl' was accepted as a session label"
    done
    ( export LC_ALL=C.UTF-8; session_label_ok 'ci-ä234567' ) && die "self-test: a non-ASCII character passed as a hex digit"
    echo "ci-jobvm: self-test: a session label is ci- and 8 lower-case hex digits, nothing else"
    for sl in 1 2 3 4 5 6 7 8; do
        ( SESSION_LABEL=; resolve_session_label; session_label_ok "$SESSION_LABEL" ) || die "self-test: a generated session label is not ci- and 8 lower-case hex digits"
    done
    [ "$(new_session_label)" != "$(new_session_label)" ] || die "self-test: the session label generator returns the same label every time"
    ( SESSION_LABEL=ci-ABC; resolve_session_label ) 2>/dev/null && die "self-test: a malformed session label was accepted"
    echo "ci-jobvm: self-test: a run gets a well-formed session label — given and checked, or generated"
    [ "$(announce_session_label ci-0badf00d)" = 'ci-jobvm: session label: ci-0badf00d — dispatch the lane workflow with input lane=ci-0badf00d' ] \
        || die "self-test: the session label line does not have the shape the runbook shows"
    jit_request_body ci-jobvm-t ci-0badf00d hw-x > "$tmp/jit.json"
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b == {"name": "ci-jobvm-t", "runner_group_id": 1, "work_folder": "_work", "labels": ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d", "hw-x"]}, b' "$tmp/jit.json" \
        || die "self-test: the request for a one-time configuration is not [self-hosted, Linux, X64, ci-jobvm, <session label>] plus the extras"
    ( jit_request_body ci-jobvm-t '' ) >/dev/null 2>&1 && die "self-test: a one-time configuration was requested with no session label"
    ( jit_request_body ci-jobvm-t ci-ABC ) >/dev/null 2>&1 && die "self-test: a one-time configuration was requested with a malformed session label"
    echo "ci-jobvm: self-test: a one-time configuration carries [self-hosted, Linux, X64, ci-jobvm, <session label>] — and is never requested without one"
    # mint_jit against a stand-in for gh: what it hands over, on stdin, and
    # in the environment of that one call.
    # (PATH names the stand-in first; the token is a dummy, so were the
    # stand-in not found the real gh could do nothing with it.)
    printf '#!/bin/sh\nprintf "%%s\\n" "$@" > "%s"\ncat > "%s"\nprintf "%%s\\n" "${GH_TOKEN-<unset>}" > "%s"\necho STUB\n' "$tmp/gh.args" "$tmp/gh.body" "$tmp/gh.token" > "$stub/gh"
    chmod +x "$stub/gh"
    rc=0; ( EXTRA_LABELS=(hw-x); PATH="$stub:$PATH" REG_TOKEN=self-test-no-token mint_jit Amperstrand/x ci-jobvm-t ci-0badf00d ) > "$tmp/mint.out" 2>"$tmp/mint.err" || rc=$?
    { [ "$rc" = 0 ] && [ "$(cat "$tmp/mint.out")" = STUB ]; } || die "self-test: mint_jit does not print the configuration it gets back (rc=$rc $(cat "$tmp/mint.err"))"
    [ "$(cat "$tmp/gh.token")" = self-test-no-token ] || die "self-test: the registration credential is not handed to gh in its environment"
    grep -qx 'repos/Amperstrand/x/actions/runners/generate-jitconfig' "$tmp/gh.args" && grep -qx -- '--input' "$tmp/gh.args" \
        && grep -qx 'Content-Type: application/json' "$tmp/gh.args" \
        || die "self-test: mint_jit no longer posts a JSON body to generate-jitconfig"
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b["name"] == "ci-jobvm-t" and b["labels"] == ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d", "hw-x"], b' "$tmp/gh.body" \
        || die "self-test: the body mint_jit sends does not carry every label"
    : > "$tmp/gh.body"
    ( EXTRA_LABELS=(); PATH="$stub:$PATH" GH_TOKEN='' REG_TOKEN='' mint_jit Amperstrand/x ci-jobvm-t ci-0badf00d ) >/dev/null
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b["labels"] == ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d"], b' "$tmp/gh.body" \
        || die "self-test: without extra labels the body is not exactly the five labels"
    [ -z "$(cat "$tmp/gh.token")" ] || die "self-test: without a registration credential gh is still handed one"
    # A standing label: the machine's own, right after the session label and
    # before the extras. Refused unless it is [a-z0-9][a-z0-9-]{1,39}; never a
    # session label's shape (that names one run), never one of the labels
    # every VM carries anyway.
    forty=$(printf 'a%.0s' $(seq 40)); fortyone="${forty}a"
    for bad in '' -hp HP hp_tg01 hp.tg01 'hp tg01' h ci-0badf00d ci-jobvm self-hosted linux x64 "$fortyone" 'hp-tg01-'"$forty"; do
        ( standing_label_ok "$bad" ) >/dev/null 2>&1 && die "self-test: accepted as a standing label: $(printf '%q' "$bad")"
    done
    for good in hp-tg01 hp-tg01-01 tg01 hp2 a1 a-1 0a "$forty"; do
        [ "$(standing_label_ok "$good")" = "$good" ] || die "self-test: refused as a standing label: $good"
    done
    ( standing_label_ok HP ) >"$tmp/standing.err" && die "self-test: an upper-case standing label was accepted"
    grep -q 'lower-case letter' "$tmp/standing.err" || die "self-test: a refused standing label does not say what a standing label is (got: $(cat "$tmp/standing.err"))"
    echo "ci-jobvm: self-test: a standing label is [a-z0-9][a-z0-9-]{1,39} — never a session label's shape, never one of the labels every VM carries"
    ( STANDING_LABEL=hp-tg01 jit_request_body ci-jobvm-t ci-0badf00d hw-x ) > "$tmp/jit.json"
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b["labels"] == ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d", "hp-tg01", "hw-x"], b' "$tmp/jit.json" \
        || die "self-test: a standing label does not sit right after the session label, before the extras"
    ( STANDING_LABEL=hp-tg01 jit_request_body ci-jobvm-t ci-0badf00d ) > "$tmp/jit.json"
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b["labels"] == ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d", "hp-tg01"], b' "$tmp/jit.json" \
        || die "self-test: the standing label is not carried when there are no extras"
    ( STANDING_LABEL=HP-TG01 jit_request_body ci-jobvm-t ci-0badf00d ) >/dev/null 2>&1 && die "self-test: a malformed standing label set behind the parser's back reached a registration"
    ( STANDING_LABEL=ci-0badf00d jit_request_body ci-jobvm-t ci-0badf00d ) >/dev/null 2>&1 && die "self-test: a standing label shaped like a session label reached a registration"
    ( STANDING_LABEL='' jit_request_body ci-jobvm-t ci-0badf00d ) > "$tmp/jit.json"
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b["labels"] == ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d"], b' "$tmp/jit.json" \
        || die "self-test: without a standing label the body is not exactly the five labels"
    : > "$tmp/gh.body"
    ( STANDING_LABEL=hp-tg01; EXTRA_LABELS=(); PATH="$stub:$PATH" GH_TOKEN='' REG_TOKEN='' mint_jit Amperstrand/x ci-jobvm-t ci-0badf00d ) >/dev/null
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b["labels"] == ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d", "hp-tg01"], b' "$tmp/gh.body" \
        || die "self-test: the body mint_jit sends does not carry the standing label after the session label"
    echo "ci-jobvm: self-test: a run with a standing label registers every VM as [self-hosted, Linux, X64, ci-jobvm, <session label>, <standing label>] — and nothing malformed or session-shaped reaches a registration"
    # A kind (2026-12-27): what a job asks for — a runner label this host
    # knows (tools/ci-jobvm-kinds.tsv), right after the session label; what
    # picks the image — the repository's own layer when it serves the kind,
    # else the kind's own image; never a machine.
    for bad in '' HP h-p 'rust_' ci-0badf00d "$(printf 'a%.0s' $(seq 41))" no-such-kind; do
        ( kind_ok "$bad" ) >/dev/null 2>&1 && die "self-test: accepted as a kind: $(printf '%q' "$bad")"
    done
    [ "$(kind_ok rust)" = rust ] && [ "$(kind_ok python)" = python ] && [ "$(kind_ok go)" = go ] || die "self-test: a known kind is refused"
    [ "$(kind_list | sort | tr '\n' ' ')" = "go python rust " ] || die "self-test: the kinds table does not read as go python rust (got: $(kind_list | tr '\n' ' '))"
    [ "$(kind_profile rust)" = core ] && [ "$(kind_profile python)" = ops ] && [ "$(kind_profile go)" = tollgate-module-basic-go ] || die "self-test: a kind does not name the profile whose image serves it"
    [ -z "$(kind_profile no-such-kind)" ] || die "self-test: an unknown kind names a profile"
    # The kinds an image serves: written by the build, else derived from what
    # it carries — its features, and python3 from a package list: the image's
    # own, else the core's. Hermetic: a store written for these checks, never
    # the host's. (Until 2026-12-27 these read the real store, and were green
    # only on a host whose core image had been built — on a fresh machine,
    # and in a container, "rust python" came out "rust".)
    store_before_kinds=$STORE; STORE=$tmp/kinds-store; rm -rf "$STORE"; mkdir -p "$STORE"
    kinds_of() { manifest_kinds "$1" | tr '\n' ' ' | sed -E 's/ +$//'; }
    printf 'profile=t\nlayer=project\nfeatures=rust cargo-tools\n' > "$tmp/m.kinds"
    [ "$(kinds_of "$tmp/m.kinds")" = "rust" ] || die "self-test: with no package list anywhere, an image's kinds are not its features' alone (got: $(kinds_of "$tmp/m.kinds"))"
    printf 'python3=3.13.1\n' > "$tmp/m.kinds.packages"
    [ "$(kinds_of "$tmp/m.kinds")" = "rust python" ] || die "self-test: a rust image's kinds are not derived as rust python from its own package list (got: $(kinds_of "$tmp/m.kinds"))"
    rm -f "$tmp/m.kinds.packages"
    printf 'python3=3.13.1\n' > "$STORE/golden-core.packages"
    printf 'profile=t\nlayer=project\nfeatures=go docker\n' > "$tmp/m.kinds"
    [ "$(kinds_of "$tmp/m.kinds")" = "go python" ] || die "self-test: a go image's kinds are not derived as go python from the core's package list (got: $(kinds_of "$tmp/m.kinds"))"
    printf 'profile=t\nlayer=project\nfeatures=go\nkinds=go special\n' > "$tmp/m.kinds"
    [ "$(manifest_kinds "$tmp/m.kinds")" = "go special" ] || die "self-test: the kinds a build wrote are not read as written"
    STORE=$store_before_kinds
    store_kinds=$STORE
    core_fake "$tmp"
    printf 'profile=x\nlayer=project\nfeatures=rust\nproject_repo=Amperstrand/x\n' > "$STORE/golden-x.manifest"
    qemu-img create -q -f qcow2 -b "$STORE/golden-core.qcow2" -F qcow2 "$STORE/golden-x.qcow2" 1M
    qemu-img create -q -f qcow2 "$STORE/golden-ops.qcow2" 1M; printf 'profile=ops\nlayer=project\nfeatures=rust\n' > "$STORE/golden-ops.manifest"
    [ "$(image_for_kind Amperstrand/x rust)" = "$STORE/golden-x.qcow2" ] || die "self-test: a repository's own layer that serves the kind is not the kind's image in that repository"
    [ "$(image_for_kind Amperstrand/y rust)" = "$STORE/golden-core.qcow2" ] || die "self-test: a repository without a layer does not get the kind's own image"
    [ "$(image_for_kind Amperstrand/x python)" = "$STORE/golden-ops.qcow2" ] || die "self-test: a kind the repository's layer does not serve falls back to the kind's own image (got: $(image_for_kind Amperstrand/x python))"
    ( image_for_kind Amperstrand/x go ) >/dev/null 2>&1 && die "self-test: a kind with no image to boot was accepted"
    err=$(image_for_kind Amperstrand/x go 2>&1) || true
    case "$err" in *'no image serves the kind go'*'image build --profile tools/ci-jobvm-profiles/tollgate-module-basic-go.sh'*) ;; *) die "self-test: a missing kind image is not said with what to build (got: $err)" ;; esac
    printf 'profile=z\nlayer=project\nfeatures=rust\nproject_repo=Amperstrand/x\n' > "$STORE/golden-z.manifest"
    qemu-img create -q -f qcow2 -b "$STORE/golden-core.qcow2" -F qcow2 "$STORE/golden-z.qcow2" 1M
    ( image_for_kind Amperstrand/x rust ) >/dev/null 2>&1 && die "self-test: two layers serving the kind were accepted without --image"
    STORE=$store_kinds
    echo "ci-jobvm: self-test: a kind is a known runner label; an image's kinds are read or derived; a repository's layer that serves the kind is its image there, else the kind's own; none to boot, or two, is refused"
    # the label set: [self-hosted, Linux, X64, ci-jobvm, <session>, <kind>, <standing>, extras]
    ( KIND=rust STANDING_LABEL=hp-tg01 jit_request_body ci-jobvm-t ci-0badf00d hw-x ) > "$tmp/jit.json"
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b["labels"] == ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d", "rust", "hp-tg01", "hw-x"], b' "$tmp/jit.json" \
        || die "self-test: the kind does not sit right after the session label, before the standing label and the extras"
    ( KIND=python jit_request_body ci-jobvm-t ci-0badf00d ) > "$tmp/jit.json"
    python3 -c 'import json,sys; b = json.load(open(sys.argv[1])); assert b["labels"] == ["self-hosted", "Linux", "X64", "ci-jobvm", "ci-0badf00d", "python"], b' "$tmp/jit.json" \
        || die "self-test: a kind alone is not carried after the session label"
    ( KIND=HP-TG01 jit_request_body ci-jobvm-t ci-0badf00d ) >/dev/null 2>&1 && die "self-test: a malformed kind set behind the parser's back reached a registration"
    ( KIND=no-such-kind jit_request_body ci-jobvm-t ci-0badf00d ) >/dev/null 2>&1 && die "self-test: an unknown kind set behind the parser's back reached a registration"
    echo "ci-jobvm: self-test: a run with a kind registers every VM as [self-hosted, Linux, X64, ci-jobvm, <session label>, <kind>] — before the standing label and the extras; nothing malformed or unknown reaches a registration"
    # ... and this shell's environment is left as it was: the credential is
    # given per call, never put into the environment of the shell itself.
    ( EXTRA_LABELS=(); before=${GH_TOKEN-<unset>}; REG_TOKEN=self-test-no-token
      PATH="$stub:$PATH" mint_jit Amperstrand/x ci-jobvm-t ci-0badf00d >/dev/null
      [ "${GH_TOKEN-<unset>}" = "$before" ] ) \
        || die "self-test: a gh call leaves GH_TOKEN in this shell's environment"
    echo "ci-jobvm: self-test: mint_jit sends that body to generate-jitconfig as JSON — five labels, extras after them; the credential goes to gh's own environment and stays out of the shell's"
    # ... and a refused request is a failure, never a value a VM could boot with.
    printf '#!/bin/sh\necho "gh: refused" >&2\nexit 1\n' > "$stub/gh"
    rc=0; out=$( EXTRA_LABELS=(); PATH="$stub:$PATH" mint_jit Amperstrand/x ci-jobvm-t ci-0badf00d 2>/dev/null ) || rc=$?
    { [ "$rc" != 0 ] && [ -z "$out" ]; } || die "self-test: a refused request for a one-time configuration looks like a success (rc=$rc)"
    echo "ci-jobvm: self-test: a refused request for a one-time configuration fails and prints nothing"
    # ... and when the call that mints a configuration fails, the factory
    # says what the call printed — its first line — never a guess about the
    # credential. The stand-in prints the refusal of this host's gh budget
    # guard (/usr/local/bin/gh), word for word, with its exit code 4.
    cat > "$stub/gh" <<'EOS'
#!/bin/sh
cat > /dev/null
printf '%s\n' \
    'gh-budget-guard: REFUSED for lane ci-jobvm-factory: 100 of 100 REST calls used in 10 min (frees in about 49 s).' \
    '  The GitHub budget belongs to the account and is shared by every lane on this host' \
    '  (5,000 REST and 5,000 GraphQL calls per hour). `gh api rate_limit` reads it for free.' \
    '  `gh run view` costs about 10 REST calls; `gh pr view <n> --json statusCheckRollup` is GraphQL.' >&2
exit 4
EOS
    chmod +x "$stub/gh"
    rc=0; jit=$( EXTRA_LABELS=(); PATH="$stub:$PATH" REG_TOKEN=self-test-no-token mint_jit Amperstrand/x ci-jobvm-t ci-0badf00d 2>"$tmp/mint.err" ) || rc=$?
    { [ "$rc" = 4 ] && [ -z "$jit" ] && [ "$(wc -l < "$tmp/mint.err")" = 4 ]; } \
        || die "self-test: a minting call the host's guard refused does not fail with its status and hand its words on (rc=$rc)"
    nrefuse='could not mint a one-time runner configuration for Amperstrand/x — the call to GitHub failed and said: gh-budget-guard: REFUSED for lane ci-jobvm-factory: 100 of 100 REST calls used in 10 min (frees in about 49 s).'
    [ "$(mint_failure_line Amperstrand/x "$tmp/mint.err")" = "$nrefuse" ] \
        || die "self-test: a minting call refused by the host's gh budget guard does not read as that refusal (got: $(mint_failure_line Amperstrand/x "$tmp/mint.err"))"
    case "$nrefuse" in *admin*) die "self-test: a refusal by the guard still reads as a missing admin token" ;; esac
    printf '%s\n' 'gh: HTTP 403: Resource not accessible by integration (https://docs.github.com/rest/actions/self-hosted-runners)' '{"message":"Resource not accessible by integration","documentation_url":"https://docs.github.com/rest"}' > "$tmp/mint.err"
    [ "$(mint_failure_line Amperstrand/x "$tmp/mint.err")" = 'could not mint a one-time runner configuration for Amperstrand/x — the call to GitHub failed and said: gh: HTTP 403: Resource not accessible by integration (https://docs.github.com/rest/actions/self-hosted-runners)' ] \
        || die "self-test: a minting call GitHub refused does not read as GitHub's own words"
    : > "$tmp/mint.err"
    case "$(mint_failure_line Amperstrand/x "$tmp/mint.err")" in *'the call to GitHub failed and said: it printed nothing'*'Administration write'*) ;; *) die "self-test: a minting call that printed nothing is not said to have printed nothing" ;; esac
    case "$(mint_failure_line Amperstrand/x "$tmp/mint.err.gone")" in *'the call to GitHub failed and said: it printed nothing'*) ;; *) die "self-test: a minting call whose words were not kept is not said to have printed nothing" ;; esac
    rm -f "$tmp/mint.err.gone"
    # the stand-in's words are the guard's: read from the guard itself, where it is installed
    if [ -r /usr/local/bin/gh ] && grep -q 'gh-budget-guard' /usr/local/bin/gh; then
        grep -qF 'gh-budget-guard: REFUSED for lane {lane}: {reason}.' /usr/local/bin/gh \
            || echo "ci-jobvm: self-test: note: the gh budget guard's first refusal line changed — the stand-in above no longer prints its words"
        grep -qF 'calls used in 10 min (frees in about {waits} s)"' /usr/local/bin/gh \
            || echo "ci-jobvm: self-test: note: the gh budget guard's ten-minute refusal reason changed — the stand-in above no longer prints its words"
    fi
    # ... which the factory reads before it deletes the directory that holds it
    nl_e=$(body_of cmd_run | grep -n '2>"\$dir/mint.err"' | cut -d: -f1) || true
    nl_f=$(body_of cmd_run | grep -n '^[[:space:]]*mint_said=\$(mint_failure_line ' | cut -d: -f1) || true
    nl_d=$(body_of cmd_run | grep -n '^[[:space:]]*teardown_vm "\$dir"; CUR_ID=$' | cut -d: -f1) || true
    { [ -n "$nl_e" ] && [ "$(body_of cmd_run | grep -c '2>"\$dir/mint.err"')" = 1 ] && [ "$(body_of cmd_run | grep -c 'mint_failure_line ')" = 1 ] \
        && [ -n "$nl_f" ] && [ -n "$nl_d" ] && [ "$nl_f" -lt "$nl_d" ] && [ "$(body_of cmd_run | grep -c 'needs a repository admin token')" = 0 ]; } \
        || die "self-test: the factory no longer keeps what the minting call printed and dies with its first line, read before the directory that holds it is deleted (lines: redirect $nl_e, read $nl_f, teardown $nl_d)"
    echo "ci-jobvm: self-test: a minting call that fails is quoted — the host's gh budget guard's refusal reads as that refusal; the factory keeps the call's words and dies with their first line"
    # The factory's gh calls carry a lane name of their own, for a host's gh
    # budget guard — in the call's environment, like the credential, and in
    # no other process's.
    printf '#!/bin/sh\nprintf "%%s\\n" "${GH_GUARD_LANE-<unset>}" "${GH_TOKEN-<unset>}" > "%s"\necho STUB-LANE\n' "$tmp/gh.lane" > "$stub/gh"
    chmod +x "$stub/gh"
    ( export GH_GUARD_LANE=an-operator-terminal
      PATH=$stub:$PATH
      reg_gh api x >/dev/null
      [ "$(cat "$tmp/gh.lane")" = $'ci-jobvm-factory\n<unset>' ] || exit 1
      [ "$GH_GUARD_LANE" = an-operator-terminal ] || exit 2
      REG_TOKEN=self-test-no-token reg_gh api x >/dev/null
      [ "$(cat "$tmp/gh.lane")" = $'ci-jobvm-factory\nself-test-no-token' ] || exit 3
      CI_JOBVM_GUARD_LANE=another-lane reg_gh api x >/dev/null
      [ "$(cat "$tmp/gh.lane")" = $'another-lane\n<unset>' ] || exit 4 ) \
        || die "self-test: a gh call of this tool does not carry the factory's own lane name (CI_JOBVM_GUARD_LANE, else ci-jobvm-factory) in its environment alone — got: $(paste -sd' ' "$tmp/gh.lane")"
    out=$(env CI_JOBVM_GH_TOKEN=lane-placeholder GH_GUARD_LANE=an-operator-terminal CI_JOBVM_GUARD_LANE=factory-named PATH="$stub:$PATH" "$0" status --repo Amperstrand/x 2>/dev/null)
    { case "$out" in *STUB-LANE*) true;; *) false;; esac && [ "$(cat "$tmp/gh.lane")" = $'factory-named\nlane-placeholder' ]; } \
        || die "self-test: a command of this tool (status, through its namespace) does not hand gh the factory's lane and the credential, in the call's environment (got: $(paste -sd' ' "$tmp/gh.lane"))"
    # ... and no function calls gh any other way
    for fn in $(grep -oE '^[A-Za-z_][A-Za-z_0-9]*\(\) \{' "$0" | sed 's/().*//'); do
        case "$fn" in reg_gh|cmd_self_test) continue ;; esac
        bad=$(body_of "$fn" | grep -nE '(^|[|&;(`$ =])gh (api|auth|run|workflow|pr|repo|search|release|issue|label|secret|variable|codespace)' | grep -vE '^[0-9]+:[[:space:]]*#') || true
        [ -z "$bad" ] || die "self-test: $fn calls gh itself, not through reg_gh — without the credential's discipline and the factory's lane name: $bad"
    done
    echo "ci-jobvm: self-test: every gh call of this tool goes through reg_gh and carries the factory's own lane name there — CI_JOBVM_GUARD_LANE, else ci-jobvm-factory — never into another process's environment"
    # The factory's line for a job that ran: the job's result as the guest
    # reported it, the runner's exit code, each with its own end — never
    # run together (2026-12-07: "Failedrunner exited rc=0").
    printf '%s\n' 'ci-jobvm login: 2026-12-07 13:40:00Z: Running job: deny' '2026-12-07 13:40:31Z: Job deny completed with result: Failed' 'CI_JOBVM: runner exited rc=0 at guest uptime 50.50 s' | tr '\n' '\r' > "$tmp/serial.job"
    out=$(job_done_line "$tmp/serial.job" 1 5 64 'runner logs kept: x')
    [ "$out" = 'job 1/5 done: Job deny completed with result: Failed; runner exited rc=0; VM wall 64 s; layer deleted; runner logs kept: x' ] \
        || die "self-test: the job line runs the job's result and the runner's exit code together, or loses one (got: $out)"
    printf 'Running job: fmt\r\nJob fmt completed with result: Succeeded\r\n' > "$tmp/serial.job"
    [ "$(job_done_line "$tmp/serial.job" 2 5 42 'runner logs: none')" = 'job 2/5 done: Job fmt completed with result: Succeeded; VM wall 42 s; layer deleted; runner logs: none' ] \
        || die "self-test: the job line of a VM whose runner has not reported its exit is not made of what was reported"
    [ "$(job_done_line "$tmp/serial.gone" 3 5 30 'runner logs: none')" = 'job 3/5 done: VM wall 30 s; layer deleted; runner logs: none' ] \
        || die "self-test: the job line of a VM that reported neither does not start clean"
    { [ "$(body_of cmd_run | grep -c 'job_done_line ')" = 1 ] && [ "$(body_of cmd_run | grep -c 'completed with result')" = 0 ]; } \
        || die "self-test: the factory's job line is no longer made by job_done_line"
    echo "ci-jobvm: self-test: the factory's line for a job that ran keeps the job's result and the runner's exit code apart — each with its own end, each optional"

    # The registration credential never enters the environment of a process
    # other than the gh call that needs it (2026-12-06: it was put into this
    # shell's environment, and so into the proxy, QEMU and every nc QEMU
    # spawns for guestfwd — all running as the VM user).
    # 1. Nothing in this tool puts GH_TOKEN into an environment.
    if grep -nE '(^|[;&|[:space:]])(export|declare[[:space:]]+-[A-Za-z]*x|local[[:space:]]+-[A-Za-z]*x)[[:space:]]+(-[A-Za-z]+[[:space:]]+)*[^#]*GH_TOKEN|GH_TOKEN=[^;&|]*;[[:space:]]*export|(^|[[:space:]])set[[:space:]]+-[A-Za-z]*a([[:space:]]|$)|al[l]export' "$0"; then
        die "self-test: a line of this tool puts GH_TOKEN into the environment of its children"
    fi
    grep -q 'VM_LAUNCH=(env -i "PATH=\$VM_PATH" setpriv --reuid=' "$0" || die "self-test: the launch chains no longer start with env -i"
    echo "ci-jobvm: self-test: no line of this tool puts GH_TOKEN into an environment; the launch chains start with env -i"
    # 2. The commands themselves: status and clean hand the credential to gh
    #    and to nothing else — as a variable, a file, or across the re-exec
    #    on a file descriptor — and a refused one is fatal, never a fall back.
    printf '#!/bin/sh\nprintf "%%s\\n" "${GH_TOKEN-<unset>}" > "%s"\nprintf "%%s\\n" "${CI_JOBVM_GH_TOKEN-<unset>}" > "%s"\n[ "$1" != auth ] || exit "${GH_STUB_AUTH:-0}"\necho STUB-LIST\n' "$tmp/gh.token" "$tmp/gh.inherited" > "$stub/gh"
    chmod +x "$stub/gh"
    printf 'file-placeholder\n' > "$tmp/token.file"
    chmod 600 "$tmp/token.file"
    out=$(env CI_JOBVM_GH_TOKEN=dedicated-placeholder PATH="$stub:$PATH" "$0" status --repo Amperstrand/x 2>/dev/null)
    case "$out" in *STUB-LIST*) true;; *) out=;; esac
    { [ -n "$out" ] && [ "$(cat "$tmp/gh.token")" = dedicated-placeholder ] && [ "$(cat "$tmp/gh.inherited")" = "<unset>" ]; } \
        || die "self-test: status does not hand a registration credential given as a variable to gh, and to gh alone"
    out=$(env "CI_JOBVM_GH_TOKEN_FILE=$tmp/token.file" PATH="$stub:$PATH" "$0" status --repo Amperstrand/x 2>/dev/null)
    case "$out" in *STUB-LIST*) true;; *) out=;; esac
    { [ -n "$out" ] && [ "$(cat "$tmp/gh.token")" = file-placeholder ]; } \
        || die "self-test: status does not hand a registration credential given as a file to gh"
    out=$(env -u GH_TOKEN -u CI_JOBVM_GH_TOKEN PATH="$stub:$PATH" "$0" status --repo Amperstrand/x 2>/dev/null)
    case "$out" in *STUB-LIST*) true;; *) out=;; esac
    t=$(cat "$tmp/gh.token")
    { [ -n "$out" ] && { [ -z "$t" ] || [ "$t" = "<unset>" ]; }; } \
        || die "self-test: without a registration credential status hands gh one"
    mkdir -p "$tmp/ram"
    if [ "$(vm_count)" = 0 ]; then
        env -u GH_TOKEN -u CI_JOBVM_GH_TOKEN "CI_JOBVM_RAM=$tmp/ram" CI_JOBVM_GH_TOKEN=clean-placeholder PATH="$stub:$PATH" "$0" clean --repo Amperstrand/x >/dev/null 2>&1
        { [ "$(cat "$tmp/gh.token")" = clean-placeholder ] && [ "$(cat "$tmp/gh.inherited")" = "<unset>" ]; } \
            || die "self-test: clean does not hand the registration credential to gh, and to gh alone"
    else
        echo "ci-jobvm: self-test: clean's credential check skipped (a job VM is running)"
    fi
    out=$(env CI_JOBVM_TOKEN_FD=1 PATH="$stub:$PATH" "$0" status --repo Amperstrand/x 3<<<fd-placeholder 2>/dev/null)
    case "$out" in *STUB-LIST*) true;; *) out=;; esac
    { [ -n "$out" ] && [ "$(cat "$tmp/gh.token")" = fd-placeholder ]; } \
        || die "self-test: the registration credential does not arrive from the file descriptor it crosses the namespace on"
    rc=0; out=$(env CI_JOBVM_TOKEN_FD=1 PATH="$stub:$PATH" "$0" status --repo Amperstrand/x 3<<<'' 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 3 ] && case "$out" in *"did not survive"*) true;; *) false;; esac; } \
        || die "self-test: a credential lost across the namespace is not refused (rc=$rc)"
    rc=0; out=$(env GH_STUB_AUTH=1 CI_JOBVM_GH_TOKEN=refused-placeholder PATH="$stub:$PATH" "$0" status --repo Amperstrand/x 2>/dev/null) || rc=$?
    { [ "$rc" = 3 ] && [ -z "$out" ]; } || die "self-test: a refused registration credential falls back to the broader login (rc=$rc)"
    echo "ci-jobvm: self-test: status and clean hand the credential to gh alone — as a variable, a file, a file descriptor; a refused one is fatal"
    # ... and what status says about runner-log archives on disk: one kept
    # (root's, mode 600), one a VM never finished with (the VM user's).
    mkdir -p "$tmp/dstore/logs"
    cp "$dg/good.tgz" "$tmp/dstore/logs/ci-jobvm-20260101T000000Z-1-diag.tgz"
    cp "$dg/good.tgz" "$tmp/dstore/logs/ci-jobvm-20260101T000001Z-2-diag.tgz"
    chmod 600 "$tmp/dstore/logs/ci-jobvm-20260101T000000Z-1-diag.tgz"
    [ "$(id -u)" != 0 ] || chown root:root "$tmp/dstore/logs/ci-jobvm-20260101T000000Z-1-diag.tgz"
    out=$(env CI_JOBVM_STORE=$tmp/dstore "CI_JOBVM_RAM=$tmp/ram" PATH="$stub:$PATH" "$0" status --repo Amperstrand/x 2>/dev/null)
    ok=''
    if [ "$(id -u)" = 0 ]; then
        case "$out" in *"runner logs kept in $tmp/dstore/logs (checked, root's, mode 600): 1 — newest ci-jobvm-20260101T000000Z-1-diag.tgz"*"unchecked (a VM still writing, or a factory that died): 1"*) ok=1 ;; esac
    else
        # not root: the kept file could not be made root's here
        case "$out" in *"runner logs kept in $tmp/dstore/logs (checked, root's, mode 600): 0; unchecked (a VM still writing, or a factory that died): 2"*) ok=1 ;; esac
    fi
    [ -n "$ok" ] || die "self-test: status does not say which runner-log archives are kept (got: $(printf '%s\n' "$out" | grep 'runner logs' | tail -1 | cut -c1-300))"
    # 3. The launch chains. Stubs take the place of setpriv, the proxy,
    #    qemu-img and QEMU; the shell that runs the chains is given
    #    credentials, and what the stubs found in their environment is read
    #    back.
    chain_check() {
        # --self-test only. $1 = where the stubs write. The stubs must be
        # what the chains find: with the real setpriv they would start the
        # real proxy and QEMU.
        local p q i
        case "$VM_PATH" in "$stub":*) true;; *) die "self-test: the stubs are not first on the chains' PATH";; esac
        [ -x "$stub/setpriv" ] && [ -x "$stub/python3" ] && [ -x "$stub/qemu-system-x86_64" ] || die "self-test: a stub is missing"
        # a VM that is not a job VM (a build, the dry run, a verification
        # boot): no runner logs, so no file for them and no serial port
        start_vm "$1/build" 3128; q=$QEMU_PID
        sleep 0.3
        kill "$q" 2>/dev/null
        wait "$q" 2>/dev/null || true
        mv "$1/qemu.args" "$1/qemu.args.plain"
        mv "$1/qemu.env" "$1/qemu.env.plain"
        start_proxy 3128 "$1/egress.log"; p=$PROXY_PID
        start_vm "$1/job" 3128 "$1/job-diag.tgz"; q=$QEMU_PID
        sleep 0.3
        mv "$1/qemu.args" "$1/qemu.args.job"
        mv "$1/qemu.env" "$1/qemu.env.job"
        start_vm "$1/term" 3128 "" tty; t=$QEMU_PID
        sleep 0.3
        mv "$1/qemu.args" "$1/qemu.args.term"
        mv "$1/qemu.env" "$1/qemu.env.term"
        start_vm "$1/imp" 3128 "" "" import; i=$QEMU_PID      # a local-mode VM with imports
        sleep 0.3
        kill "$q" "$p" "$t" "$i" 2>/dev/null
        wait "$q" "$p" "$t" "$i" 2>/dev/null || true      # they were killed: 143 is the status of a stub well stopped
        mv "$1/qemu.args" "$1/qemu.args.imp"
        mv "$1/qemu.env" "$1/qemu.env.imp"
    }
    mkdir -p "$tmp/chain/job" "$tmp/chain/build" "$tmp/chain/term" "$tmp/chain/imp"
    for c in setpriv python3 qemu-img qemu-system-x86_64; do
        case "$c" in
            setpriv) body='while [ $# -gt 0 ]; do case "$1" in -*) shift;; *) break;; esac; done; exec "$@"';;
            python3) body='env > "'"$tmp"'/chain/python3.env"; printf "%s\\n" "$@" > "'"$tmp"'/chain/python3.args"; exec sleep 1000';;
            qemu-img) body='env > "'"$tmp"'/chain/qemu-img.env"; : > disk.qcow2';;
            *) body='env > "'"$tmp"'/chain/qemu.env"; printf "%s\\n" "$@" > "'"$tmp"'/chain/qemu.args"; exec sleep 1000';;
        esac
        printf '#!/bin/sh\n%s\n' "$body" > "$stub/$c"
        chmod +x "$stub/$c"
    done
    # (PATH: chown is a stub for the chains — start_vm gives the runner-log file to the VM user, root's to do)
    # (the job VM's arguments are kept apart: the shell's VM starts after it)
    PATH="$stub:$PATH" LIB=$HERE VM_PATH="$stub:$VM_PATH" GH_TOKEN=wide-login-placeholder CI_JOBVM_GH_TOKEN=dedicated-placeholder chain_check "$tmp/chain"
    mv -f "$tmp/chain/qemu.args.job" "$tmp/chain/qemu.args"
    mv -f "$tmp/chain/qemu.env.job" "$tmp/chain/qemu.env"
    names() { cut -d= -f1 "$1" | sort | tr '\n' ' '; }
    for stage in python3 qemu-img qemu; do
        [ -s "$tmp/chain/$stage.env" ] || die "self-test: the launch chain did not reach $stage with its stubs"
        if grep -qE '^(GH_TOKEN|CI_JOBVM_GH_TOKEN)=|wide-login-placeholder|dedicated-placeholder' "$tmp/chain/$stage.env"; then
            die "self-test: a credential is in the environment of $stage ($(names "$tmp/chain/$stage.env"))"
        fi
    done
    case " $(names "$tmp/chain/python3.env") " in *" PATH "*) true;; *) die "self-test: the proxy is started without a PATH";; esac
    extra=$(names "$tmp/chain/python3.env" | tr ' ' '\n' | awk '$0 != "" && $0 != "PATH" && $0 != "PWD"' | tr '\n' ' ')
    [ -z "$extra" ] || die "self-test: the proxy inherits more than a PATH: $extra"
    for v in IMAGE DISK_GB SMP MEM nic diag diag_name tail werr disk imp imp_name PATH; do
        grep -q "^$v=" "$tmp/chain/qemu.env" || die "self-test: QEMU is not handed $v explicitly"
    done
    grep -qx "disk=disk.qcow2" "$tmp/chain/qemu.env" || die "self-test: a VM without a scratch is not told its layer is disk.qcow2 in its directory"
    grep -qx "diag=$tmp/chain/job-diag.tgz" "$tmp/chain/qemu.env" || die "self-test: a job VM's QEMU is not told which file on disk its runner logs go to"
    grep -qx "diag_name=$DIAG_PORT" "$tmp/chain/qemu.env" || die "self-test: a job VM's QEMU is not told the name of its runner-log port"
    extra=$(names "$tmp/chain/qemu.env" | tr ' ' '\n' | awk '$0 != "" && $0 !~ /^(PATH|PWD|IMAGE|DISK_GB|SMP|MEM|nic|diag|diag_name|tail|werr|disk|imp|imp_name)$/' | tr '\n' ' ')
    [ -z "$extra" ] || die "self-test: QEMU inherits more than what is passed to it: $extra"
    # A job VM's QEMU: a second serial port, whose chardev is the file on disk,
    # by the name the guest addresses it by. A VM that is not a job VM: none.
    want=$'-device\nvirtio-serial-pci\n-chardev\nfile,id=diag,path='"$tmp/chain/job-diag.tgz"$'\n-device\nvirtserialport,chardev=diag,name='"$DIAG_PORT"
    got=$(grep -B6 -x -- '-sandbox' "$tmp/chain/qemu.args" | grep -v -x -- '-sandbox' | sed -n '1,6p')
    [ "$got" = "$want" ] || die "self-test: a job VM is not given the serial device, the chardev to the file on disk and the port named $DIAG_PORT (got: $(printf '%s' "$got" | tr '\n' ' ' | cut -c1-300))"
    [ "$(stat -c %a "$tmp/chain/job-diag.tgz")" = 600 ] || die "self-test: the file a job VM writes its runner logs to is not mode 600 while the VM runs"
    ! grep -qE 'virtio-serial|virtserialport|diag' "$tmp/chain/qemu.args.plain" || die "self-test: a VM that is not a job VM is given the port for runner logs"
    [ "$(tail -4 "$tmp/chain/qemu.args" | tr '\n' ' ')" = '-serial file:serial.log -monitor unix:monitor.sock,server,nowait ' ] \
        || die "self-test: a VM that is not a shell's does not write its console to serial.log and take its monitor on a socket (got: $(tail -4 "$tmp/chain/qemu.args" | tr '\n' ' '))"
    [ "$(tail -4 "$tmp/chain/qemu.args.term" | tr '\n' ' ')" = "-serial mon:stdio -serial file:$tmp/chain/term/shell-status.log " ] \
        || die "self-test: a shell's VM does not put the console on the terminal with the monitor multiplexed on it, nor its shell's end on a second serial line (got: $(tail -4 "$tmp/chain/qemu.args.term" | tr '\n' ' '))"
    ! grep -qE 'monitor|serial[.]log|virtio-serial|diag' "$tmp/chain/qemu.args.term" || die "self-test: a shell's VM is given a monitor socket, a console file or a runner-log port"
    grep -qx "tail=-serial mon:stdio -serial file:$tmp/chain/term/shell-status.log" "$tmp/chain/qemu.env.term" || die "self-test: a shell's VM is not handed its console spec explicitly"
    grep -qx "tail=-serial file:serial.log -monitor unix:monitor.sock,server,nowait" "$tmp/chain/qemu.env.plain" \
        || die "self-test: a VM that is not a shell's is not handed its console spec and monitor socket explicitly"
    # A VM on the bounded mount reports write errors to the guest (werror=report):
    # QEMU's default would PAUSE it once the host disk is full — a job hung
    # until the watchdog. On a disk-backed layer (a build, local mode) nothing changes.
    grep -qx 'file=disk.qcow2,if=virtio,format=qcow2,discard=unmap' "$tmp/chain/qemu.args" \
        || die "self-test: a VM on a disk-backed layer no longer takes the drive as it did"
    ( PATH="$stub:$PATH" LIB=$HERE VM_PATH="$stub:$VM_PATH" RAM_MOUNT=$tmp/chain/bounded start_vm "$tmp/chain/job" 3128 )
    sleep 0.3
    grep -qx 'file=disk.qcow2,if=virtio,format=qcow2,discard=unmap,werror=report' "$tmp/chain/qemu.args" \
        || die "self-test: a VM on the bounded mount does not report write errors to the guest (got: $(grep '^file=disk' "$tmp/chain/qemu.args"))"
    grep -qx "werr=,werror=report" "$tmp/chain/qemu.env" || die "self-test: QEMU is not handed its write-error action explicitly"
    q2=$(cat "$tmp/chain/job/qemu.pid" 2>/dev/null)
    [ -n "$q2" ] && kill "$q2" 2>/dev/null
    [ -n "$q2" ] && wait "$q2" 2>/dev/null || true
    # A VM whose layer is on the run's scratch (--scratch-dir): the drive is
    # the layer in a directory of the VM's own on the scratch — seed and logs
    # stay in the job directory — and write errors are reported as on a RAM
    # mount (the scratch is capped).
    rm -f "$tmp/chain/qemu.args" "$tmp/chain/qemu.env"
    ( PATH="$stub:$PATH" LIB=$HERE VM_PATH="$stub:$VM_PATH" SCRATCH_MOUNT=$tmp/chain/scratch SCRATCH_GB=1 start_vm "$tmp/chain/job" 3128 )
    sleep 0.3
    grep -qx "file=$tmp/chain/scratch/job/disk.qcow2,if=virtio,format=qcow2,discard=unmap,werror=report" "$tmp/chain/qemu.args" \
        || die "self-test: a VM on the scratch does not take its layer from its own directory there (got: $(grep '^file=' "$tmp/chain/qemu.args"))"
    grep -qx "disk=$tmp/chain/scratch/job/disk.qcow2" "$tmp/chain/qemu.env" || die "self-test: the layer's path on the scratch is not handed to the launch chain explicitly"
    [ "$(SCRATCH_MOUNT=$tmp/chain/scratch layer_disk_path "$tmp/chain/job")" = "$tmp/chain/scratch/job/disk.qcow2" ] || die "self-test: layer_disk_path does not name the layer on the scratch"
    [ "$(layer_disk_path "$tmp/chain/job")" = "$tmp/chain/job/disk.qcow2" ] || die "self-test: layer_disk_path names a path on a scratch the run has not"
    [ "$(SCRATCH_MOUNT='' RAM_PEAK_MB=11 SCRATCH_PEAK_MB=99 layer_peak_mb)" = 11 ] && [ "$(SCRATCH_MOUNT=x SCRATCH_GB=1 RAM_PEAK_MB=11 SCRATCH_PEAK_MB=99 layer_peak_mb)" = 99 ] \
        || die "self-test: layer_peak_mb does not read the place the layer is on"
    [ "$(SCRATCH_MOUNT='' RAM_LIMIT_MB=4096 layer_limit_mb)" = 4096 ] && [ "$(SCRATCH_MOUNT=x SCRATCH_GB=3 layer_limit_mb)" = 3072 ] || die "self-test: layer_limit_mb does not name the cap of the place the layer is on"
    grep -qx 'file:serial.log' "$tmp/chain/qemu.args" && grep -qx 'file=seed.iso,if=virtio,media=cdrom,format=raw,readonly=on' "$tmp/chain/qemu.args" \
        || die "self-test: with a scratch the seed or the console left the job directory"
    q3=$(cat "$tmp/chain/job/qemu.pid" 2>/dev/null)
    [ -n "$q3" ] && kill "$q3" 2>/dev/null
    [ -n "$q3" ] && wait "$q3" 2>/dev/null || true
    echo "ci-jobvm: self-test: a VM on the scratch takes its layer from its own directory there, write errors reported; seed and console stay in the job directory"
    echo "ci-jobvm: self-test: a shell's VM has its console on the terminal (-serial mon:stdio) and a second serial line for its shell's end, nothing else; every other VM keeps serial.log and a monitor socket"
    echo "ci-jobvm: self-test: a job VM's QEMU has a second serial port writing to the file on disk, by name ($DIAG_PORT); a VM that is not a job VM has none"
    echo "ci-jobvm: self-test: the launch chains pass an explicit environment and no credential — the proxy [$(names "$tmp/chain/python3.env")], QEMU [$(names "$tmp/chain/qemu.env")]"
    # A local-mode VM with imports: a virtio-serial port of its own — on a
    # socket in its directory, by the name the guest looks for — and a second
    # serial line to a file, for the guest to say it reads the port. A VM
    # without imports: no such port.
    args1=$(tr '\n' ' ' < "$tmp/chain/qemu.args.imp")
    case " $args1 " in *" -device virtio-serial-pci -chardev socket,id=imp,path=import.sock,server=on,wait=off -device virtserialport,chardev=imp,name=$IMPORT_PORT "*) ;; \
        *) die "self-test: a VM with imports is not given a port of its own, on a socket in its directory, by the name the guest looks for (got: $(printf '%s' "$args1" | cut -c1-300))" ;; esac
    [ "$(tail -6 "$tmp/chain/qemu.args.imp" | tr '\n' ' ')" = '-serial file:serial.log -serial file:shell-status.log -monitor unix:monitor.sock,server,nowait ' ] \
        || die "self-test: a VM with imports does not keep its console to a file, nor tell the guest's import line on a second serial line (got: $(tail -4 "$tmp/chain/qemu.args.imp" | tr '\n' ' '))"
    grep -qx "tail=-serial file:serial.log -serial file:shell-status.log -monitor unix:monitor.sock,server,nowait" "$tmp/chain/qemu.env.imp" \
        || die "self-test: a VM with imports is not handed its console spec explicitly"
    grep -qx "imp=$IMPORT_PORT" "$tmp/chain/qemu.env.imp" && grep -qx "imp_name=$IMPORT_PORT" "$tmp/chain/qemu.env.imp" \
        || die "self-test: a VM with imports is not told its port, and the port's name, explicitly"
    grep -qx 'imp=' "$tmp/chain/qemu.env.plain" && grep -qx "imp_name=$IMPORT_PORT" "$tmp/chain/qemu.env.plain" \
        || die "self-test: a VM without imports is not handed an empty port, and the port's name, explicitly"
    ! grep -qE 'virtio-serial|virtserialport|import[.]sock' "$tmp/chain/qemu.args.plain" || die "self-test: a VM without imports is given the import port"
    echo "ci-jobvm: self-test: a VM with imports has a virtio-serial port of its own, on a socket in its directory, and a second serial line to a file; a VM without imports has neither"
    # The proxy enforces the list in force: the installed default, or — when
    # a run made one — that run's copy with its additions. (Found 2026-12-27:
    # the proxy was handed the default whatever the run had prepared, and a
    # run's additions never reached a VM.) Run here as the tool runs it,
    # behind the stand-ins, with LIB on a directory of this test's own.
    proxy_list() { sed -n '/^--allow$/{n;p;}' "$tmp/chain/python3.args"; }
    [ "$(proxy_list)" = "$HERE/ci-jobvm-allow.list" ] \
        || die "self-test: without a run's list the proxy is not handed the installed default (got: $(proxy_list))"
    mkdir -p "$tmp/lib" "$tmp/lists"
    cp "$HERE/ci-jobvm-egress.py" "$HERE/ci-jobvm-allow.list" "$tmp/lib/"
    { cat "$HERE/ci-jobvm-allow.list"; printf '%s\n' 'self-test-added.example'; } > "$tmp/lists/added.list"
    printf '%s\n' 'self-test-only.example' > "$tmp/lists/short.list"
    rc=0; out=$( LIB=$tmp/lib CI_JOBVM_ALLOWLIST=$tmp/lists/added.list prepare_allowlist 2>&1 ) || rc=$?
    { [ "$rc" = 0 ] && printf '%s\n' "$out" | grep -qF "egress allowlist for this factory run: $tmp/lists/added.list — " \
        && printf '%s\n' "$out" | grep -q '; added: self-test-added.example *$'; } \
        || die "self-test: a list that adds to the default is not prepared, saying what it added (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-200))"
    grep -qx 'self-test-added.example' "$tmp/lib/ci-jobvm-allow.list.run" || die "self-test: the run's list does not hold the run's addition"
    { cat "$HERE/ci-jobvm-allow.list"; printf '%s\n' 'self-test-added.example'; } | cmp -s - "$tmp/lib/ci-jobvm-allow.list.run" || die "self-test: the run's list is not the given one, as it was"
    [ "$(stat -c %a "$tmp/lib/ci-jobvm-allow.list.run")" = 644 ] || die "self-test: the run's list is not one the unprivileged proxy can read (mode $(stat -c %a "$tmp/lib/ci-jobvm-allow.list.run"))"
    ! grep -qx 'self-test-added.example' "$tmp/lib/ci-jobvm-allow.list" || die "self-test: the run's addition went into the installed default"
    ( PATH="$stub:$PATH" LIB=$tmp/lib VM_PATH="$stub:$VM_PATH" ALLOWLIST=$tmp/lib/ci-jobvm-allow.list.run
      start_proxy 3128 "$tmp/chain/egress.log"; p=$PROXY_PID; sleep 0.3; kill "$p" 2>/dev/null; wait "$p" 2>/dev/null || true )
    [ "$(proxy_list)" = "$tmp/lib/ci-jobvm-allow.list.run" ] \
        || die "self-test: a run made its own list, and the proxy is handed another (got: $(proxy_list))"
    ( PATH="$stub:$PATH" LIB=$tmp/lib VM_PATH="$stub:$VM_PATH" ALLOWLIST=$tmp/lib/ci-jobvm-allow.list
      start_proxy 3128 "$tmp/chain/egress.log"; p=$PROXY_PID; sleep 0.3; kill "$p" 2>/dev/null; wait "$p" 2>/dev/null || true )
    [ "$(proxy_list)" = "$tmp/lib/ci-jobvm-allow.list" ] \
        || die "self-test: without a run's list the proxy is handed another list than the default (got: $(proxy_list))"
    rm -f "$tmp/lib/ci-jobvm-allow.list.run"
    rc=0; out=$( LIB=$tmp/lib CI_JOBVM_ALLOWLIST=$tmp/lists/short.list prepare_allowlist 2>&1 ) || rc=$?
    { [ "$rc" != 0 ] && case "$out" in *'may add to the default list, not remove from it; missing: '*'github.com'*) true;; *) false;; esac && [ ! -e "$tmp/lib/ci-jobvm-allow.list.run" ]; } \
        || die "self-test: a list without every default entry is not refused, saying which is missing (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-200))"
    echo "ci-jobvm: self-test: the proxy is handed the list in force — the installed default, or a run's own copy with its additions; a list that drops a default entry is refused"
    # The command itself. A namespace that does not exist: should the refusal
    # ever be gone, nothing can start (no tunnel, no VM) — the check fails.
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --session-label 'ci-ABC' 2>&1 >/dev/null) || rc=$?
    [ "$rc" = 2 ] && [ -n "$out" ] || die "self-test: run did not refuse a malformed --session-label before anything else (rc=$rc)"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" status --repo Amperstrand/x --session-label ci-0badf00d 2>&1 >/dev/null) || rc=$?
    [ "$rc" = 2 ] || die "self-test: --session-label was accepted by a command that has no sessions (rc=$rc)"
    echo "ci-jobvm: self-test: a malformed session label is refused before anything else happens"
    # --max-lifetime: a whole number of seconds, at least 60, and nothing else —
    # four hours unless said otherwise, and said in the usage.
    [ "$MAX_LIFETIME" = 14400 ] || die "self-test: the factory's default maximum lifetime is not four hours ($MAX_LIFETIME s)"
    rc=0; out=$("$0" --help 2>&1) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'[--max-lifetime S]'*'(default 4 hours)'*'--max-lifetime S   how long the factory may run'*'default 14400 = 4 hours'*'exits 0'*) true;; *) false;; esac; } \
        || die "self-test: the usage does not say what --max-lifetime does, or how the factory stops (rc=$rc)"
    for v in 60 14400 060 999999999; do
        out=$(max_lifetime_ok "$v") || die "self-test: --max-lifetime $v was refused"
        [ "$out" = "$((10#$v))" ] || die "self-test: --max-lifetime $v was taken as '$out'"
    done
    for v in 0 59 abc '' 1.5 60s ' 60' +60 -60 0000 1000000000; do
        rc=0; out=$(max_lifetime_ok "$v" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && case "$out" in *'--max-lifetime must'*) true;; *) false;; esac; } \
            || die "self-test: --max-lifetime '$v' was accepted, or refused without saying so (rc=$rc: $out)"
    done
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --max-lifetime 59 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--max-lifetime must be at least 60 seconds'*) true;; *) false;; esac; } \
        || die "self-test: run did not refuse --max-lifetime 59 before anything else (rc=$rc)"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --max-lifetime 2>&1 >/dev/null) || rc=$?
    [ "$rc" = 2 ] || die "self-test: run accepted --max-lifetime without a value (rc=$rc)"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --max-lifetime 3600 2>&1 >/dev/null) || rc=$?
    { [ "$rc" != 2 ] && case "$out" in *'no CI network'*) true;; *) false;; esac; } \
        || die "self-test: --max-lifetime 3600 did not pass validation — the refusal is about the value (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-160))"
    echo "ci-jobvm: self-test: --max-lifetime is a whole number of seconds, at least 60 — a bad one is refused before anything else, a good one passes"
    # --ram-limit-gb: a whole number of GiB, at least 1, and nothing else — a
    # fraction would be a mount size rounded up behind the operator's back.
    # Refused before anything else happens, as --max-lifetime is.
    local stubm mntp
    for v in 1 2 12 012 123456; do
        out=$(ram_limit_ok "$v") || die "self-test: --ram-limit-gb $v was refused"
        [ "$out" = "$((10#$v))" ] || die "self-test: --ram-limit-gb $v was taken as '$out'"
    done
    for v in 0 00 abc '' 1.5 1,5 -1 +2 2G ' 2' '2 ' 2. .5 1000000 9999999 '2 2'; do
        rc=0; out=$(ram_limit_ok "$v" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && case "$out" in *'--ram-limit-gb must'*) true;; *) false;; esac; } \
            || die "self-test: --ram-limit-gb '$v' was accepted, or refused without saying so (rc=$rc: $out)"
    done
    while read -r avail want; do
        out=$(ram_limit_default "$avail") || die "self-test: no default layer limit for ${avail} MiB of memory available"
        [ "$out" = "$want" ] || die "self-test: with $avail MiB of memory available the default layer limit is $out GiB, want $want"
    done <<'LIMITS'
0 2
3072 2
6144 2
6145 2
9215 2
9216 3
36863 11
36864 12
61440 12
LIMITS
    ( RAM_LIMIT_GIVEN=2 ram_limit_resolve && [ "$RAM_LIMIT_MB" = 2048 ] && [ "$RAM_LIMIT_WHY" = '--ram-limit-gb 2' ] ) \
        || die "self-test: --ram-limit-gb 2 is not a layer limit of 2048 MiB"
    ( RAM_LIMIT_GIVEN='' ram_limit_resolve && [ $(( RAM_LIMIT_MB % 1024 )) = 0 ] && [ "$RAM_LIMIT_MB" -ge 2048 ] && [ "$RAM_LIMIT_MB" -le 12288 ] ) \
        || die "self-test: without --ram-limit-gb the layer limit is not a whole number of GiB between 2 and 12"
    ( RAM_LIMIT_GIVEN=1000 ram_limit_resolve ) | grep -q 'note: the layer limit of 1000 GiB is over half of' \
        || die "self-test: a layer limit over half of the memory available is not said to be that"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" dry-run --ram-limit-gb 0 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--ram-limit-gb must be at least 1'*) true;; *) false;; esac; } \
        || die "self-test: dry-run did not refuse --ram-limit-gb 0 before anything else (rc=$rc)"
    for v in abc '' 1.5; do
        rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" dry-run --ram-limit-gb "$v" 2>&1 >/dev/null) || rc=$?
        { [ "$rc" = 2 ] && case "$out" in *'--ram-limit-gb must be a whole number of GiB'*) true;; *) false;; esac; } \
            || die "self-test: dry-run did not refuse --ram-limit-gb '$v' before anything else (rc=$rc)"
    done
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" dry-run --ram-limit-gb 2>&1 >/dev/null) || rc=$?
    [ "$rc" = 2 ] || die "self-test: dry-run accepted --ram-limit-gb without a value (rc=$rc)"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --ram-limit-gb 2 2>&1 >/dev/null) || rc=$?
    { [ "$rc" != 2 ] && case "$out" in *'no CI network'*) true;; *) false;; esac; } \
        || die "self-test: --ram-limit-gb 2 did not pass validation — the refusal is about something else (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-160))"
    for args in "shell --profile p --ram-limit-gb 2" "image build --profile p --ram-limit-gb 2" "status --repo o/r --ram-limit-gb 2" "image info --ram-limit-gb 2"; do
        # shellcheck disable=SC2086
        rc=0; out=$("$0" $args 2>&1 >/dev/null) || rc=$?
        { [ "$rc" = 2 ] && case "$out" in *'--ram-limit-gb is an option of run, dry-run and image verify'*) true;; *) false;; esac; } \
            || die "self-test: '$args' did not refuse --ram-limit-gb, an option it has not (rc=$rc)"
    done
    # --scratch-dir / --scratch-gb: refused whole, before anything else happens
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" dry-run --scratch-dir /scratch/ci-jobvm 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--scratch-dir needs --scratch-gb'*) true;; *) false;; esac; } \
        || die "self-test: dry-run did not refuse --scratch-dir without --scratch-gb before anything else (rc=$rc)"
    for v in abc '' 1.5 0; do
        rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" dry-run --scratch-dir /scratch/ci-jobvm --scratch-gb "$v" 2>&1 >/dev/null) || rc=$?
        { [ "$rc" = 2 ] && case "$out" in *'--scratch-gb must be a whole number of GiB'*|*'--scratch-gb must be at least 1'*) true;; *) false;; esac; } \
            || die "self-test: dry-run did not refuse --scratch-gb '$v' before anything else (rc=$rc)"
    done
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" dry-run --scratch-gb 2 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--scratch-gb needs --scratch-dir'*) true;; *) false;; esac; } \
        || die "self-test: dry-run did not refuse --scratch-gb without --scratch-dir before anything else (rc=$rc)"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --scratch-dir /scratch/ci-jobvm --scratch-gb 2 2>&1 >/dev/null) || rc=$?
    { [ "$rc" != 2 ] && case "$out" in *'no CI network'*) true;; *) false;; esac; } \
        || die "self-test: --scratch-dir with --scratch-gb did not pass validation — the refusal is about something else (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-160))"
    # ... and never with a layer in memory: --scratch-dir puts the layer on a
    # disk, and --layer-tmpfs, or an --import, asks for memory (#105: where a
    # credential is written in the VM is no place on a disk)
    for extra in --layer-tmpfs "--import gh=/x/gh"; do
        # shellcheck disable=SC2086
        rc=0; out=$("$0" shell --profile p --scratch-dir /scratch/ci-jobvm --scratch-gb 2 $extra -- true 2>&1 >/dev/null) || rc=$?
        { [ "$rc" = 2 ] && case "$out" in *'--scratch-dir puts the layer on a disk, and a layer in memory is asked for'*) true ;; *) false ;; esac; } \
            || die "self-test: --scratch-dir with '$extra' was not refused as the two layers they are (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-160))"
    done
    echo "ci-jobvm: self-test: a layer on a scratch and a layer in memory (--layer-tmpfs, or an --import) are refused together — the layer is one"
    for args in "image build --profile p --scratch-dir /x --scratch-gb 2" "status --repo o/r --scratch-dir /x --scratch-gb 2" "image info --scratch-gb 2"; do
        # shellcheck disable=SC2086
        rc=0; out=$("$0" $args 2>&1 >/dev/null) || rc=$?
        { [ "$rc" = 2 ] && case "$out" in *'--scratch-dir and --scratch-gb are options of run, dry-run and shell'*|*'--scratch-gb needs --scratch-dir'*) true;; *) false;; esac; } \
            || die "self-test: '$args' did not refuse the scratch options, which it has not (rc=$rc)"
    done
    [ "$(scratch_gb_ok 120)" = 120 ] && [ "$(scratch_gb_ok 1)" = 1 ] || die "self-test: scratch_gb_ok refuses a whole number of GiB"
    # the scratch mounts a host has: a loop device with ext4, mounted beside this tool's sparse image — nothing else
    printf '%s\n' "ci-jobvm /run/ci-jobvm/x tmpfs rw,size=1024k 0 0" "/dev/loop0 $tmp/sm/ext4 ext4 rw 0 0" "/dev/loop1 $tmp/sm/noimg ext4 rw 0 0" "/dev/loop2 $tmp/sm/ext3 ext3 rw 0 0" "/dev/sda1 / x ext4 rw 0 0" > "$tmp/mounts.scratch"
    mkdir -p "$tmp/sm/ext4" "$tmp/sm/noimg" "$tmp/sm/ext3"; : > "$tmp/sm/ext4.img"
    out=$(CI_JOBVM_MOUNTS="$tmp/mounts.scratch" scratch_mounts)
    [ "$out" = "$tmp/sm/ext4 rw" ] || die "self-test: scratch_mounts did not list exactly the loop-mounted ext4 with this tool's image beside it (got: $(printf '%s' "$out" | tr '\n' '|'))"
    out=$(CI_JOBVM_MOUNTS="$tmp/mounts.scratch" ram_mounts)
    [ "$out" = "/run/ci-jobvm/x rw,size=1024k" ] || die "self-test: a scratch mount is listed as a RAM layer mount (got: $(printf '%s' "$out" | tr '\n' '|'))"
    echo "ci-jobvm: self-test: --scratch-dir and --scratch-gb are refused whole before anything else — one without the other, a cap that is not a whole GiB, on a command that has them not — and only a loop-mounted ext4 beside this tool's image counts as a scratch"
    for k in '' HP no-such-kind; do
        rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --kind "$k" 2>&1 >/dev/null) || rc=$?
        { [ "$rc" = 2 ] && case "$out" in *'--kind must be a runner label'*|*'unknown kind'*) true;; *) false;; esac; } \
            || die "self-test: run did not refuse --kind '$k' before anything else (rc=$rc)"
    done
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --kind rust 2>&1 >/dev/null) || rc=$?
    { [ "$rc" != 2 ] && case "$out" in *'no CI network'*) true;; *) false;; esac; } \
        || die "self-test: --kind rust did not pass validation — the refusal is about something else (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-160))"
    rc=0; out=$("$0" dry-run --artifacts /x/y 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--artifacts is an option of shell'*) true;; *) false;; esac; } || die "self-test: dry-run did not refuse --artifacts, an option it has not (rc=$rc)"
    rc=0; out=$("$0" status --repo o/r --kind rust 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--kind is an option of run'*) true;; *) false;; esac; } || die "self-test: status did not refuse --kind, an option it has not (rc=$rc)"
    echo "ci-jobvm: self-test: --kind is refused whole before anything else — malformed, unknown, on a command that has it not — and a known one passes"
    # a repository outside tools/ci-jobvm-orgs.txt (owner's ruling 2026-12-27): refused in the parsing, before anything is made
    org_allowed Amperstrand/x && org_allowed OpenTollGate/y && org_allowed opentollgate/y || die "self-test: a listed organisation was refused"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo torvalds/linux --session-label ci-0badf00d 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 1 ] && case "$out" in *torvalds/linux*"$ORGS_FILE"*OpenTollGate*Amperstrand*) ;; *) false ;; esac; } \
        || die "self-test: run --repo of a repository outside tools/ci-jobvm-orgs.txt was not refused naming itself and the list (rc=$rc: $(printf '%s' "$out" | head -1 | cut -c1-200))"
    echo "ci-jobvm: self-test: run --repo of a repository outside tools/ci-jobvm-orgs.txt is refused before anything is made — one line naming the repository and the list"
    rc=0; out=$("$0" --help 2>&1) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'[--ram-limit-gb N]'*'a third of the memory available when the run'*'starts, never below 2.'*) true;; *) false;; esac; } \
        || die "self-test: the usage does not say what --ram-limit-gb bounds and what its default is (rc=$rc)"
    case "$out" in
        *'(noswap:'*'its pages never reach a swap device)'*'ci-jobvm-need.tsv'*'a default below that'*'refuses to start, before anything is mounted, minted or'*'registered'*'an explicit --ram-limit-gb below it starts, and'*) ;;
        *) die "self-test: the usage does not say that the layer mount is noswap, nor how run holds its limit against what was measured (the table, the refusal, an explicit limit)" ;;
    esac
    case "$out" in
        *'one job VM at a time, so that row'*'whatever --jobs says'*) ;;
        *) die "self-test: the usage does not say that the need of a run is the measured row alone — one job VM at a time — and not that row times --jobs" ;;
    esac
    case "$out" in
        *'CI_JOBVM_GUARD_LANE'*'ci-jobvm-factory'*) ;;
        *) die "self-test: the usage does not say that this tool's own gh calls carry a lane name of the factory's own, and which" ;;
    esac
    for v in 1 5 012 999999; do
        out=$(jobs_ok "$v") || die "self-test: --jobs $v was refused"
        [ "$out" = "$((10#$v))" ] || die "self-test: --jobs $v was taken as '$out'"
    done
    for v in 0 00 abc '' 1.5 -1 +2 ' 2' 2.5 1000000; do
        rc=0; out=$(jobs_ok "$v" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && case "$out" in *'--jobs must'*) true;; *) false;; esac; } \
            || die "self-test: --jobs '$v' was accepted, or refused without saying so (rc=$rc: $out)"
    done
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --jobs 0 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--jobs must be at least 1'*) true;; *) false;; esac; } \
        || die "self-test: run did not refuse --jobs 0 before anything else (rc=$rc)"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --jobs 2>&1 >/dev/null) || rc=$?
    [ "$rc" = 2 ] || die "self-test: run accepted --jobs without a value (rc=$rc)"
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" run --repo Amperstrand/x --jobs 3 2>&1 >/dev/null) || rc=$?
    { [ "$rc" != 2 ] && case "$out" in *'no CI network'*) true;; *) false;; esac; } \
        || die "self-test: --jobs 3 did not pass validation — the refusal is about something else (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-160))"
    echo "ci-jobvm: self-test: --jobs is a whole number, at least 1, refused before anything else — one job VM at a time"
    echo "ci-jobvm: self-test: --ram-limit-gb is a whole number of GiB, at least 1, refused before anything else; the limit nobody chose is the smaller of 12 and a third of the memory available, never below 2; only run, dry-run and image verify take it"

    # The layer mount of a run — made, checked, taken away — with stand-ins
    # for mount, umount, findmnt and df; what the stand-ins are asked is read
    # back. (The real thing needs root: further down, when this runs as root.)
    stubm=$tmp/stubs-mount
    mkdir -p "$stubm"
    cat > "$stubm/mount" <<'STUB'
#!/bin/sh
printf '%s\n' "$@" > "${MOUNT_STUB_ARGS:?}"
[ -z "${MOUNT_STUB_FAIL:-}" ] || exit 32
exit 0
STUB
    cat > "$stubm/umount" <<'STUB'
#!/bin/sh
echo "STUB umount $*"
exit 0
STUB
    cat > "$stubm/findmnt" <<'STUB'
#!/bin/sh
case "$*" in
    *TARGET,OPTIONS*) cat "${MOUNTS_STUB_FILE:-/dev/null}" ;;
    *TARGET*) echo "${TARGET_STUB:-unset}" ;;
    *) echo "${FSTYPE_STUB:-tmpfs}" ;;
esac
STUB
    cat > "$stubm/df" <<'STUB'
#!/bin/sh
case "$*" in
    *avail*) [ "${AVAIL_STUB:-9000}" = none ] || printf 'Avail\n%sM\n' "${AVAIL_STUB:-9000}" ;;
    *used*) [ "${USED_STUB:-0}" = none ] || printf 'Used\n%sM\n' "${USED_STUB:-0}" ;;
esac
exit 0
STUB
    chmod +x "$stubm"/*
    mntp=$(readlink -f "$tmp")/mnt
    # noswap is asked for AND read back from the mount as the kernel renders
    # it (mount_noswap reads a mount table: /proc/self/mountinfo, or
    # CI_JOBVM_MOUNTINFO — a stand-in here, and never set outside these stand-ins)
    [ -z "${CI_JOBVM_MOUNTINFO:-}" ] || die "self-test: CI_JOBVM_MOUNTINFO is set in this environment — unset it: it would stand between the tool and the kernel's mount table"
    printf '%s\n' "36 30 0:49 / $mntp/selftest rw,relatime shared:5 - tmpfs ci-jobvm rw,relatime,size=2048m,mode=700,uid=997,gid=997,noswap" > "$tmp/mountinfo.noswap"
    out=$( PATH="$stubm:$PATH" MOUNT_STUB_ARGS="$tmp/mount.args" CI_JOBVM_MOUNTINFO="$tmp/mountinfo.noswap" RAM_LIMIT_MB=2048 RAM_LIMIT_WHY='the default: a test' RAM_MOUNT_PARENT=$mntp ram_mount selftest 2>&1 )
    { [ -f "$tmp/mount.args" ] && [ "$(paste -sd' ' "$tmp/mount.args")" = "-t tmpfs -o size=2048m,mode=700,uid=$VM_USER,gid=$VM_USER,noswap ci-jobvm $mntp/selftest" ]; } \
        || die "self-test: the layer mount is not made as a tmpfs of the limit's size, the VM user's, mode 700, noswap, at a mount point of the run's own (got: $(paste -sd' ' "$tmp/mount.args" 2>/dev/null))"
    case "$out" in
        *"ci-jobvm: layers of this run: $mntp/selftest — a tmpfs of at most 2 GiB, noswap (the default: a test); unmounted when this run ends"*) ;;
        *) die "self-test: where the layers live, the limit and noswap are not said when the mount is made (got: $out)" ;;
    esac
    { [ -f "$mntp/selftest/owner.pid" ] && [ "$(cat "$mntp/selftest/owner.pid")" = "$$" ]; } || die "self-test: the layer mount does not record who made it"
    ram_check() {
        # --self-test only, with the stand-ins first on PATH. $1 = what findmnt
        # says is mounted at the mount point (the mount itself, or its parent
        # — as /run would be once the mount is gone), $2 = the free room df
        # reports (MiB; none: df says nothing), $3 = the filesystem findmnt
        # names, $4 = the mount (empty: none made). Prints the refusal.
        ( PATH="$stubm:$PATH" TARGET_STUB="$1" AVAIL_STUB="$2" FSTYPE_STUB="$3" RAM_MOUNT="$4" RAM_LIMIT_MB=2048 need_tmpfs_ram )
    }
    ram_refused() {
        # $1 = what the refusal must say (after 'ci-jobvm: '), $2 = its output, $3 = its status
        { [ "$3" = 1 ] && case "$2" in *"ci-jobvm: $1"*) true;; *) false;; esac; } \
            || die "self-test: the layers were not refused with '$1' (rc=$3: $(printf '%s\n' "$2" | tail -1 | cut -c1-220))"
    }
    ram_check "$mntp/selftest" 9000 tmpfs "$mntp/selftest" \
        || die "self-test: need_tmpfs_ram refuses a layer mount that is a tmpfs of the run's own and has room"
    ram_check "$mntp/selftest" "$VM_LAYER_MIN_MB" tmpfs "$mntp/selftest" \
        || die "self-test: a layer mount with exactly the room a VM needs is refused"
    rc=0; out=$(ram_check "$mntp/selftest" 9000 ext4 "$mntp/selftest" 2>&1) || rc=$?
    ram_refused "$mntp/selftest is not a tmpfs of this run's own (found: ext4, mounted at $mntp/selftest) — layers and seeds carry one-time secrets and must never reach a disk; not starting" "$out" "$rc"
    rc=0; out=$(ram_check "$mntp" 9000 tmpfs "$mntp/selftest" 2>&1) || rc=$?
    ram_refused "$mntp/selftest is not a tmpfs of this run's own (found: tmpfs, mounted at $mntp) — layers and seeds carry one-time secrets and must never reach a disk; not starting" "$out" "$rc"
    rc=0; out=$(ram_check "$mntp/selftest" 100 tmpfs "$mntp/selftest" 2>&1) || rc=$?
    ram_refused "only 100 MiB free on $mntp/selftest (its limit is 2048 MiB): a VM wants at least $VM_LAYER_MIN_MB MiB to start" "$out" "$rc"
    rc=0; out=$(ram_check "$mntp/selftest" none tmpfs "$mntp/selftest" 2>&1) || rc=$?
    ram_refused "only ? MiB free on $mntp/selftest" "$out" "$rc"
    rc=0; out=$(ram_check "$mntp/selftest" 9000 tmpfs "" 2>&1) || rc=$?
    ram_refused "no layer mount for this run (ram_mount makes it before any VM)" "$out" "$rc"
    # a mount that cannot be made: refused, the mount point gone, and nothing
    # is this run's mount afterwards — never a fall back to /dev/shm
    rc=0; out=$( trap 'printf "%s\\n" "RAM_MOUNT=[$RAM_MOUNT]" > "$tmp/ram.after"' EXIT
                 PATH="$stubm:$PATH" MOUNT_STUB_ARGS="$tmp/mount.args2" MOUNT_STUB_FAIL=1 RAM_LIMIT_MB=2048 RAM_LIMIT_WHY=t RAM_MOUNT_PARENT=$mntp ram_mount nosuch 2>&1 ) || rc=$?
    { [ "$rc" = 1 ] && [ ! -e "$mntp/nosuch" ] && [ "$(cat "$tmp/ram.after" 2>/dev/null)" = "RAM_MOUNT=[]" ] \
        && case "$out" in *"could not mount a tmpfs (size=2048m,mode=700,uid=$VM_USER,gid=$VM_USER,noswap) at $mntp/nosuch — not starting without it (no fall back to $RAM)"*) true;; *) false;; esac; } \
        || die "self-test: a layer mount that cannot be made is not refused with its mount point gone (rc=$rc: $(printf '%s\n' "$out" | tail -1 | cut -c1-220); left: $(cat "$tmp/ram.after" 2>/dev/null))"
    # a mount point that is already there: refused, and nothing is mounted over it
    mkdir "$mntp/taken"
    rc=0; out=$( PATH="$stubm:$PATH" MOUNT_STUB_ARGS="$tmp/mount.args3" RAM_LIMIT_MB=2048 RAM_LIMIT_WHY=t RAM_MOUNT_PARENT=$mntp ram_mount taken 2>&1 ) || rc=$?
    { [ "$rc" = 1 ] && [ ! -e "$tmp/mount.args3" ] && case "$out" in *"the mount point $mntp/taken is already there"*) true;; *) false;; esac; } \
        || die "self-test: a mount point that is already there is mounted over, or not refused (rc=$rc: $(printf '%s\n' "$out" | tail -1 | cut -c1-220))"
    rmdir "$mntp/taken"
    # noswap asked for and NOT among the options the kernel renders: the
    # mount is taken away again and the run refused — a tmpfs whose pages
    # can reach a swap device is never kept, whatever was asked for
    printf '%s\n' "36 30 0:49 / $mntp/swappy rw,relatime - tmpfs ci-jobvm rw,relatime,size=2048m,mode=700,uid=997,gid=997" > "$tmp/mountinfo.plain"
    rc=0; out=$( trap 'printf "%s\\n" "RAM_MOUNT=[$RAM_MOUNT]" > "$tmp/ram.after2"' EXIT
                 PATH="$stubm:$PATH" MOUNT_STUB_ARGS="$tmp/mount.args4" CI_JOBVM_MOUNTINFO="$tmp/mountinfo.plain" RAM_LIMIT_MB=2048 RAM_LIMIT_WHY=t RAM_MOUNT_PARENT=$mntp ram_mount swappy 2>&1 ) || rc=$?
    { [ "$rc" = 1 ] && [ ! -e "$mntp/swappy" ] && [ "$(cat "$tmp/ram.after2" 2>/dev/null)" = "RAM_MOUNT=[]" ] \
        && [ "$(paste -sd' ' "$tmp/mount.args4")" = "-t tmpfs -o size=2048m,mode=700,uid=$VM_USER,gid=$VM_USER,noswap ci-jobvm $mntp/swappy" ] \
        && case "$out" in *"STUB umount $mntp/swappy"*"ci-jobvm: the layer mount $mntp/swappy was made, but the kernel does not render noswap among its options — its pages could reach a swap device; not starting"*) true;; *) false;; esac; } \
        || die "self-test: a layer mount the kernel made without noswap is kept, or not refused (rc=$rc: $(printf '%s\n' "$out" | tail -1 | cut -c1-220); left: $(cat "$tmp/ram.after2" 2>/dev/null))"
    # the reading itself, on mount tables written as /proc/self/mountinfo has its lines: found
    # for the mount asked about — with optional fields before the separator — and nowhere else
    local m m_ok lay lay_total lay_tail needtab nrow nwhy nknown nprof nl_r nl_n nl_c nl_a nl_t nl_m nl_j
    cat > "$tmp/mountinfo.mixed" <<'MOUNTINFO'
22 1 0:21 / /run rw,nosuid,nodev shared:1 - tmpfs tmpfs rw,size=3283260k,nr_inodes=820815,mode=755,inode64
3918 3470 0:183 / /run/ci-jobvm/run-4242 rw,relatime shared:5 master:3 - tmpfs ci-jobvm rw,size=2097152k,mode=700,uid=997,gid=997,noswap
3919 3470 0:184 / /run/ci-jobvm/other rw,relatime - tmpfs ci-jobvm rw,size=2097152k,mode=700,uid=997,gid=997,noswap
3920 3470 0:185 / /run/ci-jobvm/plain rw,relatime - tmpfs ci-jobvm rw,size=2097152k,mode=700,uid=997,gid=997
3921 3470 0:186 / /run/ci-jobvm/notmpfs rw,relatime - ext4 /dev/sda1 rw,noswap
MOUNTINFO
    for m in /run/ci-jobvm/run-4242 /run/ci-jobvm/other; do
        CI_JOBVM_MOUNTINFO="$tmp/mountinfo.mixed" mount_noswap "$m" 2>/dev/null \
            || die "self-test: noswap is not found among the options the kernel renders for $m"
    done
    for m in /run/ci-jobvm/plain /run/ci-jobvm/notmpfs /run/ci-jobvm/nowhere /run; do
        CI_JOBVM_MOUNTINFO="$tmp/mountinfo.mixed" mount_noswap "$m" 2>/dev/null && m_ok=1 || m_ok=0
        [ "$m_ok" = 0 ] || die "self-test: a mount without noswap as the kernel renders it ($m) is taken for one whose pages cannot be swapped"
    done
    echo "ci-jobvm: self-test: the layer mount is made noswap, and noswap is read back from the mount table as the kernel renders it — a mount without it is taken away and refused; a mount that is no tmpfs, or another mount's noswap, does not count"
    rm -f "$mntp/selftest/owner.pid"      # the real unmount takes the mount's files with it; the stand-in leaves them
    out=$( PATH="$stubm:$PATH" TARGET_STUB="$mntp/selftest" RAM_MOUNT=$mntp/selftest ram_unmount )
    { [ "$out" = "STUB umount $mntp/selftest" ] && [ ! -e "$mntp/selftest" ] && [ -d "$mntp" ]; } \
        || die "self-test: the layer mount is not unmounted, and its mount point not removed, on the way out (got: $out)"
    out=$( PATH="$stubm:$PATH" TARGET_STUB="$mntp/selftest" ram_unmount )
    { [ -z "$out" ] && [ ! -e "$mntp/selftest" ]; } || die "self-test: taking the mount away a second time does something ($out)"
    ( PATH="$stubm:$PATH" RAM_MOUNT=$mntp/selftest RAM_PEAK_MB=0
      USED_STUB=1500 ram_peak_sample
      [ "$RAM_PEAK_MB" = 1500 ] || exit 1
      USED_STUB=1000 ram_peak_sample
      [ "$RAM_PEAK_MB" = 1500 ] || exit 1
      USED_STUB=none ram_peak_sample
      [ "$RAM_PEAK_MB" = 1500 ] || exit 1
      USED_STUB=2000 ram_peak_sample
      [ "$RAM_PEAK_MB" = 2000 ] || exit 1
      RAM_MOUNT='' RAM_PEAK_MB=7
      USED_STUB=99 ram_peak_sample
      [ "$RAM_PEAK_MB" = 7 ] || exit 1 ) || die "self-test: the most the layer mount held is not kept across the readings of a VM, or is taken without a mount"
    # ... said once per run: at the end, or on the exit path — never twice, and not without a mount
    # (called as the factory calls it, not in a command substitution: the
    # "said" lives in the calling shell)
    ( PATH="$stubm:$PATH" RAM_MOUNT=$mntp/selftest RAM_PEAK_MB=0 RAM_PEAK_SAID='' RAM_LIMIT_MB=2048 RAM_LIMIT_WHY='--ram-limit-gb 2'
      USED_STUB=1500 ram_peak_line > "$tmp/peak.out"
      [ "$(cat "$tmp/peak.out")" = 'ci-jobvm: layer mount: at its most 1500 MiB of the 2048 MiB limit (--ram-limit-gb 2), as the host saw it' ] || { echo "got: $(cat "$tmp/peak.out")"; exit 1; }
      USED_STUB=2000 ram_peak_line > "$tmp/peak.out"
      [ ! -s "$tmp/peak.out" ] || { echo "said twice: $(cat "$tmp/peak.out")"; exit 1; }
      [ "$RAM_PEAK_MB" = 1500 ] || exit 1
      RAM_PEAK_SAID=''
      RAM_MOUNT=''
      USED_STUB=99 ram_peak_line > "$tmp/peak.out"
      [ ! -s "$tmp/peak.out" ] || { echo "said without a mount: $(cat "$tmp/peak.out")"; exit 1; } ) \
        || die "self-test: the line about the most the layer mount held is not said once per run, with the limit and where it is from"
    # What a job VM's layer held, said before the directory goes: du -sm of
    # the directory (the layer, and what lies beside it) and the job's name
    # from the serial log — on a stand-in directory.
    lay=$tmp/layer/ci-jobvm-20261207T120000Z-4242
    mkdir -p "$lay"
    head -c 3145728 /dev/zero > "$lay/disk.qcow2"
    head -c 1048576 /dev/zero > "$lay/seed.iso"      # whole MiB: what is counted is told apart from the layer alone
    printf 'ci-jobvm login: 2026-12-07 12:00:05Z: Running job: build (x86_64-unknown-linux-musl, x86_64, musl-gcc, strip)\r\n2026-12-07 12:00:09Z: Job build (x86_64-unknown-linux-musl, x86_64, musl-gcc, strip) completed with result: Failed\r\n' > "$lay/serial.log"
    out=$(layer_size_line "$lay")
    lay_total=${out#*deleted: }; lay_total=${lay_total%% MiB as the host saw*}
    lay_tail=' MiB as the host saw it — du -sm of the VM'"'"'s directory on the layer mount just before it was deleted (its copy-on-write layer disk.qcow2: 3 MiB; the seed ISO and the serial log are the rest); job: build (x86_64-unknown-linux-musl, x86_64, musl-gcc, strip), Failed'
    [ "$out" = "ci-jobvm: layer of ci-jobvm-20261207T120000Z-4242 deleted: $lay_total$lay_tail" ] \
        || die "self-test: the layer line does not say how much was counted, of what, and the job's name and result (got: $out)"
    case "$lay_total" in ''|*[!0-9]*) die "self-test: the layer line names no whole number of MiB (got: '$lay_total')" ;; esac
    { [ "$lay_total" -ge 4 ] && [ "$lay_total" -le 5 ]; } \
        || die "self-test: the layer line's MiB ($lay_total) is not du -sm of a stand-in holding a 3 MiB layer and a 1 MiB seed — the directory, not the layer alone"
    : > "$lay/serial.log"
    out=$(layer_size_line "$lay")
    case "$out" in *"; job: none (the VM ended without running a job)") ;; *) die "self-test: a VM that ran no job is not said to have run none (got: $out)" ;; esac
    out=$(layer_size_line "$tmp/layer/gone")
    case "$out" in *"layer of gone deleted: ? MiB as the host saw it"*"disk.qcow2: ? MiB"*"; job: none (the VM ended without running a job)") ;; *) die "self-test: a layer directory that cannot be read is not said with '?' (got: $out)" ;; esac
    # a VM that ended before its serial log existed (seen 2026-12-07: a factory
    # that could not mint the next configuration): measured, in silence
    mkdir -p "$tmp/layer/no-serial"
    head -c 1048576 /dev/zero > "$tmp/layer/no-serial/seed.iso"
    out=$(layer_size_line "$tmp/layer/no-serial" 2> "$tmp/layer.err")
    lay_total=${out#*deleted: }; lay_total=${lay_total%% MiB as the host saw*}
    { [ ! -s "$tmp/layer.err" ] && case "$out" in *"disk.qcow2: ? MiB"*"; job: none (the VM ended without running a job)") ;; *) false;; esac \
        && [ "$lay_total" -ge 1 ] && [ "$lay_total" -le 2 ]; } \
        || die "self-test: a VM that ended before its serial log existed is not measured in silence (stderr: '$(cat "$tmp/layer.err")'; line: $out)"
    rm -rf "$tmp/layer" "$tmp/layer.err"
    echo "ci-jobvm: self-test: a job VM's layer is measured before it is deleted — du -sm of its directory as the host saw it, what that counts said in the line — with the job's name and result from the serial log"
    while read -r opts want; do
        out=$(ram_limit_of "$opts") || die "self-test: no limit read from a mount's options '$opts'"
        [ "$out" = "$want" ] || die "self-test: the limit read from '$opts' is $want, got $out"
    done <<'OPTS'
rw,relatime,size=2097152k,uid=997,gid=983,mode=700 2048
rw,size=1048576k,mode=757 1024
rw,relatime,size=2G 2048
rw,size=3145728k 3072
rw,relatime ?
OPTS
    live=$mntp/dry-20260101T000000Z-$$      # a run's layer mount: this one's, still going
    dead=$mntp/run-999999999               # one whose run is gone
    mkdir -p "$live" "$dead"
    [ "$(ram_mount_owner "$live")" = "$$" ] || die "self-test: the run that made a layer mount is not found by the pid its name carries"
    [ -z "$(ram_mount_owner "$dead")" ] || die "self-test: a dead pid is taken for a run that is still going"
    [ -z "$(ram_mount_owner "$mntp/run-notapid")" ] || die "self-test: a mount point whose name carries no pid is taken for a run that is still going"
    # a table as /proc/<pid>/mounts has its lines: source, target, type, options
    printf '%s\n' "ci-jobvm $live tmpfs rw,relatime,size=1048576k,uid=997,gid=983,mode=700 0 0" "ci-jobvm $dead tmpfs rw,size=2097152k 0 0" "tmpfs /run tmpfs rw,nosuid,nodev 0 0" "ci-jobvm /elsewhere tmpfs rw,size=1k rw 0 0" > "$tmp/mounts"
    out=$(CI_JOBVM_MOUNTS="$tmp/mounts" ram_mounts)
    { [ "$(printf '%s\n' "$out" | wc -l)" = 3 ] && printf '%s\n' "$out" | grep -qx "$live rw,relatime,size=1048576k,uid=997,gid=983,mode=700" \
        && printf '%s\n' "$out" | grep -qx "$dead rw,size=2097152k" && printf '%s\n' "$out" | grep -qx "/elsewhere rw,size=1k"; } \
        || die "self-test: the layer mounts are not read from a mount table as every process's has it (got: $(printf '%s' "$out" | tr '\n' '|'))"
    [ "$(printf '%s\n' "$out" | grep -c '^/run ')" = 0 ] || die "self-test: a tmpfs that is not a layer mount is taken for one"
    echo "ci-jobvm: self-test: a run's layer mount is a tmpfs of the limit's size, the VM user's, mode 700, at a mount point of its own; a mount that is not a tmpfs of its own, or too small for a VM, is refused — and one that cannot be made is refused outright, with no fall back (stand-ins for mount, umount, findmnt and df)"

    # Every way out takes the mount away: the exit trap (cleanup) does it, and
    # each run that mounts arms the trap BEFORE it mounts — a signal on the
    # way in still finds it. Read from the source: the runs themselves need a
    # namespace and a VM.
    body_of cleanup | grep -c '^[[:space:]]*ram_unmount$' | grep -qx 1 || die "self-test: the exit path no longer takes the layer mount away, exactly once"
    l_t=$(body_of cleanup | grep -n 'teardown_vm ' | cut -d: -f1)
    l_p=$(body_of cleanup | grep -n 'kill "$PROXY_PID"' | cut -d: -f1)
    l_u=$(body_of cleanup | grep -n '^[[:space:]]*ram_unmount$' | cut -d: -f1)
    { [ -n "$l_t" ] && [ -n "$l_p" ] && [ "$l_t" -lt "$l_u" ] && [ "$l_p" -lt "$l_u" ]; } \
        || die "self-test: the layer mount is taken away before the VM is gone or the proxy is stopped"
    while read -r fn; do
        l_t=$(body_of "$fn" | grep -n '^    trap cleanup EXIT INT TERM$' | cut -d: -f1)
        l_m=$(body_of "$fn" | grep -n ' ram_mount ' | cut -d: -f1)
        { [ -n "$l_t" ] && [ -n "$l_m" ] && [ "$l_t" -lt "$l_m" ] && [ "$(body_of "$fn" | grep -c ' ram_mount ')" = 1 ]; } \
            || die "self-test: $fn does not arm the exit trap before it mounts its layers, exactly once"
        ! body_of "$fn" | grep -q 'trap - EXIT' || die "self-test: $fn disarms the exit trap: the mount would outlive it"
        body_of "$fn" | grep -F 'need_tmpfs_ram' >/dev/null || die "self-test: $fn starts VMs without asking for its layer mount"
    done <<'RUNS'
cmd_dry_run
cmd_run
cmd_image_verify
RUNS
    [ "$(body_of cmd_run | grep -c 'need_tmpfs_ram')" = 2 ] || die "self-test: the factory no longer asks for its layer mount before the factory and before every VM"
    for fn in cmd_shell cmd_image_build; do
        ! body_of "$fn" | grep -qE 'ram_mount|RAM_MOUNT|need_tmpfs_ram' || die "self-test: $fn uses the layer mount — its layer is on disk"
    done
    [ "$(body_of wait_vm | grep -c 'ram_peak_sample')" = 2 ] || die "self-test: the host no longer reads how much its layer mount holds while a VM runs, and once more when it has exited"
    echo "ci-jobvm: self-test: every run that mounts its layers arms the exit trap first, and the exit path takes the mount away once the VM is gone and the proxy stopped; the factory asks for its mount before every VM (read from the source — the runs themselves are not run here)"

    # What a job writes — the table in the repository (one row per profile),
    # the need of a run (that row alone: one job VM at a time), and the factory's refusal before
    # anything is made. The table: found, not found, malformed (each way);
    # the real one read back whole.
    needtab=$tmp/need.tsv
    njob='build (mipsel-unknown-linux-musl, mipsel_24kc, mipsel-linux-muslsf-gcc, true)'
    nrow=$'cdk-walletd\t1750\t'"$njob"$'\t47834310873\t2026-12-07'
    printf '%s\n' \
        '# what the heaviest measured job of a profile wrote into its layer' \
        '' \
        $'# profile\tMiB\tjob\trun id\tdate' \
        "$nrow" \
        $'tollgate-s3-rs\t0340\ttest (VM)\t47671918882\t2026-12-06' \
        $'   # an indented comment, with a tab\there' \
        > "$needtab"
    out=$(need_row "$needtab" cdk-walletd) || die "self-test: the row of a profile that has one is refused (got: $out)"
    [ "$out" = "$nrow" ] || die "self-test: the row read for cdk-walletd is not the table's (got: $out)"
    out=$(need_row "$needtab" micronuts) || die "self-test: a profile without a row is refused (got: $out)"
    [ -z "$out" ] || die "self-test: a profile without a row is given one (got: $out)"
    out=$(need_row "$tmp/no-such-table.tsv" cdk-walletd) || die "self-test: a missing table is refused (got: $out)"
    [ -z "$out" ] || die "self-test: a missing table gives a row (got: $out)"
    need_bad() {
        # --self-test only. $1 = a row put after the good one, $2 = what the
        # refusal must say after 'line 2: ', $3 = the profile asked for (the
        # good row's by default): a malformed row refuses the whole table.
        printf '%s\n' "$nrow" "$1" > "$tmp/need.bad.tsv"
        rc=0; out=$(need_row "$tmp/need.bad.tsv" "${3:-cdk-walletd}" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && [ "$out" = "$tmp/need.bad.tsv line 2: $2" ]; } \
            || die "self-test: a malformed row is not refused with exactly '$2' (asked for ${3:-cdk-walletd}; rc=$rc: $out)"
    }
    need_bad $'a\t1\tjob' 'a row has 3 field(s), want 5: profile, MiB, job, run id, date'
    need_bad $'a\t1\tjob\t1\t2026-12-06\textra' 'a row has 6 field(s), want 5: profile, MiB, job, run id, date'
    need_bad $'a!\t1\tjob\t1\t2026-12-06' 'its profile name is not a plain token'
    need_bad $'a\tbig\tjob\t1\t2026-12-06' 'its MiB is not a whole number of at least 1'
    need_bad $'a\t0\tjob\t1\t2026-12-06' 'its MiB is not a whole number of at least 1'
    need_bad $'a\t1\t\t1\t2026-12-06' 'it names no job'
    need_bad $'a\t1\tjob\trun7\t2026-12-06' 'its run id is not a number'
    need_bad $'a\t1\tjob\t1\t2026-12-6' 'its date is not YYYY-MM-DD'
    need_bad "$nrow" 'a second row for profile cdk-walletd'
    need_bad $'a\t1\tjob' 'a row has 3 field(s), want 5: profile, MiB, job, run id, date' micronuts
    [ -r "$NEED_TSV" ] || die "self-test: $NEED_TSV — the table of what the jobs of a profile write — is not in this tree"
    out=$(need_row "$NEED_TSV" self-test-no-such-profile) || die "self-test: the table of what jobs write in this repository is malformed: $out"
    [ -z "$out" ] || die "self-test: a profile that is not in the table gets a row (got: $out)"
    nprof=$(grep -v '^[[:space:]]*#' "$NEED_TSV" | grep -v '^[[:space:]]*$' | cut -f1) || true
    for p in $nprof; do
        out=$(need_row "$NEED_TSV" "$p") || die "self-test: $NEED_TSV: the row of $p is refused: $out"
        [ "$(printf '%s\n' "$out" | cut -f1)" = "$p" ] || die "self-test: $NEED_TSV: asking for $p gives another profile's row (got: $out)"
    done
    [ -n "$nprof" ] || echo "ci-jobvm: self-test: note: $NEED_TSV holds no row yet — nothing is measured"
    # the need of a run: the row alone — whatever --jobs says, one job VM at
    # a time — and what becomes of the limit
    nv() {
        # --self-test only. need_verdict in a subshell with a run's values:
        # $1 --jobs, $2 the limit (MiB), $3 --ram-limit-gb ('' = the default),
        # $4 where the limit is from, $5 the memory available (MiB), then the
        # row's MiB, the job's name and the profile.
        ( JOBS=$1 RAM_LIMIT_MB=$2 RAM_LIMIT_GIVEN=$3 RAM_LIMIT_WHY=$4 RAM_AVAIL_MB=$5 need_verdict "$6" "$7" 47834310873 2026-12-07 "$8" ) 2>&1
    }
    nknown='the heaviest job measured on profile cdk-walletd wrote 1750 MiB into its layer (build (mipsel), run 47834310873, 2026-12-07; ci-jobvm-need.tsv)'
    nwhy='the default: the smaller of 12 and a third of the 13112 MiB available'
    nholds="ci-jobvm: what the jobs of this run write: about 1750 MiB is known ($nknown) and the limit of 2048 MiB ($nwhy) holds it"
    rc=0; out=$(nv 5 1024 '' "$nwhy" 13112 1750 'build (mipsel)' cdk-walletd) || rc=$?
    { [ "$rc" = 1 ] && [ "$(printf '%s\n' "$out" | wc -l)" = 1 ] \
        && [ "$out" = "ci-jobvm: not starting: the layer limit of this run is 1024 MiB ($nwhy), below what its jobs are known to need — about 1750 MiB ($nknown; one job VM at a time, so the mount never holds more than this). Memory available: 13112 MiB. Start anyway with --ram-limit-gb 2 (2048 MiB) — a job that writes past it dies of an I/O error. Nothing was mounted, minted or registered." ]; } \
        || die "self-test: a default limit below the need is not refused, in one line naming the need, the limit and where it is from, the memory available and the flag (rc=$rc: $out)"
    rc=0; out=$(nv 5 1024 1 '--ram-limit-gb 1' '' 1750 'build (mipsel)' cdk-walletd) || rc=$?
    { [ "$rc" = 0 ] && [ "$(printf '%s\n' "$out" | wc -l)" = 1 ] \
        && [ "$out" = "ci-jobvm: note: --ram-limit-gb 1 (1024 MiB) is below what the jobs of this run are known to need — about 1750 MiB ($nknown). Starting, as chosen: a job that writes past the limit dies of an I/O error" ]; } \
        || die "self-test: an explicit limit below the need does not start with a line that says so (rc=$rc: $out)"
    rc=0; out=$(nv 1 2048 '' "$nwhy" 13112 1750 'build (mipsel)' cdk-walletd) || rc=$?
    { [ "$rc" = 0 ] && [ "$out" = "$nholds" ]; } \
        || die "self-test: a limit that holds the need is not said to (rc=$rc: $out)"
    # with a scratch, its cap is the limit the need is held against — not the RAM mount's
    rc=0; out=$(SCRATCH_GB=2 SCRATCH_DIR=/scratch/ci-jobvm nv 1 512 '' "$nwhy" 13112 1750 'build (mipsel)' cdk-walletd) || rc=$?
    { [ "$rc" = 0 ] && case "$out" in *"the limit of 2048 MiB (--scratch-gb 2 (the layers on /scratch/ci-jobvm; the seed and the logs on the RAM mount)) holds it"*) true;; *) false;; esac; } \
        || die "self-test: with a scratch the need is not held against the scratch's cap (rc=$rc: $out)"
    rc=0; out=$(SCRATCH_GB=1 SCRATCH_DIR=/scratch/ci-jobvm nv 1 4096 '' "$nwhy" 13112 1750 'build (mipsel)' cdk-walletd) || rc=$?
    { [ "$rc" = 0 ] && case "$out" in *'note: --scratch-gb 1 (1024 MiB) is below what the jobs of this run are known to need'*'Starting, as chosen'*) true;; *) false;; esac; } \
        || die "self-test: a scratch cap below the need, chosen, is not said to be below it (rc=$rc: $out)"
    echo "ci-jobvm: self-test: with a scratch the measured need is held against the scratch's cap, and a chosen cap below it is said"
    # the need is the row ALONE, whatever --jobs says: one job VM at a time,
    # each layer deleted before the next VM boots (2026-12-07: a five-job
    # run held one job's 1846 MiB at the most, where the row × --jobs said
    # 8750). A run that multiplies them must fail here.
    for j in 2 5 50; do
        rc=0; out=$(nv "$j" 2048 '' "$nwhy" 13112 1750 'build (mipsel)' cdk-walletd) || rc=$?
        { [ "$rc" = 0 ] && [ "$out" = "$nholds" ]; } \
            || die "self-test: the need is not the row alone, whatever --jobs says — $j job(s) on a limit that holds the heaviest job's layer are refused, or said otherwise (rc=$rc: $out)"
    done
    case "$out" in *--jobs*) die "self-test: the need of a run is said as the row times --jobs again (got: $out)" ;; esac
    rc=0; out=$(nv 2 1750 '' "$nwhy" 13112 1750 'build (mipsel)' cdk-walletd) || rc=$?
    { [ "$rc" = 0 ] && case "$out" in *'about 1750 MiB'*'holds it'*) true;; *) false;; esac; } \
        || die "self-test: a limit equal to the need is refused (rc=$rc: $out)"
    rc=0; out=$(nv 3 2048 '' "$nwhy" 13112 0340 'test (VM)' tollgate-s3-rs) || rc=$?
    { [ "$rc" = 0 ] && case "$out" in *'about 340 MiB is known'*'wrote 0340 MiB'*) true;; *) false;; esac; } \
        || die "self-test: a row's MiB with a leading zero is read as octal (rc=$rc: $out)"
    rc=0; out=$(nv 4 4095 '' "$nwhy" 13112 4096 'x' core) || rc=$?
    { [ "$rc" = 1 ] && case "$out" in *'about 4096 MiB'*'Start anyway with --ram-limit-gb 4 (4096 MiB)'*) true;; *) false;; esac; } \
        || die "self-test: the flag a refusal names is not the smallest whole GiB that holds the need (rc=$rc: $out)"
    rc=0; out=$(nv 4 4096 '' "$nwhy" 13112 4097 'x' core) || rc=$?
    { [ "$rc" = 1 ] && case "$out" in *'about 4097 MiB'*'Start anyway with --ram-limit-gb 5 (5120 MiB)'*) true;; *) false;; esac; } \
        || die "self-test: a need one MiB over a whole GiB does not name the next GiB (rc=$rc: $out)"
    rc=0; out=$(nv 5 1024 '' "$nwhy" '' 1750 'build (mipsel)' cdk-walletd) || rc=$?
    { [ "$rc" = 1 ] && case "$out" in *'Memory available: ? MiB'*) true;; *) false;; esac; } \
        || die "self-test: a refusal without a reading of the memory available does not say so, in the place the reading goes (rc=$rc: $out)"
    # the factory's check as a whole: the image's manifest names the profile
    mkdir -p "$tmp/img"
    head -c 4096 /dev/zero > "$tmp/img/plain.qcow2"
    printf 'profile=%s\nlayer=project\n' unmeasured > "$tmp/img/golden-unmeasured.manifest"
    head -c 4096 /dev/zero > "$tmp/img/golden-unmeasured.qcow2"
    printf 'profile=%s\nlayer=project\n' cdk-walletd > "$tmp/img/golden-cdk.manifest"
    head -c 4096 /dev/zero > "$tmp/img/golden-cdk.qcow2"
    nrc() {
        # --self-test only. ram_need_check in a subshell: $1 the image, $2 --jobs, $3 the limit (MiB), $4 --ram-limit-gb ('' = the default), $5 the table (the stand-in by default)
        ( IMAGE=$1 JOBS=$2 RAM_LIMIT_MB=$3 RAM_LIMIT_GIVEN=$4 RAM_LIMIT_WHY=t RAM_AVAIL_MB=1 NEED_TSV=${5:-$needtab} ram_need_check ) 2>&1
    }
    rc=0; out=$(nrc "$tmp/img/golden-unmeasured.qcow2" 5 2048 '') || rc=$?
    { [ "$rc" = 0 ] && [ "$out" = "ci-jobvm: note: what the jobs of this run write is not measured — no row for profile unmeasured in $needtab" ]; } \
        || die "self-test: a profile without a row is not said to be unmeasured, and started (rc=$rc: $out)"
    rc=0; out=$(nrc "$tmp/img/plain.qcow2" 5 2048 '') || rc=$?
    { [ "$rc" = 0 ] && [ "$out" = "ci-jobvm: note: what the jobs of this run write is not measured — plain.qcow2 was not built by this tool, or its manifest names no profile: no row to hold the limit against" ]; } \
        || die "self-test: an image without a manifest naming a profile is not said to be unmeasured (rc=$rc: $out)"
    rc=0; out=$(nrc "$tmp/img/golden-unmeasured.qcow2" 5 2048 '' "$tmp/absent.tsv") || rc=$?
    { [ "$rc" = 0 ] && [ "$out" = "ci-jobvm: note: what the jobs of this run write is not measured — there is no table at $tmp/absent.tsv" ]; } \
        || die "self-test: a missing table is not said to be missing (rc=$rc: $out)"
    rc=0; out=$(nrc "$tmp/img/golden-cdk.qcow2" 5 2048 '') || rc=$?
    { [ "$rc" = 0 ] && case "$out" in 'ci-jobvm: what the jobs of this run write: about 1750 MiB is known'*'run 47834310873, 2026-12-07; need.tsv)) and the limit of 2048 MiB ('*') holds it') true;; *) false;; esac; } \
        || die "self-test: the factory does not start five jobs on a default limit that holds the heaviest job's layer (rc=$rc: $out)"
    rc=0; out=$(nrc "$tmp/img/golden-cdk.qcow2" 5 1024 '') || rc=$?
    { [ "$rc" = 1 ] && case "$out" in 'ci-jobvm: not starting: the layer limit of this run is 1024 MiB (t), below what its jobs are known to need'*) true;; *) false;; esac; } \
        || die "self-test: the factory does not refuse a default limit below the need of the image's profile (rc=$rc: $out)"
    rc=0; out=$(nrc "$tmp/img/golden-cdk.qcow2" 5 1024 6 "$needtab") || rc=$?
    { [ "$rc" = 0 ] && case "$out" in 'ci-jobvm: note: --ram-limit-gb 6 (1024 MiB) is below'*) true;; *) false;; esac; } \
        || die "self-test: the factory does not start on an explicit limit below the need, saying so (rc=$rc: $out)"
    rc=0; out=$(nrc "$tmp/img/golden-cdk.qcow2" 1 6144 6 "$tmp/need.bad.tsv") || rc=$?
    { [ "$rc" = 1 ] && [ "$out" = "ci-jobvm: not starting: the table of what jobs write cannot be read — $tmp/need.bad.tsv line 2: a row has 3 field(s), want 5: profile, MiB, job, run id, date. Fix it; a number nobody can check is neither a need nor 'not measured'. Nothing was mounted, minted or registered." ]; } \
        || die "self-test: a malformed table does not refuse the factory, with the line and why (rc=$rc: $out)"
    # ... and all of it before anything else happens in the factory (read
    # from the source): after the limit is chosen, before anything is asked
    # of GitHub, before the session label is announced, before the exit trap
    # arms, the mount is made or a configuration is minted.
    nl_r=$(body_of cmd_run | grep -n '^    ram_limit_resolve$' | cut -d: -f1) || true
    nl_n=$(body_of cmd_run | grep -n '^    ram_need_check$' | cut -d: -f1) || true
    nl_c=$(body_of cmd_run | grep -n '^    reg_credential required$' | cut -d: -f1) || true
    nl_a=$(body_of cmd_run | grep -n '^    announce_session_label ' | cut -d: -f1) || true
    nl_t=$(body_of cmd_run | grep -n '^    trap cleanup EXIT INT TERM$' | cut -d: -f1) || true
    nl_m=$(body_of cmd_run | grep -n ' ram_mount ' | cut -d: -f1) || true
    nl_j=$(body_of cmd_run | grep -n '^        if ! jit=' | cut -d: -f1) || true
    { [ -n "$nl_r" ] && [ -n "$nl_n" ] && [ -n "$nl_c" ] && [ -n "$nl_a" ] && [ -n "$nl_t" ] && [ -n "$nl_m" ] && [ -n "$nl_j" ] \
        && [ "$nl_r" -lt "$nl_n" ] && [ "$nl_n" -lt "$nl_c" ] && [ "$nl_c" -lt "$nl_a" ] && [ "$nl_a" -lt "$nl_t" ] && [ "$nl_t" -lt "$nl_m" ] && [ "$nl_m" -lt "$nl_j" ] \
        && [ "$(body_of cmd_run | grep -c 'ram_need_check')" = 1 ]; } \
        || die "self-test: the factory no longer holds its limit against the measured need before anything is asked of GitHub, announced, mounted or minted (lines: resolve $nl_r, check $nl_n, GitHub $nl_c, label $nl_a, trap $nl_t, mount $nl_m, mint $nl_j)"
    # what was said, and when: the layer of every VM on the mount before its
    # directory goes (teardown_vm); the mount's most once per run — at the
    # end of the factory, or on its exit path, before the mount is taken away
    nl_t=$(body_of teardown_vm | grep -n 'layer_size_line ' | cut -d: -f1) || true
    nl_m=$(body_of teardown_vm | grep -n 'rm -rf "\$dir"' | cut -d: -f1) || true
    { [ -n "$nl_t" ] && [ -n "$nl_m" ] && [ "$nl_t" -lt "$nl_m" ] && [ "$(body_of teardown_vm | grep -c 'layer_size_line ')" = 1 ]; } \
        || die "self-test: a VM's layer is no longer measured before its directory is deleted"
    nl_t=$(body_of cleanup | grep -n '^[[:space:]].*|| ram_peak_line$' | cut -d: -f1) || true
    nl_u=$(body_of cleanup | grep -n '^[[:space:]]*ram_unmount$' | cut -d: -f1) || true
    { [ -n "$nl_t" ] && [ -n "$nl_u" ] && [ "$nl_t" -lt "$nl_u" ] && [ "$(body_of cleanup | grep -c 'ram_peak_line')" = 1 ] \
        && [ "$(body_of cmd_run | grep -c '^[[:space:]]*ram_peak_line')" = 1 ]; } \
        || die "self-test: the mount's most is not said on the factory's exit path before the mount goes, and once at its end"
    echo "ci-jobvm: self-test: the table of what the heaviest measured job of a profile wrote is read — found, not found, and malformed in every way refused, the repository's own included; the need of a run is that row alone, whatever --jobs says (one job VM at a time) — a run that multiplies them fails here; a default limit below it refuses before anything is asked of GitHub, announced, mounted or minted, an explicit one starts and says so, an unmeasured profile is said to be one"

    # `clean` and `status` with both places, from a table written by hand: a
    # dead run's layer mount and what the old place holds are found; a mount
    # whose run is still going is left alone.
    mkdir -p "$tmp/ram" "$dead" "$tmp/ram/ci-jobvm-20260101T000000Z-1"
    : > "$tmp/ram/ci-jobvm-20260101T000000Z-1/serial.log"
    printf '%s\n' "ci-jobvm $dead tmpfs rw,relatime,size=2097152k,uid=997,gid=983,mode=700 0 0" > "$tmp/mounts"
    if [ "$(vm_count)" = 0 ]; then
        out=$(env "CI_JOBVM_RAM=$tmp/ram" "CI_JOBVM_RAM_MOUNT=$mntp" "CI_JOBVM_MOUNTS=$tmp/mounts" PATH="$stubm:$PATH" "$0" clean 2>&1)
        case "$out" in
            *"the layer mount $dead is in no process's mount table any more (its limit was 2048 MiB) — only its mount point was left, and it is gone"*"removed leftover layer $tmp/ram/ci-jobvm-20260101T000000Z-1/ (the old place)"*) ;;
            *) die "self-test: clean does not remove a dead run's layer mount and an old layer directory (got: $(printf '%s\n' "$out" | tr '\n' '|' | cut -c1-300))" ;;
        esac
        { [ ! -e "$dead" ] && [ ! -e "$tmp/ram/ci-jobvm-20260101T000000Z-1" ]; } || die "self-test: clean says it removed what it left"
        printf '%s\n' "ci-jobvm $live tmpfs rw,relatime,size=1048576k,uid=997,gid=983,mode=700 0 0" > "$tmp/mounts"
        out=$(env "CI_JOBVM_RAM=$tmp/ram" "CI_JOBVM_RAM_MOUNT=$mntp" "CI_JOBVM_MOUNTS=$tmp/mounts" PATH="$stubm:$PATH" "$0" clean 2>&1)
        case "$out" in
            *"left alone: the layer mount $live belongs to pid $$, which is still running"*) ;;
            *) die "self-test: clean does not leave a layer mount alone whose run is still going (got: $(printf '%s\n' "$out" | tr '\n' '|' | cut -c1-300))" ;;
        esac
        [ -d "$live" ] || die "self-test: clean removed the layer mount of a run that is still going"
    else
        echo "ci-jobvm: self-test: clean's layer-mount check skipped (a job VM is running)"
    fi
    mkdir -p "$dead"
    printf '%s\n' "ci-jobvm $live tmpfs rw,relatime,size=1048576k,uid=997,gid=983,mode=700 0 0" "ci-jobvm $dead tmpfs rw,relatime,size=2097152k,uid=997,gid=983,mode=700 0 0" > "$tmp/mounts"
    out=$(env CI_JOBVM_STORE=$tmp/dstore "CI_JOBVM_RAM=$tmp/ram" "CI_JOBVM_RAM_MOUNT=$mntp" "CI_JOBVM_MOUNTS=$tmp/mounts" PATH="$stub:$stubm:$PATH" "$0" status --repo Amperstrand/x 2>/dev/null)
    { case "$out" in
        *"layer mounts below $mntp — each the bounded tmpfs of one run (a factory, a dry run, a verification boot), in the mount namespace of its run:"*$'\n'"ci-jobvm:   $live: limit 1024 MiB, made by pid $$ (still running; nsenter -m -t $$ -- df -h $live shows its use)"*$'\n'"ci-jobvm:   $dead: limit 2048 MiB, made by a run that is gone; held by pid(s) — tools/ci-jobvm.sh clean"*$'\n'"ci-jobvm: the old layer place $tmp/ram: 0 leftover layer directories"*) true;; *) false;; esac; } \
        || die "self-test: status does not say where the layer mounts are, their limits and who made them (got: $(printf '%s\n' "$out" | grep -E 'layer|old place' | tr '\n' '|' | cut -c1-500))"
    : > "$tmp/mounts"
    mkdir -p "$tmp/ram/ci-jobvm-20260101T000000Z-2"
    out=$(env CI_JOBVM_STORE=$tmp/dstore "CI_JOBVM_RAM=$tmp/ram" "CI_JOBVM_RAM_MOUNT=$mntp" "CI_JOBVM_MOUNTS=$tmp/mounts" PATH="$stub:$stubm:$PATH" "$0" status --repo Amperstrand/x 2>/dev/null)
    case "$out" in
        *"layer mounts below $mntp"*"  none"*$'\n'"ci-jobvm: the old layer place $tmp/ram: 1 leftover layer director"*) ;;
        *) die "self-test: status does not say that no layer mount is held, nor what the old place holds (got: $(printf '%s\n' "$out" | grep -E 'layer|none|old place' | tr '\n' '|' | cut -c1-300))" ;;
    esac
    rm -rf "$mntp" "$tmp/ram/ci-jobvm-20260101T000000Z-2"
    echo "ci-jobvm: self-test: clean removes a dead run's layer mount and an old layer directory, and leaves a mount alone whose run is still going; status says where the layer mounts are, their limits and who made them, and what the old place holds"

    # A layer mount lives in its run's MOUNT namespace (`ip netns exec`
    # gives each run one of its own), which the root namespace does not see.
    # For real, as root: one made in another namespace and held by a process
    # of the VM user whose run is gone — found by the reading of status and
    # clean, taken away by clean, which kills that process.
    held=$RAM_MOUNT_PARENT/selftest-$$-999999999
    if [ "$(id -u)" = 0 ] && id "$VM_USER" >/dev/null 2>&1 && [ "$(vm_count)" = 0 ] && [ -z "$(CI_JOBVM_MOUNTS='' ram_mounts)" ] && command -v unshare >/dev/null && command -v setpriv >/dev/null; then
        mkdir -p "$held"
        ( unshare -m --propagation private sh -c '
              mount -t tmpfs -o size=65536k,mode=700 ci-jobvm "$1" || exit 1
              echo mounted
              exec setpriv --reuid='"$VM_USER"' --regid='"$VM_USER"' --clear-groups sleep 60' sh "$held" > "$tmp/ns.out" 2>&1 ) &
        i=0
        while [ "$i" -lt 50 ] && ! grep -qx mounted "$tmp/ns.out" 2>/dev/null; do sleep 0.1; i=$((i + 1)); done
        grep -qx mounted "$tmp/ns.out" 2>/dev/null || die "self-test: could not make a layer mount in another mount namespace (got: $(cat "$tmp/ns.out"))"
        { [ "$(findmnt -n -o SOURCE -T "$held" 2>/dev/null)" != ci-jobvm ] && ! mount | grep -qF " on $held "; } \
            || die "self-test: a layer mount made in another mount namespace shows in this one"
        out=$(ram_mounts | grep -F "$held ")
        { [ "$(printf '%s\n' "$out" | wc -l)" = 1 ] && printf '%s\n' "$out" | grep -q 'size=65536k'; } \
            || die "self-test: a layer mount made in another mount namespace is not found (got: $(printf '%s' "$out" | tr '\n' '|'))"
        [ -z "$(ram_mount_owner "$held")" ] || die "self-test: a mount whose name carries a dead pid is taken for a run that is still going"
        holders=$(ram_mount_holders "$held")
        [ -n "$holders" ] || die "self-test: the process holding a layer mount in another mount namespace is not found"
        for p in $holders; do
            [ "$(ps -o user= -p "$p" 2>/dev/null | tr -d ' ')" = "$VM_USER" ] || die "self-test: the holder of the test's layer mount is not the VM user's"
        done
        out=$(env "CI_JOBVM_RAM=$tmp/ram" "CI_JOBVM_RAM_MOUNT=$RAM_MOUNT_PARENT" "$0" clean 2>&1)
        # (parentheses in a `case` pattern do not match what they should — a grep, then)
        printf '%s\n' "$out" | grep -qE "removed leftover layer mount $held \\(its limit was 64 MiB\\): it was held by the run's own processes \\(pid [0-9]+\\), killed" \
            || die "self-test: clean does not take away a dead run's layer mount in another mount namespace (got: $(printf '%s\n' "$out" | grep -i 'layer' | tr '\n' '|' | cut -c1-400))"
        { [ ! -e "$held" ] && [ -z "$(ram_mount_holders "$held")" ] && ! mount | grep -qF " on $held "; } \
            || die "self-test: clean says it removed the layer mount, and it is still there"
        echo "ci-jobvm: self-test: a layer mount lives in its run's mount namespace, and is found there by the reading of status and clean; one held by a dead run's own process is taken away by clean, which kills that process"
    else
        echo "ci-jobvm: self-test: the layer mount in another mount namespace skipped (needs root, the VM user, no job VM and no layer mount)"
    fi

    # The real thing, as root: a tmpfs of the size asked, the VM user's, mode
    # 700 — found again by status's reading of the mounts, and gone with its
    # mount point once unmounted.
    if [ "$(id -u)" = 0 ] && id "$VM_USER" >/dev/null 2>&1; then
        (
            m=
            # a check that fails leaves no mount behind (and the trap must not fail itself: under set -e that would be the block's status)
            trap 'if [ -n "$m" ]; then umount "$m" 2>/dev/null || true; rmdir "$m" 2>/dev/null || true; fi; true' EXIT
            RAM_LIMIT_MB=1024 RAM_LIMIT_WHY='self-test'
            ram_mount "selftest-$(date +%s)-$$" || exit 1     # the name ends in the maker's pid, as a run's does
            m=$RAM_MOUNT
            line=$(findmnt -n -o FSTYPE,OPTIONS -T "$m")
            [ "${line%% *}" = tmpfs ] || exit 1
            case "$line" in *size=1048576k*) ;; *) exit 1 ;; esac
            case "$line" in *"uid=$(id -u "$VM_USER")"*) ;; *) exit 1 ;; esac
            case "$line" in *"gid=$(id -g "$VM_USER")"*) ;; *) exit 1 ;; esac
            case "$line" in *mode=700*) ;; *) exit 1 ;; esac
            case "$line" in *noswap*) ;; *) exit 1 ;; esac
            [ "$(stat -c '%U:%G %a' "$m")" = "$VM_USER:$VM_USER 700" ] || exit 1
            need_tmpfs_ram || exit 1
            mount_noswap "$m" || exit 1                 # and from the kernel's own mount table, as every process's has it
            ram_mounts | awk -v m="$m" '$1 == m' | grep -q noswap || exit 1
            opts=$(ram_mounts | awk -v m="$m" '$1 == m { $1 = ""; sub(/^ /, ""); print }')
            [ -n "$opts" ] && [ "$(ram_limit_of "$opts")" = 1024 ] || exit 1
            [ "$(ram_mount_owner "$m")" = "$$" ] || exit 1
            ram_mounts | awk -v m="$m" '$1 == m' | grep -q 'size=1048576k' || exit 1
            holders=$(ram_mount_holders "$m") && printf '%s\n' "$holders" | grep -qx "$$" || exit 1     # read whole first: under pipefail, a `grep -q` that stops early would fail the pipeline
            ram_unmount
            [ ! -e "$m" ] && ! mount | grep -qF " on $m " || exit 1
        ) || die "self-test: a real layer mount — a tmpfs of the size asked, the VM user's, mode 700, noswap as the kernel renders it — could not be made, found again and taken away"
        echo "ci-jobvm: self-test: a real layer mount is a tmpfs of the size asked, the VM user's, mode 700, noswap as the kernel renders it — found again by the reading status and clean use, and gone with its mount point once unmounted"
    else
        echo "ci-jobvm: self-test: the real layer mount skipped (needs root and the VM user)"
    fi

    # The dry run's fill probe, in its guest script: steps, each one written
    # and synced; after the package export; both outcomes rehearsed with the
    # stand-in for dd.
    sh -n "$tmp/dry" || die "self-test: the dry run's guest script with the fill probe does not parse under $(readlink -f /bin/sh)"
    grep -qF 'dd if=/dev/zero of="$fill/block" bs=1M count=256 oflag=append conv=notrunc,fsync 2>&1' "$tmp/dry" \
        || die "self-test: the fill probe does not append its step and sync it (oflag=append alone truncates)"
    grep -qF 'while [ "$written" -lt 2048 ]; do' "$tmp/dry" || die "self-test: the fill probe does not stop at the limit it is given"
    grep -qF 'echo "CI_JOBVM: probe fill: $written MiB written, then $msg"' "$tmp/dry" \
        || die "self-test: the fill probe does not say how much was written and what the failure was"
    l_pk=$(grep -n 'CI_JOBVM_IMAGE: packages end' "$tmp/dry" | cut -d: -f1)
    l_dd=$(grep -n 'dd if=/dev/zero' "$tmp/dry" | cut -d: -f1)
    grep -qE '^[[:space:]]*rm -f "?\$fill/block' "$tmp/dry" && die "self-test: the fill probe removes its file — the host could no longer read what was written"
    l_off=$(grep -n '^systemctl poweroff' "$tmp/dry" | tail -1 | cut -d: -f1)
    { [ -n "$l_pk" ] && [ -n "$l_dd" ] && [ -n "$l_off" ] && [ "$l_pk" -lt "$l_dd" ] && [ "$l_dd" -lt "$l_off" ]; } \
        || die "self-test: the fill probe is not after the package export and before the poweroff (lines $l_pk $l_dd $l_off)"
    grep -qxF 'CI_JOBVM: probe fill: 2048 MiB written, then no failure — the probe stops at 2048 MiB (the limit is 2048 MiB)' "$tmp/dry.out" \
        || die "self-test: the dry run's rehearsal does not report a fill probe that reached its cap (got: $(grep 'probe fill' "$tmp/dry.out"))"
    [ "$(cat "$tmp/dry.box/dd.count")" = 8 ] || die "self-test: the fill probe does not write 2048 MiB in 8 steps ($(cat "$tmp/dry.box/dd.count" 2>/dev/null) calls of dd)"
    rm -f "$tmp/dry.box/dd.count"
    DD_STUB_FAIL_AT=3 guest_script_rehearsal "$tmp/dry" "$stub"
    grep -qxF 'CI_JOBVM: probe fill: 512 MiB written, then Input/output error' "$tmp/dry.out" \
        || die "self-test: the dry run's rehearsal does not report a fill probe that failed on its third step (got: $(grep 'probe fill' "$tmp/dry.out"))"
    [ "$(cat "$tmp/dry.box/dd.count")" = 3 ] || die "self-test: a fill probe that fails does not stop at the failure ($(cat "$tmp/dry.box/dd.count" 2>/dev/null) calls of dd)"
    echo "ci-jobvm: self-test: the dry run's guest script fills its disk in synced steps and says how much was written and what the failure was — both outcomes rehearsed under $(readlink -f /bin/sh) with a stand-in for dd"

    # What the dry run's verdict makes of that line, from logs written by hand:
    # the rest of the log passes every other probe.
    cat > "$tmp/dry.base" <<'BASE'
CI_JOBVM: probe allow-api rc=0 http=200
CI_JOBVM: probe allow-github rc=0 http=200
CI_JOBVM: probe allow-debian rc=0 http=200
CI_JOBVM: probe deny-other rc=7 http=403
CI_JOBVM: probe deny-other-tls rc=7 http=000
CI_JOBVM: probe deny-host rc=7 http=403
CI_JOBVM: probe deny-lan rc=7 http=403
CI_JOBVM: probe deny-direct-github rc=7 http=000
CI_JOBVM: probe deny-direct-host rc=7 http=000
CI_JOBVM: probe deny-direct-github6 rc=7 http=000
CI_JOBVM: ipv6 global addresses: 0
CI_JOBVM: DRY DONE
BASE
    dry_fill() {
        # --self-test only. $1 = the probe's line as the guest prints it ('' =
        # none), $2 = the limit of the mount (MiB), $3 = how much the probe
        # writes at most (MiB), $4 = the most the mount held (MiB). The verdict
        # on a dry-run log that passes every other probe.
        { head -11 "$tmp/dry.base"; [ -z "$1" ] || printf '%s\r\n' "$1"; tail -1 "$tmp/dry.base"; } > "$tmp/dry.log"
        dry_verdict "$tmp/dry.log" '' "$2" "$3" "$4"
    }
    dry_expect() {
        # $1 = PASS or FAIL, $2 = what a FAIL must say; then the arguments of dry_fill.
        local want=$1 say=$2 rc=0 out
        shift 2
        out=$(dry_fill "$@" 2>&1) || rc=$?
        if [ "$want" = PASS ]; then
            { [ "$rc" = 0 ] && case "$out" in *'VERDICT: PASS'*) true;; *) false;; esac; } \
                || die "self-test: the dry run's verdict does not PASS a fill line it should (rc=$rc: $(printf '%s\n' "$out" | tail -1 | cut -c1-220))"
        else
            { [ "$rc" = 1 ] && case "$out" in *"VERDICT: FAIL"*"$say"*) true;; *) false;; esac; } \
                || die "self-test: the dry run's verdict does not FAIL with '$say' (rc=$rc: $(printf '%s\n' "$out" | tail -1 | cut -c1-220))"
        fi
    }
    out=$(dry_fill 'CI_JOBVM: probe fill: 1800 MiB written, then Input/output error' 2048 2048 1950) \
        && case "$out" in *"disk-fill probe: failed after 1800 MiB; the host saw at most 1950 MiB of 2048 MiB"*) true;; *) false;; esac \
        || die "self-test: the dry run's verdict does not say what the fill probe wrote and what the host saw (got: $(printf '%s\n' "$out" | tail -2 | tr '\n' '|'))"
    dry_expect PASS '' 'CI_JOBVM: probe fill: 1792 MiB written, then Input/output error' 2048 2048 2048     # as measured: the mount at its limit exactly is not over it
    dry_expect FAIL 'the disk-fill probe wrote 2300 MiB, over the 2048 MiB limit of the layer mount' 'CI_JOBVM: probe fill: 2300 MiB written, then Input/output error' 2048 2048 1950
    dry_expect FAIL "the disk-fill probe wrote 2048 MiB without failing although the layer mount's limit is 2048 MiB" 'CI_JOBVM: probe fill: 2048 MiB written, then no failure — the probe stops at 2048 MiB (the limit is 2048 MiB)' 2048 2048 1950
    dry_expect PASS '' 'CI_JOBVM: probe fill: 2048 MiB written, then no failure — the probe stops at 2048 MiB (the limit is 12288 MiB)' 12288 2048 2010
    dry_expect FAIL "the disk-fill probe failed at 300 MiB although the layer mount's limit is 12288 MiB (the probe stops at 2048 MiB)" 'CI_JOBVM: probe fill: 300 MiB written, then Input/output error' 12288 2048 2010
    dry_expect FAIL 'the guest did not report its disk-fill probe' 'CI_JOBVM: probe fill: could not make /ci-jobvm-probe-fill' 2048 2048 0
    dry_expect FAIL 'the guest did not report its disk-fill probe' '' 2048 2048 0
    dry_expect FAIL 'the layer mount held 2049 MiB at its most, over its 2048 MiB limit' 'CI_JOBVM: probe fill: 1800 MiB written, then Input/output error' 2048 2048 2049
    dry_expect FAIL "the host saw at most 268 MiB on the layer mount although the guest wrote 2048 MiB — the probe's writes did not all reach the mount" 'CI_JOBVM: probe fill: 2048 MiB written, then no failure — the probe stops at 2048 MiB (the limit is 12288 MiB)' 12288 2048 268
    dry_expect PASS '' 'CI_JOBVM: probe fill: 2048 MiB written, then no failure — the probe stops at 2048 MiB (the limit is 12288 MiB)' 12288 2048 2050
    echo "ci-jobvm: self-test: the dry run's verdict fails when the guest wrote past the limit, failed at or over it, should have failed and did not, failed before its cap under a larger limit, reported nothing — when the host saw more on the mount than the limit, or less than the guest wrote"
    # The lifetime itself, at its boundary: elapsed at the maximum lifetime to
    # the second; a single VM (a build, the dry run) has none.
    FACTORY_STARTED=1000 MAX_LIFETIME=60
    factory_lifetime_over 1059 && die "self-test: the factory's lifetime counts as elapsed one second early"
    factory_lifetime_over 1060 || die "self-test: the factory's lifetime is not elapsed at the maximum lifetime"
    FACTORY_STARTED=''
    factory_lifetime_over 999999 && die "self-test: a single VM — a build, the dry run — has a factory's lifetime"
    # What the factory does once its lifetime has elapsed, in wait_vm: an idle
    # VM is removed, as after the idle timeout; a VM that is running a job is
    # left to finish it. Both record why no VM follows. (A stand-in process
    # is the VM.)
    wait_fake() {
        # $1 = the fake VM's serial log ('': none), $2 = seconds since the factory started, $3 = its maximum lifetime
        local d=$tmp/wait-vm
        rm -rf "$d"; mkdir -p "$d"
        [ -z "$1" ] || printf '%b' "$1" > "$d/serial.log"
        sleep 2 &
        # globals, as in the factory itself: wait_vm records its decision in them
        QEMU_PID=$! FACTORY_STOP='' FACTORY_STARTED=$(( $(date +%s) - $2 ))
        IDLE_TIMEOUT=100000 VM_WATCHDOG=100000 MAX_LIFETIME=$3
        wait_vm "$d" > "$tmp/wait.out"
    }
    wait_fake '' 100 60
    { [ "${VM_RC:-}" = 143 ] && [ -n "$FACTORY_STOP" ]; } || die "self-test: an idle VM outlives the factory's maximum lifetime (VM_RC=${VM_RC:-?}, stop='$FACTORY_STOP')"
    case "$FACTORY_STOP" in *"maximum lifetime has elapsed (60 s)"*) true;; *) die "self-test: the factory does not say why it stops: $FACTORY_STOP";; esac
    wait_fake 'Running job: 1\r\n' 100 60
    { [ "${VM_RC:-}" = 0 ] && [ -n "$FACTORY_STOP" ]; } || die "self-test: a VM that is running a job was removed at the lifetime's end, or the factory forgot why it stops (VM_RC=${VM_RC:-?}, stop='$FACTORY_STOP')"
    # a VM that is within its lifetime, printing a package list as the dry run does
    wait_fake "Running job: 1\r\nCI_JOBVM_IMAGE: packages sha256 $(printf '%064d' 0) lines 257\r\nCI_JOBVM_IMAGE: packages QUJDREVGR0hJSktMTU5PUFFSU1RVVldYWVo=\r\nCI_JOBVM_IMAGE: packages end\r\n" 10 60
    { [ "${VM_RC:-}" = 0 ] && [ -z "$FACTORY_STOP" ]; } || die "self-test: a factory whose lifetime has not elapsed stops anyway (stop='$FACTORY_STOP')"
    grep -q '^Running job: 1' "$tmp/wait.out" || die "self-test: a VM's milestones are not echoed while the factory waits for it"
    grep -q '^CI_JOBVM_IMAGE: packages sha256' "$tmp/wait.out" || die "self-test: a package list's sha256 and count line is not echoed while the factory waits"
    ! grep -qE '^CI_JOBVM_IMAGE: packages (end|QUJD)' "$tmp/wait.out" || die "self-test: the package lines a VM prints are echoed to the console while the factory waits for it"
    FACTORY_STOP='' FACTORY_STARTED='' QEMU_PID='' IDLE_TIMEOUT=1800 MAX_LIFETIME=14400
    unset VM_WATCHDOG
    # What the factory does with that decision needs a namespace and a
    # tunnel, so this is read from the source: the lifetime is asked at the
    # top of every turn, and a factory that stopped starts no next VM.
    body_of cmd_run | grep -F 'FACTORY_STARTED=$(date +%s)' >/dev/null || die "self-test: the factory no longer marks when it started — its lifetime could never elapse"
    body_of cmd_run | grep -F 'if factory_lifetime_over "$(date +%s)"; then' >/dev/null || die "self-test: the factory no longer asks whether its lifetime has elapsed"
    body_of cmd_run | grep -F '[ -z "$FACTORY_STOP" ] || break' >/dev/null || die "self-test: a factory that reached its maximum lifetime goes on to start another VM"
    echo "ci-jobvm: self-test: the factory asks whether its lifetime has elapsed before every VM, and starts none after it (read from the source — the factory itself is not run here)"
    echo "ci-jobvm: self-test: at the end of the factory's maximum lifetime an idle VM goes and a VM running a job is left to finish it — and the factory says why it stops"
    # Local mode (`shell`): what travels, the guest script, the exit line, the layer.
    need_cmds git tar
    sl=$tmp/local
    rm -rf "$sl"; mkdir -p "$sl/repo"
    (
        cd "$sl/repo" || exit 1
        export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
        git -c init.defaultBranch=t init -q .
        printf 'target/\nignored.txt\n' > .gitignore
        printf 'tracked\n' > tracked.txt
        printf 'before\n' > modified.txt
        printf 'gone\n' > removed.txt
        git add .gitignore tracked.txt modified.txt removed.txt
        git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m one || exit 1
        printf 'after\n' > modified.txt                 # modified: travels as it is
        printf 'untracked\n' > untracked.txt            # untracked, not ignored: travels
        printf 'backslash\n' > 'we\ird.txt'             # a backslash in a name: the list is NUL-separated, not escaped
        printf 'ignored\n' > ignored.txt                # ignored: does not
        mkdir target; printf 'obj\n' > target/out.o     # ignored build output: does not
        rm removed.txt                                  # tracked, but gone from the work tree: nothing to copy
        # a repository inside the repository: git names the directory, and
        # what is inside is not this repository's
        mkdir nested
        ( cd nested && git -c init.defaultBranch=t init -q . && printf 'inner\n' > inner.txt && git add inner.txt \
            && git -c user.name=t -c user.email=t@example.invalid -c commit.gpgsign=false commit -q -m inner ) || exit 1
    )
    n=$(checkout_tar "$sl/repo" "$sl/checkout.tar" "$sl/list" 2>"$sl/tar.err") || die "self-test: the checkout tarball could not be made"
    [ ! -s "$sl/tar.err" ] || die "self-test: making the copy warns — the list is not read the way tar is told to (got: $(head -1 "$sl/tar.err" | cut -c1-120))"
    tar -tf "$sl/checkout.tar" | LC_ALL=C sort > "$sl/members"
    printf '%s\n' .gitignore modified.txt nested/ tracked.txt untracked.txt 'we\\ird.txt' | LC_ALL=C sort > "$sl/want"   # as tar -t lists it: a backslash escaped
    cmp -s "$sl/members" "$sl/want" \
        || die "self-test: the checkout tarball is not exactly the tracked, the modified and the untracked file — no ignored file, no ignored build output, nothing for a tracked file that is gone: got $(tr '\n' ' ' < "$sl/members")"
    { [ "$n" = 6 ] && [ ! -e "$sl/list" ]; } || die "self-test: checkout_tar does not say how many entries it made ($n), or leaves its list behind"
    mkdir "$sl/x"; tar -xf "$sl/checkout.tar" -C "$sl/x"
    [ "$(cat "$sl/x/modified.txt")" = after ] || die "self-test: a modified file does not travel as it is on disk"
    [ "$(cat "$sl/x/we\\ird.txt" 2>/dev/null)" = backslash ] || die "self-test: a file whose name holds a backslash does not travel (the list is read as escaped, not NUL-separated)"
    { [ -d "$sl/x/nested" ] && [ -z "$(ls -A "$sl/x/nested")" ]; } || die "self-test: a repository inside the repository travels with files in it — they are not this repository's"
    mkdir "$sl/plain"
    rc=0; out=$(checkout_tar "$sl/plain" "$sl/plain.tar" "$sl/plain.list" 2>&1) || rc=$?
    { [ "$rc" != 0 ] && case "$out" in *'--dir is not a git repository'*) true;; *) false;; esac && [ ! -e "$sl/plain.tar" ]; } \
        || die "self-test: a directory that is not a git repository was tarred for the VM, or refused without saying so (rc=$rc: $(printf '%s' "$out" | tail -1 | cut -c1-160))"
    # ... and one too large for the seed disc is refused before any VM exists.
    keep=$SHELL_TARBALL_MAX; SHELL_TARBALL_MAX=100
    rc=0; out=$(checkout_tar "$sl/repo" "$sl/big.tar" "$sl/big.list" 2>&1) || rc=$?
    SHELL_TARBALL_MAX=$keep
    { [ "$rc" != 0 ] && case "$out" in *'does not go onto the seed disc'*'over the 100'*) true;; *) false;; esac && [ ! -e "$sl/big.tar" ] && [ ! -e "$sl/big.list" ]; } \
        || die "self-test: a copy too large for the seed disc was not refused, saying so, without leaving its tarball (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160))"
    echo "ci-jobvm: self-test: the copy is the files git knows — tracked, modified and untracked travel as they are; an ignored file, ignored build output and a tracked file that is gone do not; a directory without a repository, or a copy too large for the seed disc, is refused, saying so"
    # A command's words reach the guest's sh as the words they were.
    printf 'set --%s%s%s%s%s\n' "$(sh_word "it's")" "$(sh_word 'a b')" "$(sh_word '$(x)')" "$(sh_word '')" "$(sh_word end)" > "$sl/words.sh"
    printf 'for a; do printf "%%s\\n" "$a"; done\n' >> "$sl/words.sh"
    w=$(sh "$sl/words.sh")
    [ "$w" = "$(printf "it's\na b\n\$(x)\n\nend\n")" ] || die "self-test: a command's word is not quoted to survive the guest's sh (got: $(printf '%s' "$w" | tr '\n' '|'))"
    echo "ci-jobvm: self-test: a command's words — a quote, a space, a substitution, an empty one — reach the guest's sh unchanged"
    # The guest script, both ways: it parses under /bin/sh, and has no runner
    # and no one-time configuration in it.
    guest_script_shell 3128 command cargo test > "$sl/cmd"
    guest_script_shell 3128 shell xterm-256color > "$sl/sh"
    for f in cmd sh; do
        sh -n "$sl/$f" || die "self-test: the local-mode guest script ($f) does not parse under $(readlink -f /bin/sh)"
        ! grep -qiE 'jit|run[.]sh|actions-runner|Runner[.]Listener|registration' "$sl/$f" \
            || die "self-test: the local-mode guest script ($f) speaks of the runner or of a one-time configuration: $(grep -iE 'jit|run[.]sh|actions-runner|Runner[.]Listener|registration' "$sl/$f" | sed -n '1{=;p;}' | tr '\n' ' ' | cut -c1-140)"
    done
    l_of() { grep -n -- "$2" "$sl/$1" | sed -n '1{s/:.*//;p;}' || true; }      # --self-test only: the line a pattern is on
    l_tar=$(l_of cmd 'tar --no-same-owner -xf'); l_set=$(l_of cmd '^set --'); l_run=$(l_of cmd 'runuser -u runner --')
    l_rc=$(l_of cmd '^echo "CI_JOBVM_SHELL: exit'); l_off=$(l_of cmd '^systemctl poweroff')
    l_mask=$(l_of cmd '^systemctl mask serial-getty@ttyS0[.]service')
    { [ -n "$l_tar" ] && [ -n "$l_set" ] && [ -n "$l_run" ] && [ -n "$l_rc" ] && [ -n "$l_off" ] && [ -n "$l_mask" ] \
        && [ "$l_mask" -lt "$l_run" ] && [ "$l_set" -lt "$l_run" ] && [ "$l_tar" -lt "$l_run" ] && [ "$l_run" -lt "$l_rc" ] && [ "$l_rc" -lt "$l_off" ]; } \
        || die "self-test: the command's guest script does not unpack the checkout before the command, run it as runner, say its status, and power off — in that order (lines: tar $l_tar, set $l_set, mask $l_mask, run $l_run, exit $l_rc, poweroff $l_off)"
    grep -qxF "set -- 'cargo' 'test'" "$sl/cmd" || die "self-test: the command's words are not in the guest script as they were given"
    grep -qF 'runuser -u runner -- env HOME=/home/runner USER=runner LOGNAME=runner PWD="$work"' "$sl/cmd" || die "self-test: the command does not run as runner, in the work directory"
    grep -qF ') 2>&1 | cat' "$sl/cmd" || die "self-test: the command's output does not go through a pipe — it would be given the console terminal to write to"
    l_rcw=$(l_of cmd '^  echo \$? >/run/ci-jobvm-shell[.]rc')
    { [ -n "$l_rcw" ] && [ "$l_run" -lt "$l_rcw" ] && [ "$l_rcw" -lt "$l_rc" ]; } || die "self-test: the status the guest reports is not taken from the command itself (lines: run $l_run, rc $l_rcw, exit $l_rc)"
    for v in https_proxy http_proxy HTTPS_PROXY HTTP_PROXY no_proxy NO_PROXY; do
        grep -qF "$v=\"\$$v\"" "$sl/cmd" || die "self-test: the command's guest script does not hand $v to the command"
    done
    grep -qF 'setsid "$agetty" --autologin runner --noclear --keep-baud 115200,38400,9600 ttyS0 xterm-256color </dev/null >/dev/null 2>&1' "$sl/sh" || die "self-test: the shell's guest script does not log runner in on the serial console"
    l_g=$(l_of sh '^setsid "\$agetty" --autologin runner'); l_po=$(l_of sh '^systemctl poweroff'); l_mask=$(l_of sh '^systemctl mask serial-getty@ttyS0[.]service')
    { [ -n "$l_g" ] && [ -n "$l_po" ] && [ -n "$l_mask" ] && [ "$l_mask" -lt "$l_g" ] && [ "$l_g" -lt "$l_po" ]; } \
        || die "self-test: the shell's guest script does not put the system's getty out of the way, offer the login, and power the VM off once it is left (lines: mask $l_mask, getty $l_g, poweroff $l_po)"
    ! grep -qE '^(ExecStart|ExecStopPost|Restart)=' "$sl/sh" || die "self-test: the shell's login is wired into the getty's unit — a drop-in there ended the VM before the shell came up, or kept agetty from its console (seen in real runs, 2026-12-06)"
    grep -qF 'cd /home/runner/work' "$sl/sh" || die "self-test: the shell does not start in the work directory"
    ! grep -qE '^stty ' "$sl/sh" || die "self-test: the shell sets a terminal size it was not given"
    guest_script_shell 3128 shell xterm-256color "40 120" > "$sl/sh40"
    grep -qxF 'stty rows 40 cols 120 2>/dev/null' "$sl/sh40" || die "self-test: the shell is not given the host terminal's size"
    for bad in "0 120" "40 0" "40" "40 120 9" "40;120" "a b" "40 -1"; do
        guest_script_shell 3128 shell xterm-256color "$bad" > "$sl/shbad"
        ! grep -qE '^stty ' "$sl/shbad" || die "self-test: a terminal size '$bad' was taken for one"
    done
    grep -qF 'export https_proxy="http://10.0.2.100:3128"' "$sl/sh" || die "self-test: the shell's login does not get the job's proxy"
    { [ "$(l_of sh 'tar --no-same-owner -xf')" -lt "$(l_of sh '^agetty=/usr/sbin/agetty')" ]; } || die "self-test: the shell's guest script offers the shell before the checkout is unpacked"
    echo "ci-jobvm: self-test: the local-mode guest scripts parse under $(readlink -f /bin/sh), with no runner and no one-time configuration; the checkout is unpacked before the command runs, before its status is said, before the VM powers off"
    # ... and they run to poweroff here, under /bin/sh, with stand-ins for what
    # needs a VM: the command finds the unpacked files and the proxy, and its
    # status is the line the host reads.
    stubl=$tmp/stubs-local
    mkdir -p "$stubl"
    for c in systemctl dmesg chown install mount umount; do
        printf '#!/bin/sh\necho "STUB %s $*"\nexit 0\n' "$c" > "$stubl/$c"; chmod +x "$stubl/$c"
    done
    # agetty's own output goes to the console it opens, not to what it was given: the stand-in reports on fd 3
    printf '#!/bin/sh\nprintf "STUB agetty %%s\\n" "$*" >&3\nexit 0\n' > "$stubl/agetty"; chmod +x "$stubl/agetty"
    printf '#!/bin/sh\nexec "$@"\n' > "$stubl/setsid"; chmod +x "$stubl/setsid"     # no controlling tty to give here
    printf '#!/bin/sh\necho "vdb cidata"\n' > "$stubl/lsblk"; chmod +x "$stubl/lsblk"
    printf '#!/bin/sh\nwhile [ $# -gt 0 ]; do [ "$1" = -- ] && { shift; exec "$@"; }; shift; done\nexit 99\n' > "$stubl/runuser"; chmod +x "$stubl/runuser"
    local_rehearsal() {
        # --self-test only. $1 = a rendered guest script, $2 = a box: the
        # script's system paths go into it, its console output to $2/out.
        # $3 = import: its import block too — the port a plain file holding
        # what a host would have written, and the image's ci-jobvm-import a
        # stand-in that records what it was given and takes the directory
        # ($3 = import-plain: no stand-in — an image without one).
        local extra=()
        rm -rf "$2"; mkdir -p "$2/seed" "$2/work"
        case "${3:-}" in
            import|import-plain)
                extra=(-e "s#/run/ci-jobvm-import#$2/ci-jobvm-import#g" -e "s#/home/runner/[.]ci-jobvm-import#$2/import-dir#g" \
                       -e "s#/dev/virtio-ports/$IMPORT_PORT#$2/virtio-import#g")
                { printf '%s\n%d\n' gh-hosts.yml "$(stat -c %s "$tmp/imports/a.txt")"; cat "$tmp/imports/a.txt"; printf 'END\n'; } > "$2/virtio-import"
                if [ "$3" = import ]; then
                    extra+=(-e "s#/usr/local/bin/ci-jobvm-import#$stubl/ci-jobvm-import#g")
                    printf '#!/bin/sh\nprintf "%%s\\n" "$1" > %s\nls -A "$1" > %s\nrm -rf "$1"\n' "$2/handler.args" "$2/handler.ls" > "$stubl/ci-jobvm-import"
                    chmod 755 "$stubl/ci-jobvm-import"
                else
                    rm -f "$stubl/ci-jobvm-import"
                fi ;;
        esac
        cp "$sl/checkout.tar" "$2/seed/$SHELL_TARBALL"
        # the second serial line is a file here: each line said on it is
        # appended — a serial port keeps what was said, a file's `>` would not
        sed -e "s#exec >/dev/console 2>&1#exec >$2/out 2>\&1#" -e "s#/home/runner/work#$2/work#g" -e "s#/run/ci-jobvm-seed#$2/seed#g" \
            -e "s#/etc/profile[.]d#$2/etc/profile.d#g" -e "s#/run/ci-jobvm-shell[.]rc#$2/rc#g" -e "s#>/dev/ttyS1#>>$2/ttyS1#g" -e "s#/dev/ttyS1#$2/ttyS1#g" \
            -e "s#^agetty=/usr/sbin/agetty#agetty=$stubl/agetty#" "${extra[@]}" "$1" > "$2/run"
        : > "$2/ttyS1"
        PATH="$stubl:$PATH" sh "$2/run" </dev/null 3>"$2/agetty.args" || true
    }
    guest_script_shell 3128 command sh -c 'cat modified.txt; pwd; echo "proxy $https_proxy"; test ! -e ignored.txt && test ! -e target/out.o && echo no-ignored; exit 3' 'arg with space' > "$sl/cmd.run"
    local_rehearsal "$sl/cmd.run" "$sl/boxc"
    grep -q 'STUB systemctl poweroff' "$sl/boxc/out" || { echo "ci-jobvm: self-test: the command's guest script never reached poweroff; its output:"; sed 's/^/    /' "$sl/boxc/out"; die "self-test: (output above)"; }
    ! grep -qiE 'Bad substitution|not found|No such file|nonexistent' "$sl/boxc/out" || die "self-test: the command's guest script stumbles where it runs: $(grep -iE 'Bad substitution|not found|No such file|nonexistent' "$sl/boxc/out" | sed -n '1p' | cut -c1-160)"
    for line in after "proxy http://10.0.2.100:3128" no-ignored "CI_JOBVM_SHELL: exit 3"; do
        grep -qxF -- "$line" "$sl/boxc/out" || die "self-test: the command's rehearsal does not print '$line'"
    done
    grep -qxF "$sl/boxc/work" "$sl/boxc/out" || die "self-test: the command does not run in the work directory"
    [ "$(shell_exit_code "$sl/boxc/out")" = 3 ] || die "self-test: the host does not read the command's status off the console the rehearsal produced"
    local_rehearsal "$sl/sh" "$sl/boxs"
    { [ "$(cat "$sl/boxs/agetty.args" 2>/dev/null)" = 'STUB agetty --autologin runner --noclear --keep-baud 115200,38400,9600 ttyS0 xterm-256color' ]; } \
        || { echo "ci-jobvm: self-test: the shell's guest script never offered the login as runner, on the console, with the host's terminal type; its output:"; sed 's/^/    /' "$sl/boxs/out"; die "self-test: (output above; agetty was given: $(cat "$sl/boxs/agetty.args" 2>/dev/null))"; }
    l1=$(grep -n 'STUB systemctl stop serial-getty@ttyS0.service' "$sl/boxs/out" | sed -n '1{s/:.*//;p;}')
    l2=$(grep -n 'CI_JOBVM: shell — runner is logged in' "$sl/boxs/out" | sed -n '1{s/:.*//;p;}')
    l3=$(grep -n 'CI_JOBVM: the login on ttyS0 ended' "$sl/boxs/out" | sed -n '1{s/:.*//;p;}')
    l4=$(grep -n 'STUB systemctl poweroff' "$sl/boxs/out" | sed -n '1{s/:.*//;p;}')
    { [ -n "$l1" ] && [ -n "$l2" ] && [ -n "$l3" ] && [ -n "$l4" ] && [ "$l1" -lt "$l2" ] && [ "$l2" -lt "$l3" ] && [ "$l3" -lt "$l4" ]; } \
        || die "self-test: the shell's rehearsal does not stop the system's getty, say the login is offered, wait for it to end, then power off — in that order (lines $l1 $l2 $l3 $l4)"
    grep -qxF 'CI_JOBVM: the login on ttyS0 ended (status 0) — the VM powers off' "$sl/boxs/out" || die "self-test: the shell's rehearsal does not say how the login ended"
    { [ "$(cat "$sl/boxs/ttyS1" 2>/dev/null)" = 'CI_JOBVM_LOGIN: exit 0' ]; } || die "self-test: the shell's rehearsal does not tell the shell's status on the second serial line (said: $(cat "$sl/boxs/ttyS1" 2>/dev/null))"
    l5=$(l_of sh '^echo "CI_JOBVM_LOGIN: exit')
    { [ -n "$l5" ] && [ "$l_g" -lt "$l5" ] && [ "$l5" -lt "$l_po" ]; } || die "self-test: the shell's guest script does not tell the shell's status after the login and before it powers off (lines: getty $l_g, status $l5, poweroff $l_po)"
    grep -qxF 'echo "CI_JOBVM_LOGIN: exit $rc" >/dev/ttyS1 2>/dev/null || true' "$sl/sh" || die "self-test: the shell's status is not told on the second serial line"
    ! grep -qiE 'Bad substitution|not found|No such file|nonexistent' "$sl/boxs/out" || die "self-test: the shell's guest script stumbles where it runs: $(grep -iE 'Bad substitution|not found|No such file|nonexistent' "$sl/boxs/out" | sed -n '1p' | cut -c1-160)"
    grep -qxF "cd $sl/boxs/work" "$sl/boxs/etc/profile.d/ci-jobvm-shell.sh" || die "self-test: the login the rehearsal writes does not start in the work directory"
    echo "ci-jobvm: self-test: both local-mode guest scripts run to poweroff under $(readlink -f /bin/sh) with stand-ins — the command reads the unpacked files in the work directory with the proxy, and the host reads its status (3) off the console"
    # ... and with imports: the same scripts, with the import block between
    # the checkout and what the VM is for. Nothing of an import is in them —
    # not its path, not its bytes: only how many. The block's receiver is
    # Python 3, written by the tool: as rendered, it compiles.
    mkdir -p "$tmp/imports"
    printf 'a credential fixture\n' > "$tmp/imports/a.txt"
    python3 -c 'import os, sys; open(sys.argv[1], "wb").write(os.urandom(300000))' "$tmp/imports/random.bin"
    IMPORTS=("a.txt=$tmp/imports/a.txt" "random.bin=$tmp/imports/random.bin")
    guest_script_shell 3128 command true > "$sl/cmdi"
    guest_script_shell 3128 shell xterm-256color > "$sl/shi"
    IMPORTS=("gh-hosts.yml=$tmp/imports/a.txt")
    guest_script_shell 3128 command true > "$sl/cmdi1"
    guest_script_shell 3128 command cat /home/runner/.ci-jobvm-import/gh-hosts.yml > "$sl/cmdi2"
    IMPORTS=()
    for f in cmdi shi cmdi1 cmdi2; do
        sh -n "$sl/$f" || die "self-test: the local-mode guest script with imports ($f) does not parse under $(readlink -f /bin/sh)"
        ! grep -qF "$tmp/imports" "$sl/$f" || die "self-test: the path of an import is in the guest script ($f) — it is the host's, not the seed disc's"
    done
    l_tari=$(l_of cmdi 'tar --no-same-owner -xf'); l_impi=$(l_of cmdi '^mkdir -m 700 /run/ci-jobvm-import$')
    l_csi=$(l_of cmdi 'CI_JOBVM: command starts'); l_runi=$(l_of cmdi 'runuser -u runner -- env HOME=/home/runner USER=runner LOGNAME=runner PWD=')
    l_hli=$(l_of cmdi '/usr/local/bin/ci-jobvm-import "\$import_dir"')
    { [ -n "$l_tari" ] && [ -n "$l_impi" ] && [ -n "$l_hli" ] && [ -n "$l_csi" ] && [ -n "$l_runi" ] \
        && [ "$l_tari" -lt "$l_impi" ] && [ "$l_impi" -lt "$l_hli" ] && [ "$l_hli" -lt "$l_csi" ] && [ "$l_csi" -lt "$l_runi" ]; } \
        || die "self-test: the guest does not take its imports between the checkout and the command — the image's handler in between (lines: tar $l_tari, import $l_impi, handler $l_hli, command starts $l_csi, run $l_runi)"
    l_imph=$(l_of shi '^mkdir -m 700 /run/ci-jobvm-import$'); l_gh=$(l_of shi '^setsid "\$agetty" --autologin runner')
    { [ -n "$l_imph" ] && [ -n "$l_gh" ] && [ "$l_imph" -lt "$l_gh" ]; } || die "self-test: the guest does not take its imports before the shell's login is offered (lines: import $l_imph, getty $l_gh)"
    sed -n "/^cat > \/run\/ci-jobvm-import\/receive.py <<'PY'\$/,/^PY\$/p" "$sl/cmdi" | sed '1d;$d' > "$sl/receive.py"
    python3 -m py_compile "$sl/receive.py" || die "self-test: the import receiver, as the guest script renders it, does not compile"
    grep -qF 'echo "CI_JOBVM_IMPORT: done" >/dev/ttyS1 2>/dev/null || true' "$sl/cmdi1" || die "self-test: the guest does not say on its second serial line that its imports are done"
    # Both ends of the import protocol, as the tool runs them, against each
    # other: the host's sender (send_imports) and the guest's receiver (as
    # rendered above). The port stands in for a virtio-serial one — a pty,
    # relayed at once, both ways, to the socket the sender connects to — and
    # the sender starts half a second late, as a host that has not connected
    # yet. (Both were seen in real VMs, 2026-12-27: the guest read its port
    # before the host connected and took the empty answer for an end; and
    # what the host wrote just before it hung up was dropped — hence a word
    # from the guest for every file, and one at the end.)
    cat > "$sl/port.py" <<'PORT'
import os, pty, socket, subprocess, sys, threading, tty
sock, receiver, outdir, log = sys.argv[1:5]
master, slave = pty.openpty()
tty.setraw(slave)                         # bytes as they are, both ways
sname = os.ttyname(slave)
os.close(slave)                           # the receiver is to be the one holding the guest's end
srv = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
srv.bind(sock)
srv.listen(1)
srv.settimeout(60)
with open(log, "wb") as l:
    r = subprocess.Popen([sys.executable, receiver, sname, outdir, "60"], stdin=subprocess.DEVNULL, stdout=l, stderr=subprocess.STDOUT)
try:
    conn, _ = srv.accept()
except socket.timeout:
    r.kill(); r.wait(); conn = None
    print("the sender never connected"); sys.exit(3)
def put(fd, data):
    while data:
        data = data[os.write(fd, data):]
def to_guest():
    while True:
        d = conn.recv(65536)
        if not d:
            return
        put(master, d)
def to_host():
    while True:
        try:
            d = os.read(master, 65536)
        except OSError:
            return                         # the receiver is gone: its end is closed
        if d:
            conn.sendall(d)
threads = [threading.Thread(target=to_guest, daemon=True), threading.Thread(target=to_host, daemon=True)]
for t in threads:
    t.start()
rc = r.wait(timeout=90)
try:
    conn.shutdown(socket.SHUT_RDWR)
except OSError:
    pass
for t in threads:
    t.join(timeout=5)
conn.close()
srv.close()
print("receiver exit %d" % rc)
sys.exit(rc)
PORT
    mkdir -p "$sl/proto"
    python3 "$sl/port.py" "$sl/proto/import.sock" "$sl/receive.py" "$sl/proto/dir" "$sl/proto/log" > "$sl/proto/bridge.out" 2>&1 &
    bridge=$!
    sleep 0.5
    IMPORTS=("a.txt=$tmp/imports/a.txt" "random.bin=$tmp/imports/random.bin")
    rc=0; said=$(send_imports "$sl/proto" 2>"$sl/proto/sender.err") || rc=$?
    IMPORTS=()
    rc2=0; wait "$bridge" || rc2=$?
    { [ "$rc" = 0 ] && [ "$rc2" = 0 ]; } \
        || { echo "ci-jobvm: self-test: the host's sender said:"; sed 's/^/    /' "$sl/proto/sender.err"; [ -f "$sl/proto/log" ] && { echo "ci-jobvm: self-test: the guest's receiver said:"; sed 's/^/    /' "$sl/proto/log"; }; \
             sed 's/^/    /' "$sl/proto/bridge.out"; die "self-test: (output above) the host's sender and the guest's receiver did not get through the import protocol (sender $rc, port $rc2)"; }
    a_n=$(stat -c %s "$tmp/imports/a.txt"); r_n=$(stat -c %s "$tmp/imports/random.bin")
    cmp -s "$tmp/imports/a.txt" "$sl/proto/dir/a.txt" && cmp -s "$tmp/imports/random.bin" "$sl/proto/dir/random.bin" \
        || die "self-test: what the guest received is not the bytes the host sent"
    [ "$(stat -c %a "$sl/proto/dir/a.txt")" = 600 ] && [ "$(stat -c %a "$sl/proto/dir/random.bin")" = 600 ] \
        || die "self-test: an import is not the VM user's private file in the VM"
    for line in "CI_JOBVM: import a.txt: $a_n bytes" "CI_JOBVM: import random.bin: $r_n bytes" "CI_JOBVM: imports received: 2 file(s)"; do
        grep -qxF -- "$line" "$sl/proto/log" || die "self-test: the guest's receiver does not say '$line' (said: $(tr '\n' '|' < "$sl/proto/log"))"
    done
    [ -z "$said" ] || die "self-test: the sender writes to its output: $said"
    [ "$(cat "$sl/proto/sender.err")" = "ci-jobvm: imports sent after boot: 2 file(s) — a.txt ($a_n bytes); random.bin ($r_n bytes)" ] \
        || die "self-test: the host's sender does not say what it sent — how many files, by name and by size, and nothing else (said: $(cat "$sl/proto/sender.err"))"
    ! grep -rq 'credential fixture' "$sl/proto/sender.err" "$sl/proto/log" "$sl/proto/bridge.out" \
        || die "self-test: what an import holds is in a word of the protocol"
    echo "ci-jobvm: self-test: the host's sender and the guest's receiver get the import protocol through to each other — two files, one of 300000 bytes, whole and private; a word per file, one at the end; nothing of what they hold in any log"
    # ... and the block runs to the command here, under /bin/sh: the guest
    # says on its second serial line that it reads its port, takes what came,
    # lets the image's handler act on it as the VM user, and the handler's
    # directory is gone before the command starts.
    local_rehearsal "$sl/cmdi1" "$sl/boxi" import
    grep -q 'STUB systemctl poweroff' "$sl/boxi/out" || { echo "ci-jobvm: self-test: the guest script with imports never reached poweroff; its output:"; sed 's/^/    /' "$sl/boxi/out"; die "self-test: (output above)"; }
    ! grep -qiE 'Bad substitution|not found|No such file|nonexistent' "$sl/boxi/out" || die "self-test: the guest script with imports stumbles where it runs: $(grep -iE 'Bad substitution|not found|No such file|nonexistent' "$sl/boxi/out" | sed -n '1p' | cut -c1-160)"
    l1=$(grep -n 'CI_JOBVM: imports wanted: 1 file(s); asking' "$sl/boxi/out" | sed -n '1{s/:.*//;p;}')
    l2=$(grep -n "CI_JOBVM: import gh-hosts.yml: $a_n bytes" "$sl/boxi/out" | sed -n '1{s/:.*//;p;}')
    l3=$(grep -n 'CI_JOBVM: imports handled by the image' "$sl/boxi/out" | sed -n '1{s/:.*//;p;}')
    l4=$(grep -n 'CI_JOBVM: command starts' "$sl/boxi/out" | sed -n '1{s/:.*//;p;}')
    l5=$(grep -n 'STUB systemctl poweroff' "$sl/boxi/out" | sed -n '1{s/:.*//;p;}')
    { [ -n "$l1" ] && [ -n "$l2" ] && [ -n "$l3" ] && [ -n "$l4" ] && [ -n "$l5" ] && [ "$l1" -lt "$l2" ] && [ "$l2" -lt "$l3" ] && [ "$l3" -lt "$l4" ] && [ "$l4" -lt "$l5" ]; } \
        || die "self-test: the guest's rehearsal does not ask, take, hand over, start the command and power off — in that order (lines $l1 $l2 $l3 $l4 $l5)"
    { [ "$(cat "$sl/boxi/ttyS1" 2>/dev/null)" = "$(printf 'CI_JOBVM_IMPORT: ready\nCI_JOBVM_IMPORT: done')" ]; } \
        || die "self-test: the guest does not say on its second serial line that it reads its import port, and that it is done (said: $(cat "$sl/boxi/ttyS1" 2>/dev/null | tr '\n' '|'))"
    { [ "$(cat "$sl/boxi/handler.args" 2>/dev/null)" = "$sl/boxi/import-dir" ] && [ "$(cat "$sl/boxi/handler.ls" 2>/dev/null)" = 'gh-hosts.yml' ]; } \
        || die "self-test: the image's handler is not given the directory of what arrived, and that alone (got: $(cat "$sl/boxi/handler.args" 2>/dev/null); in it: $(cat "$sl/boxi/handler.ls" 2>/dev/null | tr '\n' ' '))"
    { [ ! -e "$sl/boxi/import-dir" ] && [ ! -e "$sl/boxi/ci-jobvm-import" ]; } || die "self-test: the directory of what arrived, or the receiver's place, is still there after the imports"
    { [ "$(tail -n 2 "$sl/boxi/virtio-import")" = "$(printf 'OK gh-hosts.yml\nBYE')" ]; } \
        || die "self-test: the guest does not answer the host: a word for the file, and one at the end (last lines: $(tail -n 2 "$sl/boxi/virtio-import" | tr '\n' '|'))"
    # an image without a handler: what arrived is the command's, where it was put
    local_rehearsal "$sl/cmdi2" "$sl/boxj" import-plain
    for line in "CI_JOBVM: note: this image has no ci-jobvm-import — the 1 file(s) are in $sl/boxj/import-dir for the command" 'a credential fixture' 'CI_JOBVM_SHELL: exit 0'; do
        grep -qxF -- "$line" "$sl/boxj/out" || { echo "ci-jobvm: self-test: an image without a handler: the rehearsal does not print '$line'; its output:"; sed 's/^/    /' "$sl/boxj/out"; die "self-test: (output above)"; }
    done
    echo "ci-jobvm: self-test: the guest script with imports runs to poweroff under $(readlink -f /bin/sh) — it says on its second serial line that it reads its port, takes what came as the VM user's private files, hands them to the image's handler as the VM user, answers the host per file, and the command starts after; an image without a handler leaves them to the command"
    # The exit line: there → its code, the last one; absent, malformed, or not a
    # status a process can have → a failure, never a code.
    printf 'CI_JOBVM: checkout: 4 entries\r\nhello\r\nCI_JOBVM_SHELL: exit 3\r\n' > "$sl/c1"
    [ "$(shell_exit_code "$sl/c1")" = 3 ] || die "self-test: the host does not read a status the console reports"
    printf 'CI_JOBVM_SHELL: exit 0\nCI_JOBVM_SHELL: exit 254\r\n' > "$sl/c2"
    [ "$(shell_exit_code "$sl/c2")" = 254 ] || die "self-test: the host does not take the last status the console reports"
    for bad in 'hello\r\n' 'CI_JOBVM_SHELL: exit\r\n' 'CI_JOBVM_SHELL: exit abc\r\n' 'CI_JOBVM_SHELL: exit 256\r\n' 'x CI_JOBVM_SHELL: exit 0\r\n'; do
        printf "$bad" > "$sl/c3"
        rc=0; out=$(shell_exit_code "$sl/c3" 2>"$sl/c3.err") || rc=$?
        { [ "$rc" = 1 ] && [ -z "$out" ] && grep -q 'without reporting' "$sl/c3.err"; } \
            || die "self-test: the host took '$bad' for a status, or refused it without saying so (rc=$rc: $out)"
    done
    : > "$sl/c3"
    rc=0; out=$(shell_exit_code "$sl/c3" 2>"$sl/c3.err") || rc=$?
    { [ "$rc" = 1 ] && [ -z "$out" ]; } || die "self-test: an empty console gives a status (rc=$rc: $out)"
    # a shell's: the same, under its own tag, on its own line
    printf 'CI_JOBVM_LOGIN: exit 3\r\n' > "$sl/c4"
    [ "$(shell_exit_code "$sl/c4" CI_JOBVM_LOGIN)" = 3 ] || die "self-test: the host does not read a shell's status off its second serial line"
    printf 'CI_JOBVM_SHELL: exit 3\r\n' > "$sl/c4"
    rc=0; out=$(shell_exit_code "$sl/c4" CI_JOBVM_LOGIN 2>/dev/null) || rc=$?
    { [ "$rc" = 1 ] && [ -z "$out" ]; } || die "self-test: a command's status line is taken for a shell's (rc=$rc: $out)"
    echo "ci-jobvm: self-test: the host exits with the status the console reports — and refuses an absent, malformed or impossible one"
    # The console on the host's stdout: whole lines, without the CR, each
    # once, from the guest's first line on — and, for a command, nothing
    # after its exit line.
    mkdir -p "$sl/cons" "$sl/cons2"
    printf 'kernel line\r\nkernel line 2\r\nCI_JOBVM: boot complete\r\nout 1\r\nCI_JOBVM_SHELL: exit 4\r\nshutting down\r\n' > "$sl/cons/serial.log"
    CONSOLE_SEEN=0 CONSOLE_ON='' CONSOLE_DONE='' CONSOLE_STOP='CI_JOBVM_SHELL: exit '
    # (called in this shell, its output to a file: what it remembers it keeps in CONSOLE_*, and a $(…) would be another shell)
    shell_console "$sl/cons" > "$sl/cons.out1"
    printf 'later\r\n' >> "$sl/cons/serial.log"
    shell_console "$sl/cons" > "$sl/cons.out2"
    { [ "$(cat "$sl/cons.out1")" = "$(printf 'CI_JOBVM: boot complete\nout 1\nCI_JOBVM_SHELL: exit 4')" ] && [ ! -s "$sl/cons.out2" ]; } \
        || die "self-test: the console is not shown from the guest's first line to the command's exit line, and not past it (got: $(cat "$sl/cons.out1" "$sl/cons.out2" | tr '\n' '|'))"
    : > "$sl/cons2/serial.log"
    CONSOLE_SEEN=0 CONSOLE_ON='' CONSOLE_DONE='' CONSOLE_STOP=''
    take() { shell_console "$sl/cons2" > "$sl/cons2.out"; a=$(cat "$sl/cons2.out"); }     # in this shell, likewise
    take
    [ -z "$a" ] || die "self-test: an empty console prints something"
    printf 'kernel\r\n' >> "$sl/cons2/serial.log"
    take
    [ -z "$a" ] || die "self-test: the kernel's boot log is shown"
    printf 'CI_JOBVM: one\r\npartial' >> "$sl/cons2/serial.log"
    take
    [ "$a" = 'CI_JOBVM: one' ] || die "self-test: a line the guest has not finished is shown (got: $(printf '%s' "$a" | tr '\n' '|'))"
    printf ' line\r\nCI_JOBVM: two\r\n' >> "$sl/cons2/serial.log"
    take
    [ "$a" = "$(printf 'partial line\nCI_JOBVM: two')" ] || die "self-test: a finished line is not shown once, whole, without its CR (got: $(printf '%s' "$a" | tr '\n' '|'))"
    echo "ci-jobvm: self-test: the console is shown whole-line by whole-line, without the serial CR, each line once, from the guest's first line — and a command's up to its exit line"
    # The layer goes with the VM — on the disk under the store, or in
    # memory, on the layer mount of the run's own, as a job VM's is: with
    # --layer-tmpfs, or with an import (an import is a credential, and where
    # the VM writes it is no place on a disk); never in the old place. Nothing
    # in local mode talks to GitHub; the namespace and the tunnel gate it
    # like every other command that boots a VM. (Read from the source for the
    # command; the decision itself, and the refusals of the mount, are run.)
    case "$SHELL_RUNS" in "$STORE"/*) ;; *) die "self-test: a local-mode VM's layer is not under the store ($SHELL_RUNS)";; esac
    case "$SHELL_RUNS" in "$RAM"|"$RAM"/*|"$RAM_MOUNT_PARENT"|"$RAM_MOUNT_PARENT"/*) die "self-test: a local-mode VM's layer is in tmpfs ($SHELL_RUNS)";; esac
    body_of cmd_shell | grep -F 'dir=$SHELL_RUNS/$id' >/dev/null || die "self-test: a local-mode VM's directory is not under $SHELL_RUNS"
    ! body_of cmd_shell | grep -qE '\$RAM([^_A-Z]|$)' || die "self-test: local mode uses the old layer place"
    body_of cmd_shell | grep -F 'if shell_layer_in_ram; then' >/dev/null || die "self-test: a local-mode VM's layer is not put in memory by the one decision"
    l_t=$(body_of cmd_shell | grep -n -F 'trap cleanup EXIT INT TERM' | sed -n '1{s/:.*//;p;}'); l_m=$(body_of cmd_shell | grep -n -F 'ram_mount ' | sed -n '1{s/:.*//;p;}')
    { [ -n "$l_t" ] && [ -n "$l_m" ] && [ "$l_t" -lt "$l_m" ]; } || die "self-test: a local-mode VM's layer mount is made before the exit trap is armed to take it away"
    body_of cmd_shell | grep -F 'ram_unmount' >/dev/null && body_of cleanup | grep -F 'ram_unmount' >/dev/null || die "self-test: the memory a local-mode VM's layer held is not given back on the way out, and on a signal too"
    body_of cleanup | grep -F 'rm -f "$SHELL_RUNS/$CUR_ID.tmpfs.pid"' >/dev/null || die "self-test: the one-at-a-time marker of a layer in memory outlives the VM on the way out"
    SHELL_TMPFS='' IMPORTS=()
    shell_layer_in_ram && die "self-test: a session without imports and without --layer-tmpfs has its layer in memory"
    SHELL_TMPFS=1; shell_layer_in_ram || die "self-test: --layer-tmpfs does not put the layer in memory"
    SHELL_TMPFS=''; IMPORTS=(a=/x); shell_layer_in_ram || die "self-test: an import does not put the layer in memory"
    SHELL_TMPFS=1; shell_layer_in_ram || die "self-test: --layer-tmpfs with an import does not put the layer in memory"
    SHELL_TMPFS='' IMPORTS=()
    # Imports go in when the guest says it reads its port — then, and only
    # then — and a VM whose imports could not be sent is ended: its command
    # never runs without them. Never an argument of anything, never a log
    # line, never the seed disc: the list reaches the sender on a descriptor,
    # and the seed disc is made from the checkout alone.
    body_of wait_shell_vm | grep -F 'grep -aq "^CI_JOBVM_IMPORT: ready" "$dir/shell-status.log"' >/dev/null || die "self-test: imports are sent before the guest says it reads its port"
    body_of wait_shell_vm | grep -F 'send_imports "$dir" || reason=' >/dev/null || die "self-test: a VM whose imports could not be sent is not ended"
    # (on descriptor 3 alone: the list is the heredoc of that descriptor —
    # its one line there, and nowhere else in the sender)
    l_l1=$(body_of send_imports | grep -n -F '3<<LIST' | cut -d: -f1); l_l2=$(body_of send_imports | grep -n -x 'LIST' | cut -d: -f1)
    l_li=$(body_of send_imports | grep -n -F '${IMPORTS[@]}' | cut -d: -f1)
    { [ -n "$l_l1" ] && [ -n "$l_l2" ] && [ "$l_l1" -lt "$l_l2" ] && [ "$l_li" = "$((l_l1 + 1))" ]; } \
        || die "self-test: the list of imports does not reach the sender on a descriptor of its own, and nowhere else (lines: $l_l1 $l_li $l_l2)"
    ! body_of send_imports | grep -qE '^( *)printf .*(IMPORTS|path|data)|^( *)echo .*(IMPORTS|path|data)|logger' || die "self-test: the sender writes the list of imports to its output"
    ! body_of make_seed | grep -qF 'IMPORTS' || die "self-test: an import goes onto the seed disc"
    body_of cmd_shell | grep -F 'teardown_vm "$dir" no-log' >/dev/null || die "self-test: a local-mode VM's layer is not removed when it ends, or its console is kept in the store"
    body_of cmd_shell | grep -F 'rmdir "$SHELL_RUNS"' >/dev/null && body_of cleanup | grep -F 'rmdir "$SHELL_RUNS"' >/dev/null \
        || die "self-test: the directory holding local-mode layers is not taken away when it is empty — on the way out, and on a signal too"
    ! body_of cmd_shell | grep -qE 'mint_jit|reg_gh|deregister|jit_request_body|REG_TOKEN|GH_TOKEN|image_for_repo' \
        || die "self-test: local mode speaks to GitHub: $(body_of cmd_shell | grep -nE 'mint_jit|reg_gh|deregister|jit_request_body|REG_TOKEN|GH_TOKEN|image_for_repo' | sed -n '1{=;p;}' | tr '\n' ' ' | cut -c1-140)"
    sed -n '/^    dry-run|run|image-build|shell)$/,/^    esac$/p' "$0" | grep -q 'need_tunnel' || die "self-test: shell no longer runs inside the CI namespace, or is no longer gated on the tunnel"
    body_of cmd_shell | grep -F 'start_proxy "$port"' >/dev/null || die "self-test: a local-mode VM is not put behind the egress proxy"
    body_of cmd_shell | grep -F 'shell_exit_code "$dir/shell-status.log" CI_JOBVM_LOGIN' >/dev/null || die "self-test: a shell's status is not read from the VM's second serial line — a VM ended another way would pass for a shell left"
    body_of cmd_shell | grep -F 'check_image_chain "$IMAGE"' >/dev/null || die "self-test: local mode does not check that the image sits on the core it was built on"
    [ "$SHELL_LIFETIME" = 3600 ] || die "self-test: a local-mode VM's default maximum lifetime is not one hour ($SHELL_LIFETIME s)"
    { [ "$BOOT_TIMEOUT" = 120 ] && body_of wait_shell_vm | grep -F '"$BOOT_TIMEOUT"' >/dev/null; } \
        || die "self-test: a local-mode VM that has not reached its start-up script is not ended two minutes after boot"
    echo "ci-jobvm: self-test: a local-mode VM's layer is on disk under the store — or, with an import or --layer-tmpfs, on the run's own bounded mount in memory — and goes with the VM on every exit path; its console is not kept; nothing in local mode talks to GitHub; the namespace, the tunnel and the proxy gate it like a job; imports go in only once the guest says it reads its port, and a VM without them is ended"
    # The command line: what is refused, and where.
    for args in "shell" "shell --dir x" "shell --profile p --" "dry-run --dir x" "dry-run -- true" "run --repo o/r -- true"; do
        # shellcheck disable=SC2086
        rc=0; "$0" $args >/dev/null 2>&1 || rc=$?
        [ "$rc" = 2 ] || die "self-test: '$args' was not refused as a usage error (rc=$rc)"
    done
    for form in "-- true" "--smp 2 --mem 2048"; do
        # shellcheck disable=SC2086
        rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" shell --profile "$HERE/ci-jobvm-profiles/tollgate-s3-rs.sh" --dir . $form 2>&1 >/dev/null) || rc=$?
        { [ "$rc" != 2 ] && case "$out" in *'no CI network'*) true;; *) false;; esac; } \
            || die "self-test: 'shell … $form' did not pass the option check and stop at the namespace — a command, and no -- at all, are both well-formed (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160))"
    done
    rc=0; out=$("$0" --help 2>&1) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'shell --profile FILE [--dir CHECKOUT]'*'-- COMMAND…'*'lost with it'*'125'*) true;; *) false;; esac; } \
        || die "self-test: the usage does not say how shell is used, what becomes of changes made in the VM, or its exit code (rc=$rc)"
    echo "ci-jobvm: self-test: shell without a profile, a \"--\" with nothing after it, and --dir or -- on another command are usage errors; a command — or no \"--\" at all — passes the option check and stops at the namespace when there is none"
    for args in "run --repo o/r --import a=f -- true" "run --repo o/r --layer-tmpfs -- true" "dry-run --dir x --import a=f" "dry-run --dir x --layer-tmpfs -- true" "image build --profile p --import a=f" "shell --import" "shell --profile p --dir . --ram-limit-gb 2 -- true"; do
        # shellcheck disable=SC2086
        rc=0; "$0" $args >/dev/null 2>&1 || rc=$?
        [ "$rc" = 2 ] || die "self-test: '$args' was not refused as a usage error (rc=$rc)"
    done
    for form in "--layer-tmpfs -- true" "--layer-tmpfs --ram-limit-gb 2 -- true" "--import a=b -- true" "--import a=b --ram-limit-gb 2 -- true"; do
        rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" shell --profile "$HERE/ci-jobvm-profiles/tollgate-s3-rs.sh" --dir . $form 2>&1 >/dev/null) || rc=$?
        { [ "$rc" != 2 ] && case "$out" in *'no CI network'*) true;; *) false;; esac; } \
            || die "self-test: 'shell … $form' did not pass the option check and stop at the namespace (rc=$rc: $(printf '%s' "$out" | sed -n '1p' | cut -c1-160))"
    done
    rc=0; out=$(env CI_JOBVM_NS=ci-jobvm-self-test-none "$0" shell --profile "$HERE/ci-jobvm-profiles/tollgate-s3-rs.sh" --dir . --import a=b --ram-limit-gb 1.5 -- true 2>&1 >/dev/null) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--ram-limit-gb must'*) true;; *) false;; esac; } \
        || die "self-test: --ram-limit-gb 1.5 on a shell with an import was not refused as a fraction (rc=$rc)"
    rc=0; out=$("$0" --help 2>&1) || rc=$?
    { [ "$rc" = 2 ] && case "$out" in *'--import NAME=FILE'*'--layer-tmpfs'*'every time it boots'*) true;; *) false;; esac; } \
        || die "self-test: the usage does not say what --import and --layer-tmpfs are for (rc=$rc)"
    # --import NAME=FILE: a plain name, a readable regular file of at most
    # IMPORT_MAX_BYTES, a name given once — every refusal says which and why.
    printf 'x=y\n' > "$tmp/imports/x=y"
    head -c "$IMPORT_MAX_BYTES" /dev/zero > "$tmp/imports/exactly-max"
    head -c $((IMPORT_MAX_BYTES + 1)) /dev/zero > "$tmp/imports/too-big"
    for good in "a.txt=$tmp/imports/a.txt" "x=$tmp/imports/x=y" "a.b_c-d+e=$tmp/imports/a.txt" "random.bin=$tmp/imports/random.bin" "max=$tmp/imports/exactly-max"; do
        out=$(import_ok "$good" 2>&1) || die "self-test: --import '$good' was refused: $out"
    done
    import_names_unique "a=$tmp/imports/a.txt" "b=$tmp/imports/a.txt" || die "self-test: two imports of different names are taken for one name given twice"
    for bad in "a/b=$tmp/imports/a.txt" "a b=$tmp/imports/a.txt" "..=$tmp/imports/a.txt" ".=$tmp/imports/a.txt" "a.txt=" "=$tmp/imports/a.txt" "a.txt=$tmp/imports" \
               "a.txt=$tmp/imports/no-such-file" "a.txt=$tmp/imports/too-big" "a.txt" "" "a.txt=$tmp/imports/a.txt"$'\n'"more"; do
        rc=0; out=$(import_ok "$bad" 2>&1) || rc=$?
        { [ "$rc" = 1 ] && [ -n "$out" ]; } || die "self-test: --import '$(printf '%q' "$bad")' was taken for an import, or refused without a word (rc=$rc)"
    done
    import_names_unique "a=$tmp/imports/a.txt" "a=$tmp/imports/random.bin" && die "self-test: a name given twice in --import is not refused"
    # ... before anything is made: no layer mount, no proxy, no VM comes
    # before the last import is checked (read from the source: running it
    # needs a namespace and a tunnel).
    l_io=$(body_of cmd_shell | grep -n -F 'import_ok "$spec" || exit 2' | sed -n '1{s/:.*//;p;}')
    l_rm=$(body_of cmd_shell | grep -n -F 'ram_mount ' | sed -n '1{s/:.*//;p;}'); l_sp=$(body_of cmd_shell | grep -n -F 'start_proxy "$port"' | sed -n '1{s/:.*//;p;}')
    l_sv=$(body_of cmd_shell | grep -n -F 'start_vm "$dir"' | sed -n '1{s/:.*//;p;}')
    { [ -n "$l_io" ] && [ -n "$l_rm" ] && [ -n "$l_sp" ] && [ -n "$l_sv" ] && [ "$l_io" -lt "$l_rm" ] && [ "$l_io" -lt "$l_sp" ] && [ "$l_io" -lt "$l_sv" ]; } \
        || die "self-test: something is made before the imports are checked (lines: check $l_io, mount $l_rm, proxy $l_sp, VM $l_sv)"
    echo "ci-jobvm: self-test: --import is shell's alone, NAME=FILE with a plain NAME, a readable regular FILE of at most $IMPORT_MAX_BYTES bytes, each name once — refused before anything is made, saying which and why; --layer-tmpfs and an import put the layer in memory, where --ram-limit-gb applies"
    if command -v genisoimage >/dev/null 2>&1 && command -v xorriso >/dev/null 2>&1; then
        cp "$tmp/dry" "$tmp/user-data"; printf 'instance-id: t\n' > "$tmp/meta-data"
        printf 'not a tarball, but a file of that name\n' > "$tmp/$SHELL_TARBALL"
        make_seed "$tmp"
        xorriso -indev "$tmp/seed.iso" -ls 2>/dev/null | grep -qiE 'user.?data' \
            && echo "ci-jobvm: self-test: seed ISO built and lists user-data"
        xorriso -indev "$tmp/seed.iso" -ls 2>/dev/null | grep -qi 'checkout[.]tar' \
            && echo "ci-jobvm: self-test: a checkout tarball in a job directory rides on the seed disc"
        [ ! -e "$tmp/user-data" ] && [ ! -e "$tmp/$SHELL_TARBALL" ] && echo "ci-jobvm: self-test: the plain user-data file and the tarball are removed after seeding"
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
    # The CI network of a SECOND machine (2026-12-07): its address in the
    # tunnel and its key are this machine's own (CI_JOBVM_WG_ADDR,
    # CI_JOBVM_WG_KEY), checked before anything is made. `net-up` is run
    # here as this tool runs it — through stand-ins for ip, wg and curl,
    # first in PATH, so that nothing touches this host's own namespace —
    # and what it would have done is read back. As root only: net-up's own
    # entry point refuses otherwise.
    if [ "$(id -u)" = 0 ]; then
        netn=$tmp/net; mkdir -p "$netn/bin" "$netn/etc-netns" "$netn/key"
        printf 'stand-in key\n' > "$netn/key/wgci.key"
        printf 'second machine key\n' > "$netn/key/second.key"
        cat > "$netn/bin/ip" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >> "$NET_RECORD/ip.args"
printf '%s\n' "ip $*" >> "$NET_RECORD/calls"
case "$1 $2" in
    'netns list') [ ! -e "$NET_RECORD/added" ] || echo ci-jobvm ;;
    'link show') exit 1 ;;
    'netns add') : > "$NET_RECORD/added" ;;
esac
exit 0
EOS
        cat > "$netn/bin/wg" <<'EOS'
#!/bin/sh
printf '%s\n' "$*" >> "$NET_RECORD/wg.args"
printf '%s\n' "wg $*" >> "$NET_RECORD/calls"
exit 0
EOS
        printf '#!/bin/sh\nexit 0\n' > "$netn/bin/curl"
        chmod +x "$netn/bin/"*
        netup() {
            # --self-test only: `net-up` with the stand-ins first in PATH.
            # $1 = CI_JOBVM_WG_ADDR ('' = the default), $2 = CI_JOBVM_WG_KEY
            # (a path), $3 = CI_JOBVM_NETNS_DIR.
            local out rc=0
            rm -f "$netn/ip.args" "$netn/wg.args" "$netn/calls" "$netn/added" "$netn/rc"
            out=$(env NET_RECORD="$netn" CI_JOBVM_WG_ADDR="$1" CI_JOBVM_WG_KEY="$2" CI_JOBVM_NETNS_DIR="$3" PATH="$netn/bin:$PATH" "$0" net-up 2>&1) || rc=$?
            printf '%s\n' "$rc" > "$netn/rc"   # the exit of the child: a command substitution is a subshell
            printf '%s\n' "$out"
        }
        netrc() { cat "$netn/rc" 2>/dev/null || printf '?'; }
        realres="/etc/netns/$NS/resolv.conf"
        before=$(stat -c '%Y %s' "$realres" 2>/dev/null || printf none)
        exp=$(for d in $WG_DNS; do printf 'nameserver %s\n' "$d"; done)
        hubline='set wgci peer 3cleVsgwwwutvW9jS8sMU3efcHUrgyENLBS66TBb5gE= endpoint inr2.cashu.exchange:51823 allowed-ips 0.0.0.0/0 persistent-keepalive 25'

        # The first machine, as before: its key, the hub's pinned key, its
        # address, one route — and the tunnel made in the host's own
        # namespace, moved into the CI namespace, and only then addressed.
        out=$(netup '' "$netn/key/wgci.key" "$netn/etc-netns")
        ipargs=$(cat "$netn/ip.args" 2>/dev/null) || ipargs=
        wgargs=$(cat "$netn/wg.args" 2>/dev/null) || wgargs=
        {
            printf '%s\n' "$out" | grep -qFx 'ci-jobvm: namespace ci-jobvm is up: its only route is wgci -> inr2.cashu.exchange:51823, as 10.99.2.2' &&
            printf '%s\n' "$ipargs" | grep -qFx 'link add wgci type wireguard' &&
            printf '%s\n' "$wgargs" | grep -qFx "set wgci private-key $netn/key/wgci.key" &&
            printf '%s\n' "$wgargs" | grep -qFx "$hubline" &&
            printf '%s\n' "$ipargs" | grep -qFx 'link set wgci netns ci-jobvm' &&
            printf '%s\n' "$ipargs" | grep -qFx 'netns exec ci-jobvm ip addr add 10.99.2.2/32 dev wgci' &&
            [ "$(printf '%s\n' "$ipargs" | grep -c ' route add ')" = 1 ] &&
            printf '%s\n' "$ipargs" | grep -qFx 'netns exec ci-jobvm ip route add default dev wgci'
        } || die "self-test: the first machine's tunnel is not brought up as before — its key, the hub's pinned key, its address, one default route (rc=$(netrc); $out | $ipargs | $wgargs)"
        # One record for both commands, so that their order can be read.
        calls=$(cat "$netn/calls" 2>/dev/null) || calls=
        l_add=$(printf '%s\n' "$calls" | grep -nFx 'ip link add wgci type wireguard' | cut -d: -f1)
        l_peer=$(printf '%s\n' "$calls" | grep -nFx "wg $hubline" | cut -d: -f1)
        l_move=$(printf '%s\n' "$calls" | grep -nFx 'ip link set wgci netns ci-jobvm' | cut -d: -f1)
        l_addr=$(printf '%s\n' "$calls" | grep -nFx 'ip netns exec ci-jobvm ip addr add 10.99.2.2/32 dev wgci' | cut -d: -f1)
        {
            [ -n "$l_add" ] && [ -n "$l_move" ] && [ -n "$l_addr" ] &&
            [ "$l_add" -lt "$l_peer" ] && [ "$l_peer" -lt "$l_move" ] && [ "$l_move" -lt "$l_addr" ]
        } || die "self-test: the tunnel is no longer made and given its keys in the host's own namespace, moved into the CI namespace, and only then addressed"

        # A second machine: ITS address and ITS key, and nothing of the first.
        out=$(netup 10.99.3.9 "$netn/key/second.key" "$netn/etc-netns")
        ipargs=$(cat "$netn/ip.args" 2>/dev/null) || ipargs=
        wgargs=$(cat "$netn/wg.args" 2>/dev/null) || wgargs=
        {
            printf '%s\n' "$ipargs" | grep -qFx 'netns exec ci-jobvm ip addr add 10.99.3.9/32 dev wgci' &&
            ! printf '%s\n' "$ipargs$wgargs$out" | grep -q '10\.99\.2\.2' &&
            printf '%s\n' "$wgargs" | grep -qFx "set wgci private-key $netn/key/second.key" &&
            printf '%s\n' "$wgargs" | grep -qFx "$hubline" &&
            printf '%s\n' "$out" | grep -qF ', as 10.99.3.9'
        } || die "self-test: a second CI machine's tunnel is not brought up with ITS address and ITS key (CI_JOBVM_WG_ADDR, CI_JOBVM_WG_KEY) (rc=$(netrc); $out | $ipargs | $wgargs)"

        # The namespace's resolvers where `ip netns exec` reads them — and
        # the host's own file, of the host's own namespace, untouched.
        [ "$(cat "$netn/etc-netns/ci-jobvm/resolv.conf" 2>/dev/null)" = "$exp" ] \
            || die "self-test: the namespace's resolvers are not written where ip netns exec reads them (CI_JOBVM_NETNS_DIR)"
        after=$(stat -c '%Y %s' "$realres" 2>/dev/null || printf none)
        [ "$before" = "$after" ] \
            || die "self-test: the self-test touched the host's own $realres — CI_JOBVM_NETNS_DIR is not honoured everywhere net-up writes"

        # Refused before anything is made: an address that is not an IPv4
        # address, and a machine without a key (told what to register, and
        # for which address).
        for bad in not-an-address 10.99.2.300 fe80::1; do
            out=$(netup "$bad" "$netn/key/wgci.key" "$netn/etc-netns")
            {
                [ "$(netrc)" = 1 ] && [ ! -e "$netn/ip.args" ] && [ ! -e "$netn/wg.args" ] && [ ! -e "$netn/added" ] &&
                printf '%s\n' "$out" | grep -qFx "ci-jobvm: CI_JOBVM_WG_ADDR is not an IPv4 address: '$bad' — nothing was made"
            } || die "self-test: CI_JOBVM_WG_ADDR='$bad' is not refused before anything is made (rc=$(netrc); $out)"
        done
        out=$(netup 10.99.3.9 "$netn/key/absent.key" "$netn/etc-netns")
        {
            [ "$(netrc)" = 1 ] && [ ! -e "$netn/ip.args" ] && [ ! -e "$netn/added" ] &&
            printf '%s\n' "$out" | grep -qFx "ci-jobvm: no client key at $netn/key/absent.key — create it (wg genkey) and register its public key as a /32 peer for 10.99.3.9 on the hub's wgci (one address per CI machine)"
        } || die "self-test: a machine without a tunnel key is not told what to register on the hub, and for which address (rc=$(netrc); $out)"
        after=$(stat -c '%Y %s' "$realres" 2>/dev/null || printf none)
        [ "$before" = "$after" ] \
            || die "self-test: the self-test touched the host's own $realres"
        echo "ci-jobvm: self-test: the CI network is brought up with this machine's own address and key (CI_JOBVM_WG_ADDR, CI_JOBVM_WG_KEY; one address per CI machine) and neither a wrong address nor a missing key makes anything; the hub's key pinned; one route; made in the host's namespace, moved in, then addressed; the namespace's resolvers where ip netns exec reads them, the host's own file untouched"
    else
        echo "ci-jobvm: self-test: second-machine net-up checks skipped (not root: net-up's own entry point refuses)"
    fi
    trap 'rm -rf "$tmp"' EXIT
    log "self-test finished"
}

# --- golden images: a core, and one layer per project --------------------------
#
# A profile declares what a job VM for a project contains: feature flags, the
# dependencies it adds, and — only where it differs from the core — versions.
#   PROFILE_LAYER     core | project (default: project)
#   PROFILE_FEATURES  feature flags, space-separated: rust cargo-tools pcsclite
#                     crates-cache
#   PROFILE_PACKAGES  apt packages beyond the features (a core: its base set)
#   PROFILE_RUST_TOOLCHAIN, _COMPONENTS, _TARGETS   parameters of `rust`;
#                     PROFILE_RUST_TOOLCHAIN=repo means the channel of the
#                     repository's own rust-toolchain.toml, read at
#                     PROFILE_PROJECT_REF (an exact version only)
#   PROFILE_RUST_EXTRA_TOOLCHAINS  other exact versions to install as well
#   PROFILE_CARGO_INSTALL          parameters of `cargo-tools`: name@X.Y.Z,
#                     the exact version built into the image (a bare name is
#                     refused: it builds whatever is latest)
#   PROFILE_PROJECT_URL, _REF      parameters of `crates-cache`; the URL also
#                     names the repository an image is for (`run --repo` finds
#                     the image by it)
#   PROFILE_RUNNER_VERSION, _SHA256  core only: the runner every image shares
# The core image holds what projects share and is built once. A project image
# is a delta on it — only what differs — and records which core it was built
# on; it refuses to run on any other.
#
# The manifest says what the image CONTAINS, not what the profile asked for:
# the installed package set (golden-<profile>.packages, by sha256), every
# cargo tool by its exact version, and the commit the crates cache was filled
# from — all three read back from what the build VM itself reported.
#
# Every image records the toolchain it was built with in
# /etc/ci-jobvm/toolchain and carries tools/ci-jobvm-check-toolchain.sh as
# /usr/local/bin/ci-jobvm-check-toolchain: what a job runs after checkout to
# see that the toolchain rustup picks for its repository is that one.

feature_list() { echo "rust cargo-tools pcsclite crates-cache go docker opencode"; }

feature_apt() {
    # The apt packages a feature needs. Dies on an unknown feature, so a typo
    # in a profile cannot become an image that silently lacks something.
    # go installs nothing from apt: Debian's golang-go is 1.24, and the pinned
    # toolchain comes from go.dev/dl (guest_go_install) — a distro's Go would
    # not be the one the repository's manifest names.
    case "$1" in
        rust|cargo-tools|crates-cache|go|opencode) ;;
        pcsclite) echo libpcsclite-dev ;;
        # docker.io is the daemon alone on Debian 13: the CLI is docker-cli,
        # a Recommends of it — and nothing here installs recommends.
        docker) echo docker.io docker-cli docker-buildx ;;
        *) die "unknown feature '$1' (known: $(feature_list))" ;;
    esac
}

token_ok() { case "$1" in ''|*[!A-Za-z0-9._+-]*) return 1 ;; esac; }
list_ok() { local t; for t in $1; do token_ok "$t" || return 1; done; }
version_ok() { case "$1" in ''|[!0-9]*|*[!0-9.]*|*..*|*.) return 1 ;; esac; }
sha256_ok() { case "$1" in ''|*[!0-9a-f]*) return 1 ;; esac; [ ${#1} -eq 64 ]; }
go_version_ok() {
    # $1 = PROFILE_GO_VERSION. MAJOR.MINOR.PATCH, nothing else: the form of
    # the official tarball's name (go1.26.10.linux-amd64.tar.gz) — a version
    # without its patch could name no file to verify.
    version_ok "$1" && [ "${1//[^.]}" = ".." ]
}
has_word() { case " $1 " in *" $2 "*) return 0 ;; esac; return 1; }
union_words() { local w; printf '%s' "$1"; for w in $2; do has_word "$1" "$w" || printf ' %s' "$w"; done; }
missing_words() { local w; for w in $2; do has_word "$1" "$w" || printf '%s ' "$w"; done; }
cargo_tool_ok() {
    # $1 = an entry of PROFILE_CARGO_INSTALL. It is name@MAJOR.MINOR.PATCH —
    # the crate and the exact version built into the image — or refused: a
    # bare name builds whatever is latest, and the manifest could not then
    # say what the image contains. The name is the binary the image reports
    # the version of. Status 0 when it is well formed.
    local name=${1%%@*} ver=${1#*@}
    [ "$ver" != "$1" ] || return 1
    case "$name" in ''|[!A-Za-z_]*|*[!A-Za-z0-9_-]*) return 1 ;; esac
    case "$ver" in ''|[!0-9]*|*[!0-9.]*|*..*|*.) return 1 ;; esac
    [ "${ver//[^.]}" = ".." ]
}

load_profile() {
    # $1 = profile file. Sources it and checks every value: declared and well
    # formed, or empty. A token that reaches a guest script is a plain token.
    local p=$1 f t first
    # Nothing of a profile loaded before may survive into this one.
    unset PROFILE_NAME PROFILE_LAYER PROFILE_FEATURES PROFILE_PACKAGES PROFILE_RUST_TOOLCHAIN \
        PROFILE_RUST_COMPONENTS PROFILE_RUST_TARGETS PROFILE_RUST_EXTRA_TOOLCHAINS PROFILE_CARGO_INSTALL \
        PROFILE_PROJECT_URL PROFILE_PROJECT_REF PROFILE_RUNNER_VERSION PROFILE_RUNNER_SHA256 PROFILE_BUILD_HOOK \
        PROFILE_GO_VERSION PROFILE_GO_SHA256 PROFILE_OPENCODE_VERSION PROFILE_OPENCODE_SHA256 \
        RUST_TOOLCHAIN_SOURCE RUST_TOOLCHAIN_BLOB RUST_TOOLCHAIN_VERSION
    # A profile declares itself first — its first line that says anything
    # is PROFILE_NAME — and a file that does not is refused before any of
    # its lines run. (Seen 2026-12-27: a build hook left among the profiles
    # was loaded as one by --self-test's glob — a hook is a list of the
    # guest's build steps, and there they ran on the host.)
    [ -r "$p" ] || die "no profile at $p"
    first=$(grep -vE '^[[:space:]]*(#|$)' "$p" | head -n 1 || true)
    case "$first" in
        PROFILE_NAME=*) ;;
        *) die "not a profile: $p does not begin with PROFILE_NAME (a build hook is named by a profile's PROFILE_BUILD_HOOK, and is never loaded as a profile)" ;;
    esac
    # shellcheck source=/dev/null
    . "$p"
    PROFILE_FILE=$p
    PROFILE=$(basename "$p" .sh)
    PROFILE_LAYER=${PROFILE_LAYER:-project}
    case "$PROFILE_LAYER" in core|project) ;; *) die "$p: PROFILE_LAYER must be core or project" ;; esac
    # A project's own build steps, beyond its features and packages: public
    # files only — an image is what every session of it boots, so no
    # credential is ever written by one. A file, read as sh, before anything
    # is made; and its path, relative to this tree, is made absolute.
    PROFILE_BUILD_HOOK=${PROFILE_BUILD_HOOK:-}
    if [ -n "$PROFILE_BUILD_HOOK" ]; then
        [ "$PROFILE_LAYER" = project ] || die "$p: PROFILE_BUILD_HOOK is for a project image — the core is built by this tool's own script"
        case "$PROFILE_BUILD_HOOK" in /*) ;; *) PROFILE_BUILD_HOOK=$(readlink -m -- "$HERE/../$PROFILE_BUILD_HOOK") ;; esac
        { [ -f "$PROFILE_BUILD_HOOK" ] && [ -r "$PROFILE_BUILD_HOOK" ]; } || die "$p: PROFILE_BUILD_HOOK is not a readable file: $PROFILE_BUILD_HOOK"
        sh -n "$PROFILE_BUILD_HOOK" 2>/dev/null || die "$p: PROFILE_BUILD_HOOK does not parse as sh: $PROFILE_BUILD_HOOK"
    fi
    PROFILE_FEATURES=${PROFILE_FEATURES:-}
    [ -n "$PROFILE_FEATURES" ] || die "$p: PROFILE_FEATURES is not set (known: $(feature_list))"
    for f in $PROFILE_FEATURES; do feature_apt "$f" >/dev/null; done
    PROFILE_PACKAGES=${PROFILE_PACKAGES:-}
    list_ok "$PROFILE_PACKAGES" || die "$p: PROFILE_PACKAGES has a malformed package name"
    PROFILE_RUST_TOOLCHAIN=${PROFILE_RUST_TOOLCHAIN:-}
    case "$PROFILE_RUST_TOOLCHAIN" in
        ''|repo) ;;
        *) version_ok "$PROFILE_RUST_TOOLCHAIN" \
            || die "$p: PROFILE_RUST_TOOLCHAIN must be an exact version (e.g. 1.99.0), 'repo' for the repository's own rust-toolchain.toml, or empty for the core's" ;;
    esac
    if [ "$PROFILE_RUST_TOOLCHAIN" = repo ]; then
        [ "$PROFILE_LAYER" = project ] || die "$p: PROFILE_RUST_TOOLCHAIN=repo is for a project image — a core names its own exact version"
        [ -n "${PROFILE_PROJECT_URL:-}" ] && [ -n "${PROFILE_PROJECT_REF:-}" ] \
            || die "$p: PROFILE_RUST_TOOLCHAIN=repo needs PROFILE_PROJECT_URL and PROFILE_PROJECT_REF: the repository, and the ref whose rust-toolchain.toml is read"
    fi
    PROFILE_RUST_COMPONENTS=${PROFILE_RUST_COMPONENTS:-}
    PROFILE_RUST_TARGETS=${PROFILE_RUST_TARGETS:-}
    PROFILE_RUST_EXTRA_TOOLCHAINS=${PROFILE_RUST_EXTRA_TOOLCHAINS:-}
    PROFILE_CARGO_INSTALL=${PROFILE_CARGO_INSTALL:-}
    PROFILE_PROJECT_URL=${PROFILE_PROJECT_URL:-}
    PROFILE_PROJECT_REF=${PROFILE_PROJECT_REF:-}
    # go: the pinned toolchain, exact, with the digest its manifest names.
    PROFILE_GO_VERSION=${PROFILE_GO_VERSION:-}
    PROFILE_GO_SHA256=${PROFILE_GO_SHA256:-}
    if [ -n "$PROFILE_GO_VERSION" ]; then
        go_version_ok "$PROFILE_GO_VERSION" || die "$p: PROFILE_GO_VERSION must be MAJOR.MINOR.PATCH (e.g. 1.26.10) — the form of the official tarball's name"
    fi
    if [ -n "$PROFILE_GO_SHA256" ]; then
        sha256_ok "$PROFILE_GO_SHA256" || die "$p: PROFILE_GO_SHA256 must be a lowercase hex sha256 of 64 digits"
    fi
    if has_word "$PROFILE_FEATURES" go; then
        if ! go_version_ok "$PROFILE_GO_VERSION" || ! sha256_ok "$PROFILE_GO_SHA256"; then
            die "$p: the go feature needs PROFILE_GO_VERSION and PROFILE_GO_SHA256 — the repository's pinned toolchain, exact, with the digest its manifest names (never a distro's)"
        fi
    elif [ -n "$PROFILE_GO_VERSION" ] || [ -n "$PROFILE_GO_SHA256" ]; then
        die "$p: PROFILE_GO_* is set, but the go feature is not"
    fi
    list_ok "$PROFILE_RUST_COMPONENTS" || die "$p: PROFILE_RUST_COMPONENTS is malformed"
    list_ok "$PROFILE_RUST_TARGETS" || die "$p: PROFILE_RUST_TARGETS is malformed"
    for f in $PROFILE_RUST_EXTRA_TOOLCHAINS; do version_ok "$f" || die "$p: PROFILE_RUST_EXTRA_TOOLCHAINS must list exact versions"; done
    for t in $PROFILE_CARGO_INSTALL; do
        cargo_tool_ok "$t" || die "$p: PROFILE_CARGO_INSTALL: '$t' is not name@MAJOR.MINOR.PATCH (e.g. cargo-deny@0.22.3) — an exact version, so the manifest can say what the image contains"
    done
    case "$PROFILE_PROJECT_URL" in '') ;; https://github.com/*/*.git) ;; *) die "$p: PROFILE_PROJECT_URL must look like https://github.com/OWNER/NAME.git" ;; esac
    list_ok "$PROFILE_PROJECT_REF" || die "$p: PROFILE_PROJECT_REF is malformed"
    has_word "$PROFILE_FEATURES" rust || [ -z "$PROFILE_RUST_TOOLCHAIN$PROFILE_RUST_COMPONENTS$PROFILE_RUST_TARGETS$PROFILE_RUST_EXTRA_TOOLCHAINS" ] \
        || die "$p: PROFILE_RUST_* is set, but the rust feature is not"
    has_word "$PROFILE_FEATURES" cargo-tools || [ -z "$PROFILE_CARGO_INSTALL" ] \
        || die "$p: PROFILE_CARGO_INSTALL is set, but the cargo-tools feature is not"
    PROFILE_OPENCODE_VERSION=${PROFILE_OPENCODE_VERSION:-}
    PROFILE_OPENCODE_SHA256=${PROFILE_OPENCODE_SHA256:-}
    case "$PROFILE_OPENCODE_VERSION" in '') ;; *) version_ok "$PROFILE_OPENCODE_VERSION" \
        || die "$p: PROFILE_OPENCODE_VERSION must be an exact numeric release (e.g. 2.6.7) — the form of the official tarball's URL" ;; esac
    case "$PROFILE_OPENCODE_SHA256" in '') ;; *[!0-9a-f]*) die "$p: PROFILE_OPENCODE_SHA256 must be a lowercase hex sha256 of the standalone binary" ;; esac
    [ ${#PROFILE_OPENCODE_SHA256} -eq 64 ] || [ -z "$PROFILE_OPENCODE_SHA256" ] \
        || die "$p: PROFILE_OPENCODE_SHA256 must be 64 hex digits"
    if has_word "$PROFILE_FEATURES" opencode; then
        [ -n "$PROFILE_OPENCODE_VERSION" ] && [ -n "$PROFILE_OPENCODE_SHA256" ] \
            || die "$p: the opencode feature needs PROFILE_OPENCODE_VERSION and PROFILE_OPENCODE_SHA256 — the upstream release, exact, with the binary's digest (never a package registry's)"
    elif [ -n "$PROFILE_OPENCODE_VERSION$PROFILE_OPENCODE_SHA256" ]; then
        die "$p: PROFILE_OPENCODE_* is set, but the opencode feature is not"
    fi
    if has_word "$PROFILE_FEATURES" crates-cache; then
        [ -n "$PROFILE_PROJECT_URL" ] && [ -n "$PROFILE_PROJECT_REF" ] || die "$p: the crates-cache feature needs PROFILE_PROJECT_URL and PROFILE_PROJECT_REF"
    fi
    [ -z "$PROFILE_PROJECT_REF" ] || [ -n "$PROFILE_PROJECT_URL" ] || die "$p: PROFILE_PROJECT_REF without PROFILE_PROJECT_URL"
    if [ "$PROFILE_LAYER" = core ]; then
        [ -n "$PROFILE_PACKAGES" ] || die "$p: a core needs PROFILE_PACKAGES"
        has_word "$PROFILE_FEATURES" rust && { version_ok "$PROFILE_RUST_TOOLCHAIN" || die "$p: a core with the rust feature needs PROFILE_RUST_TOOLCHAIN, an exact version"; }
        PROFILE_RUNNER_VERSION=${PROFILE_RUNNER_VERSION:-}
        PROFILE_RUNNER_SHA256=${PROFILE_RUNNER_SHA256:-}
        version_ok "$PROFILE_RUNNER_VERSION" || die "$p: PROFILE_RUNNER_VERSION must be an exact version"
        case "$PROFILE_RUNNER_SHA256" in *[!0-9a-f]*|'') die "$p: PROFILE_RUNNER_SHA256 must be a lowercase hex sha256" ;; esac
        [ ${#PROFILE_RUNNER_SHA256} -eq 64 ] || die "$p: PROFILE_RUNNER_SHA256 must be 64 hex digits"
    else
        [ -z "${PROFILE_RUNNER_VERSION:-}${PROFILE_RUNNER_SHA256:-}" ] || die "$p: the runner comes from the core image — a project profile does not pin it"
        PROFILE_RUNNER_VERSION=
        PROFILE_RUNNER_SHA256=
    fi
}

man_get() { awk -v k="$2" -F= '$1 == k { print substr($0, index($0, "=") + 1); exit }' "$1"; }

load_core() {
    # What the core image contains, from its manifest: the reference a project
    # layer is computed against. The image file itself is checked where it is
    # used (verify_core, check_image_chain).
    local k v
    [ -r "$STORE/golden-core.manifest" ] \
        || die "no core image in $STORE — build it first: tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/core.sh"
    CORE_IMAGE=$STORE/golden-core.qcow2
    CORE_FEATURES='' CORE_rust_toolchain='' CORE_rust_components='' CORE_rust_targets='' CORE_runner_version='' CORE_runner_sha256=''
    while IFS='=' read -r k v; do
        case "$k" in
            features) CORE_FEATURES=$v ;;
            rust_toolchain) CORE_rust_toolchain=$v ;;
            rust_components) CORE_rust_components=$v ;;
            rust_targets) CORE_rust_targets=$v ;;
            runner_version) CORE_runner_version=$v ;;
            runner_sha256) CORE_runner_sha256=$v ;;
        esac
    done < "$STORE/golden-core.manifest"
    [ -n "$CORE_FEATURES" ] || die "the core manifest is incomplete: no features"
}

verify_core() {
    # The core image file is what its manifest says it is.
    local have
    [ -r "$CORE_IMAGE" ] || die "the core image is missing: $CORE_IMAGE — build the core first"
    have=$(sha256sum "$CORE_IMAGE" | cut -d' ' -f1)
    [ "$have" = "$(man_get "$STORE/golden-core.manifest" golden_sha256)" ] \
        || die "the core image does not match its manifest — rebuild the core"
}

check_image_chain() {
    # $1 = image. A project image is a delta on the core and is valid only for
    # exactly the core it was built on — checked by content, because a rebuilt
    # core would otherwise sit, changed, under a stale layer.
    local img m want have
    img=$(readlink -f "$1")
    m=${img%.qcow2}.manifest
    [ -r "$m" ] || return 0                       # not built by this tool
    [ "$(man_get "$m" layer)" = project ] || return 0
    load_core
    want=$(man_get "$m" core_sha256)
    have=$(sha256sum "$CORE_IMAGE" | cut -d' ' -f1)
    [ "$want" = "$have" ] \
            || die "$(basename "$img") was built on a different core image (built on ${want:0:12}…, the core is now ${have:0:12}…) — rebuild it: tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/$(man_get "$m" profile).sh"
    qemu-img info --backing-chain "$img" 2>/dev/null | grep -q "backing file: $CORE_IMAGE" \
        || die "$(basename "$img") does not sit on $CORE_IMAGE — rebuild it"
}

# --- the repository's own pin ---------------------------------------------------

repo_toolchain_lookup() {
    # $1 = OWNER/NAME, $2 = a ref. PROFILE_RUST_TOOLCHAIN=repo: reads the
    # repository's rust-toolchain.toml at that ref — here, where gh is logged
    # in; the build VM never sees the repository — and sets
    # RUST_TOOLCHAIN_VERSION to the channel under [toolchain] and
    # RUST_TOOLCHAIN_BLOB to the file's git blob sha. An exact version only:
    # a moving channel, a range, a file that is missing or malformed is
    # refused, saying what was found.
    local got
    if ! got=$(reg_gh api "repos/$1/contents/rust-toolchain.toml?ref=$2" 2>&1); then
        case "$got" in
            *404*|*"Not Found"*) die "PROFILE_RUST_TOOLCHAIN=repo, but $1 has no rust-toolchain.toml at $2 (GitHub: Not Found — or this login cannot read the repository): pin the version in the profile instead" ;;
        esac
        die "PROFILE_RUST_TOOLCHAIN=repo: could not read rust-toolchain.toml at $2 in $1 — $(printf '%s' "$got" | head -1 | cut -c1-200)"
    fi
    # GitHub's answer travels to Python in that one process's environment,
    # and the program in a heredoc: it contains quotes of both kinds.
    got=$(CI_JOBVM_PIN_JSON="$got" python3 - "$1" "$2" 2>&1 <<'PY'
import base64, json, os, re, sys


def refuse(msg):
    print(msg, file=sys.stderr)
    sys.exit(1)


try:
    d = json.loads(os.environ["CI_JOBVM_PIN_JSON"])
except ValueError:
    refuse("GitHub's answer is not JSON")
where = f"rust-toolchain.toml at {sys.argv[2]} in {sys.argv[1]}"
if not isinstance(d, dict) or d.get("type") != "file" or d.get("encoding") != "base64":
    refuse(f"{where}: GitHub did not return a file")
sha = d.get("sha", "")
if not isinstance(sha, str) or not re.fullmatch(r"[0-9a-f]{40}", sha):
    refuse(f"{where}: GitHub names no git blob sha ({str(sha)[:40]!r})")
try:
    text = base64.b64decode(d["content"]).decode("utf-8")
except (KeyError, ValueError, UnicodeDecodeError) as e:
    refuse(f"{where}: its content could not be decoded ({e})")
try:
    import tomllib
except ImportError:
    refuse(f"{where}: this host's Python cannot read TOML (needs 3.11+)")
try:
    doc = tomllib.loads(text)
except tomllib.TOMLDecodeError as e:
    refuse(f"{where} is malformed: {' '.join(str(e).split())}")
tc = doc.get("toolchain")
if not isinstance(tc, dict):
    found = ", ".join(k for k, v in doc.items() if isinstance(v, dict)) or "none"
    refuse(f"{where} has no [toolchain] table (tables found: {found})")
if "channel" not in tc:
    refuse(f"{where}: [toolchain] names no channel (keys found: {', '.join(tc) or 'none'})")
ch = tc["channel"]
if not isinstance(ch, str):
    refuse(f"{where}: its channel is not a string ({ch!r})")
if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", ch):
    refuse(f"{where} names the channel {ch!r} - not an exact version (MAJOR.MINOR.PATCH, e.g. 1.99.0); "
           "a moving channel cannot be built into an image")
print(ch, sha)
PY
    ) || die "PROFILE_RUST_TOOLCHAIN=repo: $got"
    read -r RUST_TOOLCHAIN_VERSION RUST_TOOLCHAIN_BLOB <<< "$got"
}

resolve_rust_toolchain() {
    # PROFILE_RUST_TOOLCHAIN=repo becomes the version the repository pins;
    # nothing to do for any other value. Leaves RUST_TOOLCHAIN_SOURCE saying
    # where the version is from (core | profile | repo). Requires
    # load_profile; gh is needed only for repo.
    RUST_TOOLCHAIN_SOURCE=profile
    [ -n "$PROFILE_RUST_TOOLCHAIN" ] || RUST_TOOLCHAIN_SOURCE=core
    [ "$PROFILE_RUST_TOOLCHAIN" = repo ] || return 0
    local repo
    repo=${PROFILE_PROJECT_URL#https://github.com/}
    repo=${repo%.git}
    need_cmds gh
    repo_toolchain_lookup "$repo" "$PROFILE_PROJECT_REF"
    PROFILE_RUST_TOOLCHAIN=$RUST_TOOLCHAIN_VERSION
    RUST_TOOLCHAIN_SOURCE=repo
}

rust_source_note() {
    # One phrase — for the build log — on where an image's toolchain version
    # is from. Requires resolve_rust_toolchain.
    case "${RUST_TOOLCHAIN_SOURCE:-}" in
        repo) printf "the repository's own pin: rust-toolchain.toml at %s, blob %s…" "$PROFILE_PROJECT_REF" "${RUST_TOOLCHAIN_BLOB:0:12}" ;;
        profile) printf 'an exact version in the profile' ;;
        *) printf "the core's" ;;
    esac
}

image_manifest() {
    # Prints the manifest of the image just built: every input, what the
    # image contains, and the image's own SHA-256. Requires load_profile,
    # resolve_rust_toolchain and (a project) load_core, with the EFF_* the
    # build script left; OUT_IMAGE and BUILD_ID say what was built,
    # PACKAGES_SHA256 and CACHE_COMMIT what the build VM said it contains.
    # Every value is read before anything is printed, and a value that cannot
    # be read fails the function: there is no manifest with a field missing.
    local repo sha bytes core=''
    repo=${PROFILE_PROJECT_URL#https://github.com/}
    repo=${repo%.git}
    sha=$(sha256sum "$OUT_IMAGE") && sha=${sha%% *} || return 1
    bytes=$(stat -c %s "$OUT_IMAGE") || return 1
    [ "$PROFILE_LAYER" = core ] || { core=$(sha256sum "$CORE_IMAGE") && core=${core%% *} || return 1; }
    {
        printf 'profile=%s\n' "$PROFILE"
        printf 'layer=%s\n' "$PROFILE_LAYER"
        printf 'built=%s\n' "$(date -u +%FT%TZ)"
        printf 'features=%s\n' "$PROFILE_FEATURES"
        has_word "$PROFILE_FEATURES" go && printf 'go_version=%s\ngo_sha256=%s\n' "$PROFILE_GO_VERSION" "$PROFILE_GO_SHA256"
        has_word "$PROFILE_FEATURES" opencode && printf 'opencode_version=%s\nopencode_sha256=%s\n' "$PROFILE_OPENCODE_VERSION" "$PROFILE_OPENCODE_SHA256"
        if [ "$PROFILE_LAYER" = core ]; then
            printf 'base=%s\n' "$BASE_NAME"
            printf 'base_sha512=%s\n' "$BASE_SHA512"
            printf 'rust_toolchain=%s\n' "$PROFILE_RUST_TOOLCHAIN"
            printf 'rust_components=%s\n' "$PROFILE_RUST_COMPONENTS"
            printf 'rust_targets=%s\n' "$PROFILE_RUST_TARGETS"
            printf 'cargo_tools=%s\n' "$PROFILE_CARGO_INSTALL"
            printf 'runner_version=%s\n' "$PROFILE_RUNNER_VERSION"
            printf 'runner_sha256=%s\n' "$PROFILE_RUNNER_SHA256"
        else
            printf 'core_sha256=%s\n' "$core"
            printf 'rust_toolchain=%s\n' "$EFF_RUST_TOOLCHAIN"
            printf 'rust_components=%s\n' "$EFF_RUST_COMPONENTS"
            printf 'rust_targets=%s\n' "$EFF_RUST_TARGETS"
            printf 'cargo_tools=%s\n' "$PROFILE_CARGO_INSTALL"
            printf 'runner_version=%s\n' "$CORE_runner_version"
            printf 'runner_sha256=%s\n' "$CORE_runner_sha256"
        fi
        printf 'rust_extra_toolchains=%s\n' "$PROFILE_RUST_EXTRA_TOOLCHAINS"
        # Where the toolchain version is from. `repo`: the repository's own
        # rust-toolchain.toml, by the git blob sha of that file.
        printf 'rust_toolchain_source=%s\n' "$RUST_TOOLCHAIN_SOURCE"
        [ "$RUST_TOOLCHAIN_SOURCE" != repo ] || printf 'rust_toolchain_file_sha=%s\n' "$RUST_TOOLCHAIN_BLOB"
        # What the profile asked apt for — and what the image contains: the
        # installed set as the build VM printed it (packages_file, by
        # sha256), each cargo tool by the version it reported (image verify
        # holds it to that), and the commit the crates cache was filled from
        # (empty: there is no cache, or it was not filled).
        printf 'packages=%s\n' "$PROFILE_PACKAGES"
        printf 'packages_file=%s\n' "$STORE/golden-$PROFILE.packages"
        printf 'packages_sha256=%s\n' "$PACKAGES_SHA256"
        printf 'project_repo=%s\n' "$repo"
        printf 'project_cache=%s@%s\n' "$PROFILE_PROJECT_URL" "$PROFILE_PROJECT_REF"
        printf 'project_cache_commit=%s\n' "$CACHE_COMMIT"
        printf 'golden_sha256=%s\n' "$sha"
        printf 'golden_bytes=%s\n' "$bytes"
        printf 'build_log=%s\n' "$STORE/logs/$BUILD_ID-serial.log"
        printf 'egress_log=%s\n' "$STORE/logs/image-build-egress.log"
    }
}

write_manifest() {
    # $1 = the manifest's path. Whole or not at all: every value is read
    # first, and the file appears by one rename — `run` finds either the old
    # manifest or the new one, never half of either. Status 1, and nothing
    # written, when image_manifest fails.
    local body
    body=$(image_manifest) || return 1
    printf '%s\n' "$body" > "$1.tmp.$$" && mv -f "$1.tmp.$$" "$1" || { rm -f "$1.tmp.$$"; return 1; }
}

packages_from_log() {
    # $1 = the serial log of a VM that ran guest_package_export. Prints the
    # installed package list the VM printed — or refuses with the reason and
    # status 1: nothing was printed, the stream is truncated or damaged, or
    # what arrived does not hash and count to what the VM said it sent.
    # Lines are matched whole: a line a kernel message split is not a
    # package line, and a list that lost one does not decode.
    python3 - "$1" <<'PY'
import base64, gzip, hashlib, re, sys

def refuse(msg):
    print(f"ci-jobvm: the package list the VM printed cannot be read: {msg}", file=sys.stderr)
    sys.exit(1)

lines = [l.rstrip("\n") for l in open(sys.argv[1], errors="replace")]   # text mode: a serial line's \r\n arrives as \n
head = [m for l in lines if (m := re.fullmatch(r"CI_JOBVM_IMAGE: packages sha256 ([0-9a-f]{64}) lines *([0-9]+)", l))]
if len(head) != 1:
    refuse(f"{len(head)} 'packages sha256' line(s), want exactly 1")
ends = [i for i, l in enumerate(lines) if l == "CI_JOBVM_IMAGE: packages end"]
if not ends:
    refuse("truncated — it has no 'packages end' line")
# (a data line is base64, and never the word that ends the dump)
chunked = [(i, m.group(1)) for i, l in enumerate(lines) if (m := re.fullmatch(r"CI_JOBVM_IMAGE: packages (?!end$)([A-Za-z0-9+/]+={0,2})", l))]
if not chunked:
    refuse("it has no package data line")
if len(ends) != 1 or ends[0] < chunked[-1][0]:
    refuse("truncated — package data comes after its 'packages end' line")
try:
    data = gzip.decompress(base64.b64decode("".join(c for _, c in chunked), validate=True))
except Exception as e:
    refuse(f"the package data does not decode ({type(e).__name__}: {e})")
try:
    text = data.decode("utf-8")
except UnicodeDecodeError:
    refuse("it is not text")
if not text.strip():
    refuse("it is empty")
sha, n = head[0].group(1), int(head[0].group(2))
if hashlib.sha256(data).hexdigest() != sha:
    refuse("its sha256 is not the one the VM printed")
if text.count("\n") != n:
    refuse(f"it has {text.count(chr(10))} lines; the VM said {n}")
sys.stdout.write(text)
PY
}

cache_commit_from_log() {
    # $1 = the serial log of a build. Prints the commit the crates-cache
    # clone resolved to — or nothing: no cache, or none that was filled. A
    # line that is there and is not a commit is refused (status 1).
    local c
    c=$(grep -a -oE 'CI_JOBVM_IMAGE: cache-commit [0-9a-f]{40}' "$1" | tail -1 | awk '{print $3}') || true
    if [ -z "$c" ] && grep -aq 'CI_JOBVM_IMAGE: cache-commit' "$1"; then
        printf 'ci-jobvm: the build VM printed a cache-commit line that names no commit: %s\n' "$(grep -a 'CI_JOBVM_IMAGE: cache-commit' "$1" | tail -1 | cut -c1-160)" >&2
        return 1
    fi
    printf '%s\n' "$c"
}

listener_note() {
    # $1 = core | project, $2 = the build's serial log. Only the core's build
    # script asks the runner's listener for its version; a project layer's has
    # no such line, so there is nothing to note about it.
    [ "$1" = core ] || return 0
    grep -a 'runner listener (build VM)' "$2" | grep -aq 'rc=0, output: [0-9]' && return 0
    log "note: the runner's listener did not answer in the build VM — $(grep -a 'runner listener (build VM)' "$2" | tail -1 | sed 's/^.*rc=/rc=/' | cut -c1-200); the verification boot decides"
}

runner_eol_check() {
    # $1 = image. GitHub stops assigning jobs to a runner version some time
    # after a newer release, and publishes the dates per version. A factory
    # whose runner is near its end says so before the first job, and refuses
    # inside the last two weeks. An unreadable answer is reported, not fatal.
    local v at left
    v=$(man_get "$(readlink -f "$1" | sed 's/\.qcow2$//').manifest" runner_version)
    [ -n "$v" ] || return 0
    at=$(reg_gh api "repos/$REPO_SLUG/actions/runners/deprecations/$v" --jq '.runtime_deprecates_at // empty' 2>/dev/null) \
        || { log "note: could not read GitHub's end-of-life dates for runner $v"; return 0; }
    [ -n "$at" ] || { log "runner $v: GitHub has announced no end-of-life date for it"; return 0; }
    left=$(( ( $(date -u -d "$at" +%s) - $(date -u +%s) ) / 86400 ))
    [ "$left" -ge 14 ] || die "runner $v is retired on $at ($left days left): rebuild the images with a newer runner (bump the core profile)"
    log "note: runner $v is retired on $at ($left days left) — plan to rebuild the images"
}

# --- kinds: what a job asks for — a kind of VM, never a machine ----------------

kind_list() { awk -F'\t' '!/^[[:space:]]*#/ && NF >= 2 { print $1 }' "$KINDS_TSV" 2>/dev/null; }

kind_ok() {
    # $1 = the value of --kind. A runner label — a lower-case letter or a
    # digit first, then lower-case letters, digits and "-", at most 40 — and
    # one this host knows (tools/ci-jobvm-kinds.tsv): an unknown kind would be
    # a label no watcher ever starts a factory for, and a job waiting forever.
    # Prints the kind, or with status 1 why the value is refused.
    local why=
    case "$1" in
        '') why='it is empty' ;;
        *[!abcdefghijklmnopqrstuvwxyz0123456789-]*) why='it has a character other than a lower-case letter, a digit or "-"' ;;
        [!abcdefghijklmnopqrstuvwxyz0123456789]*) why='it does not start with a letter or a digit' ;;
        ????????????????????????????????????????*) why='it has more than 40 characters' ;;
    esac
    [ -z "$why" ] || { printf 'ci-jobvm: --kind must be a runner label — [a-z0-9][a-z0-9-]{0,39} — %s: %q\n' "$why" "$1"; return 1; }
    has_word "$(kind_list | tr '\n' ' ')" "$1" || { printf 'ci-jobvm: unknown kind %q — this host knows: %s (tools/ci-jobvm-kinds.tsv)\n' "$1" "$(kind_list | tr '\n' ' ')"; return 1; }
    printf '%s\n' "$1"
}

kind_profile() {
    # $1 = a kind. The profile whose image serves it for every repository.
    awk -F'\t' -v k="$1" '!/^[[:space:]]*#/ && $1 == k { print $2; exit }' "$KINDS_TSV" 2>/dev/null
}

manifest_kinds() {
    # $1 = a manifest. The kinds its image serves: `kinds=` when the build
    # wrote it; else derived from what the image says it carries — the rust
    # feature serves rust, the go feature serves go, and python3 (the core's
    # package list says so) serves python — so an image built before kinds
    # existed is still placed right.
    local k
    k=$(man_get "$1" kinds)
    if [ -n "$k" ]; then printf '%s\n' "$k"; return 0; fi
    has_word "$(man_get "$1" features)" rust && printf 'rust '
    has_word "$(man_get "$1" features)" go && printf 'go '
    grep -qs '^python3=' "${1%.manifest}.packages" 2>/dev/null || grep -qs '^python3=' "$STORE/golden-core.packages" 2>/dev/null
    [ $? -eq 0 ] && printf 'python'
    printf '\n'
}

image_for_kind() {
    # $1 = OWNER/NAME, $2 = a kind. Prints the image a run of that kind boots
    # for that repository: the repository's own project layer, when exactly
    # one serves the kind (its exact cargo tools, its crates cache); else the
    # kind's own image — the profile the kinds table names, golden-<it>.qcow2.
    # Dies when there is none to boot, saying what to build; with two layers
    # serving the kind, dies and asks for --image.
    local r=$1 k=$2 m n=0 found=''
    for m in "$STORE"/golden-*.manifest; do
        [ -r "$m" ] || continue
        [ "$(man_get "$m" layer)" = project ] && [ "$(man_get "$m" project_repo)" = "$r" ] || continue
        has_word "$(manifest_kinds "$m")" "$k" || continue
        found=${m%.manifest}.qcow2
        n=$((n + 1))
    done
    if [ "$n" -gt 1 ]; then
        printf 'ci-jobvm: %s images are built for %s and serve the kind %s — give --image\n' "$n" "$r" "$k" >&2
        return 1
    fi
    [ -n "$found" ] && { printf '%s\n' "$found"; return 0; }
    found=$STORE/golden-$(kind_profile "$k").qcow2
    [ -r "$found" ] || { printf 'ci-jobvm: no image serves the kind %s — none is built for %s, and the kind\x27s own image is missing: %s (tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/%s.sh)\n' "$k" "$r" "$found" "$(kind_profile "$k")" >&2; return 1; }
    printf '%s\n' "$found"
}

image_for_repo() {
    # $1 = OWNER/NAME. Prints the one project image built for that repository,
    # by its manifest — or nothing. With several projects on a host, "the
    # newest image" is the wrong default for a factory.
    local m n=0 found=
    [ -d "$STORE" ] || return 0
    for m in "$STORE"/golden-*.manifest; do
        [ -r "$m" ] || continue
        [ "$(man_get "$m" layer)" = project ] && [ "$(man_get "$m" project_repo)" = "$1" ] || continue
        found=${m%.manifest}.qcow2
        n=$((n + 1))
    done
    [ "$n" -le 1 ] || { printf 'ci-jobvm: %s images are built for %s — give --image\n' "$n" "$1" >&2; return 1; }
    [ -n "$found" ] && printf '%s\n' "$found"
    return 0
}

# --- the build scripts (run by the build VM; POSIX sh, the guest's /bin/sh) -----

guest_echo() {
    # $@ = a milestone line, expanded here. Emits the guest's echo for it: a
    # bare line here would be a command in the guest.
    printf 'echo "CI_JOBVM_IMAGE: %s"\n' "$*"
}

guest_prelude() {
    # What every build script has: honest failures, and the runner's PATH.
    cat <<'PRELUDE'
export DEBIAN_FRONTEND=noninteractive
apt_conf=/etc/apt/apt.conf.d/95ci-jobvm-proxy
run_step() {
    # $1 = label, then a command. Its last line on success; on failure its last
    # 15 lines, a FAIL line, and poweroff — never a silent skip.
    step_label=$1; shift
    if "$@" >/tmp/step.log 2>&1; then
        tail -1 /tmp/step.log
    else
        echo "CI_JOBVM_IMAGE: FAIL $step_label"; tail -15 /tmp/step.log; systemctl poweroff; exit 1
    fi
}
as_runner() { runuser -u runner -- env PATH="/home/runner/.cargo/bin:$PATH" "$@"; }
apt_install() {
    # $@ = packages. Fresh lists every time: an image is cleaned after its build.
    run_step 'apt-get update' apt-get update -qq
    run_step "apt-get install: $*" apt-get install -y -qq --no-install-recommends "$@"
}
PRELUDE
}

guest_apt_conf() {
    # $1 = proxy port. apt goes through the proxy like everything else.
    printf "printf 'Acquire::http::Proxy \"http://%s:%s\";\\nAcquire::https::Proxy \"http://%s:%s\";\\n' > \"\$apt_conf\"\n" \
        "$PROXY_IN_VM" "$1" "$PROXY_IN_VM" "$1"
}

guest_listener_check() {
    # The listener's version print is the non-interactive sanity check: it
    # loads the runner's runtime. config.sh is NOT used: in runner 2.338.2
    # "config.sh --check" is not a check but the start of the interactive setup
    # (2026-12-05: it looped on "What is the URL of your repository?").
    # Informational. In the five builds made with the old script this check
    # aborted every time. With this script it answers, and the old form
    # answers on every fresh boot since — so it was never the command, but
    # something about those build VMs, never identified. The verification
    # boot after every build is the gate; this only shows the exit status and
    # the listener's own first lines.
    cat <<'LISTENER'
( cd /opt/actions-runner && timeout 60 runuser -u runner -- ./bin/Runner.Listener --version </dev/null >/tmp/listener.out 2>&1 ); lrc=$?
echo "CI_JOBVM_IMAGE: runner listener (build VM): rc=$lrc, output: $(head -4 /tmp/listener.out | tr '\n' '|')"
rm -f /tmp/listener.out
LISTENER
}

guest_rust_flags() {
    # $1 = components, $2 = targets: rustup takes one flag per value.
    printf '%s\n' "set -- $1"' ; comps=""; for c in "$@"; do comps="$comps --component $c"; done' \
        "set -- $2"' ; targets=""; for t in "$@"; do targets="$targets --target $t"; done'
}

guest_rust_init() {
    # $1 = exact toolchain, $2 = components, $3 = targets: rustup itself, and
    # the toolchain as the default.
    guest_echo "rust $1 (+ $2; target $3)"
    guest_rust_flags "$2" "$3"
    # Double quotes on purpose: $comps and $targets belong to the script's own
    # shell. In single quotes the inner sh would expand them — to nothing — and
    # rustup would install a bare toolchain (2026-12-05: it did, and only the
    # verification boot caught it).
    printf '%s\n' "run_step rustup as_runner sh -c \"curl -sSf https://sh.rustup.rs | sh -s -- -y --profile minimal --default-toolchain $1 \$comps \$targets\""
    echo "echo \"CI_JOBVM_IMAGE: rustc \$(as_runner rustc --version)\""
}

guest_cargo_tools() {
    # $1 = cargo tools to compile into the image, once, instead of by every
    # job: name@X.Y.Z each. The version is the pin, and image verify holds
    # the image to it.
    local t
    [ -n "$1" ] || return 0
    guest_echo "cargo install $1 (into the image)"
    for t in $1; do
        printf '%s\n' "run_step 'cargo install $t' as_runner sh -c 'cargo install --locked --version ${t#*@} ${t%%@*}'"
    done
    echo "echo \"CI_JOBVM_IMAGE: cargo tools: \$(as_runner sh -c 'for t in $1; do ~/.cargo/bin/\${t%%@*} --version 2>&1 | head -1; done' | tr '\n' ';')\""
}

guest_crates_cache() {
    # Fills the cache from a shallow clone at PROFILE_PROJECT_REF, and says
    # which commit that ref resolved to — a branch name moves, a commit does
    # not — so the manifest can record it. Nothing is claimed when the cache
    # was not filled.
    guest_echo "crates cache for $PROFILE_PROJECT_URL@$PROFILE_PROJECT_REF"
    cat <<CACHE
if cache_commit=\$(as_runner sh -c 'git clone -q --depth 1 --branch $PROFILE_PROJECT_REF $PROFILE_PROJECT_URL /home/runner/project-cache && cd /home/runner/project-cache && cargo fetch --locked && git rev-parse HEAD && cd /home/runner && rm -rf /home/runner/project-cache' 2>&1); then
    echo "CI_JOBVM_IMAGE: cache-commit \$(printf '%s\\n' "\$cache_commit" | tail -1)"
else
    echo "CI_JOBVM_IMAGE: note: the crates cache could not be filled (jobs will fetch crates themselves): \$(printf '%s\\n' "\$cache_commit" | tail -1 | cut -c1-160)"
fi
CACHE
}

guest_go_install() {
    # $1 = exact Go version, $2 = its sha256. The official tarball from
    # go.dev/dl — the one the repository's own manifest names (for
    # OpenTollGate/tollgate-module-basic-go, packaging/build-inputs.json) —
    # verified against the digest, unpacked to /usr/local/go and on every
    # user's PATH: the way the repository's workflows install it themselves
    # (repro-check.yml, "Install pinned Go from manifest"). Through the proxy
    # like everything in a build VM, so go.dev and dl.google.com are on the
    # allowlist.
    guest_echo "go $1 (go.dev/dl, digest-pinned)"
    printf '%s\n' "run_step 'go download' curl -fsSL --retry 3 -o /tmp/go.tgz https://go.dev/dl/go$1.linux-amd64.tar.gz" \
        "echo '$2  /tmp/go.tgz' | sha256sum -c - >/dev/null || { echo 'CI_JOBVM_IMAGE: FAIL go digest'; systemctl poweroff; exit 1; }" \
        "run_step 'go unpack' sh -c 'rm -rf /usr/local/go && tar -C /usr/local -xzf /tmp/go.tgz && rm -f /tmp/go.tgz'" \
        "ln -sfn /usr/local/go/bin/go /usr/local/bin/go && ln -sfn /usr/local/go/bin/gofmt /usr/local/bin/gofmt" \
        "mkdir -p /etc/ci-jobvm && printf '%s\\n' '$1' > /etc/ci-jobvm/go" \
        "echo \"CI_JOBVM_IMAGE: go \$(as_runner go version); env \$(as_runner go env GOPATH CGO_ENABLED GOTOOLCHAIN | tr '\\n' ' ')\""
}

guest_docker_setup() {
    # Docker in the image: the daemon (Debian's docker.io) and buildx (for
    # `docker build -o`), enabled at boot so a job VM has the daemon from its
    # first second, and the runner user in the docker group — the ONE
    # relaxation of "the runner user is in no privileged group" (owner
    # decision 2026-12-27: the isolation is the VM, and the HP is for testing
    # and CI). No sudo: the runner still cannot become root in the VM. The
    # daemon's proxy is written by the job VM's start-up script, which knows
    # this run's proxy port (guest_docker_proxy). Nothing is pulled here: what
    # a job pulls goes through the proxy, allowlisted, and every decision is
    # logged. The daemon's data root is /var/lib/docker — on the VM's disk,
    # so on the run's layer (and, with --scratch-dir, on its scratch).
    guest_echo "docker: docker.io + buildx, the daemon enabled at boot, the runner user in the docker group (no sudo)"
    cat <<'DOCKER'
run_step 'docker: the runner user in the docker group' usermod -aG docker runner
run_step 'docker: the daemon enabled at boot' systemctl enable docker
systemctl is-active docker >/dev/null 2>&1 || systemctl start docker >/dev/null 2>&1 || true
echo "CI_JOBVM_IMAGE: docker $(docker --version 2>&1 | head -1); buildx $(docker buildx version 2>&1 | head -1 | cut -c1-60)"
DOCKER
}

image_has_docker() {
    # Does the image about to boot carry the docker feature? Read from its
    # manifest — what the build recorded, not what a profile says now.
    local m
    [ -n "${IMAGE:-}" ] || return 1
    m=${IMAGE%.qcow2}.manifest
    [ -r "$m" ] && has_word "$(man_get "$m" features)" docker
}

guest_docker_proxy() {
    # $1 = proxy port. Into the start-up script of a VM whose image has the
    # docker feature: the daemon does the pulls, so IT needs the proxy — a
    # systemd drop-in with this run's port, then a restart. The runner's own
    # docker CLI talks to the daemon over its socket and needs nothing. On the
    # VM's disk: a port and the VM's own gateway address, nothing secret.
    cat <<DOCKER
mkdir -p /etc/systemd/system/docker.service.d
printf '[Service]\nEnvironment="HTTP_PROXY=http://$PROXY_IN_VM:$1"\nEnvironment="HTTPS_PROXY=http://$PROXY_IN_VM:$1"\nEnvironment="NO_PROXY=localhost,127.0.0.1,::1"\n' > /etc/systemd/system/docker.service.d/ci-jobvm-proxy.conf
systemctl daemon-reload
systemctl restart docker || echo "CI_JOBVM: note: the docker daemon did not restart with the proxy — a pull will fail"
echo "CI_JOBVM: docker daemon proxied through $PROXY_IN_VM:$1"
DOCKER
}

guest_opencode_install() {
    # $1 = exact opencode version, $2 = the sha256 of its standalone Linux
    # x64 binary. The official release tarball from github.com/sst/opencode
    # — served from githubusercontent.com after the redirect, both on the
    # allowlist — checked first against the release's own SHA256SUMS, then
    # the unpacked binary against the pin here. One Bun-compiled ELF at
    # /usr/local/bin/opencode (libc only: no Node, no npm, no bun runtime in
    # the guest), recorded in /etc/ci-jobvm/opencode, and never fetched
    # again by anything that runs this image.
    guest_echo "opencode $1 (github.com/sst/opencode, digest-pinned)"
    printf '%s\n' \
        "run_step 'opencode download' curl -fsSL --retry 3 -o /tmp/opencode.tar.gz https://github.com/sst/opencode/releases/download/v$1/opencode-linux-x64.tar.gz" \
        "run_step 'opencode release sums' curl -fsSL --retry 3 -o /tmp/opencode-sums https://github.com/sst/opencode/releases/download/v$1/SHA256SUMS" \
        "run_step 'opencode tarball digest' sh -c 'cd /tmp && got=\$(sha256sum opencode.tar.gz | cut -d\" \" -f1) && want=\$(grep \" opencode-linux-x64.tar.gz\\\$\" opencode-sums | cut -d\" \" -f1) && [ -n \"\$want\" ] && [ \"\$got\" = \"\$want\" ] || { echo \"CI_JOBVM_IMAGE: FAIL opencode tarball digest (got \$got, want \$want)\"; systemctl poweroff; exit 1; }'" \
        "run_step 'opencode unpack' sh -c 'rm -rf /tmp/opencode-unpack && mkdir -p /tmp/opencode-unpack && tar -xzf /tmp/opencode.tar.gz -C /tmp/opencode-unpack'" \
        "echo '$2  /tmp/opencode-unpack/opencode' | sha256sum -c - >/dev/null || { echo 'CI_JOBVM_IMAGE: FAIL opencode digest'; systemctl poweroff; exit 1; }" \
        "run_step 'opencode install' sh -c 'install -m 755 /tmp/opencode-unpack/opencode /usr/local/bin/opencode && rm -rf /tmp/opencode-unpack /tmp/opencode.tar.gz /tmp/opencode-sums'" \
        "mkdir -p /etc/ci-jobvm && printf '%s\\n' '$1 $2' > /etc/ci-jobvm/opencode" \
        "echo \"CI_JOBVM_IMAGE: opencode \$(opencode --version) (sha256-pinned)\""
}

guest_package_export() {
    # What the image contains, as dpkg knows it when the build is done and
    # before the cleanup: every installed package, `name=version`, sorted.
    # Said on the serial console so the host can write it next to the
    # manifest — gzipped (-n: no file name, no time, so the same list gives
    # the same bytes) and base64 in lines of at most 200 characters, and
    # preceded by the list's sha256 and line count, so the host can prove it
    # got all of it. The kernel console is quietened meanwhile: a printk in
    # the middle of a line is a lost line on a serial console. The dry run
    # rehearses this on every boot.
    cat <<'PACKAGES'
pk=/tmp/ci-jobvm-packages
pk_level=$(cut -d' ' -f1 /proc/sys/kernel/printk 2>/dev/null) || pk_level=7
dmesg -n 1 2>/dev/null || true
dpkg-query -W -f='${db:Status-Status} ${Package}=${Version}\n' | awk '$1 == "installed" { print substr($0, index($0, " ") + 1) }' | LC_ALL=C sort > "$pk"
if [ -s "$pk" ]; then
    echo "CI_JOBVM_IMAGE: packages sha256 $(sha256sum "$pk" | cut -d' ' -f1) lines $(wc -l < "$pk")"
    gzip -9nc "$pk" | base64 -w 168 | while IFS= read -r chunk; do echo "CI_JOBVM_IMAGE: packages $chunk"; done
    echo "CI_JOBVM_IMAGE: packages end"
    dmesg -n "$pk_level" 2>/dev/null || true
else
    echo "CI_JOBVM_IMAGE: FAIL packages: dpkg-query printed nothing"
    dmesg -n "$pk_level" 2>/dev/null || true
    systemctl poweroff
    exit 1
fi
rm -f "$pk"
PACKAGES
}

guest_epilogue() {
    cat <<'EPILOGUE'
rm -f /etc/apt/apt.conf.d/95ci-jobvm-proxy
apt-get clean
rm -rf /var/lib/apt/lists/* /tmp/* /var/tmp/* /home/runner/.cache
rm -f /etc/ssh/ssh_host_*_key /etc/ssh/ssh_host_*_pub
cloud-init clean --logs --machine-id
fstrim -av 2>/dev/null | tail -1 || true
echo "CI_JOBVM_IMAGE: DONE"
systemctl poweroff
EPILOGUE
}

guest_toolchain_record() {
    # $1 = the toolchain the image was built with. Every image says so itself,
    # in a file, and carries the script a job compares that file with. The
    # script is baked in whole, from this tree, between markers it cannot
    # contain. Requires resolve_rust_toolchain.
    grep -qx 'CI_JOBVM_CHECK_TOOLCHAIN' "$HERE/ci-jobvm-check-toolchain.sh" \
        && die "ci-jobvm-check-toolchain.sh contains the heredoc's end marker"
    printf '%s\n' "mkdir -p /etc/ci-jobvm" "printf '%s\\n' '$1' > /etc/ci-jobvm/toolchain"
    cat <<'RECORD'
cat > /usr/local/bin/ci-jobvm-check-toolchain <<'CI_JOBVM_CHECK_TOOLCHAIN'
RECORD
    cat "$HERE/ci-jobvm-check-toolchain.sh"
    cat <<'RECORD'
CI_JOBVM_CHECK_TOOLCHAIN
chmod 755 /usr/local/bin/ci-jobvm-check-toolchain
RECORD
    guest_echo "toolchain record: /etc/ci-jobvm/toolchain = \$(cat /etc/ci-jobvm/toolchain) ($(rust_source_note))"
    cat <<'RECORD'
ct=$(cd / && as_runner ci-jobvm-check-toolchain >/tmp/ct.out 2>&1; echo "rc=$? $(tr '\n' ' ' </tmp/ct.out)")
rm -f /tmp/ct.out
echo "CI_JOBVM_IMAGE: ci-jobvm-check-toolchain in / : $ct"
RECORD
}

guest_core_script() {
    # $1 = proxy port. The core: the base system's packages, the runner, then
    # the features — in full. Requires load_profile (a core).
    local pkgs f
    pkgs="$PROFILE_PACKAGES"
    for f in $PROFILE_FEATURES; do pkgs="$pkgs $(feature_apt "$f")"; done
    pkgs=$(echo $pkgs)
    guest_common "$1"
    guest_prelude
    guest_apt_conf "$1"
    guest_echo "apt: $(echo $pkgs | wc -w) packages"
    echo "apt_install $pkgs"
    echo 'id runner >/dev/null 2>&1 || useradd -m -s /bin/bash runner'
    printf '%s\n' "echo \"CI_JOBVM_IMAGE: runner $PROFILE_RUNNER_VERSION (digest-pinned)\"" \
        "run_step 'runner download' curl -fsSL --retry 3 -o /tmp/runner.tgz https://github.com/actions/runner/releases/download/v$PROFILE_RUNNER_VERSION/actions-runner-linux-x64-$PROFILE_RUNNER_VERSION.tar.gz" \
        "echo '$PROFILE_RUNNER_SHA256  /tmp/runner.tgz' | sha256sum -c - >/dev/null || { echo 'CI_JOBVM_IMAGE: FAIL runner digest'; systemctl poweroff; exit 1; }" \
        "run_step 'runner unpack' sh -c 'mkdir -p /opt/actions-runner && tar -xzf /tmp/runner.tgz -C /opt/actions-runner && rm -f /tmp/runner.tgz'" \
        "run_step 'runner owner' chown -R runner:runner /opt/actions-runner"
    cat <<'DEPENDENCIES'
( cd /opt/actions-runner && ./bin/installdependencies.sh >/tmp/installdependencies.log 2>&1 ) || echo "CI_JOBVM_IMAGE: note: installdependencies.sh did not succeed on $(. /etc/os-release && echo $PRETTY_NAME)"
DEPENDENCIES
    guest_listener_check
    for f in $PROFILE_FEATURES; do
        case $f in
            rust) guest_rust_init "$PROFILE_RUST_TOOLCHAIN" "$PROFILE_RUST_COMPONENTS" "$PROFILE_RUST_TARGETS" ;;
            cargo-tools) guest_cargo_tools "$PROFILE_CARGO_INSTALL" ;;
            crates-cache) guest_crates_cache ;;
            pcsclite) ;;
            go) guest_go_install "$PROFILE_GO_VERSION" "$PROFILE_GO_SHA256" ;;
            docker) guest_docker_setup ;;
            opencode) guest_opencode_install "$PROFILE_OPENCODE_VERSION" "$PROFILE_OPENCODE_SHA256" ;;
        esac
    done
    has_word "$PROFILE_FEATURES" rust && guest_toolchain_record "$PROFILE_RUST_TOOLCHAIN"
    guest_package_export
    guest_epilogue
}

guest_feature_project() {
    # $1 = feature, for a project layer: only what the core does not have.
    # Requires load_core. Leaves EFF_RUST_* as what the image ends up with.
    local f=$1 t mc mt
    case $f in
        rust)
            EFF_RUST_TOOLCHAIN=${PROFILE_RUST_TOOLCHAIN:-$CORE_rust_toolchain}
            EFF_RUST_COMPONENTS=$(union_words "$CORE_rust_components" "$PROFILE_RUST_COMPONENTS")
            EFF_RUST_TARGETS=$(union_words "$CORE_rust_targets" "$PROFILE_RUST_TARGETS")
            [ -n "$EFF_RUST_TOOLCHAIN" ] || die "$PROFILE_FILE: the core has no rust, and the profile names no PROFILE_RUST_TOOLCHAIN"
            if ! has_word "$CORE_FEATURES" rust; then
                guest_rust_init "$EFF_RUST_TOOLCHAIN" "$EFF_RUST_COMPONENTS" "$EFF_RUST_TARGETS"
            elif [ "$EFF_RUST_TOOLCHAIN" != "$CORE_rust_toolchain" ]; then
                # This project's own version: installed beside the core's and
                # made the default, so rustup needs no network in a job.
                guest_echo "rust $EFF_RUST_TOOLCHAIN ($(rust_source_note); the core has $CORE_rust_toolchain)"
                guest_rust_flags "$EFF_RUST_COMPONENTS" "$EFF_RUST_TARGETS"
                printf '%s\n' "run_step 'rustup toolchain $EFF_RUST_TOOLCHAIN' as_runner rustup toolchain install $EFF_RUST_TOOLCHAIN --profile minimal \$comps \$targets" \
                    "run_step 'rustup default' as_runner rustup default $EFF_RUST_TOOLCHAIN"
            else
                mc=$(missing_words "$CORE_rust_components" "$PROFILE_RUST_COMPONENTS")
                mt=$(missing_words "$CORE_rust_targets" "$PROFILE_RUST_TARGETS")
                [ -z "$mc" ] || printf '%s\n' "run_step 'rustup component add' as_runner rustup component add $mc"
                [ -z "$mt" ] || printf '%s\n' "run_step 'rustup target add' as_runner rustup target add $mt"
                guest_echo "rust $EFF_RUST_TOOLCHAIN — $(rust_source_note); components added: '$mc'; targets added: '$mt'"
            fi
            for t in $PROFILE_RUST_EXTRA_TOOLCHAINS; do
                printf '%s\n' "run_step 'rustup toolchain $t' as_runner rustup toolchain install $t --profile minimal"
            done
            echo "echo \"CI_JOBVM_IMAGE: rustc \$(as_runner rustc --version); toolchains \$(as_runner rustup toolchain list | tr '\n' ' ')\""
            ;;
        cargo-tools) guest_cargo_tools "$PROFILE_CARGO_INSTALL" ;;
        crates-cache) guest_crates_cache ;;
        pcsclite) has_word "$CORE_FEATURES" pcsclite || echo "apt_install $(feature_apt pcsclite)" ;;
        go) guest_go_install "$PROFILE_GO_VERSION" "$PROFILE_GO_SHA256" ;;
        docker) has_word "$CORE_FEATURES" docker || { echo "apt_install $(feature_apt docker)"; guest_docker_setup; } ;;
        opencode) guest_opencode_install "$PROFILE_OPENCODE_VERSION" "$PROFILE_OPENCODE_SHA256" ;;
    esac
}

guest_project_script() {
    # $1 = proxy port. Only what differs from the core. Requires load_profile
    # (a project) and load_core.
    local f pkgs
    pkgs=$(echo $PROFILE_PACKAGES)               # a feature installs its own packages
    guest_common "$1"
    guest_prelude
    guest_apt_conf "$1"
    if [ -n "$pkgs" ]; then
        guest_echo "apt: $(echo $pkgs | wc -w) packages beyond the core"
        echo "apt_install $pkgs"
    fi
    for f in $PROFILE_FEATURES; do guest_feature_project "$f"; done
    has_word "$PROFILE_FEATURES" rust && guest_toolchain_record "$EFF_RUST_TOOLCHAIN"
    # the project's own steps, verbatim: run_step, as_runner and apt_install of
    # the prelude are its tools, as they are of the features above it
    if [ -n "${PROFILE_BUILD_HOOK:-}" ]; then
        guest_echo "build hook: $(basename "$PROFILE_BUILD_HOOK")"
        cat "$PROFILE_BUILD_HOOK"
    fi
    guest_package_export
    guest_epilogue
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

# --- the commands ---------------------------------------------------------------

cmd_image_script() {
    # Print the build VM's script for a profile — what `image build` runs in
    # the guest. For reading, and for `sh -n`.
    [ -n "$PROFILE_FILE" ] || { printf 'ci-jobvm: image script needs --profile FILE\n' >&2; exit 2; }
    load_profile "$PROFILE_FILE"
    resolve_rust_toolchain
    if [ "$PROFILE_LAYER" = core ]; then
        guest_core_script 3128
        return
    fi
    load_core
    EFF_RUST_TOOLCHAIN='' EFF_RUST_COMPONENTS='' EFF_RUST_TARGETS=''
    guest_project_script 3128
}

cmd_image_build() {
    # Builds the core from the base, or a project layer on the core; then
    # verifies what it captured, booted the way a job boots it.
    [ -n "$PROFILE_FILE" ] || usage
    load_profile "$PROFILE_FILE"
    need_root
    resolve_rust_toolchain
    need_cmds qemu-system-x86_64 qemu-img genisoimage nc socat python3
    EFF_RUST_TOOLCHAIN='' EFF_RUST_COMPONENTS='' EFF_RUST_TARGETS=''
    if [ "$PROFILE_LAYER" = core ]; then
        ensure_base
    else
        load_core
        verify_core
    fi
    local port bdir tmp pk_staged pk_err
    bid=build-$PROFILE-$(date +%s)
    BUILD_ID=$bid
    OUT_IMAGE=$STORE/golden-$PROFILE.qcow2
    mkdir -p "$STORE/build" "$STORE/logs"
    port=$(free_port)
    : > "$STORE/logs/image-build-egress.log"
    start_proxy "$port" "$STORE/logs/image-build-egress.log"
    trap cleanup EXIT INT TERM
    sleep 0.5
    kill -0 "$PROXY_PID" 2>/dev/null || die "the egress proxy did not start"
    bdir=$STORE/build/$bid
    install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$bdir"
    if [ "$PROFILE_LAYER" = core ]; then
        IMAGE=$BASE_IMAGE
        guest_core_script "$port" > "$bdir/user-data"
        log "image build: $bid — the core, from $(basename "$BASE_IMAGE"); ${SMP} vCPU, ${MEM} MB; layer on disk in $STORE/build"
    else
        IMAGE=$CORE_IMAGE
        guest_project_script "$port" > "$bdir/user-data"
        log "image build: $bid — the $PROFILE layer, on the core built $(man_get "$STORE/golden-core.manifest" built); ${SMP} vCPU, ${MEM} MB"
    fi
    log "rust $PROFILE_RUST_TOOLCHAIN — $(rust_source_note)"
    make_seed "$bdir"
    start_vm "$bdir" "$port"
    wait_vm "$bdir"
    [ "${VM_RC:-1}" = 0 ] && grep -q 'CI_JOBVM_IMAGE: DONE' "$bdir/serial.log" \
        || { cp -f "$bdir/serial.log" "$STORE/logs/$bid-serial.log"; rm -rf "$bdir"; die "the build VM did not finish (log: $STORE/logs/$bid-serial.log)"; }
    cp -f "$bdir/serial.log" "$STORE/logs/$bid-serial.log"
    listener_note "$PROFILE_LAYER" "$bdir/serial.log"
    grep -a 'CI_JOBVM_IMAGE: ci-jobvm-check-toolchain in /' "$bdir/serial.log" | tail -1 | grep -aq ': rc=0' \
        || log "note: ci-jobvm-check-toolchain did not pass in the build VM — $(grep -a 'CI_JOBVM_IMAGE: ci-jobvm-check-toolchain in /' "$bdir/serial.log" | tail -1 | sed 's/^.*in \/: //' | cut -c1-200); the verification boot decides"
    # What the image contains is what the build VM said it contains, read
    # back from its log — before anything is captured: a build whose package
    # list did not arrive whole yields no image and no manifest.
    if ! CACHE_COMMIT=$(cache_commit_from_log "$bdir/serial.log" 2>&1); then
        rm -rf "$bdir"; die "no image captured and no manifest written — $CACHE_COMMIT (build log: $STORE/logs/$bid-serial.log)"
    fi
    pk_staged=$STORE/build/$bid.packages
    if ! pk_err=$({ packages_from_log "$bdir/serial.log" > "$pk_staged"; } 2>&1); then
        rm -rf "$bdir" "$pk_staged"; die "no image captured and no manifest written — $pk_err (build log: $STORE/logs/$bid-serial.log)"
    fi
    PACKAGES_SHA256=$(sha256sum "$pk_staged" | cut -d' ' -f1)
    log "the image contains $(wc -l < "$pk_staged") packages${CACHE_COMMIT:+; crates cache from $CACHE_COMMIT}"
    out=$OUT_IMAGE
    tmp=$out.tmp.$$
    if [ "$PROFILE_LAYER" = core ]; then
        log "capturing the core image (compressed qcow2)"
        qemu-img convert -c -O qcow2 "$bdir/disk.qcow2" "$tmp" && chmod 444 "$tmp" && mv -f "$tmp" "$out" \
            || { rm -f "$tmp" "$pk_staged"; rm -rf "$bdir"; die "could not capture the core image"; }
    else
        # The project image is the build VM's layer: only what differs from the
        # core, with the core as its backing file. Converted with that backing
        # file, compressed — which keeps it a layer (tested 2026-12-05 on
        # throwaway images: identical content, only its own clusters written).
        # Without -B the same command would flatten the core into every project.
        log "capturing the project layer (compressed, on the core)"
        qemu-img convert -q -c -O qcow2 -B "$CORE_IMAGE" -F qcow2 "$bdir/disk.qcow2" "$tmp" \
            && chmod 444 "$tmp" && mv -f "$tmp" "$out" \
            || { rm -f "$tmp" "$pk_staged"; rm -rf "$bdir"; die "could not capture the project layer"; }
        ln -sfn "$(basename "$out")" "$STORE/golden.qcow2"
    fi
    rm -rf "$bdir"
    # The package list beside the manifest it belongs to, then the manifest —
    # each by one rename.
    mv -f "$pk_staged" "$STORE/golden-$PROFILE.packages"
    manifest=$STORE/golden-$PROFILE.manifest
    write_manifest "$manifest" || die "could not write the manifest $manifest (the image $out was captured; do not trust it without a manifest)"
    log "manifest: $manifest; package list: $STORE/golden-$PROFILE.packages"
    kill "$PROXY_PID" 2>/dev/null
    PROXY_PID=
    trap - EXIT INT TERM
    if [ "$PROFILE_LAYER" = core ]; then
        log "core image: $out ($(du -h "$out" | cut -f1)), manifest: $manifest"
    else
        log "project image: $out ($(du -h "$out" | cut -f1)) — a layer on $(basename "$CORE_IMAGE"); manifest: $manifest; golden.qcow2 -> $(basename "$out")"
    fi
    log "verifying the captured image, booted the way a job boots it"
    IMAGE=$out cmd_image_verify
}

guest_script_verify() {
    # POSIX sh; no network needed. Probes what a manifest can require.
    cat <<'VERIFY'
#!/bin/sh
exec >/dev/console 2>&1
( cd /opt/actions-runner && timeout 60 runuser -u runner -- ./bin/Runner.Listener --version </dev/null >/tmp/listener.out 2>&1 ); lrc=$?
echo "CI_JOBVM_CHECK: listener $(head -1 /tmp/listener.out) (rc=$lrc)"
p() { runuser -u runner -- env PATH="/home/runner/.cargo/bin:$PATH" "$@" 2>&1 | tr '\n' ' '; }
echo "CI_JOBVM_CHECK: rustc $(p rustc --version)"
echo "CI_JOBVM_CHECK: toolchains $(p rustup toolchain list)"
echo "CI_JOBVM_CHECK: targets $(p rustup target list --installed)"
echo "CI_JOBVM_CHECK: components $(p rustup component list --installed)"
echo "CI_JOBVM_CHECK: tools $(cd /home/runner/.cargo/bin 2>/dev/null && for t in *; do case $t in cargo|cargo-clippy|cargo-fmt|cargo-miri|clippy-driver|rls|rust-analyzer|rustc|rustdoc|rustfmt|rustup) ;; *) printf '%s=%s; ' "$t" "$(timeout 20 runuser -u runner -- env PATH="/home/runner/.cargo/bin:$PATH" "./$t" --version 2>&1 | head -1)" ;; esac; done)"
echo "CI_JOBVM_CHECK: runner groups $(id -nG runner 2>&1)"
echo "CI_JOBVM_CHECK: sudo group $(id -nG runner 2>/dev/null | grep -cw sudo)"
echo "CI_JOBVM_CHECK: toolchain-file $(cat /etc/ci-jobvm/toolchain 2>&1)"
# Go, when the image has it: the version the runner sees, and the image's own
# record of it (/etc/ci-jobvm/go). `go env` as the runner: cgo enabled (the
# -race builds of the tollgate tests need it), and a writable cache. An image
# without Go says so once and probes nothing (the judge asks only a manifest
# with go_version).
if command -v go >/dev/null 2>&1; then
echo "CI_JOBVM_CHECK: go $(p go version 2>&1)"
echo "CI_JOBVM_CHECK: go-file $(cat /etc/ci-jobvm/go 2>&1)"
ge=''
for k in GOPATH GOCACHE CGO_ENABLED GOTOOLCHAIN; do ge="$ge$k=$(runuser -u runner -- env PATH="/home/runner/.cargo/bin:$PATH" go env "$k" 2>&1 | tr '\n' ' ' | sed 's/ *$//') "; done
echo "CI_JOBVM_CHECK: go-env $ge"
d=$(mktemp -d) && chmod 755 "$d" && printf 'package main\nfunc main() {}\n' > "$d/main.go" && printf 'module probe\n' > "$d/go.mod"
gob=$(cd "$d" && runuser -u runner -- env PATH="/home/runner/.cargo/bin:$PATH" go build -o /dev/null . 2>&1); grc=$?
echo "CI_JOBVM_CHECK: go-build rc=$grc $gob"
rm -rf "$d"
else
echo "CI_JOBVM_CHECK: go none (the image has no Go)"
fi
# Docker, when the image has it: the daemon answers the runner user. No
# network is needed for that, so the verification boot (which has none) can
# prove it: the daemon starts at boot; waited for here, with a bound.
if command -v docker >/dev/null 2>&1; then
    systemctl is-active docker >/dev/null 2>&1 || systemctl start docker >/dev/null 2>&1
    i=0; while [ "$i" -lt 60 ] && ! docker info >/dev/null 2>&1; do sleep 1; i=$((i + 1)); done
    echo "CI_JOBVM_CHECK: docker $(timeout 60 runuser -u runner -- docker version --format '{{.Server.Version}}' 2>&1 | tr '\n' ' ')"
    echo "CI_JOBVM_CHECK: docker-info $(docker info --format '{{.ServerVersion}} {{.Driver}}' 2>&1 | tr '\n' ' ')"
fi
# OpenCode, when the image has it: the binary the runner sees, the image's
# own record of it (/etc/ci-jobvm/opencode: version and sha256), and the
# installed binary still digesting to that record. No network is needed.
if command -v opencode >/dev/null 2>&1; then
echo "CI_JOBVM_CHECK: opencode $(p opencode --version)"
echo "CI_JOBVM_CHECK: opencode-file $(cat /etc/ci-jobvm/opencode 2>&1)"
ocr=$(printf '%s  /usr/local/bin/opencode\n' "$(awk '{print $2}' /etc/ci-jobvm/opencode 2>/dev/null)" | sha256sum -c - >/dev/null 2>&1 && echo rc=0 || echo rc=1)
echo "CI_JOBVM_CHECK: opencode-digest $ocr"
else
echo "CI_JOBVM_CHECK: opencode none (the image has no OpenCode)"
fi
# The check script, both outcomes, in a VM that has no network at all: in /
# the image's own toolchain is the active one; under a pin no image can have
# (1.23.45 was never released) it refuses — and installs nothing to help itself.
ct() { runuser -u runner -- env PATH="/home/runner/.cargo/bin:$PATH" ci-jobvm-check-toolchain >/tmp/ct.out 2>&1; echo "rc=$? $(tr '\n' ' ' </tmp/ct.out)"; }
echo "CI_JOBVM_CHECK: check-equal $(cd / && ct)"
pin=$(mktemp -d) && chmod 755 "$pin" && printf '[toolchain]\nchannel = "1.23.45"\n' > "$pin/rust-toolchain.toml"
echo "CI_JOBVM_CHECK: check-missing $(cd "$pin" && ct)"
rm -rf "$pin" /tmp/ct.out
echo "CI_JOBVM_CHECK: DONE"
systemctl poweroff
VERIFY
}

cmd_image_verify() {
    # Boots an image the way a job VM does (layer on a bounded tmpfs of its own, no network at all)
    # and checks it against its own manifest: the runner's listener starts,
    # the manifest's toolchain, components, targets and tools are there, the
    # image's own record of its toolchain is that toolchain and its check
    # script passes and refuses as it should, and the runner user has no
    # sudo. Verdict from the VM's own output (verify_verdict).
    need_root
    need_cmds qemu-system-x86_64 qemu-img genisoimage mount umount findmnt df
    local img=${IMAGE:-$GOLDEN} port dir name line m
    img=$(readlink -f "$img")
    [ -r "$img" ] || { printf 'ci-jobvm: no image at %s\n' "$img" >&2; exit 3; }
    m=${img%.qcow2}.manifest
    [ -r "$m" ] || { printf 'ci-jobvm: no manifest next to %s — not an image this tool built\n' "$img" >&2; exit 3; }
    check_image_chain "$img"
    # The layer of this verification boot: on a tmpfs of its own, bounded. The
    # exit trap is armed first, so a signal on the way in still takes it away.
    ram_limit_resolve
    trap cleanup EXIT INT TERM
    ram_mount "verify-$(date +%s)-$$"
    need_tmpfs_ram
    VM_WATCHDOG=240
    name=verify-$(date +%s)
    dir=$RAM_MOUNT/$name
    CUR_ID=$name
    install -d -m 700 -o "$VM_USER" -g "$VM_USER" "$dir"
    IMAGE=$img
    guest_script_verify > "$dir/user-data"
    make_seed "$dir"
    log "verify: booting $name from $(basename "$img")"
    start_vm "$dir" ""
    wait_vm "$dir"
    teardown_vm "$dir"
    CUR_ID=
    line=$STORE/logs/$name-serial.log
    log "VM gone; wall ${VM_WALL:-?} s (qemu rc ${VM_RC:-?})"
    verify_verdict "$m" "$line"
}

verify_verdict() {
    # $1 = a manifest, $2 = the serial log of a verification boot. Every
    # check a manifest can require, against what the VM said; prints them
    # and VERDICT: PASS or FAIL. On its own so --self-test can feed it logs
    # written by hand.
    python3 - "$1" "$2" <<'PY'
import re, sys
man = {}
for line in open(sys.argv[1], errors="replace"):
    if "=" in line:
        k, v = line.rstrip("\n").split("=", 1)
        man[k] = v
text = open(sys.argv[2], errors="replace").read()

def get(key):
    m = re.search(r"CI_JOBVM_CHECK: " + key + r" ?(.*)", text)
    return m.group(1).strip() if m else ""

bad = []
lis = get("listener")
if not re.search(r"\d+\.\d+\.\d+", lis) or not lis.endswith("(rc=0)"):
    bad.append(f"runner listener: {lis[:160]!r}, want a version number and rc=0")
if man.get("rust_toolchain", ""):
    if man["rust_toolchain"] not in get("rustc"):
        bad.append(f"rustc: {get('rustc')[:80]!r}, want {man['rust_toolchain']}")
    installed = get("targets").split()
    for t in man.get("rust_targets", "").split():
        if t not in installed:
            bad.append(f"target {t} is not installed")
    components = get("components").split()
    for c in man.get("rust_components", "").split():
        if not any(x == c or x.startswith(c + "-") for x in components):
            bad.append(f"component {c} is not installed")
    toolchains = get("toolchains").split()
    for v in man.get("rust_extra_toolchains", "").split():
        if not any(x == v or x.startswith(v + "-") for x in toolchains):
            bad.append(f"toolchain {v} is not installed")
    # the image's own record of its toolchain, and the script a job compares it with
    tf = get("toolchain-file")
    if tf != man["rust_toolchain"]:
        bad.append(f"/etc/ci-jobvm/toolchain is {tf[:80]!r}, want {man['rust_toolchain']}")
    ct = get("check-equal")
    if not ct.startswith("rc=0"):
        bad.append(f"ci-jobvm-check-toolchain where nothing is pinned: {ct[:160]!r}, want rc=0")
    cm = get("check-missing")
    if not cm.startswith("rc=1") or "this repository pins 1.23.45" not in cm:
        bad.append(f"ci-jobvm-check-toolchain under a pin this image cannot have: {cm[:160]!r}, want rc=1 naming the pin")
if man.get("opencode_version", ""):
    ov = get("opencode")
    if not re.search(r"v?" + re.escape(man["opencode_version"]) + r"(?![\w.])", ov):
        bad.append(f"opencode: {ov[:120]!r}, want the pinned release {man['opencode_version']}")
    rec = (get("opencode-file") or "").split()
    if len(rec) != 2 or rec[0] != man["opencode_version"] or rec[1] != man["opencode_sha256"]:
        bad.append(f"/etc/ci-jobvm/opencode is {get('opencode-file')[:120]!r}, want '{man['opencode_version']} {man['opencode_sha256']}'")
    if not get("opencode-digest").startswith("rc=0"):
        bad.append(f"/usr/local/bin/opencode does not digest to the recorded pin: {get('opencode-digest')[:80]!r}")
# each cargo tool, by exactly the version the manifest names (name@X.Y.Z)
reported = {}
for item in get("tools").split("; "):
    if "=" in item:
        k, v = item.split("=", 1)
        reported[k.strip()] = v.strip().rstrip(";")
for spec in man.get("cargo_tools", "").split():
    name, _, ver = spec.partition("@")
    if not re.fullmatch(r"[0-9]+\.[0-9]+\.[0-9]+", ver):
        bad.append(f"cargo_tools entry {spec!r} names no exact version (name@X.Y.Z)")
        continue
    got = reported.get(name)
    if got is None:
        bad.append(f"cargo tool {name}: no such binary in ~/.cargo/bin reported a version")
    elif not re.search(r"(?<![\w.])" + re.escape(ver) + r"(?![\w.])", got):
        bad.append(f"cargo tool {name}: it reports '{got}', want exactly {ver}")
groups = get("runner groups").split()
if "sudo" in groups:
    bad.append("the runner user is in the sudo group (jobs must not have root)")
if get("sudo group") != "0":
    bad.append("the runner user can sudo")
# Which groups the runner user may be in: with the docker feature, the
# docker group is the one relaxation the owner allowed (2026-12-27) — the
# isolation is the VM; without it, the runner user is in no group but its
# own. Either way no sudo.
allowed = {"runner"} | ({"docker"} if "docker" in man.get("features", "").split() else set())
extra = [g for g in groups if g not in allowed]
if extra:
    bad.append(f"the runner user is in group(s) {extra}, beyond {sorted(allowed)}")
if "docker" in man.get("features", "").split():
    dv = get("docker")
    if not re.search(r"^\d+\.\d+", dv):
        bad.append(f"docker: the daemon does not answer the runner user: {dv[:160]!r}, want a server version")
if man.get("go_version", ""):
    gv = get("go")
    if not re.search(r"go version go" + re.escape(man["go_version"]) + r" ", gv):
        bad.append(f"go: {gv[:120]!r}, want 'go version go{man['go_version']}'")
    if get("go-file") != man["go_version"]:
        bad.append(f"/etc/ci-jobvm/go is {get('go-file')[:80]!r}, want {man['go_version']}")
    env = dict(x.split("=", 1) for x in get("go-env").split() if "=" in x)
    if env.get("CGO_ENABLED") != "1":
        bad.append(f"go env CGO_ENABLED is {env.get('CGO_ENABLED')!r}, want 1 (cgo: the -race builds need it)")
    if not get("go-build").startswith("rc=0"):
        bad.append(f"a hello-world go build as the runner user did not succeed: {get('go-build')[:160]!r}")
if "CI_JOBVM_CHECK: DONE" not in text:
    bad.append("the verification VM did not finish")
for l in text.splitlines():
    if "CI_JOBVM_CHECK:" in l:
        print("  " + re.sub(r"^.*(CI_JOBVM_CHECK:)", r"\1", l)[:200])
print("VERDICT: " + ("PASS" if not bad else "FAIL — " + "; ".join(bad)))
sys.exit(0 if not bad else 1)
PY
}

cmd_image_info() {
    # What an image is: qemu's view of it, its chain to the core, its manifest.
    local img m
    need_cmds qemu-img
    img=$(readlink -f "${IMAGE:-$GOLDEN}")
    [ -e "$img" ] || { printf 'ci-jobvm: no image at %s\n' "$img" >&2; exit 3; }
    qemu-img info "$img" | grep -E 'virtual size|disk size|backing file' | sed 's/^/  /'
    m=${img%.qcow2}.manifest
    if [ -f "$m" ]; then
        sed 's/^/  /' "$m"
        printf '  sha256 now: %s\n' "$(sha256sum "$img" | cut -d' ' -f1)"
        if [ "$(man_get "$m" layer)" = project ]; then
            check_image_chain "$img" && log "it sits on the core it was built on"
        fi
    else
        log "no manifest for $img: its provenance is unknown"
    fi
}

cmd_fuzz() {
    # The proxy's randomised test, on this tree's proxy: the line and the exit
    # code are the proxy's own.
    need_cmds python3
    exec python3 "$HERE/ci-jobvm-egress.py" --fuzz "$FUZZ_SECS" --seed "$FUZZ_SEED" --min-cases "$FUZZ_MIN"
}

# --- argument parsing ----------------------------------------------------------

cmd=${1:-}
[ -n "$cmd" ] || usage
shift
case "$cmd" in
    -h|--help) usage ;;
    --self-test) cmd_self_test; exit $? ;;
    dry-run|run|status|clean|shell|install|net-up|net-down|net-status|net-pin|fuzz) ;;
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
        --session-label) SESSION_LABEL=${2:?}; shift 2 ;;
        --jobs)
            # likewise: a number that is not one is refused before anything is made
            [ $# -ge 2 ] || usage
            JOBS=$(jobs_ok "$2") || { printf '%s\n\n' "$JOBS" >&2; usage; }
            shift 2 ;;
        --label) EXTRA_LABELS+=("${2:?}"); shift 2 ;;
        --standing-label)
            # The machine's own label. Refused here, whole, before the command
            # does anything at all — a malformed name must never reach a log
            # line or a registration.
            [ $# -ge 2 ] || usage
            STANDING_LABEL=$(standing_label_ok "$2") || { printf '%s\n\n' "$STANDING_LABEL" >&2; usage; }
            shift 2 ;;
        --kind)
            # The kind of VM the run's jobs ask for — likewise, whole, first.
            [ $# -ge 2 ] || usage
            KIND=$(kind_ok "$2") || { printf '%s\n\n' "$KIND" >&2; usage; }
            shift 2 ;;
        --image) IMAGE=${2:?}; shift 2 ;;
        --smp) SMP=${2:?}; shift 2 ;;
        --mem) MEM=${2:?}; shift 2 ;;
        --disk-gb) DISK_GB=${2:?}; shift 2 ;;
        --idle-timeout) IDLE_TIMEOUT=${2:?}; shift 2 ;;
        --job-timeout) JOB_TIMEOUT=${2:?}; shift 2 ;;
        --max-lifetime)
            # Refused here, whole, before the command does anything at all.
            [ $# -ge 2 ] || usage
            MAX_LIFETIME=$(max_lifetime_ok "$2") || { printf '%s\n\n' "$MAX_LIFETIME" >&2; usage; }
            LIFETIME_GIVEN=1
            shift 2 ;;
        --ram-limit-gb)
            # likewise: a bad limit is refused before anything is made
            [ $# -ge 2 ] || usage
            RAM_LIMIT_GIVEN=$(ram_limit_ok "$2") || { printf '%s\n\n' "$RAM_LIMIT_GIVEN" >&2; usage; }
            shift 2 ;;
        --scratch-dir) SCRATCH_DIR=${2:?}; shift 2 ;;
        --scratch-gb)
            # likewise: a bad cap is refused before anything is made
            [ $# -ge 2 ] || usage
            SCRATCH_GB=$(scratch_gb_ok "$2") || { printf '%s\n\n' "$SCRATCH_GB" >&2; usage; }
            shift 2 ;;
        --profile) PROFILE_FILE=${2:?}; shift 2 ;;
        --dir) SHELL_DIR=${2:?}; shift 2 ;;
        --artifacts) ARTIFACTS=${2:?}; shift 2 ;;
        --import)
            # what the session sends in after the VM has booted; checked by cmd_shell, whole
            [ "$cmd" = shell ] || { printf 'ci-jobvm: --import is an option of shell, not of %s\n\n' "$cmd" >&2; usage; }
            [ $# -ge 2 ] || usage
            IMPORTS+=("${2:?}"); shift 2 ;;
        --layer-tmpfs)
            [ "$cmd" = shell ] || { printf 'ci-jobvm: --layer-tmpfs is an option of shell, not of %s\n\n' "$cmd" >&2; usage; }
            SHELL_TMPFS=1; shift ;;
        --) [ "$cmd" = shell ] || { printf 'ci-jobvm: unknown option for %s: --\n\n' "$cmd" >&2; usage; }
            # a `--` with nothing after it is neither a command nor "no -- at all"
            [ $# -ge 2 ] || { printf 'ci-jobvm: nothing follows -- : give the command the VM runs, or no -- at all for a shell\n\n' >&2; usage; }
            shift; SHELL_CMD=("$@"); break ;;
        --seed) FUZZ_SEED=${2:?}; shift 2 ;;
        --min-cases) FUZZ_MIN=${2:?}; shift 2 ;;
        [0-9]*)
            [ "$cmd" = fuzz ] || { printf 'ci-jobvm: unknown option for %s: %s\n\n' "$cmd" "$1" >&2; usage; }
            FUZZ_SECS=$1; shift ;;
        *) printf 'ci-jobvm: unknown option for %s: %s\n\n' "$cmd" "$1" >&2; usage ;;
    esac
done
# A session label is refused here, whole, before the command does anything at
# all (refusing needs neither root nor the tunnel) — a malformed one must
# never reach a log line or a registration. Only `run` has sessions.
if [ -n "$SESSION_LABEL" ]; then
    [ "$cmd" = run ] || { printf 'ci-jobvm: --session-label is an option of run, not of %s\n\n' "$cmd" >&2; usage; }
    session_label_ok "$SESSION_LABEL" || { printf 'ci-jobvm: not a session label: %q — ci- plus 8 lower-case hex digits, e.g. ci-0badf00d\n\n' "$SESSION_LABEL" >&2; usage; }
fi
# A standing label names a machine, and only a run registers one; a kind
# names the VM a job asks for, and only a run boots one.
if [ -n "$STANDING_LABEL" ]; then
    [ "$cmd" = run ] || { printf 'ci-jobvm: --standing-label is an option of run, not of %s\n\n' "$cmd" >&2; usage; }
fi
if [ -n "$KIND" ]; then
    [ "$cmd" = run ] || { printf 'ci-jobvm: --kind is an option of run, not of %s\n\n' "$cmd" >&2; usage; }
fi
# Only a run whose layers are on a mount takes a limit: `image build` keeps
# its on disk; `shell` keeps its on disk unless its layer is in memory
# (--layer-tmpfs, or an --import).
if [ -n "$RAM_LIMIT_GIVEN" ] && [ "$cmd" != run ] && [ "$cmd" != dry-run ] && [ "$cmd" != image-verify ] \
        && { [ "$cmd" != shell ] || ! shell_layer_in_ram; }; then
    printf 'ci-jobvm: --ram-limit-gb is an option of run, dry-run and image verify — and of shell whose layer is in memory (--layer-tmpfs, or an --import) — not of %s\n\n' "$cmd" >&2; usage
fi
# --artifacts is local mode's (shell): the second serial port, where the VM hands out.
if [ -n "$ARTIFACTS" ]; then
    [ "$cmd" = shell ] || { printf 'ci-jobvm: --artifacts is an option of shell, not of %s\n\n' "$cmd" >&2; usage; }
fi
# --scratch-dir and --scratch-gb go together, and are for the commands that
# boot a VM on a layer of the run's: run, dry-run, shell.
if [ -n "$SCRATCH_DIR$SCRATCH_GB" ]; then
    case "$cmd" in run|dry-run|shell) ;; *) printf 'ci-jobvm: --scratch-dir and --scratch-gb are options of run, dry-run and shell, not of %s\n\n' "$cmd" >&2; usage ;; esac
    { [ -n "$SCRATCH_DIR" ] && [ -n "$SCRATCH_GB" ]; } || { printf 'ci-jobvm: --scratch-dir needs --scratch-gb, and --scratch-gb needs --scratch-dir\n\n' >&2; usage; }
fi

# A layer on a scratch (--scratch-dir) is a layer on a disk, and a layer in
# memory is asked for by --layer-tmpfs, or implied by an --import: where a
# credential is written in the VM is no place on a disk (#105). The two
# cannot both hold for one VM — refused whole, before anything is made
# (found in the merge of #105 with --scratch-dir: start_vm would have put
# the layer on the scratch while the session believed it in memory).
if [ -n "$SCRATCH_DIR$SCRATCH_GB" ] && [ "$cmd" = shell ] && shell_layer_in_ram; then
    printf 'ci-jobvm: --scratch-dir puts the layer on a disk, and a layer in memory is asked for (--layer-tmpfs, or an --import: where a credential is written in the VM is no place on a disk) — give one or the other\n\n' >&2; usage
fi
# `shell`: the profile names the image, a command (if any) follows `--`, and
# --dir is nobody else's — all refused here, whole, before anything is made.
if [ "$cmd" = shell ]; then
    [ -n "$PROFILE_FILE" ] || { printf 'ci-jobvm: shell needs --profile FILE — the project whose image the VM boots\n\n' >&2; usage; }
elif [ -n "$SHELL_DIR" ]; then
    printf 'ci-jobvm: --dir is an option of shell, not of %s\n\n' "$cmd" >&2; usage
fi
# A repository outside tools/ci-jobvm-orgs.txt is refused here, whole — before
# the namespace, a tunnel, a registration or a VM (owner's ruling 2026-12-27).
if [ -n "$REPO_SLUG" ]; then org_allowed "$REPO_SLUG" || die "$(org_refusal "$REPO_SLUG")"; fi

# Everything that can carry job traffic runs inside the CI namespace, or not
# at all. This re-executes the same command there; inside, need_tunnel proves
# the egress address before any VM starts.
case "$cmd" in
    dry-run|run|image-build|shell)
        if [ -z "${CI_JOBVM_IN_NS:-}" ]; then
            ns_running || die "no CI network: bring the tunnel up first (tools/ci-jobvm.sh net-up). Nothing runs without it."
            # The registration credential crosses on a file descriptor, never
            # in the environment of ip, env or what follows.
            if [ -n "$REG_TOKEN" ]; then
                exec ip netns exec "$NS" env CI_JOBVM_IN_NS=1 CI_JOBVM_TOKEN_FD=1 "$0" "${ARGS[@]}" 3<<<"$REG_TOKEN"
            fi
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
    shell) cmd_shell ;;
    status) cmd_status ;;
    clean) cmd_clean ;;
    fuzz) cmd_fuzz ;;
    image-base)
        need_cmds curl sha512sum
        ensure_base ;;
    image-build) cmd_image_build ;;
    image-verify) cmd_image_verify ;;
    image-info) cmd_image_info ;;
    image-script) cmd_image_script ;;
esac
