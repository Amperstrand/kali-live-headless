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
GitHub job  ──(waits for a runner labelled ci-jobvm)──►  job VM (QEMU/KVM)
                                                        │ boots a copy-on-write layer of a golden image
   factory (started BY HAND) ── mints a one-time  ──────┤ registers with that configuration
                              runner configuration      │ runs exactly ONE job, powers off
                                                        └─ the layer is deleted
```

What a job cannot do, by construction:

| Property | How | Evidence |
|---|---|---|
| reach the host, the site LAN, or the internet directly | QEMU user networking, `restrict=on` | from the VM: a direct connection to GitHub, to the host, to the LAN gateway all fail (`rc=6`, `rc=7`), by name and by address |
| reach anything not on the allowlist | the only way out is `tools/ci-jobvm-egress.py` (QEMU `guestfwd`): HTTP CONNECT / absolute-URI proxy, host-name allowlist, every decision logged | `https://example.com` through the proxy: refused (403 over http, failed tunnel over https); `metadata.ftp-master.debian.org`: refused 44 times inside a build |
| become root in the VM | the runner user is in no privileged group | `image verify`: `runner groups runner`, `sudo group 0` |
| leave anything behind for the next job | layer and seed live in tmpfs and are deleted at exit; the one-time registration deregisters itself | after every job: 0 layers, 0 VMs, GitHub lists 0 runners |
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
| `tools/ci-jobvm.sh` | the factory: `image base`, `image build`, `image verify`, `image info`, `image script`, `dry-run`, `run`, `status`, `clean`, `net-*`, `--self-test` |
| `tools/ci-jobvm-egress.py` | the egress proxy (Python 3, standard library only) |
| `tools/ci-jobvm-allow.list` | the default allowlist: GitHub's documented hosts, Debian, Rust |
| `tools/ci-jobvm-profiles/<project>.sh` | what a project's job VM needs: feature flags and the dependencies it adds. `core.sh` is the shared core; every other is a layer on it |

### The images: a core, and one layer per project

A **profile** is what a project declares about its job VM — nothing more:

```sh
PROFILE_NAME=tollgate-s3-rs
PROFILE_LAYER=project
PROFILE_FEATURES="rust pcsclite cargo-tools"      # feature flags
PROFILE_CARGO_INSTALL="cargo-deny cargo-audit"    # a dependency the project adds
```

Features are defined once, in the tool (`rust`, `cargo-tools`, `pcsclite`,
`crates-cache`); an unknown name is refused. Versions are declared only
where a project differs from the fleet: an empty `PROFILE_RUST_TOOLCHAIN`
means the core's; an exact version means this project's own, installed in
its layer beside the core's and made the default — so a job needs no
network for it. `PROFILE_RUST_EXTRA_TOOLCHAINS` adds more;
`PROFILE_RUST_COMPONENTS` and `_TARGETS` add to the core's.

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
built on. A manifest next to each image records every input and the
image's own SHA-256.

Every build ends with `image verify`: the captured image is booted the way
a job boots it (layer in tmpfs, no network at all) and checked against
its own manifest — the runner's listener starts; the toolchain,
components, targets and tools are there; the runner user has no sudo.
That check is the gate, and it has earned it: the first core built this
way was refused for lacking the components and target it claimed (a
quoting slip that installed a bare toolchain).

The listener check *inside the build VM* is informational. It aborted in
the five builds made with the old script; with the current one it
answers — and the old form also answers on every fresh boot since. So the
cause was never the command, but something about those build VMs; it has
not been identified.

### The one-time registration

`POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig` returns an
`encoded_jit_config`; the VM runs `./run.sh --jitconfig <value>`, which
registers, serves one job, deregisters and exits. The value is good for one
registration and is never written outside tmpfs or passed as a process
argument (it travels on stdin into the seed ISO).

The call needs a token with administration rights on **that one repository**.
On the prototype host the factory uses the operator's own `gh` login — or,
better, `CI_JOBVM_GH_TOKEN` (or `CI_JOBVM_GH_TOKEN_FILE`): a fine-grained
token limited to the one repository (Administration: write). The credential
stays with the factory; a job VM only ever gets its one-time configuration.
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
tools/ci-jobvm.sh image base                               # once: download + verify the base
tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/core.sh        # once: the core
tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/micronuts.sh    # per project: a layer on it
tools/ci-jobvm.sh image script --profile tools/ci-jobvm-profiles/micronuts.sh   # what its build VM runs
tools/ci-jobvm.sh image verify                              # boot the captured image and check it
tools/ci-jobvm.sh dry-run                                   # probe a job VM's isolation, no GitHub
tools/ci-jobvm.sh run --repo Amperstrand/micronuts --jobs 1  # BY HAND: one VM, one job, gone
tools/ci-jobvm.sh status --repo Amperstrand/micronuts
tools/ci-jobvm.sh clean --repo Amperstrand/micronuts        # after a crash
tools/ci-jobvm.sh net-down                                 # when no VM and no factory is running
```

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

`run` keeps one job VM waiting; a job that is already queued is picked up
within seconds. With `--jobs N` it repeats: after each job the VM is destroyed
and a fresh one is started. `--idle-timeout` (default 1800 s) removes a VM
that waited that long without a job. One job at a time in the prototype.

Jobs address the lane with:

```yaml
runs-on: [self-hosted, Linux, X64, ci-jobvm]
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
| layer cost per job | tens of MB in tmpfs |
| runner online → job assigned | < 30 s when a job is already queued |
| job with all traffic through the hub (same firmware-build job) | 78 s; GitHub stored its log (535 lines); the hub's CI-tunnel counters moved ~6.7 MB |
| core image (system, runner, Rust 1.99.0 + rustfmt + clippy, the Cortex-M target) | 0.94 GiB, build 5 min, once |
| project layers on the core: `tollgate-s3-rs` / `micronuts` | 0.13 GiB (6 min: two cargo tools compiled) / 0.36 GiB (3 min, with a crates cache) — as standalone images they were 1.1 and 1.26 GiB |
| jobs on the three-level chain (job layer → project → core), image found by repository | as fast as on a standalone image: fmt 11 s, test 70 s, clippy 55 s, audit 33 s, deny 24 s |
| second project, `tollgate-s3-rs` (its first image, standalone: 1.1 GiB, build 10 min incl. `cargo-deny` + `cargo-audit`) | 5 jobs (fmt, clippy, test, deny, audit), one VM each, 11–69 s job time, 30–88 s VM lifetime; all five in ~5 min, one at a time, cold caches; afterwards 0 layers / 0 VMs / 0 runners |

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

QEMU runs with a seccomp filter on its system calls, with memory merging
switched off and guest memory kept out of core dumps (2026-12-05; the
verification boot and the dry run pass under it).

Adding a host is a decision: every entry is a way for untrusted code to talk
out. Do it per project and per factory run — `CI_JOBVM_ALLOWLIST`, a copy of
this list with the additions (section 3) — not in the default list.

## 7. Trigger policy (owner decision, 2026-12-04)

CI on our hardware is never automatic. Two things are true at once:

- the factory is started **by hand** (`ci-jobvm.sh run`); without it a job
  on the lane simply waits — for up to 24 h, then fails;
- the lane workflow is limited to same-repository pull requests and
  `workflow_dispatch`.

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
| layers | tmpfs | tmpfs (`ram-store`) |
| registration token | the operator's `gh` login | a fine-grained token for the one repository, entered at boot, never persisted |
| the tunnel | `wgci` inside a namespace: created and brought up in the host's namespace (its UDP socket reaches the hub over the site uplink), then moved in; this host's key is `/etc/wireguard/wgci.key` | the same shape with a key derived per boot; the stick's own `wg0` stays what it is |
| VM lifecycle | QEMU command line | `virsh` (`vm-deploy`'s domain shape), one domain per job |

The same three properties carry over unchanged: one VM per job, one-time
registration, deny-by-default egress with a log.

## 9. Known gaps

- One job at a time; a warm pool (one idle VM plus one starting) is not
  implemented.
- Without `CI_JOBVM_GH_TOKEN` the factory registers runners with whatever `gh`
  is logged in as — on the prototype that is the operator's own login, which
  is far more than a factory needs. The token is the right credential; it is
  not minted yet.
- The listener check inside the build VM aborted in the five builds made
  with the old script and answers with the current one; the cause was never
  identified (section 2). The verification boot gates an image.
- A project needing a different Rust version declares it in its profile; it
  cannot yet say "the repository's own `rust-toolchain.toml`", so the pin
  exists in two places for such a project.
- One core image (0.94 GiB) plus 0.13–0.36 GiB per project on the host's disk.
- Fork pull requests are not wired up: the lane workflow only runs for
  same-repository pull requests and dispatch.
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
  toolchain, and the image does not read it: a pull request that adds or
  changes that file runs a toolchain `image verify` never saw (review,
  2026-12-05). The profile should take the version from the repository, and
  the job should assert that the active toolchain is the image's.
- The manifest is not yet every input: `cargo install` pins no `--version`,
  apt versions are not recorded, and the crates cache follows a branch name.
- The runner's own `_diag` logs die with the VM; the serial console and
  GitHub's job log are all that remains of a failed job.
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

