# Amperstrand/signer — what its job VM needs beyond the core: the repository's
# own Rust toolchain. Its rust-toolchain.toml pins 1.100.1 (ci.yml installs
# 1.99.0 beside it); the layer carries the pin, exactly, with the components
# and the Cortex-M target its firmware builds for, so a job of the kind rust
# in this repository runs the toolchain the repository names — and
# ci-jobvm-check-toolchain passes instead of refusing. What the layer does
# NOT carry (host jobs stay hosted): the Python, PyPI and apt dependencies
# of scripts/test.sh's demonstration legs (cryptography, secp256k1, bech32,
# opensc, pkcs11-provider), Go for nak, and Renode.
PROFILE_NAME=signer
PROFILE_LAYER=project
PROFILE_FEATURES="rust"
PROFILE_PACKAGES=""
PROFILE_RUST_TOOLCHAIN=1.100.1
PROFILE_RUST_COMPONENTS="rustfmt clippy"
PROFILE_RUST_TARGETS="thumbv7em-none-eabihf"
PROFILE_PROJECT_URL=https://github.com/Amperstrand/signer.git
PROFILE_PROJECT_REF=main
