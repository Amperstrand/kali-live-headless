# The core image: what every project's job VM is built on. Built once
# (tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/core.sh)
# and shared: the system, the runner, and the fleet's toolchain.
PROFILE_NAME=core
PROFILE_LAYER=core
PROFILE_FEATURES="rust"
PROFILE_PACKAGES="build-essential pkg-config git curl ca-certificates jq libssl-dev libudev-dev libusb-1.0-0-dev python3"
# The fleet's Rust: stable, exact-pinned, plus the STM32 target every
# Amperstrand STM32 project builds for. A project that needs another version
# declares it in its own profile; it is installed in that project's layer.
PROFILE_RUST_TOOLCHAIN=1.99.0
PROFILE_RUST_COMPONENTS="rustfmt clippy"
PROFILE_RUST_TARGETS="thumbv7em-none-eabihf"
PROFILE_RUNNER_VERSION=2.338.2
PROFILE_RUNNER_SHA256=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
