# The javacard image's own build steps, beyond its features and packages: the
# i386 runtime the kit's simulator needs, GlobalPlatformPro at one version
# and one digest, and the check a session runs against the kit once it has
# arrived. Public software only, from deb.debian.org and github.com — never
# Oracle: the kit is a licensed input that nobody in this tree downloads
# (docs/ci-jobvm.md, "A licensed input: the Oracle kit"), and no file of it
# is named here except in the check's digest list, by digest.
#
# The pins — every digest this image is built from:
#   GlobalPlatformPro v25.10.20, gp.jar (14,840,623 bytes)
#     c88e0c5093032ec4571571f5397b6174e56bf632667950fa5bb716338534b122
#   is the release asset's digest three ways (2026-12-27): as GitHub's API
#   gives it for the asset, as the downloaded file hashes, and as
#   ai-legion's /usr/local/share/ccid-bench/gp.jar — the bench's, which
#   answers "GlobalPlatformPro v25.10.20". The release page publishes no
#   checksum file of its own; the API's digest is the release's word for it.
#   The kit's digests are the check's own, below, from
#   Amperstrand/amperstrand-ops reports/javacard-farm/kit.json.
GP_VERSION=25.10.20
GP_SHA256=c88e0c5093032ec4571571f5397b6174e56bf632667950fa5bb716338534b122

# The simulator is a 32-bit x86 ELF: interpreter /lib/ld-linux.so.2, NEEDED
# libcrypto.so.3 (the kit's own) and libc.so.6. libc6:i386 is the one
# package it takes from Debian — in trixie it ships /lib/ld-linux.so.2 and
# /usr/lib/i386-linux-gnu/libc.so.6 (the suite's Contents-i386), and apt
# brings libgcc-s1:i386 and gcc-14-base:i386 with it. The architecture goes
# first; apt_install fetches the lists afresh, so the i386 ones are read.
run_step 'dpkg: add architecture i386' dpkg --add-architecture i386
apt_install libc6:i386
# The loader answers, as the user a job runs as — all an image without the
# kit can show of an i386 binary starting. The kit is never here at build
# time.
run_step 'i386 loader' as_runner sh -c '/lib/ld-linux.so.2 --version | head -1'
run_step 'i386 libc' dpkg-query -W libc6:i386

run_step "GlobalPlatformPro $GP_VERSION: download" curl -fsSL --retry 3 --max-time 900 -o /tmp/gp.jar \
    "https://github.com/martinpaljak/GlobalPlatformPro/releases/download/v$GP_VERSION/gp.jar"
run_step 'GlobalPlatformPro: digest' sh -c "printf '%s  %s\n' '$GP_SHA256' /tmp/gp.jar | sha256sum -c -"
install -D -m 644 /tmp/gp.jar /usr/local/share/ccid-bench/gp.jar
rm -f /tmp/gp.jar
# Where the bench keeps it, and how it runs it: /usr/local/bin/gp is
# `java -jar` of the jar (ai-legion, 2026-12-27).
cat > /usr/local/bin/gp <<'WRAPPER'
#!/bin/sh
# gp — GlobalPlatformPro, the jar pinned in the image
exec java -jar /usr/local/share/ccid-bench/gp.jar "$@"
WRAPPER
chmod 755 /usr/local/bin/gp
run_step 'java' as_runner sh -c 'java -version 2>&1 | head -1'
run_step 'GlobalPlatformPro' as_runner sh -c 'gp --version 2>&1 | head -1'

# What a session runs against the kit at boot, before anything of it is
# started — a workflow's first step, as ci-jobvm-check-toolchain is, or the
# start-up script once the factory attaches the kit itself (--licensed,
# proposed; docs/ci-jobvm.md). Baked in whole, between a marker it cannot
# contain, as the core bakes its own check.
cat > /usr/local/bin/javacard-kit-check <<'JAVACARD_KIT_CHECK'
#!/bin/sh
# javacard-kit-check — is the directory JAVACARD_KIT names the Oracle Java
# Card Development Kit 26.1 kit the bench measured?
#
#   exit 0   every entry is there and hashes to its digest — "javacard kit:
#            ok <path>"; or no kit is named and none is required — "absent"
#   exit 1   an entry missing or different, a required kit absent, the name
#            not a directory — every reason, one line each
#
# The kit is proprietary and never in an image: it arrives after the boot,
# as a licensed input, and this is the gate a session passes before
# anything of it is started. Nothing of a kit that fails is to be used. The
# digests are Amperstrand/amperstrand-ops reports/javacard-farm/kit.json's
# (schema amperstrand.javacard.kit/v1): its nine files — the six a lane
# uses and the bundled 32-bit OpenSSL jcsl loads — and its two archives,
# verbatim. The archives too, so that a directory is the kit as licensed and
# unpacked, not a selection of it; the CAPs beside it are not in that list
# and are not covered here.
#
#   JAVACARD_KIT=DIR          the kit, as the host attached it (read-only)
#   JAVACARD_KIT_REQUIRED=1   no kit is a failure, not an absence (any set
#                             value but 0, no and false means the same)
set -u
say() { printf 'javacard kit: %s\n' "$*"; }
kit=${JAVACARD_KIT:-}
if [ -z "$kit" ]; then
    case "${JAVACARD_KIT_REQUIRED:-}" in ''|0|no|false) ;; *)
        say "FAIL JAVACARD_KIT_REQUIRED=1, but JAVACARD_KIT names no kit — the Oracle kit is a licensed input and arrives after the boot; nothing of the farm can run without it"
        exit 1
        ;;
    esac
    say "absent (JAVACARD_KIT is not set)"
    exit 0
fi
if [ ! -d "$kit" ]; then
    say "FAIL $kit is not a directory"
    exit 1
fi
kit=$(cd "$kit" && pwd -P) || exit 1
fail=0
n=0
while read -r rel want || [ -n "$rel" ]; do
    [ -n "$rel" ] || continue
    n=$((n + 1))
    f=$kit/$rel
    if [ ! -f "$f" ]; then
        say "FAIL $rel: missing"
        fail=1
        continue
    fi
    got=$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1)
    if [ "$got" != "$want" ]; then
        say "FAIL $rel: sha256 ${got:-unreadable}, want $want"
        fail=1
    fi
done <<'DIGESTS'
sim/runtime/bin/jcsl d66e66bb3ac5c6f477404cc8df16f4c90febe325b210bdbce59affb64d34913a
sim/runtime/bin/jcsl-configured 9ca756b1398ad18a8f5984663774a56f74bfbc6a049e275d88b2145e0be850b6
sim/drivers/IFDHandler/libjcsdkifdh.so 83b04ffa07a40151020b36b639e0588e689ebd447bf9d8dcdeffe105deadeb26
sim/client/COMService/socketprovider.jar 89ab2d43f6f2e6a6e561cec19201faa4236070c79ba291084aabf25c24e86c60
sim/client/AMService/amservice.jar df73c8cdf88e55a29b85e86468c3a45f5f582b8079d5a1234fce7b38d651b8e7
sim/tools/Configurator.jar f9d402cd9d1ef7a9a874a1849c9801a1fc9982e572f784ef8bad8d00fe8defbf
sim/runtime/bin/libcrypto.so.3 1db701616f4f1f5672855a58cc60db998a8c9d50c83c049ba1957c3b6c886871
sim/runtime/bin/libssl.so.3 1e6f45d6fe0c7ab2c5fb1106161d508ef5b25eb47d7520dd45082f6f586cf5ec
sim/runtime/bin/legacy.so f29a0f52d76edbc82239b63296762b6f3ebff48ba96ad1e3605b860db8dbd203
java_card_devkit_simulator-linux-bin-v26.1-b_921-02-NOV-2026.tar.gz 1a66f9d543d5c4967493dff56d3ace5a8fa4cea301f0a8254c8e3b17a32a06ec
java_card_devkit_tools-bin-v26.1-b_857-02-NOV-2026.zip daf58641246807ec554553aa85182db97c4c0c6f1c57610e39b1e6162e2d92e1
DIGESTS
# The list is the list: eleven entries were read, or the check itself is
# broken — and a broken check passes nothing.
if [ "$n" -ne 11 ]; then
    say "FAIL the digest list is $n entries, not 11 — the check is broken; nothing of the kit is used"
    exit 1
fi
if [ "$fail" != 0 ]; then
    say "FAIL $kit is not the kit the bench measured — nothing of it is used"
    exit 1
fi
say "ok $kit"
JAVACARD_KIT_CHECK
chmod 755 /usr/local/bin/javacard-kit-check

# How the kit reaches the VM: as a licensed input, on the seed disc
# (tools/ci-jobvm.sh run|shell --licensed jcdk=DIR; docs/ci-jobvm.md, "A
# licensed input"). What takes it off the disc is the image's own, baked in
# whole between a marker it cannot contain: the slot service runs it at boot,
# and a session may run it by hand. The image has no xorriso and is never
# expected to: root mounts the disc read-only.
cat > /usr/local/bin/ci-jobvm-licensed <<'CI_JOBVM_LICENSED'
#!/bin/sh
# ci-jobvm-licensed — take a licensed input off this VM's seed disc.
#
#   ci-jobvm-licensed [--to USER] NAME [DEST]
#
# A licensed input (tools/ci-jobvm.sh run|shell --licensed NAME=PATH) reaches
# the VM on the seed disc NoCloud reads (LABEL=cidata): a file as NAME, a
# directory as one tar stream NAME.tar. This finds the disc, takes the entry
# to DEST/NAME — DEST is /run/ci-jobvm-licensed by default: a tmpfs, root's
# alone, mode 700 — a stream unpacked, a file copied; unmounts the disc; and
# prints the path. With --to USER the directory becomes USER's, for a session
# whose own user reads the input.
#
#   CI_JOBVM_SEED=ISO|DIR   the disc, or a directory that stands for one (a
#                            test); found by its label otherwise
#   root mounts the disc read-only; not root, a directory is read where it is
#   and an ISO is read with `xorriso -osirrox` when there is one — the image
#   carries none, so the not-root path is a test's
#
#   exit 0   the path, on stdout, and nothing else there
#   exit 1   NAME is not a name, is not on the disc, or could not be taken
#            off — one line, why, on stderr; nothing half-written stays
set -u
fail() { printf 'ci-jobvm-licensed: FAIL %s\n' "$*" >&2; exit 1; }
to='' name='' dest=${CI_JOBVM_LICENSED_DIR:-/run/ci-jobvm-licensed}
while [ $# -gt 0 ]; do
    case "$1" in
        --to) [ $# -ge 2 ] || fail "--to wants a user"; to=$2; shift 2 ;;
        --to=*) to=${1#--to=}; shift ;;
        -*) fail "unknown option: $1 (ci-jobvm-licensed [--to USER] NAME [DEST])" ;;
        *) if [ -z "$name" ]; then name=$1; else dest=$1; fi; shift ;;
    esac
done
[ -n "$name" ] || fail "no NAME (ci-jobvm-licensed [--to USER] NAME [DEST])"
case "$name" in ''|.|..|*[!A-Za-z0-9._+-]*) fail "not a name: $name (letters, digits, dot, underscore, plus, minus)" ;; esac
if [ -n "$to" ]; then
    case "$to" in ''|.|..|*[!A-Za-z0-9._+-]*) fail "not a user: $to" ;; esac
    id -u "$to" >/dev/null 2>&1 || fail "no user $to on this system"
fi
seed=${CI_JOBVM_SEED:-}
if [ -z "$seed" ]; then
    seed=$(blkid -L cidata 2>/dev/null || true)
    [ -n "$seed" ] && [ -b "$seed" ] || seed=/dev/disk/by-label/cidata
    [ -b "$seed" ] || [ -e "$seed" ] || fail "no seed disc (nothing is labelled cidata); CI_JOBVM_SEED names one"
fi
[ -e "$seed" ] || fail "no seed at $seed"
umask 077
mkdir -p "$dest" 2>/dev/null || fail "could not make $dest"
# everything is taken into a scratch directory of this take's own and moved
# into place at the end: a take that fails leaves nothing half-written
part=$dest/.take.$$
mnt=
cleanup() { [ -z "$mnt" ] || { umount "$mnt" 2>/dev/null || true; rmdir "$mnt" 2>/dev/null || true; }; rm -rf "$part"; }
trap cleanup EXIT
trap 'cleanup; exit 130' INT TERM
mkdir "$part" || fail "could not make $part"
if [ -d "$seed" ]; then
    src=$seed
elif [ "$(id -u)" = 0 ]; then
    mnt=$dest/.seed.$$
    mkdir "$mnt" || fail "could not make $mnt"
    mount -o ro "$seed" "$mnt" 2>/dev/null || fail "could not mount $seed read-only"
    src=$mnt
else
    command -v xorriso >/dev/null 2>&1 || fail "not root, $seed is not a directory and there is no xorriso: the disc cannot be read"
    mkdir "$part/disc" || fail "could not make $part/disc"
    xorriso -osirrox on -indev "$seed" -extract "/$name.tar" "$part/disc/$name.tar" 2>/dev/null \
        || xorriso -osirrox on -indev "$seed" -extract "/$name" "$part/disc/$name" 2>/dev/null \
        || fail "$name is not on the seed disc"
    src=$part/disc
fi
if [ -f "$src/$name.tar" ]; then
    mkdir "$part/unpack" || fail "could not make $part/unpack"
    tar -xpf "$src/$name.tar" -C "$part/unpack" --no-same-owner || fail "could not unpack $name.tar"
    rm -rf "${dest:?}/$name"
    mv "$part/unpack" "$dest/$name" || fail "could not move the unpacked $name into $dest"
elif [ -f "$src/$name" ]; then
    cp "$src/$name" "$part/$name" || fail "could not copy $name"
    chmod 600 "$part/$name"
    rm -f "${dest:?}/$name"
    mv "$part/$name" "$dest/$name" || fail "could not move $name into $dest"
else
    fail "$name is not on the seed disc"
fi
[ -z "$mnt" ] || { umount "$mnt" || fail "could not unmount $mnt"; rmdir "$mnt" || true; mnt=; }
if [ -n "$to" ]; then
    chown -R "$to:" "$dest/$name" || fail "could not give $dest/$name to $to"
else
    chmod 700 "$dest" 2>/dev/null || true
fi
printf '%s\n' "$dest/$name"
CI_JOBVM_LICENSED
chmod 755 /usr/local/bin/ci-jobvm-licensed
run_step 'ci-jobvm-licensed: sh -n' sh -n /usr/local/bin/ci-jobvm-licensed
# ... and it works in this image, as the user a job runs as, on a directory
# that stands for the disc (the image has no xorriso: a real disc is root's to
# mount, and the slot service is the one that does) — in both forms the host
# stages (licensed_stage): a directory as one tar stream NAME.tar, made the
# way the host makes it (entries from the top, root's owner), unpacked to
# DEST/NAME; a file as itself, copied. test/javacard-hook runs this step's
# script as it is, against the tool as it is baked.
run_step 'ci-jobvm-licensed: takes an entry off a disc' as_runner sh -c '
    t=/tmp/ci-jobvm-licensed-test
    rm -rf "$t" && mkdir -p "$t/disc" "$t/kit/sim/runtime/bin"
    printf "not a simulator\n" > "$t/kit/sim/runtime/bin/jcsl"
    tar -C "$t/kit" --owner=0 --group=0 --numeric-owner -cf "$t/disc/jcdk.tar" .
    printf "a licensed file\n" > "$t/disc/note"
    out=$(CI_JOBVM_SEED="$t/disc" /usr/local/bin/ci-jobvm-licensed jcdk "$t/out") || exit 1
    [ "$out" = "$t/out/jcdk" ] && cmp -s "$t/kit/sim/runtime/bin/jcsl" "$out/sim/runtime/bin/jcsl" && echo "took jcdk off the disc: $out"
    out=$(CI_JOBVM_SEED="$t/disc" /usr/local/bin/ci-jobvm-licensed note "$t/out") || exit 1
    [ "$out" = "$t/out/note" ] && cmp -s "$t/disc/note" "$out" && echo "took note off the disc: $out"
    rm -rf "$t"'

# The slot service (tools/javacard-sim/README.md): javacard_sim — the image's
# copy of amperstrand-ops tools/javacard-sim-runner, with slot.py, this
# repository's addition — the service's unit and the farm's manifest of the
# default slot came in by PROFILE_INSTALL before this hook ran, each checked
# in this VM against the tree's sha256. The slot's private pcscd is the
# image's only one: Debian's own service and socket are masked (its daemon
# exits by itself while no reader is attached, and brings libccid).
systemctl mask pcscd.service pcscd.socket
systemctl enable javacard-slot.service
run_step 'javacard-slot.service: enabled' systemctl is-enabled javacard-slot.service
run_step 'javacard-slot.service: the unit is sound' systemd-analyze verify /usr/lib/systemd/system/javacard-slot.service
run_step 'javacard_sim: imports' as_runner python3 -c 'import javacard_sim, javacard_sim.kit, javacard_sim.lane, javacard_sim.gp, javacard_sim.caps, javacard_sim.scenario, javacard_sim.scenarios.lifecycle, javacard_sim.slot'
run_step 'javacard_sim.slot: its command line' as_runner python3 -m javacard_sim.slot --help
# What the consumer of a slot asks of the image in its own first step, said
# here first, where one missing fails the build: RIPEMD-160 (the consumer
# derives an account key in Python). Debian 13's libssl3t64 3.5.10 serves it
# from the DEFAULT provider — the legacy provider is neither loaded nor
# installed — and CPython 3.13 takes every digest by EVP_MD_fetch (measured
# 2026-12-27 on trixie's packages; docs/ci-jobvm.md, "A licensed input").
run_step 'hashlib: ripemd160' as_runner python3 -c 'import hashlib; hashlib.new("ripemd160"); print("ripemd160: yes")'
run_step 'cryptography: import' as_runner python3 -c 'import cryptography; print("cryptography", cryptography.__version__)'
run_step 'libpcsclite: pkg-config' as_runner pkg-config --modversion libpcsclite

# pysatochip from PyPI by hash — the rule for PyPI on the egress allowlist is
# `pip install --require-hashes` and nothing else (docs/ci-jobvm.md,
# section 6). Every requirement of pysatochip is pinned by == and by sha256
# in the file PROFILE_INSTALL brought in; five of the seven are Debian's
# already (the profile's packages), so pysatochip and pycryptodomex are the
# two that download. --break-system-packages: Debian's Python is marked
# externally managed (PEP 668) and this image is what manages it;
# --no-cache-dir: root's cache is one the cleanup does not reach.
run_step 'pysatochip: by hash from PyPI' python3 -m pip install --no-cache-dir --require-hashes --break-system-packages \
    --root-user-action=ignore -r /usr/local/share/javacard/requirements-pysatochip.txt
run_step 'pysatochip: import' as_runner python3 -c 'import pysatochip, Cryptodome; from importlib.metadata import version; print("pysatochip", version("pysatochip"), "pycryptodomex", version("pycryptodomex"))'
