# Amperstrand/ops — the fleet ledger, the runbooks and the shell and Python
# tools: what its job VM needs beyond the core. Nothing does: the core's
# system, git and python3 are its whole toolchain (the rust feature is the
# fleet's — the core's toolchain, carried as every project layer carries it).
# The layer exists so that `run --repo Amperstrand/ops` has an image built
# for the repository — the factory refuses to fall back to another project's
# image, or to the core by itself — and records which core it sits on.
PROFILE_NAME=ops
PROFILE_LAYER=project
PROFILE_FEATURES="rust"
PROFILE_PACKAGES=""
PROFILE_PROJECT_URL=https://github.com/Amperstrand/ops.git
PROFILE_PROJECT_REF=main
