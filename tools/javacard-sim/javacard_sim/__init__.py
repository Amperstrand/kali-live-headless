#!/usr/bin/env python3
"""javacard_sim: reusable Java Card integration testing on disposable simulators (amperstrand-ops#346/#351 lineage).

One runner, N throwaway cards. Every card is one simulator process behind its own private pcscd
instance in its own network and mount namespace, so nothing a lane does can reach a reader, a
card or a port of the host: the Oracle simulator listens on 0.0.0.0 and pcscd loads every USB
driver it can see (specte-rs tools/labgrid/README.md: "what a lane can multiply needs no
coordination; it needs isolation"). A lane is created per test case, used by a scenario, and
destroyed; the evidence is a log per case and a sha256 per log.

  kit.py          the pinned simulator kit, verified by sha256 before anything starts
  lane.py         the disposable lane: simulator + private pcscd, up / recycle / down
  gp.py           GlobalPlatformPro through a lane (refuses without one)
  redact.py       key check values and test keys out of a log before it is kept
  scenarios/      the executable tests (CAP lifecycle, pysatochip wallet regression, GP edges)
  runner.py       the matrix: scenarios x applet versions x clients, in parallel, to results.json

Nothing of Oracle is in this repository: the kit stays where the owner accepted its licence.
Nothing here talks to a real card: every client is pointed at a lane socket and the scenarios
refuse to run without one.
"""
