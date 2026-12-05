# CI in throwaway VMs — one VM per job (`tools/ci-jobvm.sh`)

Status: **prototype, proven on one host (2026-12-05).** Not yet part of the
stick image; the stick path is designed but not run (section 7).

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

What it does **not** protect against: a bug in QEMU/KVM on the host (the
usual VM-escape caveat), and whatever the allowlist permits. Keep the host
worth compromising off the VM host, or accept the risk knowingly.

## 2. Pieces

| File | Role |
|---|---|
| `tools/ci-jobvm.sh` | the factory: `image base`, `image build`, `image verify`, `image info`, `dry-run`, `run`, `status`, `clean`, `--self-test` |
| `tools/ci-jobvm-egress.py` | the egress proxy (Python 3, standard library only) |
| `tools/ci-jobvm-allow.list` | the default allowlist: GitHub's documented hosts, Debian, Rust |
| `tools/ci-jobvm-profiles/<project>.sh` | what a project's golden image contains (packages, toolchain, crates cache, pinned runner) |

### The golden image

Built from the Debian 13 cloud image, **SHA-512 pinned in the script** (the
directory publishes a `SHA512SUMS` but no detached signature; the pin was
taken over TLS on 2026-12-05). The build VM runs on the same restricted
network as a job VM — `apt`, `rustup` and `cargo` all go through the proxy —
and installs what the profile lists. `actions/runner` is verified against the
digest GitHub publishes for the release asset. A manifest next to the image
records every input and the image's own SHA-256.

Every build ends with `image verify`: the captured image is booted the way a
job boots it (layer in tmpfs, no network at all) and checked — the runner's
listener starts, `rustc` and targets, the runner user has no sudo.

### The one-time registration

`POST /repos/{owner}/{repo}/actions/runners/generate-jitconfig` returns an
`encoded_jit_config`; the VM runs `./run.sh --jitconfig <value>`, which
registers, serves one job, deregisters and exits. The value is good for one
registration and is never written outside tmpfs or passed as a process
argument (it travels on stdin into the seed ISO).

The call needs a token with administration rights on **that one repository**.
On the prototype host the factory uses the operator's own `gh` login. For the
stick: a fine-grained token limited to the one repo, entered at boot
(section 7).

## 3. Runbook (prototype, QEMU directly on a host)

Needs root (KVM, tmpfs), `qemu-system-x86_64`, `qemu-img`, `genisoimage`,
`nc`, `socat`, `python3`, `gh` logged in as a repository admin. Disk: ~2 GB
for base + golden; RAM: the VM's memory plus a little.

```sh
tools/ci-jobvm.sh --self-test                              # no root, no VM
tools/ci-jobvm.sh image base                               # once: download + verify the base
tools/ci-jobvm.sh image build --profile tools/ci-jobvm-profiles/micronuts.sh
tools/ci-jobvm.sh image verify                              # boot the captured image and check it
tools/ci-jobvm.sh dry-run                                   # probe a job VM's isolation, no GitHub
tools/ci-jobvm.sh run --repo Amperstrand/micronuts --jobs 1  # BY HAND: one VM, one job, gone
tools/ci-jobvm.sh status --repo Amperstrand/micronuts
tools/ci-jobvm.sh clean --repo Amperstrand/micronuts        # after a crash
```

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

## 4. Measurements (ai-legion, i9-10900KF, 2026-12-05)

| | |
|---|---|
| job VM boot to guest script | 5.6–9.0 s (4 vCPU / 4 GB from the golden image) |
| dry run: boot → probes → poweroff → layer deleted | 12 s |
| job `micronuts` firmware-build (273 crate compilations, release build 33 s, clippy) | 74 s job, 120 s VM wall |
| golden image | 1.26 GiB on disk, 24 GiB virtual; build 6 min |
| layer cost per job | tens of MB in tmpfs |
| runner online → job assigned | < 30 s when a job is already queued |

## 5. The egress allowlist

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

Adding a host is a decision: every entry is a way for untrusted code to talk
out. Do it per project, in the workflow's own allowlist copy (`--allow`), not
in the default list.

## 6. Trigger policy (owner decision, 2026-12-04)

CI on our hardware is never automatic. Two things are true at once:

- the factory is started **by hand** (`ci-jobvm.sh run`); without it a job
  on the lane simply waits — for up to 24 h, then fails;
- the lane workflow is limited to same-repository pull requests and
  `workflow_dispatch`.

For fork pull requests the `if:` in a workflow is convenience, not the
boundary (a fork's author edits the file): the boundary is the per-job VM and
the allowlist. To run a fork's code at all, gate it on a maintainer label in
a `pull_request_target`-style trusted workflow — not implemented.

## 7. The stick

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
| VM lifecycle | QEMU command line | `virsh` (`vm-deploy`'s domain shape), one domain per job |

The same three properties carry over unchanged: one VM per job, one-time
registration, deny-by-default egress with a log.

## 8. Known gaps

- One job at a time; a warm pool (one idle VM plus one starting) is not
  implemented.
- No hardware passthrough (`hostusb`/`vfio`): a job cannot touch a board.
- The prototype host's own networking is untouched, which also means its
  egress is the site uplink — not a tunnel.
- The `runner` user's home (`~/.cargo/registry`) is the only cache; each job
  starts from the same golden image, so there is no per-PR cache.
- The runner is pinned to 2.338.2; GitHub stops assigning jobs to a runner
  version 63 days after a newer release. Rebuild the image (bump the profile).
- `config.sh --check` is not a check in runner 2.338.2 (it is the interactive
  setup); the tools do not call it.
