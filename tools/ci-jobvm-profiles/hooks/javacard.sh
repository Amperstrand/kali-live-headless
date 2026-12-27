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
