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
PROFILE_LAYER=project
# rust is not for the farm: the core's toolchain is listed so the layer
# records it in /etc/ci-jobvm/toolchain and `image verify` holds — a layer
# without the feature records none and inherits the core's file. Nothing is
# installed for it (the version is the core's). pcsclite: libpcsclite-dev.
PROFILE_FEATURES="rust pcsclite"
# pcscd — the daemon the kit's IFD handler is served through, by a private
# instance of it (its own reader file and socket: the farm's to run);
# Debian's own exits by itself while no reader is attached (--auto-exit),
# and brings libccid. openjdk-25-jdk-headless — socketprovider.jar,
# amservice.jar and Configurator.jar need Java 8 or newer, and gp.jar runs
# on the bench's OpenJDK 25: trixie has 25.0.5 and trixie-security the
# bench's own build (one update on), so the VM runs the major the bench
# measured, and Java 25 is an LTS; the JDK, not the JRE, for Java a job may
# compile.
# The Python is Toporin/pysatochip's requirements.txt as Debian packages
# (PyPI is not on the allowlist): pyscard, cryptography >= 42 (trixie:
# 43.0.0), pyopenssl >= 24 (25.0.0), pyaes (1.6.1) and certifi. Not
# python3-ecdsa: pysatochip dropped it (CVE-2024-23342). Not
# python3-pycryptodomex, its fallback backend: not in Debian
# (python3-pycryptodome is the other namespace), and imported only behind a
# try — the OpenSSL backend is the default. python3-yaml, as on the bench.
PROFILE_PACKAGES="pcscd openjdk-25-jdk-headless python3-pyscard python3-yaml python3-cryptography python3-openssl python3-pyaes python3-certifi"
PROFILE_BUILD_HOOK=tools/ci-jobvm-profiles/hooks/javacard.sh
# The repository the farm's tooling lives in; a factory's `run --repo` finds
# this image by it. master is its default branch.
PROFILE_PROJECT_URL=https://github.com/Amperstrand/amperstrand-ops.git
PROFILE_PROJECT_REF=master
