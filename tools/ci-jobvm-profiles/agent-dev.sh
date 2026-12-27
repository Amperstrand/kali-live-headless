# The agent-dev layer: what a disposable development VM with an OpenCode
# session inside needs beyond the core (the sketch in docs/ci-jobvm.md,
# "an ops-development VM with an OpenCode session inside"; the owner's
# decision of 2026-12-27 — generic code only in this public repository).
#
# A session VM is one `shell` run of this profile, the same walls a job VM
# has: one VM, no route but the egress proxy, the bounded layer, no sudo
# inside. What the session writes dies with the VM unless it is handed out
# as an artifact — the patch leaves, the host side commits. The layer bakes
# no credential of any kind: the model provider's key reaches the guest only
# through the seed at VM start and dies with the VM.
#
# opencode: the upstream release's standalone Linux x64 binary — one
# Bun-compiled ELF (links libc only; no Node, no npm, no bun runtime in the
# guest). Verified at build time against the release's own SHA256SUMS and
# then against the sha256 pinned here, installed at /usr/local/bin/opencode,
# recorded in /etc/ci-jobvm/opencode. The guest never fetches it again.
#
# git, bash, ca-certificates: a session edits a tree over HTTPS.
# tmux: the session outlives one console.
# python3-pytest: this layer's first bounded proof task is a project's test
# suite; pytest is the generic runner. No gh, no runner, no fleet facts.
PROFILE_NAME=agent-dev
PROFILE_LAYER=project
PROFILE_FEATURES="opencode"
PROFILE_PACKAGES="git bash ca-certificates tmux python3-pytest"
PROFILE_OPENCODE_VERSION=2.6.7
PROFILE_OPENCODE_SHA256=e92f7128630d206bd32ae5a8e9adfed106b1c97082ffdc591e742ae6a396d34f
