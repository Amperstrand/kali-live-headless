#!/usr/bin/env python3
"""javacard_sim.slot: ONE slot of the farm, lent to a job VM as a PC/SC socket.

This repository's one addition to the copy of amperstrand-ops
tools/javacard-sim-runner (README.md beside this package): what brings a slot up
at a VM's boot, as root, for a job that cannot bring one up itself.

    python3 -m javacard_sim.slot [--manifest PATH] [--kit DIR] [--slots-dir DIR] [--proxy URL]
                                 [--timeout S] start | stop | status

start: the manifest of the slot (`amperstrand.javacard.slot/v1`, the farm's
reports/javacard-farm/slots) is checked and its bytes hashed; the Oracle kit is
taken off the seed disc (the image's ci-jobvm-licensed: --licensed jcdk=DIR put
it there) or named by --kit, and javacard-kit-check (eleven entries) and
Kit.require() (six) pass; every CAP of the manifest is fetched from its own
url by curl, through the job's egress proxy, and verified against the
manifest's sha256; a lane comes up in <slots>/<id> — the simulator and a
private pcscd in their own namespaces (lane.py) — its socket is given to the
job user, and the CAPs are loaded and the manifest's instances installed
through GlobalPlatformPro, the form scenarios/lifecycle.py proved
(install_all); then status.json is written, whole by one rename:

    {"ready": true, "slot", "reader", "pcsc_socket", "manifest_sha256",
     "cap_sha256" (one CAP: its digest; several: a list), "gp_list", ...}

On ANY failure the lane is down and status.json says `ready: false` and why,
exit 1 — except no kit on the disc: exit 0, unless JAVACARD_SLOT_REQUIRED=1
(there is nothing to lend, which is an image without a --licensed input: a
verification boot).

stop: the lane down by its recorded pids, `ready: false, reason: stopped`.
status: the file, and whether the lane's leader is alive and the socket is there.

Environment: JAVACARD_SLOTS_DIR (default /run/javacard), JAVACARD_KIT (default
/run/ci-jobvm-licensed/jcdk), JAVACARD_SLOT_MANIFEST (default the
vjc-satochip-0.16-0.2 manifest), JAVACARD_SLOT_REQUIRED, JAVACARD_SLOT_TIMEOUT,
JAVACARD_SLOT_USER (default runner), CI_JOBVM_PROXY or https_proxy — else the
seed disc's ci-jobvm-proxy, the proxy as the VM reaches it.

A recycled simulator (lane.recycle) is a factory-fresh card: no applet is on
it, and the job's first SELECT says 6A82.
"""
import argparse
import hashlib
import json
import os
import pwd
import re
import shutil
import subprocess
import sys
import time
import traceback
from pathlib import Path

from .kit import Kit, KitError

SCHEMA = "amperstrand.javacard.slot/v1"
BACKEND = "oracle-jcdk-26.1"
KINDS = {"blank": 0, "single": 1, "historical": 1, "multi": None}
KEYS = "globalplatform-default-test"      # the one key set a factory-fresh kit simulator knows
HEX = re.compile(r"^([0-9A-F]{2})+$")
HEX64 = re.compile(r"^[0-9a-f]{64}$")
DEFAULT_MANIFEST = "/usr/share/javacard-slots/vjc-satochip-0.16-0.2.json"
KIT_CHECK = "/usr/local/bin/javacard-kit-check"
LICENSED = "/usr/local/bin/ci-jobvm-licensed"
STATUS = "status.json"


class SlotError(RuntimeError):
    """The slot cannot be lent: the manifest, the kit, a CAP, the lane or the card said no."""


def sha256_file(path, _chunk=1 << 20):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(_chunk)
            if not b:
                break
            h.update(b)
        return h.hexdigest()


def _aid(value, where):
    if not isinstance(value, str) or not HEX.match(value):
        raise SlotError("%s: %r is not an even-length hex AID" % (where, value))
    return value


def load_manifest(path):
    """(doc, sha256 of the file's bytes). The manifest as the farm's validate.py checks it —
    schema, id equal to the file's stem, kind and its applet count, hex AIDs under the package
    RID, 64-hex digests — and as this image needs it: the backend this kit is, the test key set
    (the only one known), and an https url per CAP (a `local` CAP is not in a VM)."""
    path = Path(path)
    try:
        text = path.read_bytes()
    except OSError as e:
        raise SlotError("the manifest %s cannot be read: %s" % (path, e))
    try:
        doc = json.loads(text)
    except ValueError as e:
        raise SlotError("the manifest %s is not JSON: %s" % (path, e))
    name = path.stem
    if not isinstance(doc, dict) or doc.get("schema") != SCHEMA:
        raise SlotError("%s: schema %r is not %s" % (name, doc.get("schema") if isinstance(doc, dict) else None, SCHEMA))
    for key in ("id", "kind", "backend", "card", "gp", "applets", "consumers", "status"):
        if key not in doc:
            raise SlotError("%s: missing %s" % (name, key))
    if doc["id"] != name:
        raise SlotError("%s: id %r differs from the file name" % (name, doc["id"]))
    if doc["kind"] not in KINDS:
        raise SlotError("%s: kind %r not in %s" % (name, doc["kind"], sorted(KINDS)))
    if doc["backend"] != BACKEND:
        raise SlotError("%s: backend %r is not %s — the kit this image checks for" % (name, doc["backend"], BACKEND))
    if not isinstance(doc["applets"], list):
        raise SlotError("%s: applets is not a list" % name)
    n = len(doc["applets"])
    want = KINDS[doc["kind"]]
    if (want is None and n < 2) or (want is not None and n != want):
        raise SlotError("%s: kind %s takes %s applet(s); %d listed" % (name, doc["kind"], "two or more" if want is None else want, n))
    if "persistent" not in doc["card"]:
        raise SlotError("%s: card.persistent must be stated, even when false" % name)
    if not isinstance(doc["consumers"], list):
        raise SlotError("%s: consumers must be a list" % name)
    if doc["gp"].get("keys") != KEYS:
        raise SlotError("%s: gp.keys %r — only %s is known to this image (one key set)" % (name, doc["gp"].get("keys"), KEYS))
    for i, a in enumerate(doc["applets"]):
        where = "%s: applets[%d]" % (name, i)
        for key in ("family", "version", "cap", "package_aid", "instances"):
            if not isinstance(a, dict) or key not in a:
                raise SlotError("%s: missing %s" % (where, key))
        cap = a["cap"]
        if not isinstance(cap, dict) or not HEX64.match(cap.get("sha256", "")):
            raise SlotError("%s: cap.sha256 is not 64 lower-case hex digits" % where)
        url = cap.get("url")
        if not isinstance(url, str) or not url.startswith("https://"):
            raise SlotError("%s: cap names no https url (a local build is not in a VM)" % where)
        pkg = _aid(a["package_aid"], where + ".package_aid")
        if not a["instances"]:
            raise SlotError("%s: the CAP has no instance" % where)
        for j, inst in enumerate(a["instances"]):
            aid = _aid(inst.get("aid") if isinstance(inst, dict) else None, "%s.instances[%d]" % (where, j))
            if aid[:10] != pkg[:10]:
                raise SlotError("%s: instance %s is not under the package RID of %s" % (name, aid, pkg))
    return doc, hashlib.sha256(text).hexdigest()


def manifest_caps(doc):
    """[(sha256, url)] of the manifest's CAPs, in order, each once."""
    out, seen = [], set()
    for a in doc["applets"]:
        e = (a["cap"]["sha256"], a["cap"]["url"])
        if e[0] not in seen:
            seen.add(e[0])
            out.append(e)
    return out


def _last(text):
    lines = [l for l in (text or "").splitlines() if l.strip()]
    return lines[-1] if lines else "nothing said"


def fetch_cap(url, sha256, dest, proxy=None, runner=subprocess.run):
    """dest holds the CAP whose sha256 the manifest names: taken from url by curl when it is not
    there, verified always. A file that differs is removed, never installed, and refused."""
    dest = Path(dest)
    if dest.is_file() and sha256_file(dest) == sha256:
        return dest
    tmp = dest.with_suffix(".part")
    cmd = ["curl", "-fsSL", "--retry", "3", "--retry-delay", "2", "--max-time", "60", "-o", str(tmp)]
    if proxy:
        cmd += ["--proxy", proxy, "--noproxy", ""]
    cmd.append(url)
    try:
        r = runner(cmd, capture_output=True, text=True, timeout=240)
    except (OSError, subprocess.TimeoutExpired) as e:
        tmp.unlink(missing_ok=True)
        raise SlotError("%s: download failed: %r" % (url, e))
    if r.returncode != 0:
        tmp.unlink(missing_ok=True)
        raise SlotError("%s: download failed (curl %d): %s" % (url, r.returncode, _last(r.stderr)))
    got = sha256_file(tmp)
    if got != sha256:
        tmp.unlink(missing_ok=True)
        raise SlotError("%s: sha256 %s is not the manifest's %s (file removed)" % (url, got, sha256))
    os.chmod(tmp, 0o644)
    tmp.replace(dest)
    return dest


def take_kit(kit, env, runner=subprocess.run):
    """(the kit's directory or None, why). A directory that is there is taken as it is; else the
    entry of that name is taken off the seed disc with the image's ci-jobvm-licensed."""
    kit = Path(kit or env.get("JAVACARD_KIT") or "/run/ci-jobvm-licensed/jcdk")
    if kit.is_dir():
        return kit, "named"
    try:
        r = runner([LICENSED, kit.name], capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired) as e:
        return None, "no kit: %s did not answer (%r)" % (LICENSED, e)
    if r.returncode != 0:
        return None, "no kit: %s is not on the seed disc (%s) — a licensed input reaches a VM only as --licensed %s=DIR" % (
            kit.name, _last(r.stderr), kit.name)
    out = Path(r.stdout.strip().splitlines()[-1]) if r.stdout.strip() else kit
    if not out.is_dir():
        return None, "no kit: %s took nothing off the disc" % LICENSED
    return out, "taken off the seed disc"


def seed_proxy(runner=subprocess.run):
    """The proxy as the VM reaches it, from the seed disc's ci-jobvm-proxy (make_seed) — or None
    where there is none: a boot without a proxy has no network either."""
    try:
        r = runner([LICENSED, "ci-jobvm-proxy"], capture_output=True, text=True, timeout=120)
    except (OSError, subprocess.TimeoutExpired):
        return None
    if r.returncode != 0 or not r.stdout.strip():
        return None
    try:
        return Path(r.stdout.strip().splitlines()[-1]).read_text().strip() or None
    except OSError:
        return None


def kit_ok(kit_dir, runner=subprocess.run):
    """The kit is the one the bench measured: javacard-kit-check (eleven entries, the bundled
    OpenSSL and the two archives among them, required) and Kit.require() (the six a lane uses)."""
    try:
        r = runner([KIT_CHECK], env=dict(os.environ, JAVACARD_KIT=str(kit_dir), JAVACARD_KIT_REQUIRED="1"),
                   capture_output=True, text=True, timeout=300)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise SlotError("%s did not answer (%r)" % (KIT_CHECK, e))
    if r.returncode != 0:
        raise SlotError("javacard-kit-check refused the kit: " + " ".join(l for l in (r.stdout + r.stderr).splitlines() if l))
    try:
        Kit(root=kit_dir).require()
    except KitError as e:
        raise SlotError(str(e))
    return kit_dir


def lane_module(slots_dir):
    """javacard_sim.lane with its LANES_ROOT the slots' directory. The variable is read when the
    module is first imported (lane.py's one edit), so it is set here, before — and a module
    imported with another root is refused, not used."""
    if "javacard_sim.lane" not in sys.modules:
        os.environ["JAVACARD_SIM_LANES_ROOT"] = str(slots_dir)
    from . import lane
    if str(lane.LANES_ROOT) != str(slots_dir):
        raise SlotError("javacard_sim.lane was imported with LANES_ROOT %s, not %s" % (lane.LANES_ROOT, slots_dir))
    return lane


def expose(lane, user="runner"):
    """The lane's directory and socket become the job user's: the directory 0755 (up() makes it
    0700), the socket 0660 and his (pcscd, root's, keeps listening), the logs and the pid files
    0600 — the simulator appends to its log through a descriptor it holds open."""
    try:
        who = pwd.getpwnam(user)
    except KeyError:
        raise SlotError("no user %s on this system (JAVACARD_SLOT_USER)" % user)
    os.chmod(lane.workdir, 0o755)
    os.chown(lane.socket, who.pw_uid, who.pw_gid)
    os.chmod(lane.socket, 0o660)
    for name in ("jcsl.log", "lane.log", "inner.sh", "leader.pid", "supervisor.pid", "jcsl.pid"):
        p = Path(lane.workdir) / name
        if p.exists():
            os.chmod(p, 0o600)


def install_caps(lane, gpmod, capsmod, doc, caps_dir, tag=""):
    """The manifest's CAPs loaded, their instances installed, every AID listed afterwards — the
    form scenarios/lifecycle.py proved (install_all): `gp --load` with every INSTALL[for load]
    and LOAD block 9000, then one `gp --create` per instance with its INSTALL 9000. The
    manifest decides the package and the instances; the CAP must agree. Returns the ISD, APP,
    PKG and SD lines of the list that follows."""
    want = []
    for a in doc["applets"]:
        path = Path(caps_dir) / (a["cap"]["sha256"] + ".cap")
        package, applets = capsmod.parse_cap(path)
        if package != a["package_aid"]:
            raise SlotError("%s: the CAP's package AID is %s, the manifest's %s" % (path.name, package, a["package_aid"]))
        listed = [i["aid"] for i in a["instances"]]
        undeclared = [aid for aid, _ in applets if aid not in listed]
        if undeclared:
            raise SlotError("%s: the CAP declares instances the manifest does not list: %s" % (path.name, " ".join(undeclared)))
        r = gpmod.gp(lane, "--load", path, timeout=60)
        loads = [sw.split()[-1] for cmd, sw in r.apdus if sw and (gpmod.is_apdu((cmd, sw), "E6", "02") or gpmod.is_apdu((cmd, sw), "E2"))]
        if r.rc != 0 or not loads or any(s != "9000" for s in loads):
            raise SlotError("load %s: rc=%d, status words %s" % (path.name, r.rc, " ".join(loads) or "none"))
        for aid in listed:
            r = gpmod.gp(lane, "-F", "-k", gpmod.DEFAULT_TEST_KEY, "--create", aid, "--package", a["package_aid"], "--applet", aid, timeout=60)
            inst = [sw.split()[-1] for cmd, sw in r.apdus if sw and gpmod.is_apdu((cmd, sw), "E6", "0C")]
            if r.rc != 0 or inst != ["9000"]:
                raise SlotError("install %s: rc=%d, status words %s" % (aid, r.rc, " ".join(inst) or "none"))
        want.append(a["package_aid"])
        want.extend(listed)
    r = gpmod.gp(lane, "-l", "-v", timeout=60)
    have = gpmod.installed(r)
    if r.rc != 0:
        raise SlotError("the list after the install: rc=%d, %s" % (r.rc, _last(r.text)))
    missing = [x for x in want if x not in have]
    if missing:
        raise SlotError("not listed after the install: %s (listed: %s)" % (" ".join(missing), " ".join(have) or "nothing"))
    return [l for l in r.text.splitlines() if re.match(r"^(?:ISD|APP|PKG|SD):", l)]


def write_status(slots_dir, slot_id, doc):
    """status.json, whole by one rename: a reader finds the old file or the new, never half."""
    d = Path(slots_dir) / slot_id
    d.mkdir(mode=0o755, parents=True, exist_ok=True)
    tmp = d / (STATUS + ".tmp.%d" % os.getpid())
    tmp.write_text(json.dumps(doc, indent=1, sort_keys=True) + "\n")
    os.chmod(tmp, 0o644)
    tmp.replace(d / STATUS)
    return d / STATUS


def read_status(slots_dir, slot_id):
    try:
        return json.loads((Path(slots_dir) / slot_id / STATUS).read_bytes())
    except (OSError, ValueError):
        return None


def _ids(doc):
    """(package AIDs, instance AIDs) of a manifest."""
    return [a["package_aid"] for a in doc["applets"]], [i["aid"] for a in doc["applets"] for i in a["instances"]]


def start(a, env=None, runner=subprocess.run, lane_mod=None, gpmod=None, capsmod=None, kit_check=kit_ok, expose_fn=None):
    """The slot up and lent; 0, or 1 with status.json saying why. The modules and the checks
    are parameters so that everything but the card itself is tried with stand-ins."""
    env = os.environ if env is None else env
    expose_fn = expose if expose_fn is None else expose_fn
    slots_dir = Path(a.slots_dir or env.get("JAVACARD_SLOTS_DIR") or "/run/javacard")
    manifest = Path(a.manifest or env.get("JAVACARD_SLOT_MANIFEST") or DEFAULT_MANIFEST)
    try:
        timeout = float(a.timeout or env.get("JAVACARD_SLOT_TIMEOUT") or 120)
    except ValueError:
        timeout = 120.0
    required = (env.get("JAVACARD_SLOT_REQUIRED") or "").strip().lower() not in ("", "0", "no", "false")
    slots_dir.mkdir(mode=0o755, parents=True, exist_ok=True)
    slot_id, lane, doc = manifest.stem, None, None
    try:
        doc, digest = load_manifest(manifest)
        slot_id = doc["id"]
        caps_dir = slots_dir / "caps"
        caps_dir.mkdir(mode=0o755, exist_ok=True)
        lm = lane_mod or lane_module(slots_dir)
        # an earlier lane of this slot, by its recorded pids; then the directory, so no
        # stale `ready: true` of an earlier boot survives. `stale`, not `lane`: what the
        # failure handler downs is a lane that came up, and this one never does.
        stale = lm.SimLane(slot_id, workdir=slots_dir / slot_id)
        if (stale.workdir / "leader.pid").exists():
            stale.down()
        shutil.rmtree(stale.workdir, ignore_errors=True)
        kit_dir, why = take_kit(a.kit, env, runner)
        if kit_dir is None:
            if required:
                raise SlotError(why)
            write_status(slots_dir, slot_id, {"ready": False, "slot": slot_id, "reason": why})
            return 0
        kit_check(kit_dir, runner)
        proxy = a.proxy or env.get("CI_JOBVM_PROXY") or env.get("https_proxy") or seed_proxy(runner)
        caps = manifest_caps(doc)
        paths = [fetch_cap(url, sha, caps_dir / (sha + ".cap"), proxy, runner) for sha, url in caps]
        lane = lm.SimLane(slot_id, kit=Kit(root=kit_dir), workdir=slots_dir / slot_id)
        lane.up(timeout)
        expose_fn(lane, env.get("JAVACARD_SLOT_USER") or "runner")
        gp_list = install_caps(lane, gpmod or _gp(), capsmod or _caps(), doc, caps_dir)
        cap_sha = [sha for sha, _ in caps]
        write_status(slots_dir, slot_id, {
            "ready": True, "slot": slot_id, "reader": lane.reader_name, "pcsc_socket": str(lane.socket),
            "manifest": str(manifest), "manifest_sha256": digest, "cap_sha256": cap_sha[0] if len(cap_sha) == 1 else cap_sha,
            "backend": doc["backend"], "kind": doc["kind"], "kit": str(kit_dir),
            "applets": [{"family": x["family"], "version": x["version"]} for x in doc["applets"]],
            "gp_list": gp_list, "ready_after_s": lane.ready_after, "at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        })
        return 0
    except Exception as e:  # noqa: BLE001 — ANY failure: the lane down, the reason in status.json
        if lane is not None:
            try:
                lane.down()
            except Exception:  # noqa: BLE001 — the reason is the first failure's; the teardown is its best here
                pass
        reason = "%s: %s" % (type(e).__name__, e)
        expose_status(slots_dir, slot_id)
        write_status(slots_dir, slot_id, {"ready": False, "slot": slot_id, "reason": reason})
        print("javacard slot %s: not ready: %s" % (slot_id, reason), file=sys.stderr)
        traceback.print_exc(file=sys.stderr)
        return 1


def expose_status(slots_dir, slot_id):
    """After a failure, the job must still reach its verdict: the lane's workdir IS the slot's
    directory, and up() made it 0700, root's — on success expose() opens it; on failure nothing
    did, status.json was written into a directory the job could not enter, and the consumer
    found "no status.json yet" until it gave up (the first run on the HP, 2026-12-28). The
    directory 0755, status.json 0644, every other file of the lane's 0600 — its logs and pid
    files are not the job's."""
    d = Path(slots_dir) / slot_id
    try:
        os.chmod(d, 0o755)
    except OSError:
        return
    for p in d.iterdir():
        try:
            if p.is_file() or p.is_symlink():
                os.chmod(p, 0o644 if p.name == STATUS else 0o600)
        except OSError:
            pass


def _gp():
    from . import gp
    return gp


def _caps():
    from . import caps
    return caps


def stop(a, env=None, lane_mod=None):
    """The lane down by its recorded pids — never destroyed: status.json stays to say stopped."""
    env = os.environ if env is None else env
    slots_dir = Path(a.slots_dir or env.get("JAVACARD_SLOTS_DIR") or "/run/javacard")
    manifest = Path(a.manifest or env.get("JAVACARD_SLOT_MANIFEST") or DEFAULT_MANIFEST)
    slot_id = manifest.stem
    try:
        slot_id = load_manifest(manifest)[0]["id"]
    except SlotError:
        pass
    lm = lane_mod or lane_module(slots_dir)
    lm.SimLane(slot_id, workdir=slots_dir / slot_id).down()
    write_status(slots_dir, slot_id, {"ready": False, "slot": slot_id, "reason": "stopped"})
    return 0


def status(a, env=None, lane_mod=None):
    """What the slot says, and what is there: the lane's leader alive, the socket present."""
    env = os.environ if env is None else env
    slots_dir = Path(a.slots_dir or env.get("JAVACARD_SLOTS_DIR") or "/run/javacard")
    manifest = Path(a.manifest or env.get("JAVACARD_SLOT_MANIFEST") or DEFAULT_MANIFEST)
    slot_id = manifest.stem
    said = read_status(slots_dir, slot_id) or {"ready": False, "reason": "no status.json yet"}
    work = slots_dir / slot_id
    lm = lane_mod or lane_module(slots_dir)
    lane = lm.SimLane(slot_id, workdir=work)
    leader = lm._read_pid(work / "leader.pid")
    alive = bool(leader) and lm._alive(leader)
    there = Path(lane.socket).exists()
    print(json.dumps(dict(said, leader_pid=leader, leader_alive=alive, socket_there=there), indent=1, sort_keys=True))
    return 0 if said.get("ready") is True and alive and there else 1


def main(argv=None):
    ap = argparse.ArgumentParser(prog="javacard_sim.slot", description="one slot of the JavaCard virtual card farm, lent to a job VM as a PC/SC socket")
    ap.add_argument("--manifest", help="the slot's manifest (default $JAVACARD_SLOT_MANIFEST, else %s)" % DEFAULT_MANIFEST)
    ap.add_argument("--kit", help="the Oracle kit's directory (default $JAVACARD_KIT, else /run/ci-jobvm-licensed/jcdk; taken off the seed disc when it is not there)")
    ap.add_argument("--slots-dir", help="where slots live (default $JAVACARD_SLOTS_DIR, else /run/javacard)")
    ap.add_argument("--proxy", help="the egress proxy for the CAPs (default $CI_JOBVM_PROXY, $https_proxy, else the seed disc's)")
    ap.add_argument("--timeout", type=float, help="seconds to wait for the card (default $JAVACARD_SLOT_TIMEOUT, else 120)")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("start", "stop", "status"):
        sub.add_parser(name)
    a = ap.parse_args(argv)
    return {"start": start, "stop": stop, "status": status}[a.cmd](a)


if __name__ == "__main__":
    sys.exit(main())
