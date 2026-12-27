# The specte-rs image's own build steps, beyond its features and packages:
# opencode — the agent a development session runs in the VM — and uv, the
# Python the repository's tools are installed with. Public files only, each at
# one version and one digest. Nothing here is a credential: a session imports
# what it needs after the VM has booted, every time.
#
# opencode-linux-x64.tar.gz (v1.19.3): the release publishes no checksum for
# it; the digest below is of the archive as released, whose binary is byte
# for byte the one ai-legion runs (sha256 179ca421d61eefeadfa0c50e084a6e79c16
# 23734732f0f4593f81ccfd3ab7ee9, 2026-12-27).
# uv-x86_64-unknown-linux-gnu.tar.gz (0.14.0): the digest uv publishes beside
# it (the release's .sha256 asset).
OPENCODE_VERSION=1.19.3
OPENCODE_SHA256=13a8fb2978302071b86f9d7e00da9c8895f9cd846978379c3bdc6a5333536c9b
UV_VERSION=0.14.0
UV_SHA256=5ef099434875a9c9178db4c6d058b829f9b0619aaf9258ee38dec848acc216b9
run_step "opencode $OPENCODE_VERSION: download" curl -fsSL --retry 3 --max-time 900 -o /tmp/opencode.tar.gz \
    "https://github.com/anomalyco/opencode/releases/download/v$OPENCODE_VERSION/opencode-linux-x64.tar.gz"
run_step 'opencode: digest' sh -c "printf '%s  %s\n' '$OPENCODE_SHA256' /tmp/opencode.tar.gz | sha256sum -c -"
run_step 'opencode: unpack' tar -xzf /tmp/opencode.tar.gz -C /usr/local/bin opencode
chmod 755 /usr/local/bin/opencode
rm -f /tmp/opencode.tar.gz
run_step "uv $UV_VERSION: download" curl -fsSL --retry 3 --max-time 900 -o /tmp/uv.tar.gz \
    "https://github.com/astral-sh/uv/releases/download/$UV_VERSION/uv-x86_64-unknown-linux-gnu.tar.gz"
run_step 'uv: digest' sh -c "printf '%s  %s\n' '$UV_SHA256' /tmp/uv.tar.gz | sha256sum -c -"
run_step 'uv: unpack' tar -xzf /tmp/uv.tar.gz -C /tmp
install -m 755 /tmp/uv-x86_64-unknown-linux-gnu/uv /usr/local/bin/uv
rm -rf /tmp/uv.tar.gz /tmp/uv-x86_64-unknown-linux-gnu
# What a session's imports become in this image (tools/ci-jobvm.sh shell
# --import). Runs as the VM user; a key is never an argument of anything.
cat > /usr/local/bin/ci-jobvm-import <<'HANDLER'
#!/bin/sh
# ci-jobvm-import DIR — what a development VM does with what its session
# imported after boot (tools/ci-jobvm.sh shell --import). Runs as the VM
# user, once, before the session's command; DIR goes afterwards. Each file is
# optional — a session imports what it needs:
#   gh-hosts.yml          gh's login file, as gh writes it on the host
#   opencode-auth.json    opencode's login file, as opencode writes it
#   opencode-config.json  opencode's config. Where the host's holds a key
#                         literally (__ZAI_KEY__ here), the key of
#                         opencode-auth.json goes in — in this VM alone
#   opencode-AGENTS.md    opencode's instructions
set -eu
d=$1
H=$HOME
if [ -f "$d/gh-hosts.yml" ]; then
    install -D -m 600 "$d/gh-hosts.yml" "$H/.config/gh/hosts.yml"
    gh auth setup-git >/dev/null 2>&1 || echo "ci-jobvm-import: note: gh auth setup-git did not take — git over https will ask"
    echo "ci-jobvm-import: gh login in place ($(gh api user --jq .login 2>/dev/null || echo 'not verified: no answer from GitHub'))"
fi
if [ -f "$d/opencode-auth.json" ]; then
    install -D -m 600 "$d/opencode-auth.json" "$H/.local/share/opencode/auth.json"
    echo "ci-jobvm-import: opencode login in place"
fi
if [ -f "$d/opencode-config.json" ]; then
    if grep -q '__ZAI_KEY__' "$d/opencode-config.json"; then
        python3 - "$d/opencode-config.json" "$d/opencode-auth.json" "$H/.config/opencode/opencode.json" <<'PY'
import json, os, sys
src, auth, dst = sys.argv[1:4]
text = open(src).read().replace("__ZAI_KEY__", json.load(open(auth))["zai-coding-plan"]["key"])
os.makedirs(os.path.dirname(dst), mode=0o700, exist_ok=True)
with os.fdopen(os.open(dst, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w") as f:
    f.write(text)
PY
    else
        install -D -m 600 "$d/opencode-config.json" "$H/.config/opencode/opencode.json"
    fi
    echo "ci-jobvm-import: opencode config in place"
fi
if [ -f "$d/opencode-AGENTS.md" ]; then
    install -D -m 600 "$d/opencode-AGENTS.md" "$H/.config/opencode/AGENTS.md"
    echo "ci-jobvm-import: opencode instructions in place"
fi
rm -rf "$d"
HANDLER
chmod 755 /usr/local/bin/ci-jobvm-import
