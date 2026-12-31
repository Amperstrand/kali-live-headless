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
| `tools/ci-jobvm-watch.sh` | the just-in-time watcher (section 7, "JIT on the HP" and "Labels name the kind of VM"): polls GitHub for queued jobs that name `ci-jobvm` and one kind and starts one factory per repository per kind — private repositories of the organisations `ci-jobvm-orgs.txt` names, by the owner's decision of 2026-12-27 |
| `tools/ci-jobvm-kinds.tsv` | the kinds of VM a job may ask for (`runs-on: [self-hosted, ci-jobvm, rust]`) and the profile whose image serves each |
| `tools/ci-jobvm-orgs.txt` | the organisations an automated verdict may touch — `OpenTollGate`, `Amperstrand`; every tool refuses any other repository before anything is polled, fetched, booted, published or posted |
| `tools/ci-manual.sh` | a repository's CI by hand when GitHub will not run it (section 7, "Running the CI by hand"): one job VM, Blossom, and a report that posts a PASS only, held otherwise |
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
factory run — or one local-mode session — only: `CI_JOBVM_ALLOWLIST=<file>`,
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

A third machine came the same way (2026-12-27): the HP TG01, `10.99.2.4`,
inside a Debian build root — the procedure as performed, and the one thing
that did not go as written (the hub's disk was full, so the peer is live
only), are in section 7, "JIT on the HP".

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
| Python packages: the index and the files | `pypi.org`, `files.pythonhosted.org` — see below |

GitHub documents `*.blob.core.windows.net` for logs and artifacts: every
storage account in Azure. The list names the one account family seen on the
wire instead. Two jobs uploaded to two different accounts (`…ssa10`,
`…ssa32`), so the family — not a single account — is the right size.

**PyPI** (the owner's decision of 2026-12-27). Two suffixes: the simple index
and the file host; either alone is useless. What it adds to what a job VM can
do is the class `github.com` already has: a host where untrusted code fetches
what another untrusted account published, which the code of a pull request can
already do from GitHub, and no way to publish: an upload needs a token, and a
job VM holds none unless a session imports one (D-39). The rule that goes with
the entry: an image installs from PyPI by hash only (`pip install
--require-hashes`), because an unpinned install makes an image irreproducible.
The first use is pysatochip, the reference client of the Satochip and SeedKeeper
applets, which Debian does not package.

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
a `pull_request_target`-style trusted workflow — not implemented, and for
one repository waived by the owner: OpenTollGate/tollgate-module-basic-go is
declared TRUSTED, its fork PRs need no maintainer-label gate (2026-12-27,
below).

### JIT on the HP (2026-12-27)

**This amends the policy above.** Owner decision of 2026-12-27 (recorded in
Amperstrand/ops `state/decisions.tsv`): the HP TG01 (`hp-tg01-01`, always on)
is a CI machine whose factory is **not** started by hand. A watcher on it
polls GitHub for queued jobs that name the machine and boots one VM per job,
just in time. The scope is exact — everything outside it stands as written:

- **Amperstrand's private repositories only.** For them, "CI on our hardware
  is never automatic" no longer holds: it is automatic, through the watcher.
  For anything else the by-hand policy above is unchanged.
- The session label still exists on every VM (the factory mints one per run
  and prints it); it is no longer how a job finds the machine. The
  **standing label** is: `run --standing-label hp-tg01` registers every VM
  of the run as `[self-hosted, Linux, X64, ci-jobvm, <session label>,
  hp-tg01]`, and a job asks for the machine with
  `runs-on: [self-hosted, Linux, X64, hp-tg01]`. The label is
  `[a-z0-9][a-z0-9-]{1,39}` and refused otherwise — and never a session
  label's shape (`ci-` and 8 hex digits names ONE run) nor one of the five
  labels every VM carries.
- Nothing of section 1 moves: one VM per job, the one-time registration, the
  tunnel as the only way out, the allowlist, the bounded layer. The
  watcher starts a factory; it cannot make a job less walled.

**The watcher** (`tools/ci-jobvm-watch.sh`, root, where the factory runs).
Every `--interval` seconds (300 by default since the owner's word of 2026-12-30;
15 s until then), per repository (`--repo`, default `Amperstrand/ops`): the runs
queued or in progress and each one's queued jobs with their labels, by
`gh api`; the jobs naming the standing label are counted; when that count
is over 0 and no factory is running for the repository, **one** is started
detached — `run --repo R --jobs <count> --standing-label L --idle-timeout
600 --max-lifetime 7200` — never a second while one runs. "Running" is a
lock the factory itself holds (`flock`, for its whole life: a watcher that
dies and comes back finds it) or a hand-started `run` process. Every
decision is logged; `status` and `stop` are subcommands, and `stop` tears
down the factories the watcher started through the factory's own SIGTERM
path — signalling a pid only when the process still is the factory of that
(repository, kind), or the watcher: a pid file in `/run` outlives its writer,
and a pid is recycled. It fails closed: no registration credential → said, exit 3; a
credential GitHub refuses at start → said, exit 3; an API error → logged and
the repository left alone until the next tick (60 s on GitHub's rate limit,
primary or secondary) — nothing starts on partial data. A factory it starts still refuses by itself without the tunnel and the
hub's address (`need_tunnel`): the watcher bypasses nothing and does not
bring the tunnel up. The credential is `CI_JOBVM_GH_TOKEN_FILE`, read and
handed to each `gh` call in that call's environment.

The budget is the account's: two REST calls per repository per tick plus one
per run looked into (`--max-runs`, 10). At the default 300 s (the owner's
word of 2026-12-30: 300 s until webhooks exist) that is 24 an hour for one
idle repository — half a percent of the hour's 5,000, which every lane on
the account shares; at the former 15 s it was 480 — ten percent, which ten
repositories would have spent. Raise `--interval` before anything else if
that ever pinches.

**The trigger policy's known limit still applies, and the watcher adds a
reading of it.** GitHub matches a job's labels as a *subset* of a runner's,
so the standing label is what the watcher *keys on* — which jobs to start a
factory for — not what GitHub matches on: a job with a bare `runs-on:
self-hosted` lands on an hp-tg01 VM as on any runner of the repository, if a
factory is up. The smoke workflow keeps `if: github.event_name == …` for that
reason; a repository whose workflows contain a job asking for fewer labels
should not be on the watcher's list.

**The hub peer, as performed (2026-12-27).** Read-only first: on inr2,
`wg show wgci allowed-ips` listed `10.99.2.2/32` (ai-legion) and
`10.99.2.3/32` (ai-legion-small), the conf's two `[Peer]` blocks matched,
`wg-quick@wgci` enabled and active, port 51823, `10.99.2.1/24` — so the next
free address was `10.99.2.4`, taken for the HP. Its key was made inside the
build root (`/etc/wireguard/wgci.key` there, i.e.
`/toolchain/vmhost/etc/wireguard/wgci.key` on the HP, persistent), and the
peer added live: `wg set wgci peer <the HP's public key> allowed-ips
10.99.2.4/32`. Persisting it in `/etc/wireguard/wgci.conf` did not work at
first: inr2's root filesystem was 100 % full (`/dev/sda1` 38 G of 38 G,
`Avail 0`) and the backup the procedure starts with failed with `No space
left on device`, so nothing was written to the hub's conf that day. The
owner freed the disk later the same day (two obsolete mint units were
crash-looping and filling it) and the peer is now in the conf, in its own
form, with the backup `/root/wgci.conf.bak-20261227T084230Z` beside it:

```
[Peer]
# HP TG01 hp-tg01-01 (ci-jobvm, Debian build root on /toolchain), 2026-12-27
PublicKey = <the HP's public key: wg pubkey < /etc/wireguard/wgci.key in the build root>
AllowedIPs = 10.99.2.4/32
PersistentKeepalive = 25
```

No firewall rule changed (the rules are per interface, section 4). On the
HP: `CI_JOBVM_WG_ADDR=10.99.2.4 … net-pin` pinned the hub's public address
(what `inr2.cashu.exchange` resolves to; read on inr2 with `curl -s
https://api.ipify.org` to confirm out of band — the address itself is not
written here, as `net-pin`'s note in the script asks), `net-up` made the
namespace, and `net-status` showed a handshake with the hub, one route
(`default dev wgci`), and the internet reporting that same address for it.
To remove the peer: `wg set wgci peer <public key> remove` on inr2 (and
delete the block from the conf once it is there).

**The machine, as found.** The HP runs a signed Debian 13 RAM root
(`tcu-recovery`): everything outside `/toolchain` (32 GiB ext4) and
`/scratch` (415 GiB btrfs) is lost at reboot, and `/dev/kvm` works. The
factory runs **inside a Debian build root** at `/toolchain/vmhost`
(qemu-system-x86 10.0.13, qemu-utils, genisoimage, netcat-openbsd, socat,
wireguard-tools, curl, gh, nftables, iproute2, procps, git), entered through
a small script (`/toolchain/ops-ci/enter.sh` on the HP) that guarantees the
binds a reboot takes away — `dev`, `proc`, `sys`, `run`, `/scratch` at
`/scratch`, and `/toolchain/ops-ci` at its own path so a path reads the same
on both sides. Two things it took to make `ip netns add` work in a chroot,
both found the hard way:

1. **The chroot root must be a mount point.** `ip netns` opens with
   `mount --make-rslave /` and fails on a bare chroot (`Invalid argument`).
   Binding `/toolchain/vmhost` onto itself fixes it; the rslave call then
   touches only that self-bind's subtree.
2. **Order and propagation.** The self-bind is not recursive: anything bound
   under the chroot root *before* it is made is hidden under it — and
   `mountpoint(1)` still says "mounted", matching the path textually. And
   the HP's `/` tree is `shared`, so a mount made under the self-bind is
   copied beside it to every peer of that path. Hence: self-bind first, then
   `mount --make-rslave` on it (a slave sends nothing), then each sub-bind,
   checked by the device the path resolves to (or by content, for the one
   bind on the chroot's own filesystem) — never by `mountpoint`. The HP's
   own `ip netns` cannot see a namespace made inside the build root (`Peer
   netns reference is invalid`) — a look, not a fault; `net-status` through
   the enter script is the truth.

The HP's clock is 8 h behind at every boot (the RTC keeps local time and
the kernel reads it as UTC) and the root has no NTP; `start.sh` takes the
time from an HTTP `Date:` header before anything talks to GitHub.

**The base image's pin moved under us.** `image base` downloads
`cloud.debian.org/images/cloud/trixie/latest/debian-13-genericcloud-amd64.qcow2`
and refuses what does not hash to the SHA-512 pinned in the script — and
`latest` had moved on 2026-12-08 (to `20261208-2686`), so the download was
refused. The pin names the build `20261130-2678` (found by reading the
dated directories' `SHA512SUMS`); that dated file was fetched and verified
against the same pin, byte for byte the image the fleet was proven with.
Nothing in the pin changed. The pin's URL is the thing to fix: a `latest`
symlink cannot be a stable reference — point `BASE_DIR_URL` at the dated
directory (owner's call; it is the base image's line of trust).

**Measured on the HP (12 threads, 16 GiB, 2026-12-27):**

| | |
|---|---|
| `--self-test` (as root, in the build root) | PASS — with and without the standing-label change; the change's own checks caught two defects on the way (a 40-character label refused by one `?` too few; a validator printing its reason to the wrong stream) |
| core image | 5 min 16 s incl. its verify: 394 packages, runner 2.338.2, Rust 1.99.0; `VERDICT: PASS`; 940 MB on `/toolchain` |
| `ops` layer on the core (`tools/ci-jobvm-profiles/ops.sh`) | 3.8 MB, 31 s incl. verify; `VERDICT: PASS`; `golden.qcow2 -> golden-ops.qcow2` |
| `dry-run` (the isolation probe, from a job VM) | `VERDICT: PASS` in 20 s — the table below |
| the real job: `Amperstrand/ops` run 52078894636, job `smoke` (push to the scratch branch `hp-tg01-smoke`) | queued 08:04:37Z; the watcher's next tick, 08:04:45Z, started one factory (session `ci-a5fca1a7`, `[self-hosted, Linux, X64, ci-jobvm, ci-a5fca1a7, hp-tg01]`, `--jobs 1`); 08:05:03Z it saw the job still queued and **refused a second factory** (`a factory holds the lock`); GitHub assigned the job to `ci-jobvm-20261227T080450Z-41364`; **success** at 08:05:27Z — 13 s of job, 42 s of VM, 28 MiB of layer (the `ops` profile's first row in `tools/ci-jobvm-need.tsv`); the factory exited 0 (`1 job(s). Egress decisions: 20`) |
| what the job VM talked to | its proxy log: 20 decisions, every one `ALLOW` to GitHub's own hosts (`*.actions.githubusercontent.com`, `codeload.github.com`, `github.com`, `productionresultssa12.blob.core.windows.net`) — nothing refused because nothing else was asked |
| after | `status --repo`: no layer mount, 0 leftover layers, 0 job VMs, 1 checked runner log; on the host: 0 QEMU, 0 processes of the VM user, `/run/ci-jobvm` empty, the lock released; the watcher back to idle ticks |
| `stop` against a live factory (run 52080067453, a 150 s step, since reverted) | with the job `in_progress` in its VM, `ci-jobvm-watch.sh stop` → the watcher TERMed the factory's own pid → the factory's own teardown (layer 20 MiB deleted, VM gone, `exit 0`), the watcher waited for the lock holder, the tunnel down; on the host 0 QEMU, 0 mounts, lock free. GitHub answered the deregistration `422 — currently running a job` (the job was still in flight to it) and kept the job `in_progress` and the runner `offline busy=true` until its own lost-runner timeout — GitHub's clock, not ours |
| the clean smoke again, after the stop test (run 52080799993, 08:22Z) | the restarted watcher took it on its first tick: `success`, job 08:22:45Z → 08:23:00Z on `ci-jobvm-20261227T082216Z-45707`, 28 MiB layer, 20 egress decisions, `exit 0`; afterwards everything gone again |

**The isolation, from inside a job VM (`dry-run`, the commands the guest
runs — `curl -s -o /dev/null -m 15 -w '%{http_code}' …`; the host address
is the HP's own, the LAN address its default gateway):**

| From the VM | Command | Result |
|---|---|---|
| GitHub, through the proxy | `https://api.github.com/zen`, `https://github.com/` (allowlisted) | `rc=0 http=200` |
| Debian, through the proxy | `http://deb.debian.org/debian/dists/trixie/InRelease` | `rc=0 http=200` |
| anything else, through the proxy | `http(s)://example.com/` | `rc=0 http=403` / `rc=56` (the tunnel refused) — denied by name, never resolved |
| **the host**, through the proxy | `http://<the HP's address>/` | `rc=0 http=403` |
| **the LAN gateway**, through the proxy | `http://<the gateway>/` | `rc=0 http=403` |
| **the internet, directly** | `--noproxy '*' https://github.com/` | `rc=6 http=000` — no name resolves: the proxy is the only resolver |
| **the host, directly** | `--noproxy '*' http://<the HP's address>/` | `rc=7 http=000` — connection failed: `restrict=on`, no route |
| IPv6 | `--noproxy '*' -6 https://github.com/` | `rc=6 http=000`; `ipv6 global addresses: 0` |
| the disk | the fill probe | 2048 MiB written and synced, no failure; the host saw 2060 of the 4096 MiB limit; the layer deleted with the VM |

The egress **address** is measured one step up, where it can be: inside the
CI namespace — the only egress the VM's proxy has — the internet reports the
hub's pinned address, equal to the pin (`net-status`; an address-echo
service is deliberately not on the VM's allowlist). The chain is the claim:
the VM's one way out is the proxy (`guestfwd`); the proxy's one route is the
tunnel; the tunnel leaves as the hub. The hub, the site LAN behind the
other tunnels, and the host are unreachable from that namespace by
construction (section 4), and the dry run measures the VM's end of it.

**Not done here; the owner's or a later step:**

- a boot hook in the signed image: after an HP reboot someone runs
  `/toolchain/ops-ci/start.sh` by hand (binds, clock, tunnel, watcher;
  `stop.sh` and `status.sh` beside it);
- ~~the hub peer persisted in `wgci.conf`~~ — done the same day, once inr2's disk
  was freed (above);
- the credential: for now the agents' own `gh` token lives on the HP
  (`/toolchain/ops-ci/secrets/gh-token`, mode 0600), by the owner's word —
  the target is a just-in-time fine-grained credential;
- `workflow_dispatch` from a scratch branch: GitHub honours it only once the
  workflow is on the default branch ("workflow … not found on the default
  branch"), so the smoke ran on a `push` to its own branch, guarded by `if:`;
- the budget guard: no `gh` budget guard is installed on the HP, so nothing
  counts the watcher's or the factory's calls there but GitHub itself.

### A public repository on the same VM: OpenTollGate/tollgate-module-basic-go (2026-12-27)

**Owner decisions (2026-12-27, after the HP ran its first job).** The QEMU-escape
residual risk is accepted — the HP is for testing and CI.
OpenTollGate/tollgate-module-basic-go is **TRUSTED**: no maintainer-label gate
for fork PRs (the one waiver of section 7's fork rule). Jobs may build large
things in Docker, so a job VM gets a **large, disk-backed scratch** for its
layer, and the tooling the jobs need is **baked into the image**. Egress may
gain the hosts this repository's own workflows demonstrably need — each tied
to the workflow step that needs it, never a guess. Everything else of
sections 1 and 4 stands: one VM per job, the one-time registration, the
tunnel as the only way out, the allowlist, no sudo inside.

**The scratch (`--scratch-dir DIR --scratch-gb N`; run, dry-run, shell).** A
sparse file of N GiB under DIR, ext4 on a loop device, mounted for the run
and deleted at its end. ONLY the job VMs' copy-on-write layers go there —
what a job writes, which is data; the seed (the one-time configuration) and
the logs stay on the RAM mount, `noswap`, as ever. The cap is a filesystem's
size: a job that fills it gets an I/O error, never a full host disk; DIR
must have the cap free and 2 GiB to spare, or the run refuses to start, and a
directory on a tmpfs is refused. The profile's measured need is held against
the cap. `status` lists the scratch mounts; `clean` takes those of dead runs
away (unmount, loop device, image file). Raise `--disk-gb` with it: the VM's
own disk stays 24 GB by default, whatever the cap allows. On the HP the
scratch is `/scratch` (btrfs, ~412 GB free), `--scratch-gb 120`.

**Two features.** `go`: the pinned toolchain from go.dev/dl —
`PROFILE_GO_VERSION` (MAJOR.MINOR.PATCH) and `PROFILE_GO_SHA256`, the digest
the repository's own manifest names — verified, unpacked to `/usr/local/go`,
on every user's PATH, recorded in the manifest (`go_version`, `go_sha256`)
and in `/etc/ci-jobvm/go`. Never a distro's (Debian 13's golang-go is 1.24).
`docker`: `docker.io` **and `docker-cli`** (on Debian 13 docker.io is the
daemon alone; the CLI is a Recommends of it, and nothing here installs
recommends — found by the first build), `docker-buildx`, the daemon enabled at
boot, and **the runner user in the docker group — the one relaxation of "the
runner user is in no privileged group"** the owner allowed. No sudo, ever.
The daemon does the pulls, so the job VM's start-up script writes it a
systemd drop-in with this run's proxy port and restarts it; a pull goes
through the proxy, allowlisted and logged, like everything else. The daemon's
data root is the VM's disk — the run's layer, so with a scratch it is the
scratch.

**`image verify`, by feature.** With `docker`, the docker group is allowed and
the daemon must answer the runner user — the verification boot has no network
and needs none for that (`docker version` against the local socket). Without
it, a runner in any group but its own fails: the old rule, now explicit. Go is
held to the manifest's version (what the runner sees, and the image's record),
cgo enabled (the `-race` builds need it), and a hello-world build as the
runner user. Sudo never.

**The allowlist, with the step that needs each host (2026-12-27):**

| Host | Needed by |
|---|---|
| `proxy.golang.org`, `sum.golang.org` | every `go build` / `go test` step: test.yml `go-test`, `main-test`, `build-purity`, `deps-and-imports`; count-soak.yml; build-package.yml `compile-binaries`; repro-check.yml `binaries`, `path-parity`. `GOTOOLCHAIN=auto` fetches a toolchain through the proxy as well |
| `go.dev`, `dl.google.com` | the toolchain tarball the repository's manifest names (`packaging/build-inputs.json`; go.dev redirects to dl.google.com): repro-check.yml "Install pinned Go from manifest", selfhosted-probe.yml "Manifest toolchain fetch", and the image build's `go` feature |
| `storage.googleapis.com` | where a module download is served from: `proxy.golang.org` answers the `.zip` request with a redirect there (`/proxy-golang-org-prod/…`), which the go command follows. Measured: the repository's first `go build ./...` in a job VM was denied 20-odd such fetches and failed on them |
| `registry-1.docker.io`, `auth.docker.io`, `production.cloudfront.docker.com` | Docker Hub: the registry, its token service, and the host the blobs were served from — each the next refusal in the proxy's log during a real `docker pull alpine:3.20` in a job VM, added one at a time. Needed by build-package.yml (`docker pull alpine:3.20`, `docker run … alpine:edge`), happy-path.yml (`docker pull alpine:3.20`), and repro-check.yml path-parity's `docker build` (its FROM lines: golang:1.26.10-bookworm, debian:bookworm-slim). The exact CDN host, no wildcard: if Docker moves, the proxy log names the new one |

Not added, because the jobs that need them stay on GitHub's hosted runners:
`nodejs.org` and the npm registry (build-portal, contract-lint, repro-check
`packages`), PyPI and the playwright CDN (happy-path, router-happy-path-selftest,
spec-quote), the OpenWrt feeds and download hosts (repro-check `binaries`' feed
audit, package-ipk, package-apk), and the release channel's blossom mirrors
(publish-metadata, verify-publication).

**Not added, and the owner's call — the live Cashu mints.** The `tollwallet` and
`merchant` module tests (test.yml `go-test`) talk to third-party mints over
HTTPS: in a job VM the proxy refused `mint.minibits.cash` (46), `kashu.me`
(36), `mint.westernbtc.com`, `mint.macadamia.cash`, `mint.lnserver.com`,
`mint.cubabitcoin.org` (36 each) and the fixture names (`mint.example`,
`mint1.test`, `mint2.test`, `mint.test`, `testmint.example.com`,
`unreachable.test` — the last meant to fail). Every failing test says the same
thing — "error adding new mint: network connection issue during fetching active
keyset from mint" — and one says it in its own skip message: "This test requires
network access to real mints". So in the VM those two modules fail at the
egress boundary and for no other reason seen; whether six third-party live
services belong on a CI allowlist is a decision, not a measurement. Until it
is made, `go-test` on the HP fails those two lanes (seven of nine pass), or
the matrix is split.

**The budget question, answered without a push (2026-12-27 08:43Z).** The
repository's Actions have been stalled since 2026-08-27: 29 runs queued, none
completed. A runner was registered by hand for it — `run --repo
OpenTollGate/tollgate-module-basic-go --label tbmg`, and GitHub listed the VM
`online` with `[self-hosted, Linux, X64, ci-jobvm, ci-14b5ea2b, tbmg]`: the
registration works, the admin token is good — then the probe workflow was
dispatched from `main`: `gh workflow run selfhosted-probe.yml --ref main` →
**`HTTP 422: Actions has been disabled for this repository.`** No run was
created. The repository's own setting reads `enabled: true`
(`actions/permissions`), so the switch is at the organization's level — not
readable with this token (not an org admin) — which is what a billing block on
the org looks like. A self-hosted runner does not get past it: the dispatch is
refused before any job exists. That is the owner's billing decision to make;
the factory tore down cleanly (runner deregistered, 0 VMs).

**Measured on the HP (2026-12-27), local mode ("no GitHub"), the layer on a
120 GiB scratch and a 100 GB VM disk:**

| | |
|---|---|
| the image | `tollgate-module-basic-go` layer on the core — `features=go docker`, `go_version=1.26.10` — 194 MB, about 2 min 40 s; the build VM's egress: `deb.debian.org` ×3, `go.dev` ×1, `dl.google.com` ×1, nothing refused. Verification boot: `go go version go1.26.10 linux/amd64`, `CGO_ENABLED=1`, `docker 26.1.5+dfsg1`, `overlay2`, `runner groups runner docker`, `sudo group 0` |
| the repository's own build and tests (`go build ./...` in `src`, then `go test ./... -count=1 -race` per module of test.yml's matrix, then the main package with `-tags testenv`) | build 33 s; 7 of 9 modules `ok` (config_manager 17 s, utils 1 s, tollgate-cli 11 s, lightning 1 s, tollgate_protocol 2 s, valve 11 s, wireless_gateway_manager 9 s), `tollwallet` 60 s and `merchant` 343 s FAIL on the mints (above); the main package `ok` 21 s; VM wall 547 s; layer 1016 MiB on the scratch, its most 1005 of 122880 MiB; 353 egress decisions, every refusal a mint |
| Docker | `docker pull alpine:3.20` 14 s, `docker run --rm alpine:3.20` ok, and the repository's own `tests/cloud-lab/Dockerfile.tollgate --target builder` built in 59 s (its `-o /tmp/out` client export then failed on a read-only module-cache path — a BuildKit local-export quirk of Debian's 0.13.1, the path-parity job's own; the image built); VM wall 87 s; layer 1596 MiB, the scratch's most 1585 of 122880 MiB; 20 decisions — `registry-1.docker.io` ×9, `production.cloudfront.docker.com` ×5, `auth.docker.io` ×2, `proxy.golang.org` ×3, `storage.googleapis.com` ×1 — none refused. The daemon was proxied through the run's own port and restarted by the VM's start-up script (`docker daemon proxied through 10.0.2.100:<port>`) |
| the cap bites on disk | `dry-run --scratch-gb 1`: the fill probe wrote 768 MiB and got `Input/output error` under the cap (the host saw 990 of 1024 MiB), `VERDICT: PASS`; `--scratch-gb 120`: 2048 MiB without failure (2073 of 122880), `VERDICT: PASS`; both unmounted, image file and loop device gone |
| the budget question | answered without a push, above |

Local mode now keeps the proxy's decisions (`$CI_JOBVM_STORE/logs/<vm>-egress.log`)
and names every refused host in a note: the measurement an allowlist entry must
come from. The profile has no row in `tools/ci-jobvm-need.tsv` yet — a row
names a GitHub run; the local measurements are here.

### Labels name the kind of VM, not the machine (owner decision 2026-12-27)

A job asks for a **kind** of VM and never for a machine:

```yaml
runs-on: [self-hosted, ci-jobvm, rust]     # python, go, … — tools/ci-jobvm-kinds.tsv
```

`ci-jobvm` says "a ci-jobvm VM"; the kind says which image. `run --kind rust`
registers the kind right after the session label — `[self-hosted, Linux, X64,
ci-jobvm, <session label>, <kind>, <standing label>?, extras]` — and the kind
picks the image: **the repository's own layer when exactly one serves the kind**
(its exact cargo tools, its crates cache — so `tollgate-s3-rs`'s and
`cdk-walletd`'s layers serve `rust` in their own repositories), **else the
kind's own image**, the profile the kinds table names: `rust` → the core, `python`
→ the ops layer, `go` → the Go + Docker image. An image's kinds are read from
its manifest or derived from what it carries (the rust feature serves `rust`,
`go` serves `go`, python3 serves `python`). None to boot, or two serving the
kind, is refused saying why. A kind is a runner label this host knows.

The standing label (`--standing-label hp-tg01`) stays what it was — a
machine's own label, for debugging — and **no workflow has to name it**: the
watcher no longer keys on it. It keys on `ci-jobvm` + exactly one known kind.

**The watcher, by kind.** Every tick, each repository's queued jobs are
sorted: a job is ours when its labels carry `ci-jobvm` and exactly one kind
this host knows; counted by kind. For each kind with jobs and no factory
running for that **(repository, kind)**, one factory is started — `run --repo
R --jobs <count> --kind K` — so jobs of different kinds queued in one
repository never starve each other: one factory per repository per kind, each
with its own lock and log, and they may run side by side within `--max-vm`
(default 2 job VMs on a host — each takes its VM memory); beyond that a tick
defers, and the jobs wait in GitHub's queue. A factory counts from the moment
it exists — its VM takes seconds to appear in `ps`. A job that names `ci-jobvm` with
no kind, or two kinds, is logged as odd and never started for; a job without
`ci-jobvm` is nothing of ours. A factory for the repository started by hand
(one holding none of the watcher's locks) still blocks that repository —
conservatively, for every kind. Everything else of the watcher is as before:
fail closed on the credential and on API errors, `status` and `stop` by
(repository, kind). GitHub's subset rule still applies: a job asking for
fewer labels matches any runner that has them.

### Running the CI by hand when GitHub will not (owner direction 2026-12-27; `tools/ci-manual.sh`)

OpenTollGate has Actions disabled for the whole organization. The same job VMs
run the CI anyway — by hand, on the HP — and the result goes to the pull
request, to Blossom, and to the scratch:

- **One run** (`run --repo R --pr N | --ref REF`): the head sha is fetched into
  a worktree of a mirror (never a moving branch); ONE job VM — `ci-jobvm.sh
  shell`, the kind's image or the repository's own layer, the layer on the
  scratch, **`shell --artifacts FILE`** (a second serial port, the one the
  runner logs leave by: the VM writes one `tar.gz` of `.ci-out/` and the host
  reads it back as bytes — extracted as root on the host only when it is a
  tar of plain files and directories under `.ci-out/`: no link, device or
  fifo member, nothing absolute or climbing; the archive is written by the
  pull request's code) — runs the jobs
  one after the other, each with its log, exit code and seconds. Results are
  read from the console (`CI_MANUAL: job …` lines). An isolation probe runs
  first in every VM and is said on the console (first run: `host rc=7 lan rc=7
  direct rc=6 proxy rc=0`).
- **Jobs**: `--jobs 'name=cmd'` or a TSV file; else the repository's own — for
  tollgate-module-basic-go, test.yml's go-test matrix and main-test with their
  flags (two modules talk to live Cashu mints the VM cannot reach: said, not
  run) and the release lane's five targets with its own ldflags, version fence
  and SHA256SUMS.
- **Blossom** (durable hand-out copy): every artifact in parts of at most
  90 MiB (the server's maximum is 100 MiB) and one archive of the logs, uploaded
  with `nak` from the build root — the key read from a file, passed in the
  environment of one shell, never printed, never in a VM — at least one server
  per file; a file not taken is kept and marked. Every URL is
  `https://<server>/<sha256>`, and the sha256 recorded is the file's own,
  held against what the server names before it is written down (a server
  that refuses a file, or names another sha256, is said on standard error —
  never read back as a URL). The logs archive carries the job script with
  the host's own two probe addresses withheld. A PASS only: nothing of a run
  that did not pass is uploaded.
- **The report — asymmetric (owner ruling 2026-12-27, Amperstrand/ops
  `state/decisions.tsv`: an automated harness posts only a positive result with
  positive evidence; a FAIL is never posted automatically).** A run PASSES only
  when every job exited 0, the VM exited 0, every job the VM was started with
  has its result and the script reached its own last line (a run cut short
  must not read as "the rest passed"), and every artifact and the logs were
  published with their sha256 recorded. A pass is posted: a commit status on
  the head sha (`ci-hp/<repo>`, `success`) and ONE comment from a fixed
  template — commit, per-job table with seconds, artifacts by target device
  with sha256, URL and a fetch-and-verify line, the line that says this ran on
  the HP outside GitHub Actions — and the comment **quotes what it did not
  write**: the pull request's title and the artifact names are escaped, so a
  mention, a link or HTML in them acts as nothing under our account.
  Anything else — a failing job, a non-zero VM exit, no results, a results
  list that is not whole, a publish that did not complete, a timeout, a
  transport failure — is **held**: nothing is posted and nothing
  published; the comment as it would have been is `HELD.md` in the run
  directory, the queue row says `held` (not `done`, and never run again by the
  queue), and `/scratch/ci-manual/HELD.tsv` has one line per held run (when,
  repository, PR, sha, why, run directory, posted). Review it, then
  `post-held --repo R --run DIR` posts it by hand — the one way a failure ever
  reaches GitHub from this tool; `status` lists the held runs not yet posted.
  `post --run` re-posts a PASS whose report did not go out, and refuses a run
  that did not pass. `--dry-run` prints the comment instead and posts nothing
  (a pass is published all the same, so what it prints carries real URLs).
- **Only our own projects** (owner's ruling 2026-12-27: "we only do automated
  verdicts on opentollgate and amperstrand projects. never other repos"):
  `tools/ci-jobvm-orgs.txt` names the organisations (one per line) that
  `ci-manual.sh` (every run, publish and post path — `republish`, which names
  no repository, holds the run's own record to it), `ci-jobvm-watch.sh`
  (before it polls, registers or boots) and `ci-jobvm.sh run --repo` accept;
  a repository outside them is refused in one line, naming itself and the
  list, and nothing is fetched, booted, published or posted.
- **The kill switch**: the poster refuses outright unless
  `~/.config/ci-jobvm/POSTING_ENABLED` exists — inside the HP's build root
  `/root/.config/ci-jobvm/POSTING_ENABLED` (`CI_MANUAL_POSTING_ENABLED` names
  another path). Without it a passing run is held too, unpublished. Remove the
  file and nothing leaves the machine, whatever a queue or a workflow does.
- **The queue** (`--all-prs`): every open PR newest first, one VM at a time,
  the state in `queue.tsv` after each. A stop loses nothing: the PR in flight
  keeps its `running` row and the next call takes it again. A held run is
  recorded held, not retried — and so is a PR the queue itself dies on (one
  that will not resolve, a sha that will not fetch), with the reason, instead
  of being taken again at the top of every later list. `post-missing` gives
  passed runs their missing comment; `render` shows a comment; `republish`
  publishes again.
- **Scratch**: `/scratch/ci-manual/<owner>-<name>/<sha>/<timestamp>/`;
  `prune` — older than 14 days, beyond the newest 10 per repository, and the
  oldest run directory first while the scratch is over 60 % full (run
  directories only: a mirror's own directories are never taken).
- **Device → target**, by evidence from the bench registry
  (`conwrt-bench/registry/devices/*.yaml`): `arm64` = mt3000 (filogic, aarch64)
  and ex5700 (MT7986A, aarch64_cortex-a53); `armv7` = ws3915i (IPQ4019,
  arm_cortex-a7); `mipsle-softfloat` = x1860 (MT7621A) and nr7101 (MT7621,
  ramips/mt7621); `mips-softfloat` and `amd64`: built by the repository, no
  device on the bench.

Measured on the HP (2026-12-27, PR #1350): nine jobs green — main-test 48 s,
five targets 104 s; 25 files handed out (105 MB); 16 published to Blossom in
29 s; one binary fetched back from outside and sha256-verified.

### Posting to public repositories (owner ruling, 2026-12-27)

**Where:** an automated verdict is posted only on a repository of
`OpenTollGate` or `Amperstrand`, never on any other — no automated comment,
status, check run or review from a script or a harness on an upstream or a
third-party repository (a finding there is a hand-written comment under the
human gate). **How:** a script may post only a **positive** result, and only
with positive evidence; a **FAIL is never posted automatically**. Any
non-pass — a mismatch, a transport error, a timeout, an incomplete or
unparseable run — is UNVERIFIED: it goes to a private ledger and is posted
only after a reviewed reproduction with a hand-run on the target. One
comment per thread, never one per device or per attempt. Every automated
poster carries a kill-switch file and refuses to post without it.

The incident behind it: on 2026-12-27 a different harness (the tgtest
campaign) posted five false FAILs on OpenTollGate pull requests — a verdict
taken from an incomplete run, and an output parser validated on one device
applied to another. Editing a comment notifies nobody, so a false FAIL
already mailed cannot be undone; the owner had them deleted.

In this tooling the rule is code. `tools/ci-jobvm-orgs.txt` is the list:
every run, publish, post and poll, and `ci-jobvm.sh run --repo`, refuses a
repository outside it before anything is fetched, booted, published or
posted. `ci-manual.sh` computes its verdict before anything leaves the
machine, and a pass needs every piece of evidence (above); anything else
is **held** — `HELD.md` in the run directory, a `held` row in `queue.tsv`,
a line in the private ledger `HELD.tsv` — and leaves by hand only
(`post-held`, after review). It posts one comment per run
(`comment.posted` keeps `post-missing` from a second), quotes what it did
not write, and the one place anything is posted refuses without the kill
switch `~/.config/ci-jobvm/POSTING_ENABLED`.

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
  re-establishes it automatically. Amended on the HP (2026-12-27, section 7,
  "JIT on the HP"): there `/toolchain/ops-ci/start.sh` brings it up — still by
  hand, after a reboot; a boot hook in the signed image is not done. The
  watcher itself never brings it up.
- The watcher (2026-12-27) is proven on one machine, the HP: a repository and
  one kind end to end, the `stop` against a live factory, and two
  repositories deciding within seconds of each other — which ran three VMs
  at once before `--max-vm` counted a tick's own starts, and before it
  counted a factory whose VM is not in `ps` yet (both counted since; the
  second by the self-test only). Not yet seen: two kinds of one repository
  side by side — until this review the watcher took its own factory for one
  started by hand, so a repository's second kind waited for the first
  kind's factory to exit (fixed; held by the self-test with stand-in
  processes, not yet seen on the HP); a job that never gets a runner
  (`--jobs` counts it, and the factory keeps a VM for it until the idle
  timeout replaces it and the max lifetime ends the run); a run that is
  `in_progress` with a later job queued (looked into, never observed); the
  hub peer is in the hub's conf since the same day — a hub reboot has not
  proven it. And a job the
  watcher's `stop` interrupts stays `in_progress` on GitHub, its runner
  `offline busy=true`, until GitHub's own lost-runner timeout concludes it —
  the VM and the layer are gone at once on our side (measured 2026-12-27:
  still `in_progress` seven minutes after the stop).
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
