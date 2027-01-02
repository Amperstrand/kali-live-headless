# `tools/ops-ci/` — bringing a CI runner host up (HP TG01)

The two scripts the HP TG01 (`hp-tg01-01`, HP1) is brought up with after
every boot, BY HAND, as root — the repository's copy of what is installed
at `/toolchain/ops-ci/` on the host (everything outside `/toolchain` and
`/scratch` is lost at reboot, so there is no boot hook yet). They are the
installed ones but for one comment line of `start.sh`: the installed one
names this machine's own address in the CI tunnel, the copy here says
"this machine's own /32" instead — this repository is public
(`AGENTS.md`, "Public-repo hygiene").

| script | on the host | does |
|---|---|---|
| `start.sh` | `/toolchain/ops-ci/start.sh` | binds, clock, tunnel, the watcher (`--no-watch`: the first three only) |
| `stop.sh` | `/toolchain/ops-ci/stop.sh` | the watcher first — it tears down the factories it started and waits for them — then the tunnel; leaves the binds |

They run only on the host, against `/toolchain/ops-ci/`: `enter.sh`,
`env.sh`, `status.sh`, `logs/` and the checkout `kali-live-headless/`
beside them (the host's own; not this directory's). The watcher they
start is that checkout's `tools/ci-jobvm-watch.sh` — the just-in-time
watcher of PR #110. On `main` the factory `tools/ci-jobvm.sh` alone
exists, and it takes no `--max-vm`. Neither script has a `--help`: read
it here, or `status.sh` on the host.

## Install — by hand, on the host, between jobs

```sh
install -m 0755 tools/ops-ci/start.sh tools/ops-ci/stop.sh /toolchain/ops-ci/   # never while a job VM runs
```

A replaced `start.sh` takes effect at the watcher's next start:
**restart between jobs, never while a job VM runs** (`stop.sh`, then
`start.sh`).

## The watcher's environment (`start.sh`)

Read by `start.sh` on the host, in the environment of the call — a host
sets a value there, never by editing the installed file:

| variable | default | what |
|---|---|---|
| `CI_JOBVM_MAX_VM` | `2` | the most job VMs the watcher runs on this host at once (its `--max-vm`) |
| `CI_JOBVM_INTERVAL` | `90` | seconds between the watcher's polls (its `--interval`) |
| `CI_JOBVM_REPOS` | see `start.sh` | the repositories watched (`--repo` each) |
| `CI_JOBVM_LABEL` | `hp-tg01` | the standing machine label |
| `CI_JOBVM_SCRATCH_GB`, `CI_JOBVM_DISK_GB` | `120`, `100` | the capped, disk-backed scratch the job VMs' layers go to, and a VM's disk |

`CI_JOBVM_MAX_VM`'s default `2` is HP2's, and HP2 stays at 2 — the plain
call. **HP1 runs 3**: the owner's word of 2027-01-02 ~10:44Z
(Amperstrand/amperstrand-ops#841: "RAISE HP1's watcher to --max-vm 3
(restart between jobs, never while a job VM runs; HP2 stays at 2)"):

```sh
CI_JOBVM_MAX_VM=3 /toolchain/ops-ci/start.sh        # HP1; every boot, by hand
```

As installed, the `--interval` and `--max-vm` lines sit inside the
scratch `if`: with `CI_JOBVM_SCRATCH_GB=0` neither is passed, and the
watcher's own defaults hold (300 s, 2 VMs). Reported on #841; not
changed here.

## What is private stays out

The scripts read no key and no token. The WireGuard key is the factory's
to read (`tools/ci-jobvm.sh net-up`, inside the chroot, from the path
`docs/ci-jobvm.md` names); the GitHub token is the factory's too
(`CI_JOBVM_GH_TOKEN` or `CI_JOBVM_GH_TOKEN_FILE`, `docs/ci-jobvm.md`
section 2), handed to each `gh` call's environment and never put into
the shell's. Nothing in this directory takes a literal value of either.
