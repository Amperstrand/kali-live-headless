# vls (validating-lightning-signer): what its job VM needs beyond the core —
# feature flags, and the dependencies it adds. Versions it does not name come
# from the core.
#
# Measured on the core image on 2026-12-26 (amperstrand-ops#229, the P1 probe:
# one unit booted from golden-core): rustc and cargo 1.99.0, no cargo-nextest,
# no gdb. The three lines below are that difference.
PROFILE_NAME=vls
PROFILE_LAYER=project
PROFILE_FEATURES="rust cargo-tools crates-cache"
# a debugger: for a hung test the first step is a thread backtrace (the core has none)
PROFILE_PACKAGES="gdb"
# the test runner the repository's qualification sessions use — one process per
# test and a hard per-test timeout (.config/nextest.toml in the repository) —
# at the exact version on the development box.
PROFILE_CARGO_INSTALL="cargo-nextest@0.9.143"
# The repository pins `channel = "1.98"` (rust-toolchain.toml), which is not an
# exact version, and PROFILE_RUST_TOOLCHAIN=repo refuses it by the tool's rule.
# Named here instead: what that pin resolves to on the development box
# (rustc 1.98.1, 48a229cea 2026-09-01), which is what the binaries the
# qualification sessions test are built with. When the repository pins
# MAJOR.MINOR.PATCH this becomes `repo`, and the pin exists in one place.
PROFILE_RUST_TOOLCHAIN=1.98.1
# the crates cache is filled from this branch's Cargo.lock, so a job needs no
# network for its crates; the manifest records the commit the ref resolved to.
# The fork's canonical branch. A session that tests another branch builds
# through the egress allowlist for whatever the cache does not hold.
PROFILE_PROJECT_URL=https://github.com/Amperstrand/validating-lightning-signer.git
PROFILE_PROJECT_REF=inr2-splice-dev
