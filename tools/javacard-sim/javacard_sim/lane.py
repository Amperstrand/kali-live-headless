#!/usr/bin/env python3
"""javacard_sim.lane: one disposable Java Card simulator behind a private pcscd instance.

What a lane is (amperstrand-ops#346, #351 and this lane's own measurements on ai-legion):

  - one simulator process (`jcsl`, 32-bit, with its own 32-bit OpenSSL through LD_LIBRARY_PATH),
    EEPROM in memory, so every start is a factory-fresh card;
  - one pcscd instance, started by `systemd-socket-activate` with nothing between the activator
    and the daemon, its own reader.conf.d directory (one reader: the simulator over TCP through
    its IFD handler), its own unix socket, its own 0700 directory (that is what justifies
    `--disable-polkit`);
  - both inside one network and mount namespace: the simulator listens on 0.0.0.0 and the host
    must not see that port; pcscd loads every USB driver it can see and must not see any (an
    unfiltered lane took the bench's Gemalto reader on 2026-12-10); and `/run/pcscd` is bound to
    a private directory, so the shared `pcscd.pid`, which every pcscd rewrites at start and
    removes at exit, is never touched.

Clients stay outside the namespace and reach the lane through its unix socket only:
`PCSCLITE_CSOCK_NAME=<lane socket>` (the `env()` of a lane). With the variable unset a client
falls back to the system pcscd, where the real readers are: the scenarios and wrappers here
refuse to run without it.

Teardown is by the recorded pid of the lane's leader (its process group: pcscd, the supervisor
and the simulator), never by name; TERM, 5 s, KILL, unlink the socket. `recycle()` kills the
simulator only: a supervisor inside the namespace starts a fresh one on the same port and the
lane's pcscd picks the card up again (measured: 0.5 s), which is cheaper than a new lane.

    python3 -m javacard_sim.lane up --name demo      # prints the socket and the reader
    python3 -m javacard_sim.lane probe --name demo
    python3 -m javacard_sim.lane down --name demo

The un-isolated mode (`--allow-host-net`) exists for a disposable VM that has no `unshare`:
it needs root on the host's network, probes the port on the host, and is refused by default.
"""
import argparse
import os
import shlex
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import uuid
from pathlib import Path

from .kit import Kit, KitError

READER = "JCDK Simulator"
LANES_ROOT = Path(os.environ.get("JAVACARD_SIM_LANES_ROOT") or "/run/pcscd-lane-jcdk")
DEFAULT_PORT = 9025
SELECT_ISD = "00A4040007A000000151000000"
# The bench's USB readers, by the name filter the fleet's pcscd-lane@ template uses, plus the
# one a lane took on 2026-12-10. Only for the un-isolated mode.
IGNORE_READER_NAMES = "Cherry:ACS:OMNIKEY:Gemalto"

_INNER = r'''
set -u
if [ -d /usr/lib/pcsc/drivers ]; then mount --bind {nodrivers} /usr/lib/pcsc/drivers || exit 90; fi
if [ -d /run/pcscd ]; then mount --bind {runpcscd} /run/pcscd || exit 91; fi
ip link set lo up || exit 92
export LD_LIBRARY_PATH={simbin} OPENSSL_MODULES={simbin}
(
  n=0
  while [ $n -lt 500 ]; do
    {sim} -p={port} {args} >> {work}/jcsl.log 2>&1 < /dev/null &
    echo $! > {work}/jcsl.pid
    n=$((n+1))
    wait $!
    sleep 0.1
  done
) &
echo $! > {work}/supervisor.pid
exec systemd-socket-activate -l {sock} -- /usr/sbin/pcscd --foreground --disable-polkit -c {conf}
'''

_INNER_HOST = r'''
set -u
export LD_LIBRARY_PATH={simbin} OPENSSL_MODULES={simbin}
(
  n=0
  while [ $n -lt 500 ]; do
    {sim} -p={port} {args} >> {work}/jcsl.log 2>&1 < /dev/null &
    echo $! > {work}/jcsl.pid
    n=$((n+1))
    wait $!
    sleep 0.1
  done
) &
echo $! > {work}/supervisor.pid
exec systemd-socket-activate -l {sock} -E PCSCLITE_FILTER_IGNORE_READER_NAMES={ignore} -- /usr/sbin/pcscd --foreground --disable-polkit -c {conf}
'''

# Runs as a subprocess with the lane's environment: a client of the lane, nothing else.
_PROBE = r'''
import os, sys, time
from smartcard.System import readers
from smartcard.util import toBytes
sock, reader, timeout = sys.argv[1], sys.argv[2], float(sys.argv[3])
deadline, last = time.time() + timeout, "(no attempt)"
while True:
    try:
        rs = [r for r in readers() if str(r).startswith(reader)]
        if rs:
            c = rs[0].createConnection()
            c.connect()
            _, s1, s2 = c.transmit(toBytes("00A4040007A000000151000000"))
            c.disconnect()
            if (s1, s2) == (0x90, 0x00):
                print("ready %s" % rs[0])
                sys.exit(0)
            last = "SELECT ISD -> %02X%02X" % (s1, s2)
        else:
            last = "reader not listed"
    except Exception as e:
        last = repr(e)
    if time.time() > deadline:
        print("not ready: %s" % last)
        sys.exit(1)
    time.sleep(0.1)
'''


class LaneError(RuntimeError):
    """A lane could not be brought up, or something else than a lane is being used."""


def lanes_root():
    """Where lanes live: /run/pcscd-lane-jcdk when creatable, else $TMPDIR/javacard-sim."""
    for root in (LANES_ROOT, Path(tempfile.gettempdir()) / "javacard-sim"):
        try:
            root.mkdir(mode=0o700, parents=True, exist_ok=True)
            os.chmod(root, 0o700)
            if os.access(root, os.W_OK):
                return root
        except OSError:
            continue
    raise LaneError("no writable directory for lanes (tried %s and $TMPDIR)" % LANES_ROOT)


def reader_conf(reader, port, ifd_handler):
    return 'FRIENDLYNAME "%s"\nDEVICENAME 127.0.0.1:%d\nLIBPATH %s\nCHANNELID 1\n' % (reader, port, ifd_handler)


def probe_port(host="127.0.0.1", low=9100, high=9199):
    """A TCP port nobody listens on right now, for the un-isolated mode only."""
    for port in range(low, high + 1):
        with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
            try:
                s.bind((host, port))
                return port
            except OSError:
                continue
    raise LaneError("no free port in %d..%d" % (low, high))


def _alive(pid):
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


def _read_pid(path):
    try:
        return int(Path(path).read_text().split()[0])
    except (OSError, ValueError, IndexError):
        return None


class SimLane:
    """One disposable simulator behind a private pcscd. Use as a context manager, or up()/down()."""

    def __init__(self, name=None, *, kit=None, workdir=None, port=None, binary=None, extra_args=(), reader=READER,
                 isolated=True, allow_host_net=False):
        self.name = name or ("lane-%s" % uuid.uuid4().hex[:8])
        self._port = port
        self.kit = kit or Kit()
        self.binary = Path(binary) if binary else self.kit.simulator
        self.extra_args = list(extra_args)
        self.reader = reader
        self.isolated = isolated
        self.allow_host_net = allow_host_net or os.environ.get("JAVACARD_SIM_ALLOW_HOST_NET") == "1"
        if workdir is None:
            self.workdir = lanes_root() / self.name
        else:
            self.workdir = Path(workdir)
        self.socket = self.workdir / "pcscd.comm"
        self.confdir = self.workdir / "conf"
        self._proc = None
        self.leader = None
        self.port = None
        self.ready_after = None

    # ---------------------------------------------------------------- properties
    @property
    def reader_name(self):
        """The name pcscd lists the reader under (pcsc-lite appends slot and channel)."""
        return "%s 00 00" % self.reader

    def env(self, base=None):
        env = dict(os.environ if base is None else base)
        env["PCSCLITE_CSOCK_NAME"] = str(self.socket)
        env["JAVACARD_SIM_LANE"] = self.name
        return env

    def logs(self):
        out = {}
        for n in ("jcsl.log", "lane.log"):
            try:
                out[n] = (self.workdir / n).read_text(errors="replace")
            except OSError:
                out[n] = ""
        return out

    def pids(self):
        return {"leader": self.leader or _read_pid(self.workdir / "leader.pid"),
                "supervisor": _read_pid(self.workdir / "supervisor.pid"),
                "simulator": _read_pid(self.workdir / "jcsl.pid")}

    # ---------------------------------------------------------------- lifecycle
    def up(self, timeout=30.0):
        """Start the lane and wait until the card answers a SELECT of the ISD."""
        self.kit.require()
        if self._proc is not None or (self.workdir / "leader.pid").exists():
            raise LaneError("lane %s exists: down() it first" % self.name)
        if self.workdir.exists() and any(self.workdir.iterdir()):
            raise LaneError("workdir %s is not empty" % self.workdir)
        if not self.isolated and not self.allow_host_net:
            raise LaneError("the un-isolated mode puts the simulator on the host's network and pcscd beside "
                            "the system instance: refused (JAVACARD_SIM_ALLOW_HOST_NET=1 --allow-host-net)")
        if self.isolated and not shutil.which("unshare"):
            raise LaneError("unshare not found: no isolation possible")
        self.workdir.mkdir(mode=0o700, parents=True, exist_ok=True)
        os.chmod(self.workdir, 0o700)
        self.confdir.mkdir(mode=0o700, exist_ok=True)
        (self.workdir / "nodrivers").mkdir(mode=0o700, exist_ok=True)
        (self.workdir / "run-pcscd").mkdir(mode=0o755, exist_ok=True)
        self.port = int(self._port) if self._port else DEFAULT_PORT
        if not self.isolated:
            self.port = probe_port()
        (self.confdir / "reader.conf").write_text(reader_conf(self.reader, self.port, self.kit.ifd_handler))
        values = dict(nodrivers=shlex.quote(str(self.workdir / "nodrivers")),
                      runpcscd=shlex.quote(str(self.workdir / "run-pcscd")),
                      simbin=shlex.quote(str(self.kit.simulator_bin_dir)),
                      sim=shlex.quote(str(self.binary)), port=self.port,
                      args=" ".join(shlex.quote(a) for a in self.extra_args),
                      work=shlex.quote(str(self.workdir)), sock=shlex.quote(str(self.socket)),
                      conf=shlex.quote(str(self.confdir)), ignore=IGNORE_READER_NAMES)
        script = (_INNER if self.isolated else _INNER_HOST).format(**values)
        (self.workdir / "inner.sh").write_text(script)
        cmd = (["unshare", "-n", "-m", "--propagation", "private"] if self.isolated else []) + ["sh", "-c", script]
        log = open(self.workdir / "lane.log", "ab")  # noqa: SIM115
        try:
            self._proc = subprocess.Popen(cmd, stdout=log, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL,
                                          start_new_session=True, close_fds=True)
        finally:
            log.close()
        self.leader = self._proc.pid
        (self.workdir / "leader.pid").write_text("%d\n" % self.leader)
        try:
            deadline = time.time() + timeout
            while not self.socket.exists():
                if self._proc.poll() is not None or time.time() > deadline:
                    raise LaneError("lane %s: socket never appeared (leader rc=%s)\n%s" % (
                        self.name, self._proc.poll(), self._tail()))
                time.sleep(0.05)
            self.ready_after = self.wait_ready(max(1.0, deadline - time.time()))
        except Exception:
            self.down()
            raise
        return self

    def wait_ready(self, timeout=30.0):
        """Block until a client of this lane can SELECT the ISD; returns the seconds it took."""
        if not self.socket.exists():
            raise LaneError("lane %s has no socket" % self.name)
        t0 = time.time()
        r = subprocess.run([sys.executable, "-c", _PROBE, str(self.socket), self.reader, str(timeout)],
                           env=self.env(), capture_output=True, text=True)
        if r.returncode != 0:
            raise LaneError("lane %s: card not ready: %s%s" % (self.name, r.stdout.strip(), self._tail()))
        return round(time.time() - t0, 3)

    def recycle(self, timeout=30.0):
        """A factory-fresh simulator on the same lane (new EEPROM image in memory), same pcscd."""
        old = _read_pid(self.workdir / "jcsl.pid")
        leader = self.leader or _read_pid(self.workdir / "leader.pid")
        if leader is None or old is None or not _alive(leader):
            raise LaneError("lane %s is not up" % self.name)
        os.kill(old, signal.SIGTERM)
        deadline = time.time() + timeout
        # the supervisor reaps the old process and writes the new pid: wait for both
        while _alive(old) or _read_pid(self.workdir / "jcsl.pid") == old:
            if time.time() > deadline:
                raise LaneError("lane %s: simulator %d did not exit" % (self.name, old))
            time.sleep(0.05)
        return self.wait_ready(timeout)

    def down(self, timeout=5.0):
        """TERM the lane's process group, KILL what is left after the timeout, unlink the socket."""
        pids = self.pids()
        pg = pids["leader"]
        if pg and _alive(pg):
            try:
                os.killpg(pg, signal.SIGTERM)
            except ProcessLookupError:
                pass
            deadline = time.time() + timeout
            while time.time() < deadline and _alive(pg):
                time.sleep(0.05)
            if _alive(pg):
                try:
                    os.killpg(pg, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        for key in ("supervisor", "simulator"):
            pid = pids[key]
            if pid and _alive(pid):
                try:
                    os.kill(pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
        if self._proc is not None:
            try:
                self._proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                pass
        for p in ("socket",):
            try:
                Path(self.socket).unlink()
            except OSError:
                pass
        for f in ("leader.pid", "supervisor.pid", "jcsl.pid"):
            try:
                (self.workdir / f).unlink()
            except OSError:
                pass
        self._proc = None
        self.leader = None

    def destroy(self):
        """down(), then remove the workdir (the runner copies the logs out first)."""
        self.down()
        shutil.rmtree(self.workdir, ignore_errors=True)

    def __enter__(self):
        return self.up()

    def __exit__(self, *exc):
        self.down()
        return False

    def _tail(self, n=15):
        parts = []
        for name, text in sorted(self.logs().items()):
            if text.strip():
                parts.append("--- %s\n%s" % (name, "\n".join(text.strip().splitlines()[-n:])))
        return "\n".join(parts)


def assert_lane_socket(sock):
    """Refuse a client unless its PC/SC socket is a lane's: with the variable unset or foreign, a
    client would reach the system pcscd and the real readers."""
    if not sock or not sock.startswith((str(LANES_ROOT) + "/", str(Path(tempfile.gettempdir()) / "javacard-sim") + "/")):
        raise LaneError("refusing to run: PCSCLITE_CSOCK_NAME=%r is not a javacard_sim lane socket" % sock)
    if not os.path.exists(sock):
        raise LaneError("refusing to run: lane socket %s does not exist" % sock)
    return sock


def main(argv=None):
    ap = argparse.ArgumentParser(description="a disposable Java Card simulator lane")
    sub = ap.add_subparsers(dest="cmd", required=True)
    for name in ("up", "down", "status", "probe", "recycle"):
        p = sub.add_parser(name)
        p.add_argument("--name", required=True)
        p.add_argument("--workdir")
        if name == "up":
            p.add_argument("--port", type=int)
            p.add_argument("--binary", help="simulator binary (default: the kit's jcsl-configured)")
            p.add_argument("--arg", action="append", default=[], help="extra jcsl argument, e.g. --arg=-log_groups=gp")
            p.add_argument("--allow-host-net", action="store_true")
    a = ap.parse_args(argv)
    if a.cmd == "up":
        lane = SimLane(a.name, port=a.port, binary=a.binary, extra_args=a.arg, workdir=a.workdir,
                       allow_host_net=a.allow_host_net).up()
        print("lane %s up (card ready after %ss)\n  socket: %s\n  reader:  %s\n  env:     PCSCLITE_CSOCK_NAME=%s" % (
            lane.name, lane.ready_after, lane.socket, lane.reader_name, lane.socket))
        return 0
    lane = SimLane(a.name, workdir=a.workdir)
    if a.cmd == "down":
        lane.down()
        print("lane %s down" % a.name)
    elif a.cmd == "recycle":
        print("recycled, ready after %ss" % lane.recycle())
    elif a.cmd == "probe":
        print("card ready after %ss" % lane.wait_ready(10))
    elif a.cmd == "status":
        pids = lane.pids()
        state = "up" if pids["leader"] and _alive(pids["leader"]) else "down"
        print("lane %s: %s  pids=%s  socket=%s" % (a.name, state, pids, lane.socket.exists()))
    return 0


if __name__ == "__main__":
    sys.exit(main())
