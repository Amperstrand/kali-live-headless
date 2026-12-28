# Handoff — lane/javacard-jobvm, parts 3–6 (worker of session #380, 2026-12-27)

Untracked on purpose: the notes of a worker for the next one, not a file of the
repository. Delete it when the lane lands.

Worktree `/storage/src/worktrees/kali-live-headless-javacard-jobvm`, branch
`lane/javacard-jobvm`. `cbb495a` was the base; `861b71a` is parts 1–2 of the
brief, done: `--licensed NAME=PATH` on `run` and `shell` (on the seed disc,
staged once on the run's mount, hard-linked into each job directory, removed
after seeding), `make_seed DIR PORT [NAME...]` (writes `ci-jobvm-proxy` on every
seed made with a proxy), and `/usr/local/bin/ci-jobvm-licensed` baked by the
javacard hook. `tools/ci-jobvm.sh --self-test` rc 0 as `ubuntu`; 20 unittests in
`test/javacard-hook/` OK; shellcheck clean. Parts 3–6 are NOT started. Measured
context hit the rule-7 threshold at this boundary.

## Rules that bind the next worker

The same as this worker's: no `ops-checkin start` (session #380 holds
`Amperstrand/kali-live-headless:lane/javacard-jobvm`), no push, no PR, no
GitHub comment, no sudo/root, nothing on ai-legion changed, commit locally only;
the repository is PUBLIC (no LAN address, no credential, no Oracle file, URL,
download or text — the eleven digests in `javacard-kit-check` and the public
GlobalPlatform default test key are all that is there). The disk `/` is 99 %
full: scratch under `/storage`, and remove it.

## The plan for parts 3–6, as settled here (decide differently only for a reason)

### (a) The package copy — `tools/javacard-sim/javacard_sim/`

Source: Amperstrand/amperstrand-ops, branch `tools/javacard-sim-runner` @
`78872c4` (private; the source of truth), at
`/storage/src/worktrees/amperstrand-ops-sim-runner/javacard_sim/` (clean working
tree, so a copy of it equals the commit). Eight files, 1,004 lines, modes 100644;
sha256 of each at `78872c4`:

```
26f348d140fa6a52314fd675e6a50b8b2790ce6acad49dcd8533699cccf5b459  __init__.py
bdfc5693b7bbe1324b030897768e1b7c7da4b9c6b333cbe916c79f060522a8a6  caps.py
be05a6aac72c7c7487c9fba725371bd553567a7a97e4ecb8f2f276f4e8fbefaf  gp.py
db3b3a55249dbce206366e0bc093eda7f9ec1588d725cefff9ce70a7d9291e98  kit.py
7f4779c8271ff4cb1693a7cb9b2979dbf8b47dc8b21fe1c7780590676d8d2eed  lane.py
4072adf953f02d9d93d680b3f2e46ee3e5d1cb7c0228ece216e242ac69cbf40e  scenario.py
dd12af8d9bffb9a6144001dc0981e5e57e7f0d022aa74ab97b27bceaf5204c16  scenarios/__init__.py
da4416b9b02c1823e88378ef94679ae5ec354c05175ebc116c9deec3693bd441  scenarios/lifecycle.py
```

A README beside it (`tools/javacard-sim/README.md`): the image's copy of
amperstrand-ops `tools/javacard-sim-runner` @ `78872c4`; amperstrand-ops is the
source of truth; the list of edits; `slot.py` is this repository's addition.
A test pins every file's sha256 against constants (both the upstream digest and
the copy's; equal but for an edited file).

**The one edit the copied files need** — `lane.py` line 51:

```python
LANES_ROOT = Path("/run/pcscd-lane-jcdk")
```
→
```python
LANES_ROOT = Path(os.environ.get("JAVACARD_SIM_LANES_ROOT") or "/run/pcscd-lane-jcdk")
```

Why it bites: `assert_lane_socket()` refuses any socket not under `LANES_ROOT`
(or `$TMPDIR/javacard-sim`), and `gp.lane_env()` calls it for every `gp` call —
so a lane under `/run/javacard/` could never be talked to through `gp.py`. It
is read at import time, so whatever sets the variable does so BEFORE
`javacard_sim.lane` is first imported (`gp` imports `lane`; `slot.py` must
import both lazily, after `os.environ.setdefault("JAVACARD_SIM_LANES_ROOT",
slots_dir)` in `main`, and then check `str(lane.LANES_ROOT) == slots_dir`).

Nothing else needs an edit: `Kit(root=...)` takes the kit and reads
`JAVACARD_SIM_KIT` (so `DEFAULT_KIT` is bypassed by passing the root);
`SimLane(workdir=..., kit=..., port=...)` takes the lane's directory, kit and
port (`DEFAULT_PORT` 9025 is private to the lane's own network namespace);
`gp.GP` is `/usr/local/bin/gp`, where the hook puts it; the un-isolated mode is
reached only by a caller that asks for `isolated=False`, and `slot.py` never
does. `lane.py` needs `unshare` (util-linux, Priority: required) and `ip`
(iproute2; cloud images have it — declare `iproute2 util-linux` in the profile
anyway so the image says what it needs) and `systemd-socket-activate` (the
`systemd` package). Socket activation inside `unshare -n -m` is how the lane
runs on ai-legion today: an AF_UNIX socket is not a network-namespace thing,
and the socket file is made in the mount namespace at a path nothing overmounts,
so a client outside connects to it. Not verified in a Debian 13 VM: pcscd there
is 2.0.3 as on the bench.

What `lane.py` could not give as it is, and what `slot.py` does about it:
- `up()` refuses a workdir that exists and is not empty — so the slot's status
  file cannot be written before the lane is up. Write `ready: false` only after
  a failure; during the bring-up there is no `status.json`, which the consumer
  (`jcslot.lent`) polls through ("no status.json yet"). Remove the slot
  directory first, so no stale `ready: true` of an earlier lane survives.
- `up()` makes its workdir mode 0700, root's; the socket is inside it. The
  consumer expects `/run/javacard/<slot>/pcscd.comm` and `status.json` beside
  it, both usable by `runner`. So the lane's workdir IS the slot directory
  (`SimLane(id, kit=kit, workdir=slots_dir / id)`), and after `up()`:
  `chmod 0755` the directory, `chown runner` + `chmod 0660` the socket, and
  `chmod 0600` the lane's logs and pid files (the simulator appends through an
  already open descriptor).
- The inner supervisor restarts a dead simulator as a factory-fresh card (for
  `recycle()`), silently. Not edited (isolation and lifecycle stay as they
  are). Say in the docs: a recycled simulator has no applet; the job's first
  SELECT says 6A82.
- `down()` removes the socket and the pid files and leaves the directory —
  what `stop` wants. Never `destroy()` (it removes the workdir, status.json
  with it).

### (b) `javacard_sim/slot.py` — the ONE added module

`python3 -m javacard_sim.slot [--manifest PATH] [--kit DIR] [--slots-dir DIR] [--proxy URL] [--timeout S] start|stop|status`.
Environment: `JAVACARD_KIT` (default `/run/ci-jobvm-licensed/jcdk`),
`JAVACARD_SLOTS_DIR` (default `/run/javacard`), `JAVACARD_SLOT_MANIFEST`
(default `/usr/share/javacard-slots/vjc-satochip-0.16-0.2.json`),
`JAVACARD_SLOT_REQUIRED=1` (no kit fails the unit instead of being an absence),
`JAVACARD_SLOT_TIMEOUT`, `CI_JOBVM_PROXY` or `https_proxy` (else the seed's
`ci-jobvm-proxy`, taken off with `ci-jobvm-licensed ci-jobvm-proxy`).

`start`: parse the manifest (schema `amperstrand.javacard.slot/v1`, as
`reports/javacard-farm/slots/validate.py` checks it: `id` equals the file's
stem, `kind` in blank/single/historical/multi, `backend` = `oracle-jcdk-26.1`,
hex AIDs, 64-hex digests, a `url` per CAP — a `local` CAP is not in a VM) and
hash its bytes; take the kit off the seed (`ci-jobvm-licensed <basename of
JAVACARD_KIT>` unless the directory is there); run `javacard-kit-check` with
`JAVACARD_KIT_REQUIRED=1` (eleven entries, the bundled OpenSSL included — the
package's `Kit.require()` pins six) and `Kit(root=...).require()`; fetch each
CAP from its own `url` with the image's downloader (`curl -fsSL --retry 3
--max-time 60 --proxy URL --noproxy ''`) into `<slots>/caps/<sha256>.cap`,
verify, remove on mismatch (not `caps.py`'s registry); `lane = SimLane(id,
kit=kit, workdir=slots_dir / id)`; `lane.up(timeout)` (waits for SELECT ISD
9000); expose the socket; then the PROVEN install form of
`scenarios/lifecycle.py` (`install_all`), per CAP: `gp(lane, "--load", path)`
with every INSTALL[for load] and LOAD block 9000, then per instance
`gp(lane, "-F", "-k", DEFAULT_TEST_KEY, "--create", aid, "--package",
package_aid, "--applet", aid)` with its INSTALL answering 9000 — the manifest's
`instances[].aid` decides, not the CAP's defaults; then `gp(lane, "-l", "-v")`
and every package and instance AID in `installed(r)`; `gp_list` = the
`ISD|APP|PKG|SD:` lines. Write `status.json` atomically (tmp + rename, 0644):
`ready`, `slot`, `reader` ("JCDK Simulator 00 00", the lane's `reader_name`),
`pcsc_socket`, `manifest_sha256`, `cap_sha256` (one CAP: its digest; several: a
list), `gp_list`. On ANY failure: `lane.down()`, `status.json` = `ready: false`
+ `reason`, exit 1 — except no kit: exit 0 unless `JAVACARD_SLOT_REQUIRED=1`.
`gp()` calls with `timeout=60`. `stop`: `SimLane(id, workdir=...).down()`, then
`ready: false, reason: stopped`. `status`: prints the file and whether the
leader is alive and the socket is there. The manifest's `gp.keys` must be
`globalplatform-default-test-key`, else not ready (one key set is known).

Pure parts to test with no root and no network (`test/javacard-hook/`):
`load_manifest`, the CAP digest check (a temp file, a fake `curl` on PATH for
the download), `lane.reader_conf()` (already in the package), the status JSON,
the unit file text, and the orchestration with fakes (a lane class whose `up`
raises, a `gp` that answers 6A80, a fetch whose bytes differ → `ready: false`,
`down()` called, nothing half-installed).

### (c) The unit — `tools/javacard-sim/javacard-slot.service`, baked to `/usr/lib/systemd/system/`

The runner has NO unit of its own: `guest_script_run` writes the user-data
script and cloud-init runs it in `cloud-final.service`. So:

```ini
[Unit]
Description=JavaCard virtual card slot: the manifest's CAPs on the Oracle JCDK simulator, lent to the job as a PC/SC socket
After=cloud-init-local.service
Before=cloud-final.service

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=JAVACARD_SLOTS_DIR=/run/javacard
Environment=JAVACARD_KIT=/run/ci-jobvm-licensed/jcdk
Environment=JAVACARD_SLOT_MANIFEST=/usr/share/javacard-slots/vjc-satochip-0.16-0.2.json
RuntimeDirectory=ci-jobvm-licensed
RuntimeDirectoryMode=0700
ExecStart=/usr/bin/python3 -m javacard_sim.slot --manifest ${JAVACARD_SLOT_MANIFEST} start
ExecStop=/usr/bin/python3 -m javacard_sim.slot --manifest ${JAVACARD_SLOT_MANIFEST} stop
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
```

`After=cloud-init-local.service`: the seed disc has been read by then.
`Before=cloud-final.service`: the runner script, and the job, start after the
service has ended — ready or not; a failed oneshot does not hold cloud-final
back (no `Requires=`). The consumer polls 120 s from the job's start, by which
time the service has finished. `systemctl mask pcscd.service pcscd.socket` in
the hook too (the slot's private pcscd is the image's only one).

### (d) How the package reaches the image — a generic `PROFILE_INSTALL`

The hook is rendered verbatim and cannot read the tree. Embedding 1,200 lines
of Python as heredocs is the wrong shape. The smallest clean change: a profile
list `PROFILE_INSTALL="FROM:TO ..."` (project layer): FROM a file or a
directory under the tree, TO a path in the image; `load_profile` refuses
anything but regular files and directories, a symlink, a file over 1 MiB,
without a final newline, with a NUL or with the heredoc's marker;
`guest_project_script` renders, before the hook, `install -d` + a quoted
heredoc per file and a `run_step` that checks every file's sha256 in the build
VM against the host's — a build whose copy differs yields no image. The javacard
profile names the package directory
(`tools/javacard-sim/javacard_sim:/usr/lib/python3/dist-packages/javacard_sim`),
the unit and the manifest. Self-test as for hooks (`hook_check`): parsed under
dash, every file whole and in order, refusals.

`PROFILE_BUILD_HOOK` becomes a list too (same rendering, one `cat` per file):
javacard names `hooks/specte-rs.sh` then `hooks/javacard.sh` — a hook cannot
run another hook inside the guest, because only its text is there.

### The profile and the image selection

`javacard.sh`: `PROFILE_NAME=javacard` first, then
`. "$(dirname -- "${BASH_SOURCE[0]}")/specte-rs.sh"`, then `PROFILE_NAME=javacard`
again, `PROFILE_FEATURES="rust pcsclite"`, packages = specte-rs's + the
javacard ones (+ `iproute2 util-linux`), the two hooks, and ITSELF declares
`PROFILE_PROJECT_URL=https://github.com/Amperstrand/specte-rs.git` /
`PROFILE_PROJECT_REF=main`. And `specte-rs.sh` DROPS its `PROFILE_PROJECT_URL`
and `_REF` (it uses neither crates-cache nor `PROFILE_RUST_TOOLCHAIN=repo`; the
image is a development VM for `shell`): with both claiming the repository,
`run --repo Amperstrand/specte-rs` refuses ("2 images are built for … — give
--image", `image_for_repo`) — explicit, never silent, but not what the
consumer's runbook (`run --repo Amperstrand/specte-rs --jobs 1`, no `--image`)
can use. With one claimant the plain command selects the javacard image. Make
the refusal name the images (profile, built, path) so an old specte-rs image on
a host says what to rebuild or remove. The manifest stays truthful:
`profile=javacard` (from the file's name), `project_repo=Amperstrand/specte-rs`.

### The manifest (part 5 of the first brief, still needed as the image's default)

Byte-identical copy of Amperstrand/amperstrand-ops
`reports/javacard-farm/slots/vjc-satochip-0.16-0.2.json` (branch
`tools/javacard-farm`, `7dd7ca4`; at
`/storage/src/worktrees/amperstrand-ops-javacard-farm/reports/javacard-farm/slots/`),
sha256 `926a89cb1b9de766fcdfe6c4f97add497a5fd03799222c9ba418dfccfe3cf58c`, to
`/usr/share/javacard-slots/`, with a test pinning that digest. The docs say
where it is from; the JSON says nothing (it is copied as it is).

### What the consumer needs, and RIPEMD-160 in Debian 13 (measured here)

The consumer: `/storage/src/worktrees/specte-rs-javacard-cap` — read
`.github/workflows/javacard-lane.yml`, `rust/board/tools/jcslot/jcslot.py`
(`lent_from`: `pcsc_socket` from the status, the manifest at
`/usr/share/javacard-slots/<slot>.json` hashed against `manifest_sha256`),
`JOB-VM.md`. Its preflight as `runner`: `cargo`/`rustc` 1.100.1 (inherited from
specte-rs.sh), `cc`, `pkg-config`, `libpcsclite-dev` (the pcsclite feature and
specte-rs's list), `python3` + `cryptography` (javacard's list), RIPEMD-160.

RIPEMD-160: NO change is needed, and the docs should say so with the
measurement. Debian 13's `libssl3t64` 3.5.10 serves RIPEMD-160 from the
DEFAULT provider: with the stock `/etc/ssl/openssl.cnf` (`[provider_sect]
default = default_sect`, `[default_sect] # activate = 1` — the legacy provider
is not activated, and is not even installed: it is the separate package
`openssl-provider-legacy`), `openssl list -digest-algorithms` lists
`{ 1.3.36.3.2.1, RIPEMD, RIPEMD-160, RIPEMD160, RMD160 } @ default`, and a C
program linked to that libcrypto got `EVP_MD_fetch("ripemd160"): ok` with no
legacy provider loaded. CPython 3.13 takes every digest by `EVP_MD_fetch`
(`Modules/_hashopenssl.c`, 3.13 branch, `PY_EVP_MD_fetch`; no fallback to the
static `EVP_get_digestbyname`), so `hashlib.new("ripemd160")` works there.
Ubuntu 24.04 (3.0.13, Python 3.12) is the same. The "legacy provider" worry
dates from OpenSSL 3.0.0, where RIPEMD-160 was legacy-only. Reproduce:
download `libssl3t64_3.5.10-1~deb13u1_amd64.deb`, `openssl_3.5.10-1~deb13u1_amd64.deb`
from `https://deb.debian.org/debian/pool/main/o/openssl/`, `dpkg-deb -x`, run
the extracted `openssl list -digest-algorithms` with `LD_LIBRARY_PATH` set to
the extracted library directory. Still put the preflight's own line in the hook
as a build-time gate: `run_step 'hashlib: ripemd160' as_runner python3 -c
'import hashlib; hashlib.new("ripemd160")'`, and `import cryptography`,
`pkg-config --modversion libpcsclite`.

## What remains unverified until a VM boots on the HP

Everything of the slot: the image builds (the i386 loader, `libc6:i386`,
GlobalPlatformPro, the package imports, `systemd-analyze verify` on the unit);
the service's order against cloud-final; `ci-jobvm-licensed` mounting the real
disc by label as root; `unshare -n -m`, `systemd-socket-activate` and pcscd
2.0.3 in the cloud kernel; the simulator starting as root inside the namespace
from the kit taken off the disc; GlobalPlatformPro's `--reader` by the lane's
name; `--install` by the lifecycle's form answering 9000; the socket owned by
`runner`; what a javacard job writes (no row in `tools/ci-jobvm-need.tsv`).

## Observed, not changed

Two pre-existing `--self-test` assertions pipe `body_of` (a sed) into `grep -q`
under `set -o pipefail`: when `grep -q` stops at the first match before sed has
finished writing, sed dies of SIGPIPE and the match reads as a failure
(`for fn in cmd_shell cmd_image_build; ! body_of | grep -qE 'ram_mount|...'`
is one; the `CALLS` loop is the other). It passed here every time; it is a
race. The new assertions read into a variable and use `grep -c`.
