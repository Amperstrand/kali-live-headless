# javacard: what a job VM for Amperstrand's JavaCard virtual card farm needs
# beyond the core — the runtime Oracle's Java Card Development Kit 26.1
# simulator is served through, and the public clients beside it. The kit
# itself is not here and never will be: it is proprietary, its licence is
# accepted per host (Amperstrand/amperstrand-ops,
# reports/javacard-farm/kit.json), and it reaches a VM only as a licensed
# input after the boot — never downloaded, committed or baked by anything in
# this tree. What the image carries of it is the check that what arrived is
# the kit the bench measured (PROFILE_BUILD_HOOK).
#
# It is specte-rs's image and the farm's runtime: the first consumer of a slot
# is specte-rs's Satochip client (Amperstrand/specte-rs,
# rust/board/tools/jcslot), so this profile is specte-rs.sh — sourced below:
# its toolchain, its packages, its build hook — and what the farm adds. A
# change to specte-rs's pin is javacard's the next time an image is built.
#
# Read from the kit's own binaries on ai-legion (2026-12-27):
#   sim/runtime/bin/jcsl — ELF 32-bit i386, interpreter /lib/ld-linux.so.2,
#     NEEDED libcrypto.so.3 and libc.so.6; the libcrypto is the kit's own
#     (OpenSSL 3.5.8 beside it, NEEDED libc.so.6 only). So the one i386
#     package the simulator takes from Debian is libc6:i386 — in the hook,
#     not here: a profile's package names are plain tokens (no colon), and
#     the architecture is added before the lists are fetched.
#   sim/drivers/IFDHandler/libjcsdkifdh.so — ELF 64-bit, NEEDED libc.so.6:
#     pcscd loads it, and is 64-bit.
#   libssl3:i386 is not needed: the kit brings its own OpenSSL.
# Every name below is in Debian 13 trixie (qa.debian.org/madison, and the
# suite's own Contents for the i386 paths; 2026-12-27).
PROFILE_NAME=javacard
. "$(dirname -- "${BASH_SOURCE[0]}")/specte-rs.sh"
PROFILE_NAME=javacard
PROFILE_LAYER=project
# rust is specte-rs's: the consumer builds satochip-tool from its tree, and
# the core's toolchain is listed so the layer records it in
# /etc/ci-jobvm/toolchain and `image verify` holds. pcsclite:
# libpcsclite-dev (the pcsc crate builds against it).
PROFILE_FEATURES="rust pcsclite"
# pcscd — the daemon the kit's IFD handler is served through, by a private
# instance of it (the slot service's: its own reader file and socket); the
# image's own service is masked by the hook. openjdk-25-jdk-headless —
# socketprovider.jar, amservice.jar and Configurator.jar need Java 8 or
# newer, and gp.jar runs on the bench's OpenJDK 25: trixie has 25.0.5 and
# trixie-security the bench's own build (one update on), so the VM runs the
# major the bench measured, and Java 25 is an LTS; the JDK, not the JRE, for
# Java a job may compile. The Python is Toporin/pysatochip's requirements as
# Debian packages (pyscard, pyaes, cryptography, pyopenssl, certifi) — the
# versions tools/ci-jobvm-profiles/javacard/requirements-pysatochip.txt pins,
# so the hook's `pip install --require-hashes` downloads pysatochip and
# pycryptodomex alone (python3-pycryptodomex is not in Debian: the other
# namespace is, python3-pycryptodome). Not python3-ecdsa: pysatochip dropped
# it (CVE-2024-23342). python3-pip is the installer, python3-yaml as on the
# bench; iproute2 and util-linux for the slot's lane (unshare, ip).
PROFILE_PACKAGES="$PROFILE_PACKAGES pcscd openjdk-25-jdk-headless python3-pip python3-pyscard python3-yaml python3-cryptography python3-openssl python3-pyaes python3-certifi iproute2 util-linux"
# specte-rs's hook first (opencode, uv, ci-jobvm-import: a development VM
# imports its logins), then the javacard one. Both are rendered into the
# build script, in this order.
PROFILE_BUILD_HOOK="tools/ci-jobvm-profiles/hooks/specte-rs.sh tools/ci-jobvm-profiles/hooks/javacard.sh"
# What the hooks cannot carry: the image's copy of amperstrand-ops
# tools/javacard-sim-runner with the slot service this repository adds
# (tools/javacard-sim/README.md), the service's unit, the farm's manifest of
# the default slot (byte for byte; docs/ci-jobvm.md names its digest), and
# the requirements the hook installs by hash. Each file is written whole and
# checked in the build VM against this tree's sha256.
PROFILE_INSTALL="tools/javacard-sim/javacard_sim:/usr/lib/python3/dist-packages/javacard_sim tools/javacard-sim/javacard-slot.service:/usr/lib/systemd/system/javacard-slot.service tools/javacard-sim/slots/vjc-satochip-0.16-0.2.json:/usr/share/javacard-slots/vjc-satochip-0.16-0.2.json tools/ci-jobvm-profiles/javacard/requirements-pysatochip.txt:/usr/local/share/javacard/requirements-pysatochip.txt"
# The repository the consumer of a slot lives in — the same one specte-rs.sh
# claims, on purpose: this image is that one and the farm's runtime. A
# factory's `run --repo Amperstrand/specte-rs` finds the one image built for
# the repository by it; where both are built it refuses and names each, and
# --image chooses (docs/ci-jobvm.md, section 3, "The first end-to-end run").
PROFILE_PROJECT_URL=https://github.com/Amperstrand/specte-rs.git
PROFILE_PROJECT_REF=main
