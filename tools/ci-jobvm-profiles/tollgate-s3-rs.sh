# tollgate-s3-rs: what its job VM needs beyond the core — feature flags, and
# the dependencies it adds. Versions it does not name come from the core.
PROFILE_NAME=tollgate-s3-rs
PROFILE_LAYER=project
PROFILE_FEATURES="rust pcsclite cargo-tools"
PROFILE_PACKAGES=""
# fmt / clippy / test / deny / audit: the two cargo tools, compiled into the
# image once instead of by every job — at the exact versions this project's
# image carries (its build log and verification boot, 2026-12-05).
PROFILE_CARGO_INSTALL="cargo-deny@0.22.3 cargo-audit@0.23.0"
PROFILE_PROJECT_URL=https://github.com/Amperstrand/tollgate-s3-rs.git
PROFILE_PROJECT_REF=main
