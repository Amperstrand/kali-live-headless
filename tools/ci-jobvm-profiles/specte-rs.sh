# specte-rs: what a development VM for it needs beyond the core — the
# toolchain the repository pins, Python for its tools, gh and git for the work
# itself, and (PROFILE_BUILD_HOOK) opencode and uv. No credential is an image
# property: every session imports what it needs after the VM has booted
# (tools/ci-jobvm.sh shell --import), and the image's ci-jobvm-import puts it
# where gh and opencode read it.
PROFILE_NAME=specte-rs
PROFILE_LAYER=project
PROFILE_FEATURES="rust"
# The repository pins its toolchain in rust/rust-toolchain.toml (1.100.1, with
# rustfmt) — not at its root, where PROFILE_RUST_TOOLCHAIN=repo reads — so the
# pin is written here too: the same version, and the gate's clippy.
PROFILE_RUST_TOOLCHAIN=1.100.1
PROFILE_RUST_COMPONENTS="rustfmt clippy"
PROFILE_RUST_TARGETS="thumbv7em-none-eabihf"
# gh and Python's installer, venv and headers (the gate's .venv, pyscard);
# the rest of a build the core has (git, curl, jq, python3, gcc, genisoimage).
PROFILE_PACKAGES="gh python3-pip python3-venv python3-dev libpcsclite-dev"
# The image's own build steps. A hook is not a profile — it is a list of
# build steps, which run on the HOST if ever loaded as one — so hooks live
# in their own directory, out of the reach of every glob over the profiles.
PROFILE_BUILD_HOOK=tools/ci-jobvm-profiles/hooks/specte-rs.sh
PROFILE_PROJECT_URL=https://github.com/Amperstrand/specte-rs.git
PROFILE_PROJECT_REF=main
