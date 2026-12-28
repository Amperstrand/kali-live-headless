#!/usr/bin/env python3
"""javacard_sim.scenario: what a scenario is, how it reports, and how it is run alone.

A scenario is a module in javacard_sim/scenarios/ with a `run(lane, params, result)` function.
It gets a lane that is up (fresh factory card), a dict of parameters from the runner and a
Result to fill; it never creates or destroys the lane (the runner does) and never touches a
client without the lane's environment. The runner starts every scenario in its own process:

    python3 -m javacard_sim.scenarios.lifecycle --lane demo --param cap=satochip-v0.16-0.2 \
        --result /path/result.json

so that a scenario's threads (pysatochip runs a card monitor), its exit code and its logs are its
own. A check is a named boolean with a detail; a fact is a measured value the compatibility
matrix quotes. The status is `pass` when every check holds, `fail` otherwise, `skip` when the
scenario said why it could not run, `error` when it raised.
"""
import argparse
import json
import os
import sys
import traceback
from pathlib import Path

from .lane import SimLane

STATUS = ("pass", "fail", "skip", "error")


class Result:
    def __init__(self, name, **meta):
        self.name = name
        self.meta = meta
        self.checks = []
        self.facts = {}
        self.status = "pass"
        self.reason = None

    def check(self, name, ok, detail=""):
        ok = bool(ok)
        self.checks.append({"name": name, "ok": ok, "detail": str(detail)[:4000]})
        if not ok and self.status == "pass":
            self.status = "fail"
        return ok

    def fact(self, key, value):
        self.facts[key] = value

    def skip(self, reason):
        if self.status == "pass":
            self.status = "skip"
        self.reason = reason

    def to_dict(self):
        return {"name": self.name, "status": self.status, "reason": self.reason, "meta": self.meta,
                "checks": self.checks, "facts": self.facts,
                "passed": sum(1 for c in self.checks if c["ok"]), "failed": sum(1 for c in self.checks if not c["ok"])}


def run_main(module_run, argv=None):
    """The common entry point of a scenario module: parse, bind to the lane, run, write the result."""
    ap = argparse.ArgumentParser()
    ap.add_argument("--lane", required=True)
    ap.add_argument("--param", action="append", default=[])
    ap.add_argument("--result", required=True)
    a = ap.parse_args(argv)
    params = {}
    for p in a.param:
        k, _, v = p.partition("=")
        params[k] = v
    lane = SimLane(a.lane)
    if not lane.socket.exists():
        sys.exit("lane %s is not up (no socket %s)" % (a.lane, lane.socket))
    # every client of this process is pointed at the lane before anything else runs
    os.environ.update(lane.env())
    result = Result(Path(a.result).stem, lane=a.lane, pid=os.getpid(), **params)
    try:
        module_run(lane, params, result)
    except Exception as ex:  # noqa: BLE001
        result.status = "error"
        result.reason = "%s: %s" % (type(ex).__name__, ex)
        result.facts["traceback"] = traceback.format_exc()[-4000:]
    Path(a.result).write_text(json.dumps(result.to_dict(), indent=1, sort_keys=True, default=str))
    print("RESULT %s: %s (%d checks, %d failed) %s" % (result.name, result.status, len(result.checks),
                                                      result.to_dict()["failed"], result.reason or ""))
    return 0 if result.status in ("pass", "skip") else 1
