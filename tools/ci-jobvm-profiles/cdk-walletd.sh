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
PROFILE_PACKAGES="musl-tools gcc-aarch64-linux-gnu binutils-aarch64-linux-gnu gh"
PROFILE_RUST_TARGETS="x86_64-unknown-linux-musl aarch64-unknown-linux-musl"
# deny: compiled into the image once instead of by every job.
PROFILE_CARGO_INSTALL="cargo-deny"
PROFILE_PROJECT_URL=https://github.com/Amperstrand/cdk-walletd.git
PROFILE_PROJECT_REF=main
