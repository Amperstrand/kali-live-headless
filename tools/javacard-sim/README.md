# tools/javacard-sim — the slot service of the javacard image

The image's copy of Amperstrand/amperstrand-ops `tools/javacard-sim-runner`
(`javacard_sim/`, at `78872c4`, 2026-12-27): the Oracle Java Card simulator
behind a private pcscd, in its own namespaces, with GlobalPlatformPro through
it. **amperstrand-ops is the source of truth**; a change to what a lane is is
made there and copied here, never here alone. Nothing of Oracle is in this
directory: the kit is a licensed input (`docs/ci-jobvm.md`, "A licensed
input: the Oracle kit") and reaches a VM only after the boot.

| file | what it is |
|---|---|
| `javacard_sim/` | the eight files of the runner, byte for byte as they are at `78872c4`, but for one line of `lane.py` (below) |
| `javacard_sim/slot.py` | this repository's one addition: ONE slot of the farm brought up at a VM's boot and lent to the job as a PC/SC socket |
| `javacard-slot.service` | the unit that runs it, before cloud-final (the runner and the job start after it has ended — ready or not, and the card wait is 45 s so that it always ends inside the factory's 120 s boot window; a lane that does not come up leaves its last lines in `status.json`) |
| `slots/vjc-satochip-0.16-0.2.json` | the farm's manifest of the default slot, byte for byte (amperstrand-ops `reports/javacard-farm/slots/`, `tools/javacard-farm` at `7dd7ca4`), the image's `/usr/share/javacard-slots/` |

`test/javacard-hook/test_javacard_sim.py` pins every file's sha256 — the
upstream digest and this copy's — and tries the pure parts of `slot.py` with
no root and no network.

## The one edit: `lane.py`, its `LANES_ROOT`

```python
LANES_ROOT = Path("/run/pcscd-lane-jcdk")                                   # as it is there
LANES_ROOT = Path(os.environ.get("JAVACARD_SIM_LANES_ROOT") or "/run/pcscd-lane-jcdk")   # here
```

Why it bites: `assert_lane_socket()` refuses any socket not under `LANES_ROOT`
(or `$TMPDIR/javacard-sim`), and `gp.lane_env()` calls it for every `gp` call
— so a lane under `/run/javacard/` could never be talked to through `gp.py`.
The variable is read when the module is first imported, so `slot.py` sets it
before (`lane_module()`), then checks that the module's root is the slots'
directory. Nothing else is edited: `Kit(root=...)` takes the kit as the seed
disc gave it; `SimLane(workdir=...)` makes the slot's directory the lane's;
`gp.GP` is `/usr/local/bin/gp`, where the javacard hook puts it.

## What the slot does with the lane (`slot.py`)

- `up()` refuses a workdir that exists and is not empty, so during the
  bring-up there is no `status.json` — the consumer polls through that
  ("no status.json yet"). A stale directory is removed first; an earlier
  lane is taken down by its recorded pids.
- `up()` makes its workdir 0700, root's. The consumer wants
  `/run/javacard/<slot>/pcscd.comm` and `status.json` beside it, usable by
  `runner`: after `up()`, the directory is 0755, the socket 0660 and
  `runner`'s, the logs and pid files 0600.
- The inner supervisor restarts a dead simulator as a factory-fresh card
  (for `recycle()`), silently. Not edited: a recycled simulator has no
  applet, and the job's first SELECT says 6A82.
- `down()` removes the socket and the pid files and leaves the directory —
  what `stop` wants. `destroy()` is never called (it would take status.json
  with it).

```
python3 -m javacard_sim.slot [--manifest PATH] [--kit DIR] [--slots-dir DIR] [--proxy URL] [--timeout S] start | stop | status
```

`start` ends with `/run/javacard/<slot>/status.json` — `ready: true` with
`slot`, `reader`, `pcsc_socket`, `manifest_sha256`, `cap_sha256`, `gp_list`;
or `ready: false` with `reason`. No kit on the seed disc is exit 0 (nothing to
lend) unless `JAVACARD_SLOT_REQUIRED=1`. The consumer's side of the contract
is Amperstrand/specte-rs `rust/board/tools/jcslot/` (`README.md`,
`JOB-VM.md`).
