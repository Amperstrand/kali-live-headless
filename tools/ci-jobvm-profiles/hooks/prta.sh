# The prta image's own build steps (PROFILE_BUILD_HOOK of
# tools/ci-jobvm-profiles/prta.sh): OpenTollGate/physical-router-test-automation at
# one commit, the OpenWrt x86_64 and Debian 12 cloud images at one digest each, the
# CDK FakeWallet mint (cdk-mintd) built --locked from crates.io, two Python venvs,
# the lab entrypoint and its sudoers line, and a client overlay provisioned once —
# every version and digest recorded in /etc/ci-jobvm/prta.
#
# Where this runs: as root, in the build VM, behind the job egress allowlist
# (github.com, crates.io, pypi.org, deb.debian.org — plus downloads.openwrt.org and
# cloud.debian.org when the factory run names tools/ci-jobvm-profiles/prta-allow.list
# in CI_JOBVM_ALLOWLIST), after the profile's packages. Public files only.
#
# Why the client is provisioned here: PRTA's Debian client boots once with a NoCloud
# seed whose cloud-config installs packages with apt (docs/virtual-lab.md, "Client
# provisioning"). A job guest of this profile has no egress, so that first boot can
# only happen where the packages are already there — PRTA's own contract: the
# ephemeral-client mode "requires an already-provisioned overlay". The build boots the
# lab once in persistent mode (nested KVM: the build VM's /dev/kvm), stops it, and the
# image carries the provisioned overlay; a job copies it and never does a first boot.
# Which of the seed's packages the provisioned client holds is recorded; the preflight
# requires the two the targeted tests need (openssh-server, curl) and reports the rest.
#
# What this hook does NOT stage: the router's offline apk dependency closure (tollgate-wrt's
# runtime dependencies for OpenWrt 25.12.7 x86/64). It is owed from the x280 lane #755
# (amperstrand-ops #755, branch ci-jobvm/prta-overnight-20261231). Without it, `apk add
# --allow-untrusted tollgate-wrt.apk` on the router fails in a no-egress guest and the lab
# BLOCKS at install-package — the correct fail-closed behaviour, not a bug to paper over.
#
# The PRTA_* values below are the profile's pins, repeated because a hook is rendered
# alone; tests/test_prta_profile.py holds the two files to each other.

PRTA_REVISION=3af856aa7ddd135103f0a51d10d8870fddf902ca
PRTA_URL=https://github.com/OpenTollGate/physical-router-test-automation.git
PRTA_OPENWRT_VERSION=25.12.7
PRTA_OPENWRT_IMAGE=openwrt-25.12.7-x86-64-generic-ext4-combined.img.gz
PRTA_OPENWRT_IMAGE_URL=https://downloads.openwrt.org/releases/25.12.7/targets/x86/64/openwrt-25.12.7-x86-64-generic-ext4-combined.img.gz
PRTA_OPENWRT_IMAGE_SHA256=968ef1e1c9aaa312048a13f175c9fe98de758b304fffa08cb9e61e182fca4821
PRTA_DEBIAN_SNAPSHOT=20261217-2695
PRTA_DEBIAN_IMAGE=debian-12-generic-amd64.qcow2
PRTA_DEBIAN_IMAGE_URL=https://cloud.debian.org/images/cloud/bookworm/20261217-2695/debian-12-generic-amd64-20261217-2695.qcow2
PRTA_DEBIAN_IMAGE_SHA512=f06282cbd7cff52406d93e1bf205ec41c0d841bbac9664fc32044b148bb96033fff736655b5dff045f887927c41973ba7a697198af8ed6a6bca4ff38872f9ef9
PRTA_CDK_MINTD_VERSION=0.18.0
PRTA_CDK_MINTD_FEATURES=fakewallet,sqlite
PRTA_DEP_NOSTR_PUBLISH=20ca9ba1cd9536ccb6eee9f9f3d90ef734cad14e
PRTA_DEP_TOLLGATE_LAB=34afaa872b117b12cd7705f34c1c67d84769150b
PRTA_DEP_SHC_TOOLKIT=d18730aec7533c1918cb5e8c76895b5d114ffc8b
PRTA_CASHU_VERSION=0.21.0
PRTA_MIN_MEM_MB=3072
PRTA_SCRATCH_MIN_GB=6
PRTA_TEST_PLAN="tests/api/test_quote_persistence.py tests/api/test_lightning_backoff.py tests/api/test_payment_regression.py tests/api/test_mint_url_fuzzy.py tests/api/test_double_spend.py tests/api/test_edge_tokens.py"
PRTA_REQUIRED_TESTS="tests/api/test_quote_persistence.py::test_quotes_json_created_on_invoice tests/api/test_quote_persistence.py::test_quotes_survive_restart tests/api/test_quote_persistence.py::test_corrupt_quotes_json_recovery tests/api/test_quote_persistence.py::test_monitor_relaunch_after_restart tests/api/test_lightning_backoff.py::test_backoff_progression_on_mint_error tests/api/test_lightning_backoff.py::test_jitter_present_in_polling tests/api/test_lightning_backoff.py::test_no_backoff_hammering_on_mint_error tests/api/test_payment_regression.py::test_ecash_payment_end_to_end tests/api/test_payment_regression.py::test_ecash_payment_minimum_token tests/api/test_payment_regression.py::test_ecash_payment_verify_allotment tests/api/test_mint_url_fuzzy.py::test_payment_with_trailing_slash_mismatch tests/api/test_mint_url_fuzzy.py::test_payment_with_path_normalization tests/api/test_double_spend.py::test_same_invoice_queried_twice_returns_same_state tests/api/test_double_spend.py::test_duplicate_invoice_request_returns_distinct_quote tests/api/test_double_spend.py::test_invoice_expiry_state_transitions tests/api/test_edge_tokens.py::test_empty_token_rejected tests/api/test_edge_tokens.py::test_garbage_token_rejected tests/api/test_edge_tokens.py::test_malformed_cashu_prefix tests/api/test_edge_tokens.py::test_duplicate_token_immediate_reuse"
PRTA_RUNNER_URL_BASE=https://raw.githubusercontent.com/Amperstrand/kali-live-headless/ci-jobvm/prta-profile-20261230/tools/ci-jobvm-profiles
PRTA_RUNNER_SHA256_LAB=928fb2025aef0a1fe9b18166bcccd52ae19aec5a0803e54236b1060d1f8bb358
PRTA_RUNNER_SHA256_RECEIPT=d23a7aab68c307f7612469ee2abb7c7742fe8ff49e72491e820e5dbccf03cddb
PRTA_RUNNER_SHA256_PREFLIGHT=7e408eb594d1543584d25c9eddb9ac051233802866c42a29fd1f74054788641a

REC=/etc/ci-jobvm/prta
OPT=/opt/prta
JOBS=$(nproc)

record() { printf '%s=%s\n' "$1" "$2" >> "$REC"; }

mkdir -p "$OPT/images" "$OPT/bin" "$OPT/run" /etc/ci-jobvm /opt/cdk-mintd
: > "$REC"

# 1. Build dependencies of this hook (apt_install is the factory's helper).
apt_install git curl ca-certificates jq python3 python3-venv python3-pip sudo \
    qemu-system-x86 qemu-utils genisoimage iproute2 dnsmasq-base bridge-utils iptables sshpass

# 2. PRTA at the pinned commit — the commit verified before anything uses the tree.
run_step 'prta: clone' git clone --quiet "$PRTA_URL" "$OPT/prta"
run_step 'prta: commit' sh -c "cd '$OPT/prta' && git checkout --quiet $PRTA_REVISION && test \"\$(git rev-parse HEAD)\" = '$PRTA_REVISION' && test -z \"\$(git status --porcelain)\""
record prta_revision "$PRTA_REVISION"
record test_plan "$PRTA_TEST_PLAN"
record required_tests "$PRTA_REQUIRED_TESTS"
record min_mem_mb "$PRTA_MIN_MEM_MB"
record scratch_min_gb "$PRTA_SCRATCH_MIN_GB"

# 3. The images, each at one digest. OpenWrt's digest is the one in the release's
#    sha256sums (fetched beside it, so the provenance is checked, not quoted).
run_step 'openwrt: download' curl -fsSL --retry 3 --max-time 900 -o "$OPT/images/$PRTA_OPENWRT_IMAGE" "$PRTA_OPENWRT_IMAGE_URL"
run_step 'openwrt: sha256sums' curl -fsSL --retry 3 --max-time 120 -o /tmp/openwrt-sha256sums "$(dirname "$PRTA_OPENWRT_IMAGE_URL")/sha256sums"
run_step 'openwrt: pin in sha256sums' sh -c "grep -q '^$PRTA_OPENWRT_IMAGE_SHA256 \*\?$PRTA_OPENWRT_IMAGE\$' /tmp/openwrt-sha256sums"
run_step 'openwrt: digest' sh -c "printf '%s  %s\n' '$PRTA_OPENWRT_IMAGE_SHA256' '$OPT/images/$PRTA_OPENWRT_IMAGE' | sha256sum -c -"
record openwrt_version "$PRTA_OPENWRT_VERSION"
record openwrt_image "$PRTA_OPENWRT_IMAGE"
record openwrt_image_sha256 "$PRTA_OPENWRT_IMAGE_SHA256"
run_step 'debian: download' curl -fsSL --retry 3 --max-time 1800 -o "$OPT/images/$PRTA_DEBIAN_IMAGE" "$PRTA_DEBIAN_IMAGE_URL"
run_step 'debian: snapshot SHA512SUMS' curl -fsSL --retry 3 --max-time 120 -o /tmp/debian-SHA512SUMS "$(dirname "$PRTA_DEBIAN_IMAGE_URL")/SHA512SUMS"
run_step 'debian: pin in SHA512SUMS' sh -c "grep -q '^$PRTA_DEBIAN_IMAGE_SHA512  ${PRTA_DEBIAN_IMAGE_URL##*/}\$' /tmp/debian-SHA512SUMS"
rm -f /tmp/debian-SHA512SUMS
run_step 'debian: digest' sh -c "printf '%s  %s\n' '$PRTA_DEBIAN_IMAGE_SHA512' '$OPT/images/$PRTA_DEBIAN_IMAGE' | sha512sum -c -"
record debian_snapshot "$PRTA_DEBIAN_SNAPSHOT"
record debian_image "$PRTA_DEBIAN_IMAGE"
record debian_image_sha512 "$PRTA_DEBIAN_IMAGE_SHA512"
rm -f /tmp/openwrt-sha256sums

# 4. The lab entrypoints, fetched by digest (the URL is a branch; the digest is the pin).
for pair in prta-lab.sh:$PRTA_RUNNER_SHA256_LAB prta-receipt.py:$PRTA_RUNNER_SHA256_RECEIPT prta-preflight.py:$PRTA_RUNNER_SHA256_PREFLIGHT; do
    name=${pair%%:*}; want=${pair#*:}
    run_step "runner: $name" sh -c "curl -fsSL --retry 3 --max-time 120 -o '$OPT/bin/$name' '$PRTA_RUNNER_URL_BASE/$name' && printf '%s  %s\n' '$want' '$OPT/bin/$name' | sha256sum -c - && chmod 0755 '$OPT/bin/$name'"
    record "runner_sha256_$name" "$want"
done
# One sudoers line: the job user may run exactly that one root-owned file, no
# arguments, no environment — the entrypoint reads its input from fixed paths and
# validates it (prta-receipt.read_job). Not the sudo group: image verify's probe of
# "the runner user has no sudo" stays true.
run_step 'sudoers: the lab entrypoint' sh -c "printf '%s\n' 'runner ALL=(root) NOPASSWD: /opt/prta/bin/prta-lab' > /etc/sudoers.d/prta-lab && chmod 0440 /etc/sudoers.d/prta-lab && visudo -cf /etc/sudoers.d/prta-lab"

# 5. cdk-mintd, built --locked from the published Cargo.lock; its digest is this
#    image's own (no publisher hash exists for the binary) and is recorded.
run_step "cdk-mintd $PRTA_CDK_MINTD_VERSION: cargo install" \
    cargo install cdk-mintd --version "$PRTA_CDK_MINTD_VERSION" --no-default-features --features "$PRTA_CDK_MINTD_FEATURES" --locked --root "$OPT/cdk"
run_step 'cdk-mintd: place' sh -c "install -m 0755 '$OPT/cdk/bin/cdk-mintd' /opt/cdk-mintd/cdk-mintd && /opt/cdk-mintd/cdk-mintd --version"
record cdk_mintd_version "$PRTA_CDK_MINTD_VERSION"
record cdk_mintd_features "$PRTA_CDK_MINTD_FEATURES"
record cdk_mintd_sha256 "$(sha256sum /opt/cdk-mintd/cdk-mintd | cut -d' ' -f1)"

# 6. The two venvs run-local-tests.sh expects (its own paths): the test venv in the
#    lab home, the cashu venv at /opt/cashu-venv. PRTA's requirements name three
#    Amperstrand packages at @main: rewritten to the profile's commits before pip sees
#    the file (any @main left refuses the step); the PyPI closure is resolved at the
#    build and RECORDED (pip freeze, its digest in the record), not hash-pinned.
GOLD=$OPT/home.golden
run_step 'python: test venv' python3 -m venv "$GOLD/.tollgate-test-venv"
run_step 'python: requirements pinned' sh -c "cd '$OPT/prta' && grep -q 'nostr-publish-file-metadata-action.git@main' requirements.txt && grep -q 'tollgate-lab.git@main' requirements.txt && grep -q 'shc-toolkit.git@main' requirements.txt && sed -e 's|nostr-publish-file-metadata-action.git@main|nostr-publish-file-metadata-action.git@$PRTA_DEP_NOSTR_PUBLISH|' -e 's|tollgate-lab.git@main|tollgate-lab.git@$PRTA_DEP_TOLLGATE_LAB|' -e 's|shc-toolkit.git@main|shc-toolkit.git@$PRTA_DEP_SHC_TOOLKIT|' requirements.txt > /tmp/prta-requirements.txt && ! grep -q '@main' /tmp/prta-requirements.txt"
run_step 'python: test venv requirements' sh -c "cd '$OPT/prta' && '$GOLD/.tollgate-test-venv/bin/pip' install --quiet --disable-pip-version-check -r /tmp/prta-requirements.txt"
run_step 'python: cashu venv' sh -c "python3 -m venv /opt/cashu-venv && /opt/cashu-venv/bin/pip install --quiet --disable-pip-version-check 'cashu==$PRTA_CASHU_VERSION' && /opt/cashu-venv/bin/cashu --version"
record dep_nostr_publish "$PRTA_DEP_NOSTR_PUBLISH"
record dep_tollgate_lab "$PRTA_DEP_TOLLGATE_LAB"
record dep_shc_toolkit "$PRTA_DEP_SHC_TOOLKIT"
record cashu_version "$PRTA_CASHU_VERSION"
run_step 'python: record freeze' sh -c "'$GOLD/.tollgate-test-venv/bin/pip' freeze > /etc/ci-jobvm/prta-pip-freeze.txt && sha256sum /etc/ci-jobvm/prta-pip-freeze.txt | cut -d' ' -f1 | sed 's/^/pip_freeze_sha256=/' >> '$REC'"
run_step 'python: the modules the tests import' sh -c "'$GOLD/.tollgate-test-venv/bin/python' -c 'import pytest, coincurve, cbor2, requests, paramiko, yaml, httpx'"

# 7. Provision the Debian client once, in persistent mode, with the pinned images
#    pre-placed (prepare-* skip their downloads when the files are there). This is
#    the build VM's own nested KVM; a host without it fails here, at the build.
HOME=$GOLD
LAB=$GOLD/tollgate-virtual-lab
export HOME
run_step 'client: prepare images' sh -c "mkdir -p '$LAB/images' '$LAB/overlays' && ln '$OPT/images/$PRTA_OPENWRT_IMAGE' '$LAB/images/$PRTA_OPENWRT_IMAGE' && ln '$OPT/images/$PRTA_DEBIAN_IMAGE' '$LAB/images/$PRTA_DEBIAN_IMAGE'"
run_step 'client: prepare-image' sh -c "cd '$OPT/prta' && python3 scripts/virtual-lab.py prepare-image --openwrt-version $PRTA_OPENWRT_VERSION --host localhost --workdir '$LAB'"
run_step 'client: prepare-debian' sh -c "cd '$OPT/prta' && python3 scripts/virtual-lab.py prepare-debian --host localhost --workdir '$LAB'"
run_step 'client: first boot (persistent mode)' sh -c "cd '$OPT/prta' && TOLLGATE_VLAB_PROVISION_TIMEOUT=900 python3 scripts/virtual-lab.py start-poc --host localhost --workdir '$LAB'"
run_step 'client: seed packages present' sh -c "sshpass -p \"\$(jq -r .password '$OPT/prta/credentials/virtual-lab-credentials.json')\" ssh -o StrictHostKeyChecking=no -o ConnectTimeout=10 root@10.99.99.100 'for p in openssh-server curl iputils-ping iproute2 chromium python3-pip; do if dpkg -s \$p >/dev/null 2>&1; then echo \"client_package_\$p=present\"; else echo \"client_package_\$p=absent\"; fi; done' | tee -a '$REC'"
run_step 'client: stop-poc' sh -c "cd '$OPT/prta' && python3 scripts/virtual-lab.py stop-poc --host localhost --workdir '$LAB'"
run_step 'client: keep the provisioned overlay' sh -c "mv '$LAB/overlays/debian-client.qcow2' '$OPT/images/client-provisioned.qcow2' && rm -rf '$LAB' '$OPT/prta/overlays' && test -z \"\$(pgrep -c qemu-system-x86_64 || true)\""
run_step 'client: a fresh home for every job' sh -c "rm -rf '$OPT/prta/.env' '$OPT/prta/credentials' && rm -rf '$GOLD/.ssh' && chown -R runner:runner '$GOLD'"
record client_provisioned_sha256 "$(sha256sum "$OPT/images/client-provisioned.qcow2" | cut -d' ' -f1)"

# 8. What the image holds, said once more, plainly.
run_step 'record' sh -c "sort -o '$REC' '$REC' && cat '$REC'"
