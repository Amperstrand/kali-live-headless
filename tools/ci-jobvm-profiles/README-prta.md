# ci-jobvm profiles: `prta` — the PRTA virtual-lab venue (amperstrand-ops #545 comment 8206714883, PRTA-HP-02)

**Status 2026-12-30: the OFFLINE half is built and tested (30 tests, green); the guest half is NOT RUN.**
From ai-legion-small, `operator@`HP1 (`tcu-recovery.lan`, now 192.168.13.173 by DHCP) refuses both
identities the account holds (publickey only — the owner-key gate, D-84/D-57/D-45; #629 met the same
door at 01:25Z); HP2 is offline; HP3 is being installed. So no image was built, no nested VM booted, no
TollGate test ran today. Everything below that needs a host is the exact command for a session that
holds the HP's keys (x280). Nothing here claims a result a guest produced.

## What this is

One disposable ci-jobvm guest that holds OpenTollGate/physical-router-test-automation's virtual lab —
an OpenWrt x86_64 router VM and a Debian 12 client VM, nested in KVM — and a local CDK FakeWallet mint
(`cdk-mintd`), so TollGate's payment suite runs against an artifact under test on an ephemeral HP job
host with **no model call** in the loop. PRTA's own scripts do the lab work (`scripts/virtual-lab.py`
`prepare-image`/`prepare-debian`/`start-poc --fresh --ephemeral-client`/`install-package`/`stop-poc`,
`scripts/run-local-tests.sh`); this venue only surrounds them with pins, isolation, evidence and a
host-side check. No new scheduler, VM platform or runner: the factory is `tools/ci-jobvm.sh shell`.

## Files

| file | what |
|---|---|
| `prta.sh` | the profile: packages, the build hook, and the `PRTA_*` pins with their provenance; run as a program (`prta.sh preflight`) it is the preflight |
| `hooks/prta.sh` | the build VM's steps: PRTA at the pin, the two images at their digests, cdk-mintd `--locked` from crates.io, two venvs, the entrypoints by digest, one sudoers line, and the client overlay provisioned once (nested KVM in the build VM) |
| `prta-allow.list` | the default egress allowlist plus `downloads.openwrt.org` and `cloud.debian.org` — for the **image build only** (`CI_JOBVM_ALLOWLIST=`), add-only, checked by the factory |
| `prta-preflight.py` | READY / NOT_RUN before anything expensive: record vs pins, runner digests (it checks itself), image digests, `/dev/kvm` + `vmx/svm`, memory and scratch floors, tools, venv modules, the client's packages |
| `prta-lab.sh` | the guest entrypoint (`/opt/prta/bin/prta-lab`, root via the one sudoers line, no arguments): job → preflight → prepare → start → install → isolation sentinels → tests → stop → teardown check → receipt; a 2 s sampler for RSS/memory/CPU; every exit path writes the receipt |
| `prta-receipt.py` | `build` (guest) and `verify` (host) of `amperstrand-prta-receipt/v1`; `job` validates the job input. The host **re-derives** the verdict from the junit files and the job input; the guest's receipt is compared, never trusted |
| `prta-qual.sh` | the one deterministic command on the host (below) |
| `prta-pin-runners.sh` | re-writes the three entrypoints' sha256 into the profile and the hook after editing one |
| `../../tests/test_prta_profile.py` | 32 offline tests: contract, option refusals, job validator, receipt round-trip with negative fixtures, preflight verdict logic |

The factory gained two shell options for this (reviewed separately in the PR): `--no-egress` (no proxy,
no allowlist, no guestfwd — the namespace and the tunnel gate are untouched) and `--evidence DIR
[--evidence-out FILE]` (the guest hands a directory out as it ends, over the data port a job VM's
runner logs already leave by, at most 64 MB; root takes the file, gzip-checked, mode 600, sha256 said;
a command that exits 0 and sends none leaves status 125).

## Pins, and how each was verified (2026-12-30, from ai-legion-small)

| pin | value | verified how |
|---|---|---|
| PRTA | `3af856aa7ddd135103f0a51d10d8870fddf902ca` (upstream main; not the archived Amperstrand fork) | `git rev-parse origin/main` |
| OpenWrt | **25.12.7** x86/64 `generic-ext4-combined.img.gz` · `968ef1e1c9aaa312048a13f175c9fe98de758b304fffa08cb9e61e182fca4821` | the minimum supported series per **D-110** (amperstrand-ops #291; owner ruling 2026-12-25, restated 2026-12-31) — 24.10.x is out of interest. The release's own `sha256sums`, **GPG-verified 2026-12-31**: Good signature, "OpenWrt Build System (NitroKey3)", primary key `8A8BC12F46B836C0F9CDB36F1D53D1877742E911`; the pin line is in the signed file; the hook checks it appears in the file it downloads. Not PRTA's `DEFAULT_OPENWRT_VERSION` (24.10.1 at the pin): every `prepare-image` call passes `--openwrt-version` explicitly (a test holds it) |
| Debian | bookworm `20261217-2695` `debian-12-generic-amd64-20261217-2695.qcow2` (dated, versioned) · SHA512 `f06282cb…9ef9` | that directory's `SHA512SUMS` — **unsigned** (cloud.debian.org publishes no `.signatures` there): digest over TLS, nothing more; the hook checks the pin appears in it |
| cdk-mintd | 0.18.0, `--no-default-features --features fakewallet,sqlite --locked` | `run-local-tests.sh`'s `CDK_VER` default; the features of TollGate's own `tests/cloud-lab/Dockerfile.mint`; `--locked` = the published Cargo.lock. No publisher hash exists for the binary: the image records its own |
| the entrypoints | three sha256 in the profile | computed from the files on this branch (`prta-pin-runners.sh`); fetched from the branch URL, kept only at the digest |
| the plan | PRTA's default local plan + `test_double_spend.py` + `test_edge_tokens.py`; **19 required tests** | the test names read at the pin; all module-level, so junit ids are `file::test` |
| three Amperstrand Python packages | `nostr-publish-file-metadata-action@20ca9ba1`, `tollgate-lab@34afaa87`, `shc-toolkit@d18730ae` (their `main` of 2026-12-31) | the hook rewrites PRTA's `@main` to these commits before pip sees the file and refuses any `@main` left |
| `cashu` | 0.21.0 (PyPI, 2026-12-31) | pinned; the PyPI closure of PRTA's `>=` specs is resolved at the build and RECORDED (`pip freeze`, digest in the record), not hash-pinned |

## The one command (host side; needs the factory: `install`, `net-up`, `golden-prta.qcow2`)

```
# 0. build the image once (adds the two download hosts to the egress allowlist for this run only)
CI_JOBVM_ALLOWLIST=$PWD/tools/ci-jobvm-profiles/prta-allow.list \
  tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/prta.sh --smp 4 --mem 6144
tools/ci-jobvm.sh image verify --image "$CI_JOBVM_STORE/golden-prta.qcow2"     # VERDICT: PASS/FAIL; the manifest beside it
# 1. a job input: a git repo with job.json + inputs/<artifact>.apk + inputs/SHA256SUMS (see prta-qual.sh)
# 2. the lab, with no model anywhere:
tools/ci-jobvm-profiles/prta-qual.sh --job-dir /path/to/job --out /path/to/evidence --smp 4 --mem 8192 --max-lifetime 2700
# → <out>/<run_id>/{factory.log, evidence.tgz, evidence/, host-verdict.json, host-receipt.json}; exit 0 PASS · 1 FAIL · 2 BLOCKED · 3 NOT_RUN · 125 no evidence
```

`job.json` (`amperstrand-prta-job/v1`): `run_id` (`prta-YYYYMMDDTHHMMSSZ-8hex`), `artifact {name,
sha256}`, `prta_revision`, `required_tests` — the same list the profile pins; a job cannot choose what
runs. The artifact is a `.apk` (25.12 era) built from the candidate — e.g. the release asset
`tollgate-wrt_v0.5.0_x86_64.apk`; PRTA's `install-package` picks `apk add --allow-untrusted` by the
extension. Baseline and candidate are two jobs with two artifacts.

## Trust model — read before using this for a candidate

- **The outer guest is not a sandbox for untrusted code.** PRTA's lab needs root on its lab host; here
  that is the outer guest, through exactly one sudoers line (`runner ALL=(root) NOPASSWD:
  /opt/prta/bin/prta-lab`, no arguments). Everything that runs as guest-root is pinned and
  digest-checked at the preflight. `image verify`'s "the runner user has no sudo" stays true (it is
  the group the probe reads, and runner is not in it).
- **The untrusted thing is the artifact**, and it is installed into the INNER OpenWrt VM by PRTA's
  `install-package` — never executed in the outer guest. The job directory is the one thing the job
  user owns; the entrypoint validates it (`prta-receipt.py job`: plain file name, 64-hex digest, the
  SHA256SUMS binding, fixed test ids), copies the artifact to a root-owned place and hashes it there.
- **No egress.** The VM boots with `--no-egress`: no proxy, no guestfwd, QEMU user-net `restrict=on`.
  The inner VMs NAT through the outer guest into that — and reach nothing. Sentinels are measured in
  every run (`evidence/isolation.json`): from the guest and from the client VM, a public address, the
  site LAN gateway and DNS must all fail; client → router must work. A sentinel that passes is FAIL.
- **Evidence is bytes.** The host unpacks the archive as untrusted data (path-checked, no ownership or
  permissions kept), checks `SHA256SUMS` covers every file, re-hashes its own artifact, holds the
  record's pins to the profile's, and **re-derives the tests verdict from the junit**. A missing,
  skipped, xfailed or erroring required test is BLOCKED / NOT_RUN / FAIL; a receipt that claims PASS
  where the host derives otherwise is BLOCKED ("forged or stale"). Unsigned (D-25 is a separate gate).
- Mutable state — the lab home with the per-run SSH key and credentials, the PRTA copy (its import-time
  `.env`/credential writes land there), the overlays, the mint DB — lives under `/opt/prta/run/<id>` and
  is removed at the end; the image's golden trees are never written. Synthetic funds only (FakeWallet).

## What this validates, and what it does not

Validated in a guest (when one runs): unpaid denial, valid payment and connectivity
(`test_ecash_payment_end_to_end`, `…_minimum_token`), the allotment check that is the accounting this
venue supports, invalid/empty/garbage/duplicate tokens rejected, quote lifecycle, mint restart — all
through PRTA's suite against a FakeWallet mint. Not validated: RADIUS accounting (the built-in server
is external-NAS work, deferred with Lightning), anything physical (radio, phone, flashing), release.
Separate verdicts, per tier, in every receipt: `lab`, `tests`, `isolation`; physical and human review
are NOT_RUN by construction.

## Measured — NOT RUN today

Cold (VM boot → tests start) and warm (a second `start-poc` on the same overlays; not yet scripted — a
follow-up: `cold_to_tests` and `start_poc` are in `timings.json`), peak QEMU RSS, minimum
MemAvailable, CPU seconds and busy fraction, scratch bytes, evidence bytes, teardown cleanliness: all
recorded per run by the entrypoint (`evidence/metrics.json`, `timings.json`, `teardown.json`) and the
host (`vm_wall_s`, `host_wall_s`). Parallel labs: one HP (6c/12t, 16 GB) holds one 4 vCPU / 8 GiB lab at
the proposed envelope; two concurrent labs need two HPs or a measured smaller envelope — a decision
for after the first measured run. Targets from the work order (warm ready ≤ 5 min) are provisional.

## Review checklist for the PR

1. The factory change: `guest_evidence_export`, `evidence_keep`, the `--no-egress` branch in
   `cmd_shell`, option parsing and refusals — nothing else in `tools/ci-jobvm.sh` moved; the
   namespace/tunnel gate is as it was (`self-test` line "shell … is gated on the tunnel" unchanged).
2. The hook's client-provisioning leg is the one step that needs nested KVM **in the build VM**; a host
   without it fails there, at the build, saying so.
3. The sudoers line and the trust model above — the owner's call whether this venue's class (pinned
   root in the outer guest; untrusted artifact confined to the inner VM) is acceptable for candidates.
4. The three unpinned Python packages (recorded, not hashed) and the unverified signature files.
5. **router apk dependency closure — owed from #755.** The hook stages the 25.12.7 router image but
   NOT tollgate-wrt's runtime dependencies as offline `.apk`s; that closure is owed from the x280 lane
   (amperstrand-ops #755, branch `ci-jobvm/prta-overnight-20261231`) and is not derived here. Until it
   lands, `apk add --allow-untrusted tollgate-wrt.apk` on the router fails in a no-egress guest and the
   lab BLOCKS at `install-package` — the correct fail-closed behaviour, not a bug to paper over.

## Tests

`python3 -m unittest tests.test_prta_profile` — 32 tests, offline, no root: the profile/hook contract
(every `PRTA_*` equal in both; the runner digests equal the files; sourcing prints nothing; run as a
program it is the preflight; every `prepare-image` passes `--openwrt-version`; `PRTA_OPENWRT_VERSION`
is at or above the D-110 floor 25.12.7), the allowlist is add-only, the rendered build script parses, the shell
options' refusals, the job validator (traversal, odd names, unbound digest, foreign test ids), the
receipt round-trip (PASS; missing test → BLOCKED; skipped → NOT_RUN; failure → FAIL; forged PASS with
and without re-written SUMS → BLOCKED; swapped artifact, altered evidence, pin drift, dirty runner,
isolation FAIL, missing junit, lab blocker → BLOCKED), and the preflight's verdict against a fake root.
