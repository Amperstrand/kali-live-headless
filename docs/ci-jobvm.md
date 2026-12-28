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
| fill the host's memory with what it writes | the layers, the seed and the logs of a run live on a tmpfs of the run's own, `size=`-limited (`--ram-limit-gb`; default: the smaller of 12 and a third of the memory available, never below 2 — and never below what the image's profile is known to need, `tools/ci-jobvm-need.tsv`), mounted `noswap` (read back from the kernel's mount table at every start), unmounted on every exit path; nothing falls back to an unbounded place | dry runs (2026-12-07): the guest fills its disk on purpose — with `--ram-limit-gb 2`: 1792 MiB written and synced, then `Input/output error`, the host saw 2048 MiB of its 2048 MiB at the most; at the default (3 GiB): 2048 MiB without a failure, the host saw 2061 MiB. `--self-test`: a mount made without `noswap` is taken away and refused; a mount whose table entry carries another mount's `noswap` does not count |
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
| `tools/ci-jobvm-profiles/hooks/<project>.sh` | a project's own build steps (`PROFILE_BUILD_HOOK`), kept out of the profiles' directory: a hook is not a profile, and is refused as one |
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

`PROFILE_BUILD_HOOK=<file>` (a project layer only) is the project's own
build steps beyond its features and packages: a file of `sh`, relative to
the tree, rendered whole into the build script after the features and before
the package list, with the build script's helpers to hand (`run_step`,
`as_runner`, `apt_install`). It is read as `sh` before anything is made, and
it belongs under `tools/ci-jobvm-profiles/hooks/`, never beside the
profiles: every profile is found by a glob over that directory, and a hook
loaded as one would run its steps — the guest's — on the host (seen
2026-12-27: the self-test's glob took one; nothing ran but its first,
undefined step; `load_profile` now refuses a file that does not begin with
`PROFILE_NAME` before any of its lines runs). **A hook writes no
credential**: an image is what every session boots, so what a hook installs
is public software only. What a session needs in the way of a login — gh's,
a model API's — is put in place by the hook's *handler*
(`/usr/local/bin/ci-jobvm-import`, left in the image by the hook), from
files the session imports after the VM has booted (section 3, local mode).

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
built on. A profile is a file whose first line that says anything is
`PROFILE_NAME=`; `load_profile` refuses any other file before one of its
lines runs (a file dropped among the profiles would otherwise be loaded,
and what it does would run on the host). A manifest next to each image
records every input, the image's own SHA-256, and what the image contains
— as the build VM itself reported it:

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

On a machine other than the first, two values are its own and are given in
the environment of every call: `CI_JOBVM_WG_ADDR` (its `/32` in the tunnel)
and `CI_JOBVM_WG_KEY` (its key) — section 4, "A second CI machine".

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

The mount is `noswap` (tmpfs takes it since Linux 6.4), and the run reads
that back from the kernel's own mount table (`/proc/self/mountinfo`: the
superblock's options, as every process sees them) before it uses the mount:
asked-for is not the same as made. A kernel that does not take the option
refuses the mount, and the run with it; one that takes it and does not render
it — the mount is taken away and the run refuses. The run never keeps a layer
mount whose pages could reach a swap device: on a host whose swap is full,
that is where a layer's writes would go to disk.

What a job writes is said, and the default is held against it (2026-12-07).
Every VM's layer is measured as the host sees it just before it is deleted —
`du -sm` of the VM's directory on the run's mount: the copy-on-write layer,
the seed ISO, the serial log — and the factory says one line per VM
(`layer of <VM> deleted: N MiB as the host saw it — …; job: <name>, <result>`)
and, once, at the end of the run, the most the mount held.
`tools/ci-jobvm-need.tsv` holds, per profile, the heaviest job measured that
way (its MiB, the job, the run id, the date). `run` finds the image's profile
through its manifest, reads the row, and takes that row as the run's need —
whatever `--jobs` says: the factory runs one job VM at a time and deletes
each layer before the next VM boots, so its mount never holds more than the
heaviest job's layer (2026-12-07: the most a five-job run held was 1846 MiB).
A warm pool that holds several layers at once would need their sum, and the
check would have to know of it. The limit nobody chose, below that need, refuses to
start — before anything is asked of GitHub, mounted, minted or registered —
and names the need, the limit and where it is from, the memory available and
the flag that lifts it. An explicit `--ram-limit-gb` below the need starts and
says so: the operator's choice; a job that writes past the limit dies of an
I/O error. A profile without a row is said to be unmeasured and starts as
before. The table is in the repository, not in the image, so an image built
before a row was added keeps working; a row that is not five tab-separated
fields as its header says refuses every factory, like a table nobody can
read. When a job writes more than its row, raise the row — never lower it on
the strength of one smaller run.

The factory's own GitHub calls — minting a configuration, deregistering, the
runner's end-of-life check — all go through one function: with the
registration credential in that call's environment and nothing else's, and
with a lane name of the factory's own for a host's `gh` budget guard
(`GH_GUARD_LANE=ci-jobvm-factory`; `CI_JOBVM_GUARD_LANE` names another).
Whoever started the factory keeps a budget of their own, and so does the
factory: on 2026-12-07 one died mid-run because its operator's polling had
used up the lane they shared. When the call that mints a configuration fails,
the run passes on what it printed and dies with its first line — a call that
was refused says so, in the refuser's words (section 9).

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
factory run — one local-mode session, or one image build — only:
`CI_JOBVM_ALLOWLIST=<file>`,
a copy of the default list with the additions. The factory refuses a list
that drops a default entry (an override may add, never remove), logs what
was added, and uses the list for that run only. (Found and fixed
2026-12-27: the proxy had always been handed the default list, whatever a
run had prepared; `--self-test` now runs the proxy's start behind stand-ins
and reads the list out of its arguments.)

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
# a development VM for specte-rs: its logins go in after the boot, every time (below)
tools/ci-jobvm.sh shell --profile tools/ci-jobvm-profiles/specte-rs.sh --import gh-hosts.yml=~/.config/gh/hosts.yml \
    --import opencode-auth.json=~/.local/share/opencode/auth.json -- bash -c 'git clone https://github.com/Amperstrand/specte-rs.git && cd specte-rs/rust && cargo test --locked -p specte-model'
```

**What it is.** The VM runs as the unprivileged VM user, in the CI namespace,
behind the job's egress proxy and allowlist, as a job VM does — the run's
list too: `CI_JOBVM_ALLOWLIST` is honoured here as in a factory run (until
2026-12-27 it was not: the proxy was always handed the default list) — and
it refuses without the tunnel like every other command that boots one. The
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
VM is lost when it ends. The VM's layer goes with the VM — on disk under
`$CI_JOBVM_STORE/run/` for a session without imports; in memory, on a
bounded tmpfs of the run's own, as a job VM's is, with `--layer-tmpfs` or
with an `--import` (both below); its console is not kept in the store.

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

**A credential: `--import NAME=FILE`** (repeatable). No image holds a login,
and no session puts one on the seed disc: what a session needs — gh's
`hosts.yml`, a model API's auth file, a config — is sent into the VM *after*
it has booted, each time it boots. `NAME` is a plain file name (letters,
digits, dot, underscore, plus, minus; not `.` or `..`), `FILE` a regular
file of at most 4 MiB that root can read; both are checked before anything
is made. The guest says on a second serial line that it reads a
virtio-serial port of its own; then, and only then, does the host write the
bytes to that port's socket — never an argument of a process, never a log
line, never the seed disc — and waits for the guest's word per file and one
at the end. The files arrive as `/home/runner/.ci-jobvm-import/NAME`,
`runner`'s and mode 600; the image's `/usr/local/bin/ci-jobvm-import`, if
it has one, acts on them (gh's login, opencode's, a config with the key
substituted in from the auth file) and removes the directory; an image
without one leaves them there for the command, and says so. A VM whose
imports cannot be sent is ended: its command never runs without them. An
import puts the VM's layer in memory by itself (next paragraph).

**The layer in memory: `--layer-tmpfs`.** With it — or with an `--import` —
the VM's layer is not on a disk but on a tmpfs of the run's own: bounded
(`--ram-limit-gb`, else the default: the smaller of 12 GiB and a third of
what is available, never below 2 GiB), noswap, and unmounted when the VM is
gone, on every exit path. What the VM writes never reaches a disk — which is
what a credential written in the VM asks for. A session without imports
keeps its layer on disk by default: a build's output is no secret, and the
memory is the host's to keep.

**What a by-hand session puts in** (the owner's ruling, 2026-12-27). A
session a person starts may import the operator's own logins whole — gh's
`hosts.yml`, opencode's auth file — every time it boots; nothing narrower
is asked of it. That reaches by-hand sessions only: an automated guest
(the continuation work's `agent-dev`) keeps to its own lines — no
repository-write credential by default, and never a fleet key. And know
what a token can do from inside: `github.com` is on every allowlist, and a
token with `gist` or `repo` scope can publish through it — whatever the
VM's agent can read, it can put there. Which token goes in stays the
session starter's choice, made knowing that.

**How long.** `--max-lifetime` seconds, the factory's option, with a default
of one hour here; a VM that has not reached its start-up script 120 s after
boot is ended. Measured on ai-legion (2026-12-06): `cargo test` on a crate
without dependencies in 11–20 s wall, the start-up script reached 5.6–7.4 s
after boot; the shell's prompt about 11 s after start. With imports and a
real task, 2026-12-27: section 5, "A development session with imports".

**What it is for.** Your own tree, by hand: a test run in the image a job
would use, a look around in it. The copy takes no review with it. Nothing of
a job's isolation is given up.

### A licensed input: the Oracle kit

Amperstrand's JavaCard virtual card farm runs Oracle's Java Card
Development Kit 26.1 simulator inside a job VM: a 32-bit x86 `jcsl` with a
bundled 32-bit OpenSSL 3.5.8, a 64-bit pcsc-lite IFD handler, and three
client jars (socketprovider, amservice, Configurator), served through a
private pcscd. The kit is proprietary, under the Oracle licence the owner
accepted per host (2026-12-27; `Amperstrand/amperstrand-ops`,
`reports/javacard-farm/kit.json`). It is never downloaded, committed or
baked by anything in this repository. What the repository builds around it
is `tools/ci-jobvm-profiles/javacard.sh`: the runtime the kit needs from the
allowlisted hosts — `libc6:i386` (the simulator's one i386 need; its
OpenSSL is its own), a headless OpenJDK 25, `pcscd`, `libpcsclite-dev` and
the Python pysatochip names — and, from GitHub, GlobalPlatformPro v25.10.20
at one digest. Its hook bakes in `/usr/local/bin/javacard-kit-check`: at
boot, `JAVACARD_KIT=DIR` names the kit and the check hashes its eleven
entries (the nine files and the two archives of `kit.json`) — every one
present and equal: `javacard kit: ok <path>`, exit 0; anything else: every
reason, exit 1; with `JAVACARD_KIT_REQUIRED=1` and no kit: exit 1. Nothing
of a kit that fails is to be used. `test/javacard-hook/` runs the check
against temporary directories, under dash and under bash.

**Why `--import` does not fit.** An import is one regular file of at most
4 MiB, sent after the boot into the runner's home, for a session's
credentials, and it is a `shell` option: a job VM gets none. The kit is a
directory: the simulator archive alone is 8,041,021 bytes (7.7 MiB), and
the kit as staged on ai-legion is 30 MiB with its archives. And nothing of
it belongs in an image, which every session of a profile boots.

**What is built: `--licensed NAME=PATH` on `run` and `shell`.** A licensed
input goes on the seed disc — the mechanism that already exists: NoCloud's
cidata disc is made by `make_seed` from the run's own bounded, noswap
mount, attached read-only, and carries the checkout the same way. `PATH` is
a readable file of at most 2 GiB, or a directory, packed as one
uncompressed tar stream `NAME.tar`; the inputs of a run are staged once on
the run's mount, hard-linked into each job directory, and onto the seed
disc; with one, the VM's layer is in memory as an import's is. Checked
before anything is made. Nothing of it reaches an image, the store, or a
log; what the disc carried is said when the run ends. A job VM gets a
licensed input only when a dispatch's factory was started with it — the
owner's word per run, never a default.

**What takes it off: `ci-jobvm-licensed` (in the javacard image).** Root at
boot (`javacard-slot.service`, which the javacard profile enables —
`tools/javacard-sim/README.md`) or a session by hand runs it: it finds the
disc by its `cidata` label, mounts it read-only, takes the entry to
`/run/ci-jobvm-licensed` (a tmpfs, root's alone), unmounts the disc, and
prints the path — `--to USER` hands the directory to a user. A kit that
fails `javacard-kit-check` is never started: the slot service runs the
check before anything of it is used, and says `ready: false` with the
reason when it refuses.

**It is the owner's decision.** The licence names the hosts it was accepted
for, and `kit.json`'s rule allows a kit "imported into a VM after boot or
attached read-only" — this is that. Whether an untrusted job VM may see
the kit at all, and on which host, stays the owner's: until it is answered,
a licensed input is a `shell`'s (a session a person started) or a factory
the owner started with it.

### The JavaCard slot: a first end-to-end run, by hand

`tools/javacard-first-run.sh KIT_DIR SPECTE_RS_DIR [EVIDENCE_DIR]` is the
one command of the first run — every gate it passes is said as it passes,
and anything not met is refused before a VM boots: root and KVM; the tunnel
up (`net-status`; `net-up` is the operator's, by hand); the factory
installed (`$CI_JOBVM_LIB`, `$CI_JOBVM_STORE` as the environment names them
— a shared host's own install is untouched when another is named); the kit
verified — `javacard-kit-check`, taken out of the javacard hook whole and
run against `KIT_DIR` on the host first, the image's own gate a second
time at the boot, the slot service's a third; the checkout a git
repository with the consumer (`rust/board/tools/jcslot/jcslot.py` of
Amperstrand/specte-rs, `lane/javacard-cap`); the image built only if
nothing is built (`golden-javacard.qcow2`; a host with no core is told how
to get one). Then one local-mode VM — the kit on its seed disc as
`--licensed jcdk=KIT_DIR`, the checkout carried in as local mode carries
one — and, inside it, as `runner`, the run the lane workflow runs: what the
image has, `satochip-tool` built from the tree, `jcslot.py check`, `status`,
`journey --record`, `evidence`, the result printed between two markers.
`EVIDENCE_DIR` (default `javacard-first-run-<UTC timestamp>`) keeps
`console.log` (everything the run said), `exit.code`, and `result.json`
(the consumer's result, taken out between the markers, checked to be JSON);
the script exits with the run's code.

The image installs pysatochip from PyPI by hash: a host whose default
allowlist does not name PyPI yet (kali-live-headless #111) gives the run a
list that does — `CI_JOBVM_ALLOWLIST` of a file that adds `pypi.org` and
`files.pythonhosted.org` to the default list, as any factory run's may.

What the run proves, and what it does not:
`rust/board/tools/jcslot/JOB-VM.md` of the consumer's tree — L1,
application, over the client's own pcsc path; nothing of L3 or L4, and
nothing of what a secure element is trusted for.

The slot the VM lends by default is the farm's `vjc-satochip-0.16-0.2`
(`amperstrand.javacard.slot/v1`), carried into the image byte for byte by
`PROFILE_INSTALL` from `tools/javacard-sim/slots/` — sha256
`926a89cb1b9de766fcdfe6c4f97add497a5fd03799222c9ba418dfccfe3cf58c`
(Amperstrand/amperstrand-ops `tools/javacard-farm` @ `7dd7ca4`), the
digest a test of `test/javacard-hook/` pins.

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

### A second CI machine

The hub holds one peer per CI machine, each with a single `/32`
(`10.99.2.2` is the first machine's). A second machine brings nothing of the
first: its own key, its own address, its own images. By hand, once each:

| Where | What |
|---|---|
| the machine | the runbook's needs above, and `wireguard-tools`; a checkout of this repository; `sudo tools/ci-jobvm.sh install` |
| the machine | its key: `sudo sh -c 'install -d -m 700 /etc/wireguard && wg genkey > /etc/wireguard/wgci.key && chmod 600 /etc/wireguard/wgci.key'`; the public key the hub needs: `sudo wg pubkey < /etc/wireguard/wgci.key` |
| the hub | that public key as the peer for the machine's own address — `wg set wgci peer <public key> allowed-ips 10.99.2.3/32` — and the same peer in `/etc/wireguard/wgci.conf`, or it is gone at the hub's next boot |
| the machine | `sudo CI_JOBVM_WG_ADDR=10.99.2.3 tools/ci-jobvm.sh net-pin` (once) and `… net-up` (per boot, by hand), then `net-status`: a handshake, one route, the hub's address |
| the machine | the credential the factory will use: it runs as root, and root has no `gh` login of its own — `run` refuses with `no registration credential` until `CI_JOBVM_GH_TOKEN` or `CI_JOBVM_GH_TOKEN_FILE` names one. The login of that machine's user, in a root-only file: `gh auth token` piped into `sudo -n sh -c 'umask 077; cat > /etc/ci-jobvm/gh-token'`, then `CI_JOBVM_GH_TOKEN_FILE=/etc/ci-jobvm/gh-token`; or a token minted for one repository. A token is never an argument: an argument is every user's to read in `ps` |
| the hub | no firewall change for a new peer: the rules are per interface (`wgci` out to `eth0` only, replies only, nothing into the hub itself) and masquerade the whole `10.99.2.0/24` |

Nothing of it sits in the tool's defaults: the address and the key's path are
read from the environment (`CI_JOBVM_WG_ADDR`, `CI_JOBVM_WG_KEY`), and
`net-up` refuses an address that is not an IPv4 address before it makes
anything. `--self-test` (as root) runs `net-up` through stand-ins for `ip`,
`wg` and `curl` and reads back what it would have done. Two machines are two
factories with one exit address, the hub's; the GitHub budget behind them is
still the account's one (a host's `gh` budget guard counts what runs on that
host — nothing counts it where no guard is installed). A lane's label still
names one session, so a job still lands only on the machine whose factory
started it. One factory per machine at a time, by hand.

## 5. Measurements (ai-legion, i9-10900KF, 2026-12-05)

| | |
|---|---|
| job VM boot to guest script | 5.6–9.0 s (4 vCPU / 4 GB from the golden image) |
| dry run: boot → probes → poweroff → layer deleted | 12 s |
| job `micronuts` firmware-build (273 crate compilations, release build 33 s, clippy) | 74 s job, 120 s VM wall |
| golden image | 1.26 GiB on disk, 24 GiB virtual; build 6 min |
| layer cost per job | from 15 MiB (`targets`) to 1750 MiB (a release build) on the run's bounded tmpfs — per job in the next table; a job that fills it: the limit |
| runner online → job assigned | < 30 s when a job is already queued |
| job with all traffic through the hub (same firmware-build job) | 78 s; GitHub stored its log (535 lines); the hub's CI-tunnel counters moved ~6.7 MB |
| core image (system, runner, Rust 1.99.0 + rustfmt + clippy, the Cortex-M target) | 0.94 GiB, build 5 min, once |
| project layers on the core: `tollgate-s3-rs` / `micronuts` | 0.13 GiB (6 min: two cargo tools compiled) / 0.36 GiB (3 min, with a crates cache) — as standalone images they were 1.1 and 1.26 GiB |
| jobs on the three-level chain (job layer → project → core), image found by repository | as fast as on a standalone image: fmt 11 s, test 70 s, clippy 55 s, audit 33 s, deny 24 s |
| second project, `tollgate-s3-rs` (its first image, standalone: 1.1 GiB, build 10 min incl. `cargo-deny` + `cargo-audit`) | 5 jobs (fmt, clippy, test, deny, audit), one VM each, 11–69 s job time, 30–88 s VM lifetime; all five in ~5 min, one at a time, cold caches; afterwards 0 layers / 0 VMs / 0 runners |
| the session label (2026-12-06): `run --repo Amperstrand/tollgate-s3-rs --jobs 1 --idle-timeout 30`, nothing dispatched | the factory printed `session label: ci-5c5cad04 — dispatch the lane workflow with input lane=ci-5c5cad04` before the first VM; GitHub listed the run's job-VM runners `online` with exactly `[self-hosted, Linux, X64, ci-jobvm, ci-5c5cad04]`, every VM of the run alike; six VMs came and went at the 30 s idle timeout (wall 32 s each), no job ran; after `kill -TERM` of the factory: 0 VMs, 0 layers, 0 job-VM runners |
| third project, `cdk-walletd` (layer on the core: two musl targets, `musl-tools`, the aarch64 cross gcc and binutils, `gh`, `cargo-deny` compiled; 2026-12-06) | 0.24 GiB, build 4 min 21 s at 4 vCPU / 3072 MB; `image verify` PASS after the build and again by hand |

### What a job writes (ai-legion, 2026-12-07)

Two factories by hand, one per repository, `--jobs 5`, an explicit limit,
nothing dispatched but the lane workflow once per factory; every job ran on
its own VM, one at a time, 4 vCPU / 4 GB for `cdk-walletd` and 2 vCPU / 2 GB
for `tollgate-s3-rs`. Layer MiB is `du -sm` of the VM's directory on the
run's layer mount as the host saw it just before it was deleted (the
copy-on-write layer is all but 1–2 MiB of it); VM wall is boot to layer
deleted. The factory logs are `factory-u17-*.log` in the host's
`$CI_JOBVM_STORE/logs/`, not in the repository.

| repository | job | layer MiB | VM wall | limit | GitHub run id | date | result |
|---|---|---|---|---|---|---|---|
| `cdk-walletd` | `build (mipsel-unknown-linux-musl, …)` | 1750 | 277 s | 6 GiB | 47834310873 | 2026-12-07 | job failure at `upload-artifact` (the account's artifact storage quota) after `Finished release … in 3m 09s` — not the limit |
| `cdk-walletd` | `build (x86_64-unknown-linux-musl, …)` | 1001 | 209 s | 6 GiB | 47834310873 | 2026-12-07 | same: failed at `upload-artifact`, not the limit |
| `cdk-walletd` | `build (aarch64-unknown-linux-musl, …)` | 989 | 213 s | 6 GiB | 47834310873 | 2026-12-07 | same: failed at `upload-artifact`, not the limit |
| `cdk-walletd` | `deny` | 404 | 60 s | 6 GiB | 47834310873 | 2026-12-07 | job failure: `cargo deny check` on RUSTSEC-2026-0649/0650 — the dependencies, not the limit |
| `cdk-walletd` | `targets` | 15 | 34 s | 6 GiB | 47834310873 | 2026-12-07 | success |
| `tollgate-s3-rs` | `test (VM)` | 1409 | 247 s | 4 GiB | 47831509057 | 2026-12-07 | success |
| `tollgate-s3-rs` | `clippy (VM)` | 634 | 115 s | 4 GiB | 47831509057 | 2026-12-07 | success |
| `tollgate-s3-rs` | `deny (VM)` | 411 | 52 s | 4 GiB | 47831509057 | 2026-12-07 | job failure: `cargo deny check` on RUSTSEC advisories — the dependencies, not the limit |
| `tollgate-s3-rs` | `audit (VM)` | 101 | 48 s | 4 GiB | 47831509057 | 2026-12-07 | job failure: `cargo audit` on RUSTSEC advisories — the dependencies, not the limit |
| `tollgate-s3-rs` | `fmt (VM)` | 21 | 42 s | 4 GiB | 47831509057 | 2026-12-07 | success |

The most the mounts held, by the host's own reading at the end of each run:
1846 MiB of the 6144 MiB limit (`cdk-walletd`), 1409 MiB of 4096 MiB
(`tollgate-s3-rs`). No job came near a limit, and no write failed for want of
room: the job failures above are the repositories' own (advisories, the
artifact quota), each read from the job's log. Both factories stopped by
themselves after their fifth job: 0 VMs, 0 layers, 0 job-VM runners, no mount.

A first `cdk-walletd` factory that day ran its `deny` job (405 MiB) and then
died on its second VM: the host's GitHub budget guard refused the `gh` call
that mints a configuration — the operator's polling had used up the lane they
shared — and the run said "needs a repository admin token", a wrong reason for
a refused call. Since then the factory has a lane of its own and quotes the
call (section 3). The rest of that run (47833021198) was cancelled and the
jobs repeated in 47834310873.

### The second machine (ai-legion-small, 16 threads, 2026-12-07)

Brought up by hand from a fresh checkout, the hub's peer added the same
evening (section 4). Everything the first machine does, from nothing:

| | |
|---|---|
| base image | downloaded and verified against the pinned SHA-512 in 74 s, through the tunnel |
| core image | 4 min 33 s, 394 packages; `image verify` PASS |
| project layers on the core: `tollgate-s3-rs` / `cdk-walletd` | 0.13 GiB in 4 min 16 s / 0.25 GiB in 4 min; verify PASS each |
| dry run at the default limit (9 GiB: a third of 27 GiB available) | PASS: 2048 MiB written, the host saw 2060 MiB |
| factory `run --repo Amperstrand/tollgate-s3-rs --jobs 1`, default limit | `about 1409 MiB is known … and the limit of 9216 MiB holds it`; job `audit (VM)`: layer 100 MiB, VM wall 84 s, Succeeded; the mount at its most 100 of 9216 MiB; the run's other four jobs cancelled by hand |
| factory `run --repo Amperstrand/cdk-walletd --jobs 5`, default limit | `about 1750 MiB is known … holds it`; deny 404 MiB (VM wall 165 s), targets 14 MiB (36 s), build x86_64 993 MiB (167 s), mipsel 1747 MiB (261 s), aarch64 992 MiB (185 s); the mount at its most 1825 of 9216 MiB; exit 0, nothing left behind |
| the registry afterwards | one runner per job, removed with its VM: both repositories show only the two old, offline `legion-vm` registrations of the removed fleet, untouched |
| `micronuts` (2026-12-08, from a snapshot of `main` `bfe0515`): its layer on the core, `image build --profile tools/ci-jobvm-profiles/micronuts.sh` | 0.35 GiB, build and `image verify` PASS in 2 min 20 s; the crates cache is from `72587d25`, the repository's `main` of that hour |
| factory `run --repo Amperstrand/micronuts --jobs 1`, default limit — the profile's first measurement | `what the jobs of this run write is not measured — no row for profile micronuts`, and it started as before; job `firmware build (ephemeral VM)` (the dispatch-only `vm-lane.yml`, run 48076820637 on `72587d25`): layer 1568 MiB, VM wall 111 s, Succeeded; the mount at its most 1568 of 9216 MiB; exit 0, nothing left behind |

The layers are the first machine's rows within a few MiB (1750 → 1747 for
the heaviest cdk-walletd job, 101 → 100 for the audit job) on different
hardware: the rows in `tools/ci-jobvm-need.tsv` are not one host's accident.
The three cdk-walletd build jobs still end at `upload-artifact` (the
account's storage quota — the repositories' own). The runs were 47926697410
and 47927487870; with the account's three-day retention their pages are gone
three days later — these lines and the factory logs are the record.

The micronuts row is the table's third and the first measurement of a profile
that had none: the run said so before its first VM and started as before,
and its layer line is now the row — 1568 MiB, all but a few MiB of it the
copy-on-write layer. The first machine had run the same job on 2026-12-05
(74 s job, 120 s VM wall) without measuring what it wrote.

### A development session with imports (ai-legion, 2026-12-27, the specte-rs image)

Measured by hand, one VM at a time (2 vCPU, 2560 MB, the layer on a tmpfs of
at most 4 GiB), from the session's own log. The VM imported gh's login and
opencode's auth file, config and instructions (four files, 212–1966 bytes)
after boot; the script in the VM then did the task itself, and asked opencode
to do it again:

| Step | Time |
|---|---|
| boot to the start-up script | 6.1 s after boot |
| a shallow clone of Amperstrand/specte-rs (82 MB), through the proxy | 4 s |
| `cargo test --locked -p specte-model`, cold — crates.io and the `ur` patch from GitHub through the proxy | 73 s, status 0; every test binary `ok`; 1.2 GB of `target/` |
| the same clone and test, done by opencode itself (`opencode run`, one task, no help) | 226 s; its answer in the three lines asked for: the same commit, `test result: ok. 111 passed` (354 over 20 test binaries, by its count), its cargo command 69 s |
| the whole session, boot to layer deleted | 314 s (boot, imports and shut-down about 11 s of it); the layer was 2490 MiB as the host saw it |
| the terminal form, the same four imports, a script at the pseudo-terminal: `id`, `gh auth status`, `exit` | 26 s wall; the layer 18 MiB |

Nothing stayed: no process, no mount, no directory under the store. No
credential is in the image — it and its backing chain were searched raw
(24 GiB) for the key and the token — and none is in a log.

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
out. Do it per project and per run — a factory run, a local-mode session, an
image build — `CI_JOBVM_ALLOWLIST`, a copy of
this list with the additions (section 3) — not in the default list. The image
build honours it as the others do (2026-12-28: a build VM's hook installs
from the hosts its project needs — the javacard image's pysatochip from PyPI
— and the build's proxy had been handed the installed default).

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
- What a job writes is known for three profiles only, from one run each
  (2026-12-07 and 2026-12-08, section 5): `tools/ci-jobvm-need.tsv` holds
  `cdk-walletd` (1750 MiB), `tollgate-s3-rs` (1409 MiB) and `micronuts`
  (1568 MiB, measured on the second machine); every other profile is said to
  be unmeasured and starts as before. A row is one measurement, not a bound:
  a job can write more on another day (other dependencies, other inputs, a
  longer release build). When one does — the layer line says how much —
  raise the row; measure again when a profile changes.
- The need of a run is its row — the heaviest job's layer — not that row
  times `--jobs`: this factory runs one VM at a time and deletes each layer
  before the next VM boots (2026-12-07: the most a five-job run held was one
  job's 1846 MiB, where the row times `--jobs` said 8750). A warm pool — the
  first gap above — would hold several layers at once; then the need is the
  sum of the layers it holds, and the check, which knows nothing of a pool,
  would under-estimate for one. Change it with the pool.
- `noswap` on tmpfs needs Linux 6.4 or newer; on an older kernel the mount
  fails and with it the run — by design, since the layers would otherwise be
  swappable. Verified on this host's kernel only (7.0): the option is asked
  for and read back from `/proc/self/mountinfo` at every start, and a kernel
  that took the option without rendering it would be refused the same way.
- A factory shares the account's GitHub budget with every other lane on its
  host. Where a `gh` budget guard is installed, the factory's own calls are
  charged to a lane of their own (`ci-jobvm-factory`; section 3), so neither
  the terminal nor an agent that started it can starve it, nor it them. Its
  bucket is as finite as any other's — a mint refused for want of calls ends
  the run, since 2026-12-07 with the guard's words (it used to say "needs a
  repository admin token"). Where no guard is installed nothing counts the
  factory's calls at all.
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
- An import is a file of at most 4 MiB, sent once per boot: a credential
  that has to be renewed inside the VM is not renewed — the session ends
  and the next boot imports again. What the image does with the files is
  its handler's, fixed when the image was built: a new place for a
  credential is a new hook, and a new `image build`.
- A session with imports on a terminal was run once (2026-12-27: the four
  imports handled while the terminal was live, `gh auth status` as
  Amperstrand, the import directory gone, `exit` and the VM off; 26 s
  wall), driven through a pseudo-terminal by a script — not typed into by
  hand. A host that gives up midway was never run: the VM is then ended by
  the tool, a path `--self-test` reads from the source.
- A licensed input — a host directory attached read-only after the boot
  (`--licensed`, section 3, "A licensed input: the Oracle kit") — is a
  proposal, not built: the kit reaches a VM in no way yet, and the
  `javacard` image has not been built, so its packages are known from the
  suite's index, not from a boot. `javacard-kit-check` has never seen the
  real kit inside a VM (its digests are `kit.json`'s, read back from the
  staged kit on ai-legion; its tests run it on temporary directories). The
  kit's bundled OpenSSL (`libcrypto.so.3`, `libssl.so.3`, `legacy.so`) and
  the CAPs beside it are not in `kit.json`'s list, so the check does not
  cover them. What a javacard job writes is unmeasured.

## 10. Hardware through labgrid (design — not built, not verified on hardware)

Some projects need a board, and several of them need the same board. The
question is how a job VM gets one without the properties of sections 1
and 4 giving way.

**The rule: a job VM never learns that a coordinator exists.** It already
cannot reach one — its only route is the tunnel to the hub, and the
coordinator is not on it. (It runs on the lab workstation, which
`tools/seedling-wifi/labgrid-ssh` reaches through an SSH tunnel; and a VM
cannot reach the site network at all: `dry-run`: `deny-lan`.) The only way
to get a device is to be lent one, and the lending happens outside the VM.

```
              job VM ── only what was lent: a serial port, a USB device
                 ▲
              QEMU (the VM user, in the CI namespace; no route but the proxy)
                 │  a Unix socket per lent resource
              the broker ── the factory's one part outside the CI namespace
                 │           (started by `run`, gone with it)
                 ├── lease ───────────────────────► the labgrid coordinator
                 │                                  (on the workstation)
                 └── serial, USB/IP, power ─────────── the device host
                                                    (exporter and USB/IP server,
                                                     a machine of its own)
```

### A job asks by label, never by call

A hardware job names a place as an extra runner label. `run` is started by
hand with `--hw-place PLACE`, and the factory registers the VMs of that
session with one label more, `hw-PLACE` (a place name of lower-case letters,
digits and `-`; whether GitHub accepts every such label is to be seen on a
first run). A lane workflow with hardware jobs takes a second input,
`hw_lane`, and such a job names it and the place:

```yaml
runs-on: [self-hosted, Linux, X64, ci-jobvm, "${{ inputs.hw_lane }}", "hw-PLACE"]
```

With two inputs, neither kind of job matches the other kind of VM. A job
that names a place never runs on a VM without it, so it never runs without
its board; and a job that names none never runs on a VM that has one. (One
input would not give the second guarantee: a VM's labels are matched as a
superset, so a job naming only the session label also matches a VM that
carries a place's.) The operator passes as `hw_lane` the label the hardware
factory printed, and as `lane` the label of a plain session if the run has
plain jobs too — on one host, with one factory at a time, that is two
sessions in a row, and the jobs of the run wait in GitHub's queue for the
one that fits them.

The factory creates a VM for such a job only once the broker holds a lease
on that place, and hands the VM exactly that place's devices. The lease
lasts as long as the VM: nothing to forget, nothing a job can hold longer
than its own lifetime, and no API inside the VM to misuse. Queueing is
where it already is — the job waits in GitHub's queue.

**A lease nobody uses ends by itself.** A VM that waits longer than
`--idle-timeout` for a job is removed, and its lease with it; a hardware
session is started with a short one (the runbook's 600 s). One place per
session in the first cut.

### What labgrid lends — read from its source (2026-12-06)

labgrid 26.0, as installed on ai-legion
(`/usr/local/lib/python3.12/dist-packages/labgrid`). The coordinator's
own version on the workstation was not checked.

| Question | Answer | Read in |
|---|---|---|
| who holds a place | a string the client sends, `host/user`; any client may claim any name (`LG_HOSTNAME`, `LG_USERNAME`) | `remote/client.py` (`gethostname`, `getuser`); `remote/coordinator.py` (`AcquirePlace`) |
| is a held place refused | yes, whoever holds it: `Place NAME is already acquired by HOST/USER` | `remote/client.py` (`_acquire_place`); `remote/coordinator.py` |
| does only the holder release | no. The check is in the client (`--kick` overrides it); the coordinator releases for whoever asks | `remote/client.py` (`_release_place`); `remote/coordinator.py` (`ReleasePlace`) |
| does an acquisition expire | no: *acquired reservations do not expire* | `remote/coordinator.py` (`schedule_reservations`) |
| is there a tag on an acquisition | no. Tags are a place's metadata (`set-tags key=value`) | `remote/client.py` (`set_tags`) |
| a serial port | the exporter starts `ser2net` while the port is acquired: `telnet(rfc2217,mode=server),tcp,PORT` on a free port of its own host | `remote/exporter.py` (`SerialPortExport`, `poll`) |
| a USB device | not the device. The client does the work **on the exporter's host**, over SSH: it runs the tool there, or a `labgrid` agent it copies there. A plain `USBDevice` has no export at all | `util/agentwrapper.py`, `util/proxy.py`; `remote/exporter.py` (no `exports["USBDevice"]`) |
| power | the client drives the switch itself, over SSH to the exporter's host: a USB or serial switch by running its tool there, a networked PDU through a forward opened there | `driver/powerdriver.py`; `util/proxy.py` |

So labgrid is the **lease** and the **serial channel** of this design, and
not the way a USB device travels. Three things follow:

- the lease is the coordinator's own record, keyed by the name the broker
  claims; `who` shows a person and the factory alike — a hold is a hold
  regardless of who holds it;
- anyone who can reach the coordinator's port can release a lease from
  under a running job. That is a denial of service every labgrid user has
  today, not a hole in the VM host — provided the broker is the only
  client on the VM host, and no VM can reach the port (none can);
- how a board travels into a VM is this tool's own mechanism, and the
  device host has to provide it (below).

What the places are today was **not re-read**: the tunnel key that
`tools/seedling-wifi/labgrid-ssh` expects (`~/.ssh/klh-seedling`) is not
on ai-legion, and the coordinator's port does not answer on the
workstation's site-LAN address (measured 2026-12-06: the connection times
out). The reading of 2026-12-05 stands (13 places, 3 held by other
sessions). The places that `tools/seedling-wifi/blabgrid-exporter.py`
creates are **machines** (a `NetworkService`: SSH as root), not devices;
whether all of them are of that kind was not re-read either.

### Three machines, three amounts of trust

| Machine | Runs | Holds | Its kernel enumerates a lent board? |
|---|---|---|---|
| the VM host (ai-legion) | the broker, the factory, QEMU, the proxy | the registration token, the tunnel key | never |
| the device host | an exporter, a USB/IP server, the lending hook | nothing that opens anything else | yes — that is what it is for |
| the workstation | the coordinator | what it holds today | no |

The device host is the machine that pays if a board is hostile. Its kernel
sees the device, so it holds no credential but what a boot derives, is on
no mesh and no tunnel, has no SSH authorization anywhere, and boots clean
(on the stick: live boot, system in RAM — section 8). A board that
misbehaves costs a reboot, and the place is quarantined (below).

Why not run the factory on the device host — the "KVM on the machine that
holds the hardware" model of `docs/labgrid-access-control.md`? It would
work, and it would put the hostile device on the kernel that runs the job
VMs and holds the one-time registration. Keeping the two machines apart
limits what a board can reach to a machine with nothing on it. The cost is
the relay below.

### The broker sits outside the CI namespace

The factory, its proxy and QEMU run in the namespace whose only route is
the tunnel to the hub (`net-up`: `ip route add default dev $WG_IF`). The
coordinator and the device host are on the site LAN: unreachable from
there, by construction (section 1). And `run` gets there by replacing
itself (`exec ip netns exec … "$0"`), so no part of it is left outside.
Therefore:

- `run --hw-place P` does **not** exec. Its outer instance stays as the
  broker, in the host's own network namespace (it is root, as the factory
  is today), and starts the factory of today as its child inside the CI
  namespace. What the broker holds that talks to the network — the SSH
  tunnel, the client, the relays — runs as the VM user, through the same
  `setpriv` the launch chains use. Plain runs keep the `exec` and change
  nothing.
- The two talk over a pipe the child inherits (one JSON object per line)
  and over Unix sockets in `/run/ci-jobvm/hw/` (the run's directory, group
  `ci-jobvm`, mode 750) — a path is the same in both namespaces. Each
  socket is a relay the broker holds: what the VM writes goes into one TCP
  connection of the broker's, to the exporter's `ser2net` port or to the
  device host's USB/IP port, and back. Bytes, nothing parsed.
- The broker reaches the coordinator the way people do, through an SSH
  tunnel to the workstation, with a key of its own that may forward to
  that one port and nothing else — on the workstation's side:

  ```
  restrict,port-forwarding,permitopen="127.0.0.1:20408" ssh-ed25519 <the broker's public key>
  ```

  It reaches the device host on the site LAN.
- QEMU is started with what was lent: a serial port as
  `-chardev socket,path=SOCKET` behind a virtio-serial port with a fixed
  name; USB as a `guestfwd` to a command that connects to the socket — the
  shape in which the proxy is handed to the VM today. The guest attaches
  the board itself (`usbip attach`), before the runner starts, with the
  address and the bus id rendered into its boot script.

**The lease, per job VM:**

| Step | Who | What | If it fails |
|---|---|---|---|
| 1 | operator | `run --repo … --hw-place P`; it prints the session label; dispatch the lane workflow with it as `hw_lane` | — |
| 2 | broker | is the place known, and does it export what the session needs? Note its exported resources as the baseline | the run refuses before any VM |
| 3 | broker | acquire the place. Held by anyone — a person, another factory — it waits, up to a bound it prints; a place is never taken from its holder | no VM is started; the factory says who holds it and exits |
| 4 | broker | the device host lends: exactly the leased device is bound to the USB/IP server. The broker opens the relays | release, say why, exit |
| 5 | factory | the VM starts with the sockets; the guest attaches the board; one job, or the idle timeout | — |
| 6 | factory | VM gone: it tells the broker | — |
| 7 | broker | the relays close; the device host unbinds the board; power off, if the place has a power port; release | `clean` (below) |
| 8 | broker | health: the place exports again what its configuration matches. Then the pause | the place is quarantined for this session |

The broker grants no lease on a place while a job VM of this factory holds
it, and none before a per-place pause has passed since that place's last
lease ended, so a person is never starved by a queue of jobs.

### What reaches the VM

| Resource | To the VM | Open |
|---|---|---|
| serial (`SerialPort`, `USBSerialPort` — exported as `NetworkSerialPort`) | a virtio-serial port with a fixed name, fed from the exporter's `ser2net` port through the broker's socket | the node's name and its permissions for the runner user (unverified); the telnet negotiation of `ser2net` — answered away by the broker, or by QEMU's `telnet:` client (unverified) |
| USB (`USBDevice`) | **USB/IP from the device host into the guest.** The guest's kernel is the client, the device host's the server; the VM host relays bytes and never sees the device | the device host must not let the board's own drivers bind before the handoff (below) |
| power (`NetworkPowerPort`) | not passed: stays with the broker | whether a job needs to switch power at all; if it does, a fixed set of requests through the broker |

The alternative for USB is QEMU's own redirection: `-device usb-redir`
(present in QEMU 8.2.2; it takes any chardev), fed by a `usbredirserver`
on the device host. It asks nothing of the guest but a USB-capable kernel,
and QEMU follows a board that re-enumerates. It costs more on the VM host:
QEMU then parses every USB packet on the way. USB/IP is the design because
the VM host only relays; `usb-redir` is the fallback if USB/IP fails its
first proof.

**Passing a whole USB controller by VFIO is not possible on ai-legion
today.** The host has one controller (`0000:00:14.0`, xHCI), and it shares
IOMMU group 4 with another SoC device (`0000:00:14.2`). It would take a
controller of its own, on a card.

**The image cannot use a USB device today, however it is handed over.**
The job image's kernel is Debian's cloud kernel, built with
`CONFIG_USB_SUPPORT` unset: no host controller, no USB serial, no USB/IP
(`modinfo vhci-hcd`: *not found*), no `usbip` tool, and `/sys/bus/usb` does
not exist (measured 2026-12-06 in the core image). A hardware lane needs an
image with the generic kernel (`linux-image-amd64`), plus — for USB/IP —
`usbip-core`, `vhci-hcd` and the `usbip` tool: a layer on the core, as the
project profiles are. `image verify` of such an image asserts the modules
the lane needs — for USB/IP `usbip-core` and `vhci-hcd`; for `usb-redir`
the driver of the emulated controller (`xhci-hcd`); in both cases the
project's own — and that the runner user can reach the lent serial port.

### The device host

What runs on it, and nothing else:

- `labgrid-exporter`, with one place per board: its serial port, its USB
  device, its power port if it has one;
- the USB/IP server (`usbipd`), on the address the VM host reaches it at;
- **the lending hook**, run over SSH with a forced command from the
  broker's key: `lend BUSID` binds exactly that device to the USB/IP
  server; `unlend` unbinds it; `off` switches the power off. It is
  idempotent, because `clean` may call `unlend` at any time.

A board stays closed to the device host's own drivers until the hook lends
it, so that the kernel gets no chance to probe it as a mass-storage device
— USB2Shell's path. *Which mechanism guarantees that* (authorization, the
order of binding, a filter of the server) is the first thing to prove on
hardware; it is not assumed here.

No job VM runs on the device host. It has no route to the hub, and nothing
of the VM host's is on it.

### A lent board is a hostile USB device

Job code that can reflash a board can make it re-enumerate as anything,
and whichever kernel enumerates it is then attacked by it — USB2Shell
(CVE-2026-98232, disclosed 2026-12) takes root on an unpatched Linux from
a crafted USB storage device at plug-in, with no login. So a board must
never hang off the VM host's own USB stack: not through `usb-host`, not
attached there by USB/IP, not exported from it by USB/IP, and not on a
machine that holds credentials. Two shapes are safe: a **separate device
host**, as designed here — serial and power through the broker, USB by
USB/IP *from the device host into the VM*, so that only the guest kernel
and the device host ever see the device; or a **whole USB controller
passed to the VM by VFIO** (an IOMMU, and a controller per concurrent
job; not available on this host today). The table above says what the VM
receives; it does not say the VM host may touch the device. The broker
asserts it before and after every lease: nothing attached on the VM host's
USB/IP client (ai-legion has `vhci_hcd` and `usbip_core` loaded today, and
nothing listening on the USB/IP port — measured 2026-12-06).

After every lease, a health check; a place that fails it is quarantined
until a person looks (the LAVA and Twister pattern).

`docs/labgrid-access-control.md` hands USB devices to its VMs with
libvirt's `usb-host` (`managed='yes'`) and says the host is still
protected. With USB2Shell that does not hold: the host's kernel enumerates
the device. That note predates this section and is not corrected here.

### When a factory dies; health and quarantine

Every exit path of the broker releases (a signal, the end of its jobs, an
error). After a `kill -9` nothing runs — and the lease does not go away by
itself: acquisitions never expire (the table above; on 2026-12-05 `who`
listed holds five days old). So the broker must be tested for the crash
case, not trusted. `clean` then:

1. refuses while a factory of this host is alive;
2. lists what the broker's name still holds (`labgrid-client who`) and
   releases it — `release` works for any holder, a fact of the coordinator
   used here on purpose;
3. tells the device host `unlend` for each place it held.

**Health (step 8)** compares the place's exported resources after the
lease with the baseline of step 2. A device that is gone, one at another
bus path, or an exporter that no longer answers quarantines the place: the
broker takes no further lease on it in this session and says so. A board
a job reflashed may legitimately show another identity — that is exactly
the case a person has to look at, which is what quarantine means. On a
stick-booted device host the operator can reboot it; that proves nothing
by itself, and the next lease takes a new baseline.

### Decisions that are the owner's

- which machine is the device host, and where it stands;
- the broker's tunnel key on the workstation (forwarding to the
  coordinator's port and nothing else);
- the lending hook and the USB/IP server on the device host;
- an image with the generic kernel for hardware lanes (larger: the generic
  kernel, its modules and firmware);
- which places get a `hw-` label, the bound on waiting for a held place,
  and the pause after each lease;
- whether a job may ever switch power.

### What has to be proven before this exists (hardware, by hand)

1. **On the device host:** a board lent by USB/IP (fallback: `usb-redir`)
   with no driver of its own ever bound — `lsusb -t` and the kernel log
   during a whole lease.
2. **Into the guest:** the image with the generic kernel attaches the
   board; a reflash that makes it re-enumerate; the serial port's name and
   permissions for the runner user.
3. **Through the broker:** the relay under both namespaces carries bytes
   and nothing else.
4. **The coordinator's real answers:** a held place refused; `who` naming
   the broker; a lease released by `clean` after a `kill -9`. The table
   above was read from the source of the client installed here; the
   coordinator on the workstation is a program of its own.
5. **A hostile device on the device host**, if one is available: what it
   costs, and whether the quarantine sees it.

### What can be built and tested first, with no hardware

The broker's state machine (the eight steps) against a stand-in for
`labgrid-client` that behaves as the table says: refuses a held place;
records as holder whatever name the client claims; releases for any
holder; never expires. A stand-in for `ser2net` and for the USB/IP server
on loopback. The pipe protocol between broker and factory. The relays:
bytes in, bytes out, nothing parsed. `clean` after a `kill -9` of the
broker. The image checks in `image verify`. The stand-in must model the
real client's behaviour, or it proves nothing.

Status (2026-12-06): re-designed. Read from labgrid 26.0's source and
measured on ai-legion and in the core image as marked; the live
coordinator was not reached from this host. No code, no lease taken,
nothing acquired. The reading of 2026-12-05 stands.
