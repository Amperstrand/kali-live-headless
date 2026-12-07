# CI in throwaway VMs — one VM per job (`tools/ci-jobvm.sh`)

Status: **prototype, proven on one host (2026-12-05).** Every job so far ran
in a VM that existed only for that job, with no way to reach the VM host or
the site network, and left the internet only through the hub. Not yet part of
the stick image; the stick path is designed but not run (section 8).

## 1. The model

GitHub's own runners are ephemeral: every job gets a machine that did not
exist before and does not exist afterwards. This tool does the same with QEMU
on a host you control.

```
GitHub job  ──(waits for ci-jobvm AND the session label)──►  job VM (QEMU/KVM)
                                                           │ boots a copy-on-write layer of a golden image
    factory (started BY HAND) ── mints a one-time  ────────┤ registers as [self-hosted, Linux, X64, ci-jobvm, <session label>]
                               runner configuration        │ runs exactly ONE job, powers off
                                                           └─ the layer is deleted
```

The **session label** (`ci-` and 8 hex digits) belongs to one factory run.
The factory prints it before the first VM boots and registers every VM of
the run with it; a dispatch that names it is the only thing that reaches
these VMs (sections 3 and 7).

What a job cannot do, by construction:

| Property | How | Evidence |
|---|---|---|
| reach the host, the site LAN, or the internet directly | QEMU user networking, `restrict=on` | from the VM: a direct connection to GitHub, to the host, to the LAN gateway all fail (`rc=6`, `rc=7`), by name and by address |
| reach anything not on the allowlist | the only way out is `tools/ci-jobvm-egress.py` (QEMU `guestfwd`): HTTP CONNECT / absolute-URI proxy, host-name allowlist, every decision logged | `https://example.com` through the proxy: refused (403 over http, failed tunnel over https); `metadata.ftp-master.debian.org`: refused 44 times inside a build |
| become root in the VM | the runner user is in no privileged group | `image verify`: `runner groups runner`, `sudo group 0` |
| leave anything behind for the next job | layer and seed live in tmpfs and are deleted at exit; the one-time registration deregisters itself | after every job: 0 layers, 0 VMs, GitHub lists 0 runners |
| fill the host's memory with what it writes | the layers, the seed and the logs of a run live on a tmpfs of the run's own, `size=`-limited (`--ram-limit-gb`; default: the smaller of 12 and a third of the memory available, never below 2), unmounted on every exit path; nothing falls back to an unbounded place | dry run (2026-12-06): the guest fills its disk on purpose — 1792 MiB written and synced, then `Input/output error`; the host saw 2048 MiB of its 2048 MiB at the most |
| carry the runner's own logs off the VM unchecked | a job VM's `_diag` leaves as **data**, through a second serial port, into a file the factory owns — after the one-time configuration is gone; kept only if it is gzip and tar, every entry under `_diag/`, at most 64 MB, without the configuration; never extracted | `--self-test`: the guest's own lines, rehearsed, send one archive the check takes and none over 64 MB; thirteen hand-made archives refused, each with its reason |
| use IPv6 | `ipv6=off` on the NIC | `ipv6 global addresses: 0` |
| get a name on the allowlist to mean an address on the site network | the proxy resolves first, keeps public addresses only, and connects to an address it checked | `localhost` / `127.0.0.1` deliberately allowlisted: refused, "resolves to no public address" |
| leave the VM host by any way but the hub | the proxy, the VM and the factory's own GitHub calls run in a network namespace whose only route is a WireGuard tunnel to the hub; the tool refuses to start unless, from inside, the internet reports the hub's address | from the namespace: the internet reports the hub; the site LAN, the hub itself, and every other tunnel on it are unreachable; with a wrong expected address the tool refuses to run |
| run as root on the VM host | the proxy and QEMU run as the system user `ci-jobvm` (group `kvm`, nothing else); the golden image is read-only to it | `ps`: the VM runs as `ci-jobvm` |

What it does **not** protect against: a bug in QEMU/KVM on the host (the
usual VM-escape caveat), and whatever the allowlist permits. Keep the host
worth compromising off the VM host, or accept the risk knowingly. The
factory's registration token is whatever `gh` is logged in as.

## 2. Pieces

| File | Role |
|---|---|
| `tools/ci-jobvm.sh` | the factory: `image base`, `image build`, `image verify`, `image info`, `image script`, `dry-run`, `run`, `status`, `clean`, `net-*`, `fuzz`, `--self-test`; `shell`: local mode, section 3 |
| `tools/ci-jobvm-egress.py` | the egress proxy (Python 3, standard library only) |
| `tools/ci-jobvm-allow.list` | the default allowlist: GitHub's documented hosts, Debian, Rust |
| `tools/ci-jobvm-profiles/<project>.sh` | what a project's job VM needs: feature flags and the dependencies it adds. `core.sh` is the shared core; every other is a layer on it |
| `tools/ci-jobvm-check-toolchain.sh` | baked into every image as `/usr/local/bin/ci-jobvm-check-toolchain`: the first step of a lane workflow after checkout — is the toolchain rustup picks for this repository the one the image was built with? |

### The images: a core, and one layer per project

A **profile** is what a project declares about its job VM — nothing more:

```sh
PROFILE_NAME=tollgate-s3-rs
PROFILE_LAYER=project
PROFILE_FEATURES="rust pcsclite cargo-tools"      # feature flags
 PROFILE_CARGO_INSTALL="cargo-deny@0.22.3 cargo-audit@0.23.0"    # a dependency the project adds, at an exact version
 ```

 Features are defined once, in the tool (`rust`, `cargo-tools`, `pcsclite`,
 `crates-cache`); an unknown name is refused. A cargo tool is `name@X.Y.Z` —
 the crate, and the exact version built into the image — and nothing else: a
 bare name, `@latest` or `@1.2` is refused when the profile is loaded. The
 build runs `cargo install --locked --version X.Y.Z name`, and `image verify`
 holds the image to that version, exactly. Versions are declared only
 where a project differs from the fleet: an empty `PROFILE_RUST_TOOLCHAIN`
 means the core's; an exact version means this project's own, installed in
its layer beside the core's and made the default — so a job needs no
network for it. `PROFILE_RUST_EXTRA_TOOLCHAINS` adds more;
`PROFILE_RUST_COMPONENTS` and `_TARGETS` add to the core's.

`PROFILE_RUST_TOOLCHAIN=repo` (a project layer only) means the version in the
repository's own `rust-toolchain.toml`, so the pin exists in one place. At
`image build` and `image script` the host — where `gh` is logged in — reads
the file at `PROFILE_PROJECT_REF` (`gh api
"repos/OWNER/NAME/contents/rust-toolchain.toml?ref=REF"`, base64-decoded) and
takes `channel` under `[toolchain]`; only the version string travels into the
build VM. An exact version only (`MAJOR.MINOR.PATCH`): `stable`, `nightly`,
`beta`, a range, a missing or a malformed file is refused, saying what was
found. The manifest records `rust_toolchain_source=repo` and the file's git
blob sha (`rust_toolchain_file_sha`), so a build says exactly which pin it
was built for. Empty still means the core's.

The **core image** (`tools/ci-jobvm-profiles/core.sh`) is built once from
the Debian 13 cloud image, **SHA-512 pinned in the script**: the system,
`actions/runner` (verified against the digest GitHub publishes for the
release asset), and the fleet's toolchain. A **project image** is a layer
on it holding only what differs — a version of its own, extra packages,
cargo tools, a crates cache — so a project costs a few hundred megabytes
and a few minutes instead of a full image. The layer records which core
it was built on (by content) and refuses to run on any other: a rebuilt
core cannot sit, changed, under a stale layer.

Builds run in a build VM with the same restricted network as a job VM.
`tools/ci-jobvm.sh image script --profile FILE` prints the script the
guest runs — for reading and for `sh -n`. `--self-test` parses every
shipped profile's script under dash, and checks that a project layer
holds only its difference from the core and runs only on the core it was
built on. A manifest next to each image records every input, the
image's own SHA-256, and what the image contains — as the build VM itself
reported it:

| field | what it says |
|---|---|
| `packages_file`, `packages_sha256` | the installed set as the build VM printed it before its cleanup: every installed package `name=version`, sorted; the file lies beside the image as `golden-<profile>.packages` |
| `cargo_tools` | each cargo tool as `name@X.Y.Z` — the version `image verify` holds the image to |
| `project_cache_commit` | the commit the crates-cache clone resolved to (a branch name moves; a commit does not); empty when there is no cache or it was not filled |

The build VM prints its package list on the serial console (gzipped and
base64, lines of at most 200 characters, preceded by the list's sha256 and
line count). The host reads it back from the build log and refuses a list
that is empty, truncated, or does not hash and count to what the VM said it
sent — such a build yields no image and no manifest. The manifest is written
whole or not at all: every value is read first, and the file appears by one
rename, so `run` never finds half of one.

Every build ends with `image verify`: the captured image is booted the way
a job boots it (layer on the run's bounded tmpfs, no network at all) and checked against
its own manifest — the runner's listener starts; the toolchain,
components, targets and tools are there, each cargo tool at exactly the
version the manifest names; the runner user has no sudo.
That check is the gate, and it has earned it: the first core built this
way was refused for lacking the components and target it claimed (a
quoting slip that installed a bare toolchain).

Every image also records the toolchain it was built with in
`/etc/ci-jobvm/toolchain` (the core: the core's; a project layer: its
effective one). `image verify` checks that the file equals the manifest's
`rust_toolchain`, and that the image's own `ci-jobvm-check-toolchain` passes
where nothing is pinned and refuses under a pin no image can have — in the
verification VM, which has no network at all.

**In the job: `ci-jobvm-check-toolchain`, the first step of every lane
workflow, right after `actions/checkout`.** A repository's own
`rust-toolchain.toml` outranks the image's default toolchain — rustup resolves
it first — and a job VM can reach rustup's download hosts. So a pull request
that adds or changes that file would run a toolchain `image verify` never
saw. The script compares the toolchain rustup would use in the current
directory (`rustup show active-toolchain`) with `/etc/ci-jobvm/toolchain`:
equal → exit 0; different → exit 1 and one clear line, `this repository pins
X; the image was built for Y — rebuild the image before trusting this job`.

```yaml
- uses: actions/checkout@<full commit sha>  # v4
- run: ci-jobvm-check-toolchain
```

It downloads nothing and needs no network — by construction, not by rustup's
defaults: it runs rustup with `RUSTUP_AUTO_INSTALL=0` and `RUSTUP_DIST_SERVER`
pointed at a closed port of the VM's own loopback. Without the first,
`rustup show active-toolchain` *installs* a toolchain the repository names and
the image lacks (measured with rustup 1.29.3: it, `rustup toolchain list`
and `rustc -vV` all printed "syncing channel updates").

The Rust download hosts (`rustup.rs`, `static.rust-lang.org`, `crates.io`)
stay on the allowlist on purpose: some jobs install a nightly themselves —
`cdk-walletd`'s mipsel leg builds `std` from source with one. The check is a
step a workflow calls, not a wall: a workflow that omits it has no guard.

The listener check *inside the build VM* is informational, and only the
core's build script makes it — so the note is a core build's; a project
layer's build has no such line to be noted for. It aborted in the
five builds made with the old script; with the current one it
answers — and the old form also answers on every fresh boot since. So the
cause was never the command, but something about those build VMs; it has
not been identified.

### The one-time registration

`POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig` returns an
`encoded_jit_config`; the VM runs `./run.sh --jitconfig <value>`, which
registers, serves one job, deregisters and exits. The value is good for one
registration and is never written outside tmpfs or passed as a process
argument (it travels on stdin into the seed ISO).

The same request names the runner's labels, and that is where the session
label is set: every VM of a run registers as
`[self-hosted, Linux, X64, ci-jobvm, <session label>]` (extra `--label`s
after them). `jit_request_body` in the script is the one place this set is
written — it refuses to build a body without a well-formed session label,
so there is no run without one — and `--self-test` parses its JSON and
checks `mint_jit` hands exactly that body to `gh`.

The call needs a token with administration rights on **that one repository**.
On the prototype host the factory uses the operator's own `gh` login — or,
better, `CI_JOBVM_GH_TOKEN` (or `CI_JOBVM_GH_TOKEN_FILE`): a fine-grained
token limited to the one repository (Administration: write). The credential
stays with the factory: it lives in a shell variable and is handed to each
`gh` call (`mint_jit`, `deregister`, the end-of-life check, `status`, `clean`)
in that call's environment — never put into the shell's, so no other process
has it; the proxy, QEMU and every `nc` QEMU spawns are started with `env -i`
before `setpriv` and see an explicit environment only. A token that GitHub
refuses is fatal, never a fall back to the broader login. A job VM only ever
gets its one-time configuration.
For the stick: the same kind of token, entered at boot (section 8).

## 3. Runbook (prototype, QEMU directly on a host)

Needs root (KVM, netns, tmpfs), `qemu-system-x86_64`, `qemu-img`,
`genisoimage`, `nc`, `socat`, `setpriv`, `python3`, `wireguard-tools`,
`curl`, `gh` logged in as a repository admin. Disk: ~2 GB for base +
golden; RAM: the VM's memory plus a little.

```sh
tools/ci-jobvm.sh install                                  # once: VM user, proxy, allowlist, store
tools/ci-jobvm.sh net-up                                   # per boot, BY HAND: the CI tunnel
tools/ci-jobvm.sh net-status                               # handshake + the address the internet sees
tools/ci-jobvm.sh --self-test                              # no root, no VM
tools/ci-jobvm.sh fuzz                                     # the proxy, randomised: no root, no VM
tools/ci-jobvm.sh image base                               # once: download + verify the base
tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/core.sh        # once: the core
tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/micronuts.sh    # per project: a layer on it
tools/ci-jobvm.sh image script --profile tools/ci-jobvm-profiles/micronuts.sh   # what its build VM runs
tools/ci-jobvm.sh image verify                              # boot the captured image and check it
tools/ci-jobvm.sh dry-run                                   # probe a job VM's isolation, no GitHub; rehearse the package export
tools/ci-jobvm.sh run --repo Amperstrand/micronuts --jobs 1  # BY HAND: starts a session, prints its label
tools/ci-jobvm.sh shell --profile tools/ci-jobvm-profiles/tollgate-s3-rs.sh -- cargo test   # BY HAND: local mode, no GitHub (below)
tools/ci-jobvm.sh status --repo Amperstrand/micronuts
tools/ci-jobvm.sh clean --repo Amperstrand/micronuts        # after a crash
tools/ci-jobvm.sh net-down                                 # when no VM and no factory is running
```

### A job on the lane: two steps, both by hand

```sh
# 1. Start the factory. Before the first VM boots it prints the session label
#    of this run (made here, or the one given with --session-label ci-…):
tools/ci-jobvm.sh run --repo Amperstrand/micronuts --jobs 1
# ci-jobvm: session label: ci-3f9a1c0e — dispatch the lane workflow with input lane=ci-3f9a1c0e

# 2. Dispatch the lane workflow from a ref that has the dispatch-only lane
#    workflow (section 7), naming that label:
gh workflow run vm-lane.yml --repo Amperstrand/micronuts --ref REF -f lane=ci-3f9a1c0e
```

The label is not a secret — it is only of use to someone who can dispatch
the workflow — but it is never written anywhere but the terminal, the
factory log and the registration itself. A dispatch with another label does
not match these VMs: its jobs wait. Every VM of the run carries the same
label; when the factory is stopped the label names no runner. There is no
option to run without one, and a malformed `--session-label` is refused
before anything else happens.

The factory stops by itself: `--max-lifetime S` (default 14400 = 4
hours) is a whole number of seconds, at least 60 — anything else is refused
before anything else happens. Once it has elapsed no new VM is started and
no one-time configuration is minted; an idle VM is removed at once, a VM
that is running a job may finish it; then the factory tears down,
deregisters and exits 0, saying why — the same teardown a SIGTERM starts.
Without it a run nobody dispatches to would replace its idle VM — and mint
a configuration — for as long as the terminal stays open.

How much a job may write: `--ram-limit-gb N` (`run`, `dry-run`, `image
verify`) is a whole number of GiB, at least 1, the size of the tmpfs a run
mounts for itself at `/run/ci-jobvm/<run>` — the VM user's, mode 700 — and
unmounts when it ends, on every exit path; if the mount cannot be made the
run refuses to start, it never falls back to `/dev/shm`. Default: the
smaller of 12 and a third of the memory available when the run starts,
never below 2 (on a host with 7 GiB available: 2); a limit over half of
what is available is said to be. The first lines of a run say where the
layers live and the limit. A job that writes past the limit gets an I/O
error from its disk — *not* `no space left on device`: its own filesystem
still has room, its writeback meets the full mount (measured 2026-12-06:
`dd` reports `Input/output error`, ext4 logs `failed to convert unwritten
extents … error -5` and stays mounted read-write). QEMU is told
`werror=report` for these VMs — its default would *pause* the VM until the
watchdog. The mount lives in the run's own mount namespace (the one `ip
netns exec` gives it), so `mount | grep ci-jobvm` shows nothing while a
factory runs: `status` reads every process's mount table and lists each
mount with its limit and the run that made it; after the run it is gone.
`clean` takes away the mount of a run that is gone (what still holds it is
that run's own — its proxy, a VM — and is killed) and leaves a running
run's alone. `shell` and `image build` keep their layer on disk and take no
limit.

The dry run's fill probe writes its disk in synced steps of 256 MiB, up to
the limit and no further than 2 GiB: with a limit it reaches the write must
fail under the limit (only what was written *and synced* counts — the step
that fails does not), with a larger limit it must get to 2 GiB without
failing; the host's own reading of the mount may never be over the limit
and must show what the guest synced. The verdict fails on any of these.

`dry-run` also rehearses what an image build does with the package list:
the guest prints it on the serial console, the host reads it back whole,
and the verdict fails if it does not. Every dry run so proves the path an
image build depends on, without a build.

`dry-run`, `run` and `image build` re-execute themselves inside the
namespace and refuse to start without it — and refuse again unless, from
inside, the internet reports the hub's address (pinned on the machine by
`tools/ci-jobvm.sh net-pin` into `/etc/ci-jobvm/exit-ip`, or given as
`CI_JOBVM_EXIT_IP`; deliberately not in this repository). No tunnel, no
fallback: a job simply does not run.

A project that needs more hosts than the default allowlist gets them for one
factory run only: `CI_JOBVM_ALLOWLIST=<file>`, a copy of the default list
with the additions. The factory refuses a list that drops a default entry
(an override may add, never remove), logs what was added, and uses the list
for that run only.

### A failed job: the runner's own logs

A job VM's runner writes `_diag` logs under `/opt/actions-runner`. They do
not die with the VM: after the runner has exited and the one-time
configuration is gone, the guest tars `_diag`, writes it to a second serial
port, and powers off. On the host it lands in

    $CI_JOBVM_STORE/logs/<vm id>-diag.tgz     # /var/lib/ci-jobvm/store/logs by default

and the factory's end-of-job line says what became of it (`runner logs kept`
or `runner logs not kept — <why>`); `status` counts the kept against the
unchecked (`tools/ci-jobvm.sh status --repo OWNER/REPO`).

What is kept is checked first, and stays untrusted data:

- gzip and tar, whole (stream, end blocks, every member), every entry under
  `_diag/` and a plain file or a directory. The tool never extracts one:
  `tar -tzf FILE` lists it before you extract it anywhere.
- at most 64 MB on disk and 128 MB inflated. A `_diag` over 64 MB is **not
  sent** (the console says its size). Nothing prunes old archives.
- not one byte of the one-time configuration the VM ran with: refused when
  it holds the registration value, or a credential decoded from it. A log
  that echoes it re-encoded or split across lines is not recognised — read
  an archive before pasting it into a ticket.

A kept archive is `root:root`, mode 600. An unchecked one (`status`) is a VM
still writing, or a factory that died before it judged the file: treat it
with the same care, then delete it.

### Local mode: the project's image on this machine, with your checkout

`shell` boots the image a job of that profile boots — no GitHub, no runner —
for you, by hand, on a machine the tunnel is up on:

```sh
tools/ci-jobvm.sh shell --profile tools/ci-jobvm-profiles/tollgate-s3-rs.sh -- cargo test
tools/ci-jobvm.sh shell --profile tools/ci-jobvm-profiles/tollgate-s3-rs.sh --dir ../tollgate-s3-rs     # a shell
```

**What it is.** The VM runs as the unprivileged VM user, in the CI namespace,
behind the job's egress proxy and allowlist, as a job VM does — and it
refuses without the tunnel like every other command that boots one. The
image is `golden-<profile>.qcow2`; when there is none, the tool says so and
names the `image build` to run first. One local-mode VM runs at a time.

**What goes in.** A copy of the files git knows in `--dir` (the current
directory by default): tracked and untracked-but-not-ignored, as they are on
disk now (`git ls-files -co --exclude-standard -z`). A modified file travels
modified. Ignored build output (`target/`), an ignored file, and a tracked
file removed from the work tree but not from the index do not travel; a
submodule or a nested repository is an empty directory. The directory has to
be a git repository. The copy is a tarball on the cloud-init seed disc,
unpacked into `/home/runner/work`, owned by `runner`: at most 2 GiB, which an
ISO 9660 image carries whole.

**What does not go in: `.git`.** No git command works in the VM (`git
status` says "not a git repository"), and a build script that asks git finds
nothing. I followed the file list as it was given and did not decide
otherwise; it is the first thing to revisit if a build needs the history or
a version from it.

**One way.** Nothing is shared and nothing comes back: what changes in the
VM is lost when it ends. The VM's layer is on disk under
`$CI_JOBVM_STORE/run/`, never the tmpfs, and goes with the VM; its console
is not kept in the store.

**A command.** With `-- COMMAND…` the command runs as `runner`, in
`/home/runner/work`, with `~/.cargo/bin` on the PATH, the six proxy
variables and `TERM=dumb`; its stdout and stderr go through a pipe, as a
job's step sees them (no colour). The tool prints the console from the
guest's first `CI_JOBVM:` line to `CI_JOBVM_SHELL: exit N` on stdout — two
lines of the system's own may come before `CI_JOBVM: command starts` — and
exits with N. Exit 125: the VM ended without reporting (it had not reached
its start-up script 120 s after boot, its maximum lifetime had elapsed, or
it was killed). The tool's own notes go to stderr. The tool's own codes are
1, 2 and 3 as well (a failed step, usage, a missing prerequisite): a
command's status is told by the exit line, not by the code alone.

**A shell.** Without `--`, and only on a real terminal: QEMU's serial
console is the terminal (`-serial mon:stdio`), and `runner` is logged in on
it, in `/home/runner/work`, with a command's PATH and proxy. Leaving the
shell powers the VM off, and the tool exits with the shell's status. Ctrl-A
x, QEMU's own escape, ends the VM at any time: exit 125, and the tool says
so. Ctrl-C is the guest's interrupt, not a way out. The host's `TERM` and
terminal size are passed in; a later resize of the terminal does not reach
the guest (`stty` inside it does).

**How long.** `--max-lifetime` seconds, the factory's option, with a default
of one hour here; a VM that has not reached its start-up script 120 s after
boot is ended. Measured on ai-legion (2026-12-06): `cargo test` on a crate
without dependencies in 11–20 s wall, the start-up script reached 5.6–7.4 s
after boot; the shell's prompt about 11 s after start.

**What it is for.** Your own tree, by hand: a test run in the image a job
would use, a look around in it. The copy takes no review with it. Nothing of
a job's isolation is given up.

## 4. The hub end

One WireGuard interface on the hub, separate in keys, port and subnet from
every tunnel that already existed there (`wg0` for the sticks, `wgfleet`,
`wg-mgmt`):

```
[Interface]   wgci   10.99.2.1/24   ListenPort 51823   enabled at boot
[Peer]        one per CI machine, AllowedIPs a single /32
```

What CI traffic may do there — and measured from inside a CI namespace:

| To | Result |
|---|---|
| the internet (`wgci` → `eth0`, masqueraded as the hub's address) | works |
| the hub itself, on any of its addresses (tunnel, sticks, fleet, management, public) | unreachable |
| networks behind other tunnels (`10.50.0.0/24`, `10.51.0.0/16`) and peers' addresses | unreachable |
| new connections into CI from elsewhere on the hub | dropped |

Two findings from bringing it up, both closed at the top of the hub's
forwarding chain and in its input chain: the hub's own SSH answered on its
other tunnel addresses (input chain allowed 22 from anywhere), and a network
behind the sticks' tunnel was reachable (that tunnel's `FORWARD -o wg0
ACCEPT` rule accepts regardless of where a packet came from). The rules live
in `wgci.conf` (`PostUp`/`PostDown`) so they survive a hub reboot. To remove
the tunnel from the hub: `systemctl disable --now wg-quick@wgci`, delete
`/etc/wireguard/wgci.conf`, remove the two `ufw` rules commented `wgci`.

`run` keeps one job VM waiting; a job that is already queued **and names the
run's session label** is picked up within seconds. With `--jobs N` it
repeats: after each job the VM is destroyed and a fresh one is started, all
with the run's session label. `--idle-timeout` (default 1800 s) removes a
VM that waited that long without a job — the run then goes on with a fresh
VM, with the same label, until its jobs are done or the factory is stopped.
One job at a time in the prototype.

Jobs address the lane with the session label of one run:

```yaml
runs-on: [self-hosted, Linux, X64, ci-jobvm, ${{ inputs.lane }}]
```

and nothing else changes in the job: `cargo`, `rustc`, `git`, `curl` work
through the proxy via the standard `https_proxy` variables the runner process
exports to the job.

## 5. Measurements (ai-legion, i9-10900KF, 2026-12-05)

| | |
|---|---|
| job VM boot to guest script | 5.6–9.0 s (4 vCPU / 4 GB from the golden image) |
| dry run: boot → probes → poweroff → layer deleted | 12 s |
| job `micronuts` firmware-build (273 crate compilations, release build 33 s, clippy) | 74 s job, 120 s VM wall |
| golden image | 1.26 GiB on disk, 24 GiB virtual; build 6 min |
| layer cost per job | tens of MB on the run's bounded tmpfs (at most `--ram-limit-gb`; a job that fills it: the limit) |
| runner online → job assigned | < 30 s when a job is already queued |
| job with all traffic through the hub (same firmware-build job) | 78 s; GitHub stored its log (535 lines); the hub's CI-tunnel counters moved ~6.7 MB |
| core image (system, runner, Rust 1.99.0 + rustfmt + clippy, the Cortex-M target) | 0.94 GiB, build 5 min, once |
| project layers on the core: `tollgate-s3-rs` / `micronuts` | 0.13 GiB (6 min: two cargo tools compiled) / 0.36 GiB (3 min, with a crates cache) — as standalone images they were 1.1 and 1.26 GiB |
| jobs on the three-level chain (job layer → project → core), image found by repository | as fast as on a standalone image: fmt 11 s, test 70 s, clippy 55 s, audit 33 s, deny 24 s |
| second project, `tollgate-s3-rs` (its first image, standalone: 1.1 GiB, build 10 min incl. `cargo-deny` + `cargo-audit`) | 5 jobs (fmt, clippy, test, deny, audit), one VM each, 11–69 s job time, 30–88 s VM lifetime; all five in ~5 min, one at a time, cold caches; afterwards 0 layers / 0 VMs / 0 runners |
| the session label (2026-12-06): `run --repo Amperstrand/tollgate-s3-rs --jobs 1 --idle-timeout 30`, nothing dispatched | the factory printed `session label: ci-5c5cad04 — dispatch the lane workflow with input lane=ci-5c5cad04` before the first VM; GitHub listed the run's job-VM runners `online` with exactly `[self-hosted, Linux, X64, ci-jobvm, ci-5c5cad04]`, every VM of the run alike; six VMs came and went at the 30 s idle timeout (wall 32 s each), no job ran; after `kill -TERM` of the factory: 0 VMs, 0 layers, 0 job-VM runners |
| third project, `cdk-walletd` (layer on the core: two musl targets, `musl-tools`, the aarch64 cross gcc and binutils, `gh`, `cargo-deny` compiled; 2026-12-06) | 0.24 GiB, build 4 min 21 s at 4 vCPU / 3072 MB; `image verify` PASS after the build and again by hand; no job of this project has run yet |

## 6. The egress allowlist

Deny by default. The default list, with GitHub's own grouping (Self-hosted
runners reference, "Accessible domains by function"):

| Needed for | Allowed |
|---|---|
| essential operations, action downloads, results receiver, runner updates, release assets, OIDC | `github.com`, `githubusercontent.com` (suffix match: the host and its subdomains) |
| job logs, summaries, artifacts, caches | `productionresultssa*.blob.core.windows.net` — see below |
| Debian packages | `deb.debian.org` |
| Rust: rustup, toolchains, crates | `rustup.rs`, `static.rust-lang.org`, `crates.io` |

GitHub documents `*.blob.core.windows.net` for logs and artifacts: every
storage account in Azure. The list names the one account family seen on the
wire instead. Two jobs uploaded to two different accounts (`…ssa10`,
`…ssa32`), so the family — not a single account — is the right size.

**A missing entry is visible, never silent.** The first real job succeeded
but its logs were never stored: the runner's upload to the results storage
was refused 40 times. The proxy log names every refused host; the self-test
pins the hosts a runner needs, so a removed line fails `--self-test`.

An independent review (2026-12-05) read the proxy and found three real
defects — all fixed, with tests that failed first: bytes read past a
request head were dropped (a client that sends data right after
`CONNECT`, or the start of a request body, stalled); `Proxy-*` headers
travelled on to the origin; a control character in a request line reached
the log. Its corpus of fourteen adversarial request lines — odd address
notations, `@` in authorities, a trailing dot, IPv4-mapped and NAT64
addresses — was already refused by the allowlist's label-boundary match,
and is now part of `--self-test`. One gap it exposed: the standard library
calls the NAT64 translation prefixes globally reachable; they are excluded
from candidates explicitly now.

**A request line is three fields, and nothing else** (2026-12-06). A host
written `evil.example\x00.github.com` passed the allowlist as a subdomain of
github.com while the resolver, reading a C string, saw only evil.example: a
host is now only a strict name or a strict address, refused by the parser
before anyone is asked. The same parser took NUL, VT, NBSP and a bare CR for
separators (`str.split()`) and served whatever they separated, and a request
line ended by a bare LF lost its first header — the `Host`. A request is now
exactly what RFC 9110 says: a method that is a token, a target, a version,
one space between them and no control character anywhere. Real clients send
that (the dry run's curl, through the stricter parser: VERDICT PASS); a
client that sends anything else is refused with a 400.

**`tools/ci-jobvm.sh fuzz`** is the proxy's randomised test: random requests,
in random fragments, through the real proxy with a stub origin and a stub
resolver, checked against eight invariants and a reference parser written
independently of the code under test — the parser serves only what the
reference serves; the head ends at the first blank line and loses nothing;
the handler never raises; the origin receives bytes only after an ALLOW, and
exactly what the reference says; ALLOW and the resolver are only for
destinations the allowlist accepts; the log carries no control character;
nothing is connected to but the stub (a tripwire on every socket call); a
well-formed allowlisted request is served. Seeded (`--seed`), so a failure
replays case for case. It is not part of `--self-test` (which stays short
and fixed): run `fuzz` after touching the parser or the handler. It found
the separator defect at case 11. It is checked like the code: eight
scratch copies of the proxy, one invariant broken in each, are each caught by
that invariant (and one thing it cannot catch: `printable()` made the
identity — since the strict parser no control character can reach a log
field, so that filter is defence in depth without a reachable input).

QEMU runs with a seccomp filter on its system calls, with memory merging
switched off and guest memory kept out of core dumps (2026-12-05; the
verification boot and the dry run pass under it).

Adding a host is a decision: every entry is a way for untrusted code to talk
out. Do it per project and per factory run — `CI_JOBVM_ALLOWLIST`, a copy of
this list with the additions (section 3) — not in the default list.

## 7. Trigger policy (owner decision, 2026-12-04; session label 2026-12-06)

CI on our hardware is never automatic. Three things are true at once:

- the factory is started **by hand** (`ci-jobvm.sh run`), and every run has
  a one-time **session label** it prints before the first VM boots;
- the lane workflow is **dispatch-only**: it triggers on `workflow_dispatch`
  alone, takes one required string input, `lane`, and every job is
  `runs-on: [self-hosted, Linux, X64, ci-jobvm, ${{ inputs.lane }}]` with
  `if: github.event_name == 'workflow_dispatch'`;
- a job reaches the VMs of a run only by naming that run's label (in the
  lane workflow: through its `lane` input). A dispatch that names another
  label never matches these VMs: its jobs wait — for up to 24 h, then fail.
  What a job that names *fewer* labels does is the known limit below.

The label is what makes "by hand" true at both ends: the person at the
terminal starts the factory and reads its label there, and only a dispatch
carrying that label can use the VMs. It is not a secret and it is not a
credential — anyone who can dispatch the workflow and learns the label can
send jobs to the same VMs, and a repository's collaborators always can.
What an untrusted job can do is bounded by the VM and the allowlist (section
1), not by the label.

**Known limit — a job that asks for fewer labels matches.** GitHub gives a
job to any runner that has every label the job names, so a job's labels are
a *subset* of a matching runner's. A bare `runs-on: self-hosted` therefore
matches every runner of the repository, the lane's VMs included, label or
no label; so does a job with the four lane labels and no session label (the
lane workflow's form before it became dispatch-only). The label narrows who
can *target* the lane; it cannot keep a job off it that asks for less.
Never start a factory for a repository whose workflows contain such a job:
check the `runs-on:` lines first.

For fork pull requests the `if:` in a workflow is convenience, not the
boundary (a fork's author edits the file): the boundary is the per-job VM and
the allowlist. To run a fork's code at all, gate it on a maintainer label in
a `pull_request_target`-style trusted workflow — not implemented.

## 8. The stick

Nothing here conflicts with the stick's VM model; the prototype simply runs
its pieces directly on a host instead of through the stick's tools.

| Piece | Prototype (QEMU direct) | On the stick |
|---|---|---|
| host | the installed system of a workstation | live boot, system in RAM (clean on every boot) |
| VM network | QEMU user networking, `restrict=on` | `virbr0` + `kali-live-kvm-firewall` (guest → LAN dropped, DNS/DHCP to host only, no IPv6) + egress through the WireGuard tunnel |
| egress allowlist | the proxy, wired with `guestfwd` | the same proxy on the host; the VM's only route out leads to it (or, simpler: the VM network is the stick's and the proxy is its gateway) |
| golden image | `$CI_JOBVM_STORE/golden-*.qcow2` on a disk | the VM store (`vm-store.conf`) or rebuilt by `ci-vm-bootstrap` |
| layers | tmpfs of the run's own, `size=`-limited (`--ram-limit-gb`) | tmpfs (`ram-store`) |
| registration token | the operator's `gh` login | a fine-grained token for the one repository, entered at boot, never persisted |
| the tunnel | `wgci` inside a namespace: created and brought up in the host's namespace (its UDP socket reaches the hub over the site uplink), then moved in; this host's key is `/etc/wireguard/wgci.key` | the same shape with a key derived per boot; the stick's own `wg0` stays what it is |
| VM lifecycle | QEMU command line | `virsh` (`vm-deploy`'s domain shape), one domain per job |

The same three properties carry over unchanged: one VM per job, one-time
registration, deny-by-default egress with a log.

## 9. Known gaps

- One job at a time; a warm pool (one idle VM plus one starting) is not
  implemented.
- The bound on what a job writes is per factory (2026-12-06): each `run` on
  a host mounts its own limited tmpfs, and nothing adds the limits of
  several runs up against the host's memory — the default takes a third of
  what is available *when the run starts*. One factory at a time per host
  stays the operator's rule — the tool itself does not refuse a second
  `run`. And a job that hits the limit gets an I/O error, not `ENOSPC`
  (its filesystem still has room): a scratch disk sized to the limit would
  give a job the ordinary "disk full"; not built.
- Without `CI_JOBVM_GH_TOKEN` the factory registers runners with whatever `gh`
  is logged in as — on the prototype that is the operator's own login, which
  is far more than a factory needs. The token is the right credential; it is
  not minted yet.
- The listener check inside the build VM aborted in the five builds made
  with the old script and answers with the current one; the cause was never
  identified (section 2). The verification boot gates an image.
- `PROFILE_RUST_TOOLCHAIN=repo` takes the version from the repository's own
  `rust-toolchain.toml` at build time, so the pin exists in one place — for a
  repository that pins an exact version at the ref the profile names. Still
  open: the profile names the *ref* (a branch moves, and a changed pin needs
  a rebuild — which `ci-jobvm-check-toolchain` then makes visible in the
  job); a repository that pins a moving channel (`nightly`) cannot have it
  baked and cannot use `repo`; and a project with no `rust-toolchain.toml`
  at its root names its version in the profile.
- One core image (0.94 GiB) plus 0.13–0.36 GiB per project on the host's disk.
- Fork pull requests are not wired up: the lane workflow is dispatch-only.
- A job that asks for fewer labels than the lane's VMs carry still matches
  them (section 7): a bare `runs-on: self-hosted` matches any runner of the
  repository. A dispatch's label is checked by GitHub's label match, which
  is by subset; there is no second check inside the VM.
- The tunnel is brought up by hand per boot (`net-up`), by decision; nothing
  re-establishes it automatically.
- No hardware passthrough (`hostusb`/`vfio`): a job cannot touch a board.
- The prototype host's own networking is untouched, which also means its
  egress is the site uplink — not a tunnel.
- The `runner` user's home (`~/.cargo/registry`) is the only cache; each job
  starts from the same golden image, so there is no per-PR cache.
- The runner is pinned to 2.338.2; GitHub stops assigning jobs to a runner
  version 63 days after a newer release. Rebuild the image (bump the profile).
- `config.sh --check` is not a check in runner 2.338.2 (it is the interactive
  setup); the tools do not call it.
- A repository's own `rust-toolchain.toml` outranks the image's default
  toolchain (review, 2026-12-05). Built 2026-12-06: the profile can take the
  version from the repository (`repo`), every image records its toolchain in
  `/etc/ci-jobvm/toolchain`, and `ci-jobvm-check-toolchain` makes a job
  refuse another one (section 2). Still open: the check is a step the
  workflow must call — nothing in the VM or the runner enforces it; it
  compares channel names, not the toolchain's content; and images built
  before 2026-12-06 have neither the record nor the script — on them it
  exits 1 ("does not record the toolchain"), so rebuild the core and its
  layers before a lane workflow gains that step.
- Built 2026-12-06: the manifest records what the image contains — the
  installed package list (`golden-<profile>.packages`, by sha256), each
  cargo tool by exact version, the commit the crates cache was filled from
  (section 2); `run` stops by itself after `--max-lifetime`. Still open:
  `image verify` does not compare the booted image's package set with the
  recorded list (the list is what the build VM printed before its cleanup,
  not a measurement of the captured image) and `image info` does not show
  it; what a cache holds follows from the repository's lock file, and
  `project_cache_commit` names the commit the cache was filled at, not the
  crates; and images built before 2026-12-06 have no
  package list and an unversioned `cargo_tools=` — `image verify` refuses
  those until they are rebuilt.
- A kept runner-log archive is read by nobody before it is kept (section 3,
  "A failed job"): the search for the one-time configuration is a byte search
  for the registration value and the credentials decoded from it — not for
  one re-encoded or split across lines; and nothing prunes old archives.
- Proxy log lines carry no VM identity (one proxy per factory run).
- The allowlist entry `productionresultssa*.blob.core.windows.net` names a
  namespace anyone may create a storage account in (review; not verified).
  Narrow it to the accounts actually seen, and extend it from the proxy's
  log when GitHub moves.
- The default display device stays in the guest: with `-nodefaults` or
  `-vga none` the cloud image does not come up (bisected 2026-12-05; cause
  not investigated).
- A VM that has to go is terminated, not asked: an idle guest that is asked
  through the monitor does not shut down within a minute (the request
  reaches QEMU; the guest stalls while its start-up script is still
  running). Measured 2026-12-05; the stall itself is not explained.
- The host has nested virtualisation enabled, so a guest can run VMs inside
  the VM. Other lanes may need it; the owner decides. Not changed.
- The factory's calls to GitHub run as root — it must be root for the
  namespace and QEMU setup.
- Local mode (section 3) does not carry `.git`: no git command works in the
  VM. It copies the files git knows, as told; whether a build that needs the
  history should get the repository is not decided.
- In local mode the host's cargo cache is not copied: crates are fetched
  through the proxy. `crates.io`, its index and its static host are on the
  default allowlist (measured 2026-12-06: a crate with one dependency
  fetched it and passed its test). The web front of crates.io answers 403 to
  curl's default user agent — the origin, not the proxy.
- Not verified in local mode: a checkout near the 2 GiB limit; file names
  outside ASCII; a command whose output is not text. The interactive shell
  was driven through a pseudo-terminal by a script, not typed into by hand.

## 10. Hardware through labgrid (design — not built, not verified on hardware)

Some projects need a board, and several of them need the same board. The
question is how a job VM gets one without the properties of sections 1
and 4 giving way.

**The rule: a job VM never learns that a coordinator exists.** It already
cannot reach one — its only route is the tunnel to the hub, and the
coordinator listens on the site network (`dry-run`: `deny-lan`). The only
way to get a device is to be lent one, and the lending happens outside
the VM.

```
job VM ── no route to the coordinator ────────────────┐
   │  exactly the lent device (USB passthrough / a serial socket)
   ▼                                                  │
QEMU (unprivileged) ◄── starts it with the device ── the factory
                                                       │  asks, per job
                                            the hardware broker (host side)
                                                       │  acquire / release, tagged
                                                       ▼
                                            the labgrid coordinator
```

**A job asks by label, never by call.** A hardware job names a place as an
extra runner label (`runs-on: [..., ci-jobvm, hw-stm32-ccid]`). The factory
creates a VM for such a job only once the broker holds a lease on that
place, and passes exactly that place's devices to the VM. The lease lasts
as long as the VM: nothing to forget, nothing a job can hold longer than
its own lifetime, and no API inside the VM to misuse. Queueing is where it
already is — the job waits in GitHub's queue.

**The broker** (part of the factory process, started by `run`, gone with
it — no daemon) keeps one FIFO per place and grants the next lease when:

- the place is free on the coordinator — held by nobody, human sessions
  included; a hold is a hold regardless of who holds it;
- no job VM of this factory holds it;
- a per-place pause since the last job lease has elapsed, so a person is
  never starved by a queue of jobs.

Acquisitions carry a tag naming the lease, so only the broker can release
what it took. On VM exit the lease is released at once; a factory that
dies releases in its exit path, and `clean` releases what a crash left
behind. (Acquisitions on this coordinator outlive the process that made
them: on 2026-12-05 `labgrid-client who` listed holds five days old. The
broker must therefore be tested for the crash case, not trusted.)

**How a place's devices reach the VM** depends on the place's resources:

| Resource | To the VM | Open |
|---|---|---|
| serial (`SerialPort`, `NetworkSerialPort`) | a socket QEMU offers as a serial device — no device node needed | — |
| USB (`USBDevice`) | QEMU USB passthrough of exactly the named devices | the unprivileged QEMU must be given access to those nodes, without disturbing the exporter's own udev rules — unverified |
| power (`NetworkPowerPort`) | not passed: stays with the broker | whether a job needs to switch power at all |

**A lent board is a hostile USB device.** Job code that can reflash a board
can make it re-enumerate as anything, and whichever kernel enumerates it is
then attacked by it — USB2Shell (CVE-2026-98232, disclosed 2026-12) gets
root from a crafted USB device on an unpatched Linux. So a board must never
hang off the VM host's own USB stack: not through `usb-host`, not exported
from it by USB/IP, not on a machine that holds credentials. Two shapes are
safe. A **separate device host** — a labgrid exporter on its own small
machine, which the job reaches only over the network: serial and power
through the broker, USB by USB/IP *from the device host into the VM*, so
that only the guest kernel and the device host ever see the device. Or a
**whole USB controller passed to the VM by VFIO** (needs IOMMU, and a
controller per concurrent job). The table above says what the VM receives;
it does not say the host may touch the device. After every lease, a health
check; a place that fails it is quarantined until a person looks (the LAVA
and Twister pattern).

**What has to be proven before this exists** (hardware, by hand): USB/IP
from a device host into the VM, or VFIO of a controller; coexistence with
labgrid's exporter; behaviour across a device reset.

**What can be built and tested first, with no hardware:** the broker's
logic against a stand-in for `labgrid-client` — FIFO order; a place held
by anyone is not granted; release on VM exit and on factory death; the
pause. The stand-in must model the real client's behaviour (`acquire`
refuses a held place; `who`'s output; tags), or it proves nothing.

Status (2026-12-05): designed after reading the live coordinator's state
through the client (13 places, 3 held by other sessions). No code, no
lease taken, nothing acquired.

