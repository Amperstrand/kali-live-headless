# micronuts: what its job VM needs beyond the core — feature flags, and the
# dependencies it adds. The Rust toolchain and the Cortex-M target are the
# core's (the fleet's).
PROFILE_NAME=micronuts
PROFILE_LAYER=project
PROFILE_FEATURES="rust crates-cache"
PROFILE_PACKAGES="libxkbcommon-dev libfontconfig1-dev"
PROFILE_PROJECT_URL=https://github.com/Amperstrand/micronuts.git
PROFILE_PROJECT_REF=main
