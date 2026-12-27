# OpenTollGate/tollgate-module-basic-go — what its job VM needs beyond the
# core: Go at the version its own manifest pins, and Docker.
#
# go: the toolchain that compiles the shipped binaries — SOURCE OF TRUTH is
# the repository's packaging/build-inputs.json (.go.version and
# .go.tarball_linux_amd64.sha256), which the pin's own feed check
# (scripts/sdk-go-version.sh) enforces. Taken from go.dev/dl and verified
# against that digest, as repro-check.yml "Install pinned Go from manifest"
# does — never a distro's (Debian 13's golang-go is 1.24). Modules come
# through proxy.golang.org and sum.golang.org, both on the allowlist.
# docker: the daemon and buildx, the runner user in the docker group (owner
# decision 2026-12-27 — the isolation is the VM): Build and Publish, Happy
# path and path-parity build and pull. Jobs that build large things want the
# factory run with --scratch-dir/--scratch-gb and a raised --disk-gb.
PROFILE_NAME=tollgate-module-basic-go
PROFILE_LAYER=project
PROFILE_FEATURES="go docker"
PROFILE_PACKAGES=""
PROFILE_GO_VERSION=1.26.10
PROFILE_GO_SHA256=ccfe7ae822d2c2f41f4fe7c956199967a4dac22d0ee0d2b2bfdb440aab3b20c5
PROFILE_PROJECT_URL=https://github.com/OpenTollGate/tollgate-module-basic-go.git
PROFILE_PROJECT_REF=main
