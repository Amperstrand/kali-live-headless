# prta: the PRTA virtual-lab venue for ci-jobvm (amperstrand-ops #545 comment 8206714883,
# PRTA-HP-02) — one disposable outer VM that holds OpenTollGate/physical-router-test-
# automation's virtual lab (an OpenWrt x86_64 router VM and a Debian 12 client VM,
# nested in KVM) and a local CDK FakeWallet mint, so TollGate's payment suite runs on an
# ephemeral HP job host with no model in the loop. Documentation: README-prta.md here.
#
# The conventions are the ci-jobvm factory's (tools/ci-jobvm.sh, docs/ci-jobvm.md,
# "Profiles"): this file declares — nothing more; its first line that says anything is
# PROFILE_NAME; the build steps are the hook's (PROFILE_BUILD_HOOK: run in the build VM
# as root, behind the job egress allowlist widened by tools/ci-jobvm-profiles/prta-allow.list
# for the two distribution hosts it downloads from); every download is at one version
# and one digest; what the image holds is recorded in /etc/ci-jobvm/prta, and
# `prta.sh preflight` holds a running guest to it.
#
# Trust class: NOT a sandbox for untrusted code. PRTA's lab scripts need root on their
# lab host — here the outer guest, through one sudoers line for one root-owned
# entrypoint (/opt/prta/bin/prta-lab, no arguments). What runs as guest-root is pinned
# and digest-checked; the only untrusted input is the TollGate artifact under test,
# which is installed into the INNER OpenWrt VM and never executed in the outer guest.
# The wall is the VM: no egress (a job of this profile runs with --no-egress), no host
# mount, no token; the factory's own.
PROFILE_NAME=prta
PROFILE_LAYER=project
# rust: cdk-mintd is built --locked from crates.io at the image build; nothing else needs it.
# The lab's own packages: PRTA's APT list (scripts/virtual-lab.py) plus what its seed,
# runner and this venue's entrypoint call (genisoimage for the NoCloud seed, iptables
# for the lab NAT, jq and sshpass for run-local-tests.sh, git for the pinned checkout).
PROFILE_FEATURES="rust"
PROFILE_PACKAGES="qemu-system-x86 qemu-utils ovmf iproute2 curl dnsmasq-base bridge-utils iptables genisoimage sshpass jq git ca-certificates python3 python3-venv python3-pip sudo"
PROFILE_PROJECT_URL=https://github.com/OpenTollGate/physical-router-test-automation.git
PROFILE_PROJECT_REF=3af856aa7ddd135103f0a51d10d8870fddf902ca
PROFILE_BUILD_HOOK=tools/ci-jobvm-profiles/hooks/prta.sh

# ---- pins (every PRTA_* value here is repeated in the hook; tests/test_prta_profile.py holds the two together) ----
# PRTA: upstream main at the spike's audit (2026-12-30); not the archived Amperstrand fork.
PRTA_REVISION=3af856aa7ddd135103f0a51d10d8870fddf902ca
PRTA_URL=https://github.com/OpenTollGate/physical-router-test-automation.git
# OpenWrt: 25.12.7, the minimum supported series per D-110 (amperstrand-ops #291; the owner's
# ruling of 2026-12-25, restated 2026-12-31) — 24.10.x is out of interest. NOT PRTA's
# DEFAULT_OPENWRT_VERSION (still 24.10.1 at the pin), so every prepare-image call passes
# --openwrt-version explicitly (the hook and prta-lab.sh; tests/test_prta_profile.py holds them
# to it). The artifact era is .apk: PRTA's install-package picks apk by the extension. The digest
# is the release's own sha256sums line (downloads.openwrt.org/releases/25.12.7/targets/x86/64/
# sha256sums), GPG-verified 2026-12-31 — "Good signature from OpenWrt Build System (NitroKey3)",
# primary key 8A8BC12F46B836C0F9CDB36F1D53D1877742E911; the hook checks the pin appears in the file.
PRTA_OPENWRT_VERSION=25.12.7
PRTA_OPENWRT_IMAGE=openwrt-25.12.7-x86-64-generic-ext4-combined.img.gz
PRTA_OPENWRT_IMAGE_URL=https://downloads.openwrt.org/releases/25.12.7/targets/x86/64/openwrt-25.12.7-x86-64-generic-ext4-combined.img.gz
PRTA_OPENWRT_IMAGE_SHA256=968ef1e1c9aaa312048a13f175c9fe98de758b304fffa08cb9e61e182fca4821
# Debian: PRTA's URL says `latest`; this pins the dated snapshot `latest` named on
# 2026-12-30 (20261217-2695) by its VERSIONED file name, with the digest from that
# directory's SHA512SUMS — which cloud.debian.org publishes UNSIGNED (no .signatures
# there): the check is the digest over TLS, nothing more; said plainly.
PRTA_DEBIAN_SNAPSHOT=20261217-2695
PRTA_DEBIAN_IMAGE=debian-12-generic-amd64.qcow2
PRTA_DEBIAN_IMAGE_URL=https://cloud.debian.org/images/cloud/bookworm/20261217-2695/debian-12-generic-amd64-20261217-2695.qcow2
PRTA_DEBIAN_IMAGE_SHA512=f06282cbd7cff52406d93e1bf205ec41c0d841bbac9664fc32044b148bb96033fff736655b5dff045f887927c41973ba7a697198af8ed6a6bca4ff38872f9ef9
# The mint: cdk-mintd 0.18.0, run-local-tests.sh's CDK_VER default, built --locked with
# FakeWallet and sqlite — the features TollGate's own tests/cloud-lab/Dockerfile.mint
# uses. No publisher hash exists for the binary; the image records its own.
PRTA_CDK_MINTD_VERSION=0.18.0
PRTA_CDK_MINTD_FEATURES=fakewallet,sqlite
# The three Amperstrand Python packages PRTA's requirements.txt names at @main, pinned to
# the commits their main carried on 2026-12-31 (the hook rewrites @main to these before
# pip sees the file, and refuses any @main left); cashu (the /opt/cashu-venv the tests
# expect) at its PyPI version of that day. The PyPI closure itself is resolved at the
# build and RECORDED (pip freeze, its digest in the record), not hash-pinned.
PRTA_DEP_NOSTR_PUBLISH=20ca9ba1cd9536ccb6eee9f9f3d90ef734cad14e
PRTA_DEP_TOLLGATE_LAB=34afaa872b117b12cd7705f34c1c67d84769150b
PRTA_DEP_SHC_TOOLKIT=d18730aec7533c1918cb5e8c76895b5d114ffc8b
PRTA_CASHU_VERSION=0.21.0
# The entrypoints, fetched from this branch by digest (the URL names a branch; the
# sha256 is the pin): prta-lab.sh, prta-receipt.py, prta-preflight.py.
PRTA_RUNNER_URL_BASE=https://raw.githubusercontent.com/Amperstrand/kali-live-headless/ci-jobvm/prta-profile-20261230/tools/ci-jobvm-profiles
PRTA_RUNNER_SHA256_LAB=928fb2025aef0a1fe9b18166bcccd52ae19aec5a0803e54236b1060d1f8bb358
PRTA_RUNNER_SHA256_RECEIPT=d23a7aab68c307f7612469ee2abb7c7742fe8ff49e72491e820e5dbccf03cddb
PRTA_RUNNER_SHA256_PREFLIGHT=7e408eb594d1543584d25c9eddb9ac051233802866c42a29fd1f74054788641a
# The envelope (the work order's proposal for one PRTA lab; the preflight's floors are
# lower — 3 GiB is what start-poc plus the two inner VMs need; 6 GB of layer for overlays).
PRTA_SMP=4
PRTA_MEM_MB=8192
PRTA_MIN_MEM_MB=3072
PRTA_SCRATCH_GB=32
PRTA_SCRATCH_MIN_GB=6
# The test plan — PRTA's own default local plan (run-local-tests.sh with no targets)
# plus the two files that hold the invalid-token and double-spend rejections. Pinned
# here so the job input cannot choose what runs.
PRTA_TEST_PLAN="tests/api/test_quote_persistence.py tests/api/test_lightning_backoff.py tests/api/test_payment_regression.py tests/api/test_mint_url_fuzzy.py tests/api/test_double_spend.py tests/api/test_edge_tokens.py"
# Every test of the plan is required: unpaid denial, valid payment and connectivity
# (test_ecash_payment_end_to_end, minimum_token), the allotment check that is the
# accounting this venue supports, invalid/empty/garbage/duplicate tokens rejected,
# quote lifecycle. A missing, skipped, xfailed or erroring one is a non-PASS.
PRTA_REQUIRED_TESTS="tests/api/test_quote_persistence.py::test_quotes_json_created_on_invoice tests/api/test_quote_persistence.py::test_quotes_survive_restart tests/api/test_quote_persistence.py::test_corrupt_quotes_json_recovery tests/api/test_quote_persistence.py::test_monitor_relaunch_after_restart tests/api/test_lightning_backoff.py::test_backoff_progression_on_mint_error tests/api/test_lightning_backoff.py::test_jitter_present_in_polling tests/api/test_lightning_backoff.py::test_no_backoff_hammering_on_mint_error tests/api/test_payment_regression.py::test_ecash_payment_end_to_end tests/api/test_payment_regression.py::test_ecash_payment_minimum_token tests/api/test_payment_regression.py::test_ecash_payment_verify_allotment tests/api/test_mint_url_fuzzy.py::test_payment_with_trailing_slash_mismatch tests/api/test_mint_url_fuzzy.py::test_payment_with_path_normalization tests/api/test_double_spend.py::test_same_invoice_queried_twice_returns_same_state tests/api/test_double_spend.py::test_duplicate_invoice_request_returns_distinct_quote tests/api/test_double_spend.py::test_invoice_expiry_state_transitions tests/api/test_edge_tokens.py::test_empty_token_rejected tests/api/test_edge_tokens.py::test_garbage_token_rejected tests/api/test_edge_tokens.py::test_malformed_cashu_prefix tests/api/test_edge_tokens.py::test_duplicate_token_immediate_reuse"

# `prta.sh preflight` is this file run as a program: it hands over to the preflight,
# which reads the pins above without sourcing anything. Loaded as a profile ($0 is the
# factory's name) the case matches nothing and nothing runs.
case "${0##*/}" in
    prta.sh) [ "${1:-}" = preflight ] && shift; exec python3 "$(dirname "$0")/prta-preflight.py" --profile "$0" "$@" ;;
esac
