#!/usr/bin/env python3
"""prta-receipt: build and independently verify a PRTA virtual-lab receipt.

Two modes, one file, standard library only.

  build   runs INSIDE the outer guest, as guest-root, at the end of a lab run: it
          reads the junit files the pinned run-local-tests.sh wrote, the metrics the
          lab sampled, the record file /etc/ci-jobvm/prta and the job input, and
          writes receipt.json + SHA256SUMS into the evidence directory.

  verify  runs on the HOST, outside the guest, after the evidence came back: it
          re-derives the verdict from the junit files and the job input ON ITS OWN
          — the guest's receipt.json is compared against that derivation, never
          trusted. A forged PASS, a missing or skipped required test, a changed
          artifact, a pin that is not the profile's, an evidence file the SUMS does
          not cover: none of them can verify as PASS.

Verdicts (per tier, and overall): PASS | FAIL | BLOCKED | NOT_RUN.
Exit: 0 PASS, 1 FAIL, 2 BLOCKED, 3 NOT_RUN, 4 usage/invalid input.

Schema: amperstrand-prta-receipt/v1. Not signed (D-25 is a separate gate): the
integrity here is digest consistency, not cryptographic authority.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import sys
import xml.etree.ElementTree as ET
from glob import glob

SCHEMA = "amperstrand-prta-receipt/v1"
JOB_SCHEMA = "amperstrand-prta-job/v1"
PASS, FAIL, BLOCKED, NOT_RUN = "PASS", "FAIL", "BLOCKED", "NOT_RUN"
EXIT = {PASS: 0, FAIL: 1, BLOCKED: 2, NOT_RUN: 3}
HEX64 = re.compile(r"^[0-9a-f]{64}$")
HEX128 = re.compile(r"^[0-9a-f]{128}$")
HEX40 = re.compile(r"^[0-9a-f]{40}$")
TEST_ID = re.compile(r"^tests/(?:api|gateway-tests)/test_[a-z0-9_]+\.py::test_[A-Za-z0-9_]+$")
SAFE_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
ARTIFACT_NAME = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]*\.(ipk|apk)$")
# every junit outcome that is not a pass, as pytest-json/junit names them
NON_PASS = ("skipped", "error", "failure", "disabled")


class Invalid(Exception):
    """An input that does not parse or is not allowed — never a verdict of any kind."""


def sha256_file(path: str) -> str:
    h = hashlib.sha256()
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def read_job(job_dir: str) -> dict:
    """The job input: job.json + the artifact it names. Validated strictly, because the
    directory is the one thing in the guest a non-root user owns."""
    path = os.path.join(job_dir, "job.json")
    with open(path, encoding="utf-8") as f:
        job = json.load(f)
    if job.get("schema") != JOB_SCHEMA:
        raise Invalid(f"job.json: schema must be {JOB_SCHEMA}")
    run_id = job.get("run_id")
    if not isinstance(run_id, str) or not re.fullmatch(r"prta-[0-9]{8}T[0-9]{6}Z-[0-9a-f]{8}", run_id):
        raise Invalid("job.json: run_id must look like prta-YYYYMMDDTHHMMSSZ-<8 hex>")
    art = job.get("artifact")
    if not isinstance(art, dict):
        raise Invalid("job.json: artifact object required")
    name = art.get("name", "")
    if not isinstance(name, str) or not ARTIFACT_NAME.fullmatch(name):
        raise Invalid(f"job.json: artifact.name must be a plain .ipk/.apk file name, got {name!r}")
    digest = art.get("sha256", "")
    if not isinstance(digest, str) or not HEX64.fullmatch(digest):
        raise Invalid("job.json: artifact.sha256 must be 64 lower-case hex")
    rev = job.get("prta_revision", "")
    if not isinstance(rev, str) or not HEX40.fullmatch(rev):
        raise Invalid("job.json: prta_revision must be a 40-hex commit")
    tests = job.get("required_tests")
    if not isinstance(tests, list) or not tests or not all(isinstance(t, str) and TEST_ID.fullmatch(t) for t in tests):
        raise Invalid("job.json: required_tests must be a non-empty list of tests/<suite>/test_x.py::test_y ids")
    if len(set(tests)) != len(tests):
        raise Invalid("job.json: required_tests has duplicates")
    sums_path = os.path.join(job_dir, "inputs", "SHA256SUMS")
    if not os.path.isfile(sums_path):
        raise Invalid("inputs/SHA256SUMS missing")
    sums: dict[str, str] = {}
    with open(sums_path, encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split(None, 1)
            if len(parts) != 2 or not HEX64.fullmatch(parts[0]):
                raise Invalid("inputs/SHA256SUMS: a line is not '<sha256>  <name>'")
            sums[parts[1].lstrip("*")] = parts[0]
    if sums.get(name) != digest:
        raise Invalid(f"inputs/SHA256SUMS does not bind {name} to the artifact's sha256")
    artifact = os.path.join(job_dir, "inputs", name)
    if not os.path.isfile(artifact):
        raise Invalid(f"inputs/{name}: the artifact is not in the job input")
    return {"job": job, "artifact_path": artifact, "sums": sums}


def read_record(path: str = "/etc/ci-jobvm/prta") -> dict:
    """/etc/ci-jobvm/prta: what the image holds, written by the build hook (key=value)."""
    rec: dict[str, str] = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if not line or line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            rec[k.strip()] = v.strip()
    return rec


def read_pins(profile_path: str) -> dict:
    """PRTA_* assignments from the profile, without sourcing it."""
    pins: dict[str, str] = {}
    with open(profile_path, encoding="utf-8") as f:
        for line in f:
            m = re.match(r"^(PRTA_[A-Z0-9_]+)=(.*)$", line.rstrip("\n"))
            if not m:
                continue
            v = m.group(2)
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            pins[m.group(1)] = v
    return pins


def parse_junit(path: str) -> dict[str, str]:
    """test id -> outcome, from the junit pytest wrote (classname tests.api.test_x,
    name test_y[...]); a file that is not junit raises Invalid."""
    outcomes: dict[str, str] = {}
    root = ET.parse(path).getroot()
    for tc in root.iter("testcase"):
        cls = tc.get("classname", "")
        name = (tc.get("name") or "").split("[", 1)[0]
        m = re.fullmatch(r"tests\.(api|gateway-tests)\.(test_[a-z0-9_]+)", cls)
        if not m or not name:
            continue
        tid = f"tests/{m.group(1)}/{m.group(2)}.py::{name}"
        child_tags = {c.tag for c in tc}
        if "error" in child_tags or "failure" in child_tags:
            outcomes[tid] = "error" if "error" in child_tags else "failure"
        elif "skipped" in child_tags:
            outcomes[tid] = "skipped"
        else:
            outcomes[tid] = "passed"
    if not outcomes and not list(root.iter("testsuite")):
        raise Invalid(f"{path}: not a junit file")
    return outcomes


def derive(job: dict, junit_dir: str, pins: dict) -> tuple[dict, str, list[str]]:
    """The verdict from the junit files and the required-test list alone.
    Returns (tests: {id: outcome|'missing'}, tests_verdict, reasons)."""
    tests: dict[str, str] = {}
    for path in sorted(glob(os.path.join(junit_dir, "*.xml"))):
        for tid, out in parse_junit(path).items():
            tests[tid] = out   # a repeated id keeps the worse outcome below
    reasons: list[str] = []
    verdict = PASS
    for tid in job["required_tests"]:
        out = tests.get(tid, "missing")
        if out == "passed":
            continue
        tests[tid] = out
        if out == "missing":
            verdict, why = BLOCKED, "missing"
        elif out == "skipped":
            verdict, why = NOT_RUN, "skipped"
        else:
            verdict, why = FAIL, out
        reasons.append(f"required {tid}: {why}")
        if verdict == FAIL:
            break
    return tests, verdict, reasons


def cmd_build(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="prta-receipt build")
    ap.add_argument("--job-dir", required=True)
    ap.add_argument("--evidence", required=True)
    ap.add_argument("--junit-dir", required=True)
    ap.add_argument("--metrics", required=True)
    ap.add_argument("--timings", required=True)
    ap.add_argument("--blockers", default="", help="why the lab could not reach the tests, if it could not")
    ap.add_argument("--isolation", default="NOT_RUN", help="PASS|FAIL|NOT_RUN of the sentinel probes")
    a = ap.parse_args(argv)
    with open(a.timings, encoding="utf-8") as f:
        timings = json.load(f)
    with open(a.metrics, encoding="utf-8") as f:
        metrics = json.load(f)
    job = read_job(a.job_dir)["job"]
    record = read_record()
    junit_dir = a.junit_dir if os.path.isdir(a.junit_dir) else None
    tests, tests_verdict, reasons = ({"all": "missing"}, BLOCKED, ["no junit was written: the lab did not reach the tests"]) \
        if junit_dir is None else derive(job, junit_dir, {})
    blockers = [b for b in a.blockers.split("|") if b.strip()] if a.blockers else []
    lab = PASS if (junit_dir is not None and not blockers) else (BLOCKED if blockers else FAIL)
    overall = PASS if (lab == PASS and tests_verdict == PASS and a.isolation == PASS) else (
        tests_verdict if lab == PASS else lab)
    receipt = {
        "schema": SCHEMA,
        "run_id": job["run_id"],
        "work": {
            "prta_revision": record.get("prta_revision"),
            "openwrt_version": record.get("openwrt_version"),
            "openwrt_image_sha256": record.get("openwrt_image_sha256"),
            "debian_snapshot": record.get("debian_snapshot"),
            "debian_image_sha512": record.get("debian_image_sha512"),
            "cdk_mintd_version": record.get("cdk_mintd_version"),
            "cdk_mintd_sha256": record.get("cdk_mintd_sha256"),
            "runner_sha256": {k[len("runner_sha256_"):]: v for k, v in record.items() if k.startswith("runner_sha256_")},
        },
        "job": {"run_id": job["run_id"], "artifact": job["artifact"], "required_tests": job["required_tests"]},
        "tests": tests,
        "timings_s": timings,
        "resources": metrics,
        "verdict": {"lab": lab, "tests": tests_verdict, "isolation": a.isolation, "overall": overall},
        "reasons": reasons + blockers,
    }
    os.makedirs(a.evidence, exist_ok=True)
    out = os.path.join(a.evidence, "receipt.json")
    with open(out, "w", encoding="utf-8") as f:
        json.dump(receipt, f, indent=1, sort_keys=True)
        f.write("\n")
    sums = []
    for root, _dirs, files in os.walk(a.evidence):
        for fn in sorted(files):
            if fn == "SHA256SUMS":
                continue
            p = os.path.join(root, fn)
            sums.append(f"{sha256_file(p)}  {os.path.relpath(p, a.evidence)}")
    with open(os.path.join(a.evidence, "SHA256SUMS"), "w", encoding="utf-8") as f:
        f.write("\n".join(sorted(sums)) + "\n")
    print(f"prta-receipt: built {out}: overall {overall} (lab {lab}, tests {tests_verdict}, isolation {a.isolation})")
    return EXIT[overall]


def check_sums(evidence: str) -> list[str]:
    """Every file under evidence is covered by SHA256SUMS with the right digest, and the
    SUMS names nothing outside it."""
    bad: list[str] = []
    path = os.path.join(evidence, "SHA256SUMS")
    if not os.path.isfile(path):
        return ["evidence/SHA256SUMS missing"]
    listed: dict[str, str] = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            parts = line.rstrip("\n").split("  ", 1)
            if len(parts) != 2 or not HEX64.fullmatch(parts[0]):
                bad.append("SHA256SUMS: malformed line")
                continue
            rel = parts[1]
            if rel.startswith("/") or ".." in rel.split("/"):
                bad.append(f"SHA256SUMS: path outside evidence: {rel}")
                continue
            listed[rel] = parts[0]
    present = set()
    for root, _dirs, files in os.walk(evidence):
        for fn in files:
            rel = os.path.relpath(os.path.join(root, fn), evidence)
            if rel == "SHA256SUMS":
                continue
            present.add(rel)
            if rel not in listed:
                bad.append(f"not covered by SHA256SUMS: {rel}")
            elif sha256_file(os.path.join(evidence, rel)) != listed[rel]:
                bad.append(f"digest differs from SHA256SUMS: {rel}")
    for rel in sorted(set(listed) - present):
        bad.append(f"named in SHA256SUMS but absent: {rel}")
    return bad


def cmd_verify(argv: list[str]) -> int:
    ap = argparse.ArgumentParser(prog="prta-receipt verify")
    ap.add_argument("--evidence", required=True, help="the extracted evidence directory")
    ap.add_argument("--job-dir", required=True, help="the job input as the host shipped it")
    ap.add_argument("--profile", required=True, help="the profile the image was built from")
    ap.add_argument("--out", help="write the host-side verdict here (json)")
    a = ap.parse_args(argv)
    problems: list[str] = []     # integrity: anything here is BLOCKED, whatever the tests said
    test_reasons: list[str] = []  # what the junit files say about the required tests

    def finish(verdict: str) -> int:
        reasons = problems + test_reasons
        report = {"schema": SCHEMA, "side": "host", "verdict": verdict, "reasons": reasons,
                  "integrity_problems": len(problems), "test_reasons": len(test_reasons)}
        text = json.dumps(report, indent=1, sort_keys=True) + "\n"
        if a.out:
            with open(a.out, "w", encoding="utf-8") as f:
                f.write(text)
        print(text, end="")
        return EXIT[verdict]

    try:
        job_in = read_job(a.job_dir)
    except Invalid as e:
        problems.append(f"job input invalid: {e}")
        return finish(BLOCKED)
    job, pins = job_in["job"], read_pins(a.profile)
    if job["prta_revision"] != pins.get("PRTA_REVISION"):
        problems.append("job.json prta_revision is not the profile's PRTA_REVISION")
    plan = pins.get("PRTA_REQUIRED_TESTS", "").split()
    if plan and sorted(plan) != sorted(job["required_tests"]):
        problems.append("job.json required_tests is not the profile's PRTA_REQUIRED_TESTS")

    problems.extend(check_sums(a.evidence))
    receipt_path = os.path.join(a.evidence, "receipt.json")
    if not os.path.isfile(receipt_path):
        problems.append("evidence/receipt.json missing")
        return finish(BLOCKED)
    with open(receipt_path, encoding="utf-8") as f:
        receipt = json.load(f)
    if receipt.get("schema") != SCHEMA:
        problems.append("receipt.json: wrong schema")
    if receipt.get("run_id") != job["run_id"]:
        problems.append("receipt.json: run_id is not the job's")
    # the artifact: the receipt's binding must equal the host's own digest of its own input
    actual = sha256_file(job_in["artifact_path"])
    if actual != job["artifact"]["sha256"]:
        problems.append("the host's artifact does not match job.json (the input changed under the run)")
    if (receipt.get("job") or {}).get("artifact", {}).get("sha256") != actual:
        problems.append("receipt.json binds a different artifact than the host's input")
    # the pins: the image's record must be the profile's
    work = receipt.get("work") or {}
    for rk, pk in (("prta_revision", "PRTA_REVISION"), ("openwrt_image_sha256", "PRTA_OPENWRT_IMAGE_SHA256"),
                   ("debian_image_sha512", "PRTA_DEBIAN_IMAGE_SHA512"), ("cdk_mintd_version", "PRTA_CDK_MINTD_VERSION"),
                   ("openwrt_version", "PRTA_OPENWRT_VERSION"), ("debian_snapshot", "PRTA_DEBIAN_SNAPSHOT")):
        if work.get(rk) != pins.get(pk):
            problems.append(f"receipt work.{rk} is not the profile's {pk}")
    for name, key in (("prta-lab.sh", "PRTA_RUNNER_SHA256_LAB"), ("prta-receipt.py", "PRTA_RUNNER_SHA256_RECEIPT"),
                      ("prta-preflight.py", "PRTA_RUNNER_SHA256_PREFLIGHT")):
        if (work.get("runner_sha256") or {}).get(name) != pins.get(key):
            problems.append(f"receipt work.runner_sha256[{name}] is not the profile's {key}")
    # the timings: every phase present, non-negative
    t = receipt.get("timings_s") or {}
    for phase in ("preflight", "prepare", "start_poc", "install", "tests", "stop_poc", "teardown", "total"):
        v = t.get(phase)
        if not isinstance(v, (int, float)) or v < 0:
            problems.append(f"timings_s.{phase} missing or negative")

    # the verdict, re-derived from the junit files — never read from the receipt
    junit_dir = os.path.join(a.evidence, "junit")
    if os.path.isdir(junit_dir):
        _tests, tests_verdict, test_reasons = derive(job, junit_dir, pins)
    else:
        tests_verdict = BLOCKED
        test_reasons.append("evidence/junit missing")
    claimed = (receipt.get("verdict") or {})
    if claimed.get("overall") == PASS and (problems or tests_verdict != PASS or claimed.get("isolation") != PASS or claimed.get("lab") != PASS):
        problems.append("receipt.json claims PASS where the host derives otherwise: forged or stale")
    if problems:
        return finish(BLOCKED)
    if tests_verdict != PASS:
        return finish(tests_verdict)
    if claimed.get("isolation") != PASS:
        return finish(BLOCKED)
    if claimed.get("lab") != PASS:
        return finish(FAIL if claimed.get("lab") == FAIL else BLOCKED)
    return finish(PASS)


def cmd_job(argv: list[str]) -> int:
    """Print the validated job as the lab consumes it: run_id and the artifact's
    name, digest and path relative to the job directory. Exit 2 on anything else."""
    ap = argparse.ArgumentParser(prog="prta-receipt job")
    ap.add_argument("--job-dir", required=True)
    a = ap.parse_args(argv)
    try:
        j = read_job(a.job_dir)
    except Invalid as e:
        print(f"job input invalid: {e}", file=sys.stderr)
        return 2
    out = {"run_id": j["job"]["run_id"], "artifact": {
        "name": j["job"]["artifact"]["name"], "sha256": j["job"]["artifact"]["sha256"],
        "path": os.path.relpath(j["artifact_path"], os.path.abspath(a.job_dir))}}
    print(json.dumps(out, sort_keys=True))
    return 0


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else argv
    if not argv or argv[0] not in ("build", "verify", "job"):
        print(__doc__, file=sys.stderr)
        return 4
    if argv[0] == "job":
        return cmd_job(argv[1:])
    try:
        return cmd_build(argv[1:]) if argv[0] == "build" else cmd_verify(argv[1:])
    except Invalid as e:
        print(f"prta-receipt: BLOCKED: {e}", file=sys.stderr)
        return 2


if __name__ == "__main__":
    sys.exit(main())
