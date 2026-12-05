# Profile for tools/ci-jobvm.sh image build — the golden job VM for micronuts.
# Mirrors what micronuts' hosted CI (rust-ci.yml) installs: toolchain, system
# libraries, Cortex-M target. Sourced by the image builder; every variable is
# required. ESP32 toolchains are deliberately absent (heavy): add a second
# profile when a job proves it needs them.
PROFILE_NAME=micronuts
PROFILE_PACKAGES="build-essential pkg-config git curl ca-certificates jq libssl-dev libudev-dev libusb-1.0-0-dev libxkbcommon-dev libfontconfig1-dev python3"
PROFILE_RUST_TOOLCHAIN=1.99.0
PROFILE_RUST_COMPONENTS="rustfmt clippy"
PROFILE_RUST_TARGETS="thumbv7em-none-eabihf"
PROFILE_PROJECT_URL=https://github.com/Amperstrand/micronuts.git
PROFILE_PROJECT_REF=main
# actions/runner release asset, pinned by the digest GitHub publishes for it.
PROFILE_RUNNER_VERSION=2.338.2
PROFILE_RUNNER_SHA256=baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40
