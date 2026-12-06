# cdk-walletd: what its job VM needs beyond the core — feature flags, and
# the dependencies it adds. Versions it does not name come from the core.
PROFILE_NAME=cdk-walletd
PROFILE_LAYER=project
PROFILE_FEATURES="rust cargo-tools"
# build-packages: the C cross toolchains its build scripts and strip steps
# name, and gh — the mipsel leg fetches its musl.cc toolchain from a release
# asset of this (private) repository. The mipsel target itself is not an
# image property: it has no prebuilt std and is built from source with a
# nightly the job installs.
# libc6-dev-arm64-cross: the image installs with --no-install-recommends, and on Debian 13 that package
# is only a Recommends of the aarch64 cross compiler — without it ring's C build fails (run 47652479381).
PROFILE_PACKAGES="musl-tools gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu libc6-dev-arm64-cross gh"
PROFILE_RUST_TARGETS="x86_64-unknown-linux-musl aarch64-unknown-linux-musl"
# deny: compiled into the image once instead of by every job — at the exact
# version this project's image carries (its build log, 2026-12-06).
PROFILE_CARGO_INSTALL="cargo-deny@0.22.3"
PROFILE_PROJECT_URL=https://github.com/Amperstrand/cdk-walletd.git
PROFILE_PROJECT_REF=main
