# Profile for tools/ci-jobvm.sh image build — the golden job VM for tollgate-s3-rs.
# Mirrors what its CI installed (fmt / clippy / test / deny / audit): toolchain,
# rustfmt, clippy, libpcsclite-dev, and the two cargo tools each job used to
# compile from source — here once, in the image. Host-only: no cross target.
PROFILE_NAME=tollgate-s3-rs
PROFILE_PACKAGES="build-essential pkg-config git curl ca-certificates jq libssl-dev libpcsclite-dev libudev-dev libusb-1.0-0-dev"
PROFILE_RUST_TOOLCHAIN=1.99.0
PROFILE_RUST_COMPONENTS="rustfmt clippy"
PROFILE_RUST_TARGETS=""
PROFILE_CARGO_INSTALL="cargo-deny cargo-audit"
PROFILE_PROJECT_URL=https://github.com/Amperstrand/tollgate-s3-rs.git
PROFILE_PROJECT_REF=main
PROFILE_RUNNER_VERSION=2.338.2
PROFILE_RUNNER_SHA256=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
