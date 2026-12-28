#!/usr/bin/env python3
"""javacard_sim.gp: GlobalPlatformPro and raw APDUs through a lane, never through anything else.

GlobalPlatformPro is the reference card manager of the fleet (specter-diy replays a recorded
session of it byte for byte); here it is run live. Every function takes the lane (or the env()
of one) and refuses a client without a lane socket: with the variable unset, `gp`, pyscard and
javax.smartcardio all fall back to the system pcscd, where the real readers are.

  gp(lane, *args)        -> GpResult(rc, text, apdus, seconds);  `-d` is always on, so the
                           transcript of every APDU as sent (`A>>`) and answered (`A<<`) is kept
  raw(lane, apdu_hex)    -> (response_hex, sw)  through pyscard, one connection per call
  select(lane, aid)      -> sw of a plain SELECT
"""
import os
import re
import subprocess
import sys
import time
from collections import namedtuple

from .lane import assert_lane_socket

GP = os.environ.get("JAVACARD_SIM_GP", "/usr/local/bin/gp")
DEFAULT_TEST_KEY = "404142434445464748494A4B4C4D4E4F"  # public GlobalPlatform default test key
# JVM noise on ai-legion (JDK 25 restricted-method warnings), as filtered by the PR #347 scripts
_FILTER = re.compile(r"restricted method|Native\.loadLibrary|^WARNING: (A restricted|java\.lang|Use --enable|A terminally|Terminal)"
                     r"|^\s+at (com\.sun|java\.base)|^WARNING: Restricted|^\s*$")
_ANSI = re.compile(r"\x1b\[[0-9;]*m")
# GlobalPlatformPro -d trace: `A>> T=1 (Ne+Nc) CLA INS P1 P2 [Lc data] Le` and `A<< (len+2) (ms) [data] SW`
_A_CMD = re.compile(r"^A>>(?: T=\d)? \([0-9A-F]+\+[0-9A-F]+\) ([0-9A-F]{2})([0-9A-F]{2})([0-9A-F]{2})([0-9A-F]{2})"
                    r"(?: ([0-9A-F]{2}) ([0-9A-F]*))?(?: ([0-9A-F]{2}))?\s*$")
_A_RESP = re.compile(r"^A<< \([0-9A-F]+\+2\) \(\d+ms\) ([0-9A-F ]*?)\s*([0-9A-F]{4})\s*$")

GpResult = namedtuple("GpResult", "rc text apdus seconds")


def lane_env(lane):
    env = lane.env() if hasattr(lane, "env") else dict(os.environ, PCSCLITE_CSOCK_NAME=str(lane))
    assert_lane_socket(env.get("PCSCLITE_CSOCK_NAME", ""))
    return env


def reader_of(lane):
    return lane.reader_name if hasattr(lane, "reader_name") else "JCDK Simulator 00 00"


def gp(lane, *args, timeout=300):
    env = lane_env(lane)
    cmd = [GP, "-r", reader_of(lane), "-d"] + [str(a) for a in args]
    t0 = time.time()
    try:
        r = subprocess.run(cmd, env=env, capture_output=True, text=True, timeout=timeout)
        rc, out = r.returncode, r.stdout + r.stderr
    except subprocess.TimeoutExpired:
        rc, out = 124, "TIMEOUT after %ss: %s" % (timeout, " ".join(cmd))
    lines = [_ANSI.sub("", l) for l in out.splitlines()]
    clean = [l for l in lines if not _FILTER.search(l)]
    apdus = []
    for l in clean:
        m = _A_CMD.match(l)
        if m:
            apdus.append([m.group(1) + m.group(2) + m.group(3) + m.group(4) + (m.group(6) or ""), None])
            continue
        m = _A_RESP.match(l)
        if m and apdus and apdus[-1][1] is None:
            apdus[-1][1] = ((m.group(1) or "").strip() + " " + m.group(2)).strip()
    return GpResult(rc, "\n".join(clean), [tuple(a) for a in apdus], round(time.time() - t0, 3))


def sws(result):
    """The status words answered, in order."""
    out = []
    for _, resp in result.apdus:
        if resp:
            out.append(resp.split()[-1])
    return out


def raw(lane, *apdus, reader=None):
    """Raw APDUs through one connection; [(response_hex, 'SW')]. Refuses without a lane."""
    env = lane_env(lane)
    from smartcard.System import readers
    from smartcard.util import toBytes
    rs = [r for r in readers() if str(r).startswith(reader or reader_of(lane).rsplit(" ", 2)[0])]
    if not rs:
        raise RuntimeError("lane reader not listed")
    c = rs[0].createConnection()
    c.connect()
    try:
        out = []
        for a in apdus:
            data, s1, s2 = c.transmit(toBytes(a))
            out.append(("".join("%02X" % b for b in data), "%02X%02X" % (s1, s2)))
        return out
    finally:
        c.disconnect()


def select(lane, aid):
    return raw(lane, "00A40400%02X%s00" % (len(aid) // 2, aid))[0][1]


def installed(result):
    """AIDs listed by `gp -l -v`: every ISD, APP and PKG line."""
    return re.findall(r"^(?:ISD|APP|PKG|SD):\s*([0-9A-Fa-f]+)", result.text, flags=re.M)


def is_apdu(apdu, ins, p1=None):
    """True for a traced command with this INS (and P1): secure or plain, data optional."""
    cmd = apdu[0]
    return len(cmd) >= 8 and cmd[2:4] == ins and (p1 is None or cmd[4:6] == p1)
