#!/bin/sh
# ci-jobvm-check-toolchain — does this job run the toolchain its image was
# built with? The recommended first step of every lane workflow, right after
# actions/checkout.
#
# A repository's own rust-toolchain.toml outranks the image's default toolchain
# (rustup resolves it first), and a job VM can reach rustup's download hosts.
# So a pull request that adds or changes that file would otherwise run a
# toolchain `ci-jobvm.sh image verify` never saw. This compares what rustup
# would use in the current directory with what the image records of itself in
# /etc/ci-jobvm/toolchain:
#
#   exit 0   the same — one line says so
#   exit 1   different, or either side could not be read — one line says
#            which, e.g. "this repository pins X; the image was built for Y —
#            rebuild the image before trusting this job"
#
# It downloads nothing and needs no network, and neither is left to rustup's
# defaults. Without RUSTUP_AUTO_INSTALL=0 rustup INSTALLS a missing active
# toolchain — measured with rustup 1.29.3, where `rustup show active-toolchain`,
# `rustup toolchain list` and even `rustc -vV` printed "syncing channel
# updates" — and RUSTUP_DIST_SERVER points a rustup that ignores the first
# variable at a closed port of this VM's own loopback, so that no download can
# leave the VM either way.
#
# CI_JOBVM_TOOLCHAIN_FILE   where the image's record is read from (a test
#                           hook; the image writes /etc/ci-jobvm/toolchain)

record=${CI_JOBVM_TOOLCHAIN_FILE:-/etc/ci-jobvm/toolchain}
say() { printf 'ci-jobvm: %s\n' "$*"; }

if ! recorded=$(cat "$record" 2>&1) || [ -z "$recorded" ]; then
    say "this image does not record the toolchain it was built with ($recorded) — rebuild the image before trusting this job"
    exit 1
fi
if ! command -v rustup >/dev/null 2>&1; then
    say "rustup is not on the PATH; the image was built for $recorded — rebuild the image before trusting this job"
    exit 1
fi
export RUSTUP_AUTO_INSTALL=0 RUSTUP_DIST_SERVER=http://127.0.0.1:9/
out=$(rustup show active-toolchain 2>&1)
rc=$?
# The host triple ends every toolchain name; it is not part of the version.
host=$(rustup show 2>/dev/null | awk '$1 == "Default" && $2 == "host:" { print $3; exit }')
# What rustup said names a toolchain file (not an environment variable): then
# the mismatch is the repository's own doing.
case "$out" in *"toolchain file at"*|*"override file"*|*rust-toolchain*) pin=1 ;; *) pin= ;; esac
if [ "$rc" = 0 ]; then
    name=$(printf '%s\n' "$out" | awk '{ print $1; exit }')
else
    # rustup refused. Usually a toolchain the repository names and the image
    # does not have — the case this check exists for.
    name=$(printf '%s\n' "$out" | sed -n "s/.*toolchain '\([^']*\)' is not installed.*/\1/p" | head -1)
    if [ -z "$name" ]; then
        say "rustup could not say which toolchain this job uses: $(printf '%s\n' "$out" | head -1 | cut -c1-160); the image was built for $recorded — rebuild the image before trusting this job"
        exit 1
    fi
fi
channel=$name
[ -z "$host" ] || channel=${channel%"-$host"}
case "$name" in
    "$recorded"-*)
        say "the active toolchain is $channel — the one this image was built for"
        exit 0
        ;;
esac
if [ -n "$pin" ]; then
    say "this repository pins $channel; the image was built for $recorded — rebuild the image before trusting this job"
else
    say "the active toolchain is $channel, not the one the image was built for ($recorded) — rebuild the image before trusting this job"
fi
exit 1
