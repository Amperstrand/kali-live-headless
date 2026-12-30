#!/usr/bin/env python3
"""prta-preflight — is this guest READY to run the PRTA virtual lab? (stdlib only)

  prta.sh preflight --format json|text          # from the profile, anywhere (workstation)
  /opt/prta/bin/prta-preflight.py --mode guest  # inside a prta image, before the lab runs

Output: amperstrand-prta-preflight/v1 — mode, pins, record, checks, reasons, verdict.
Exit 0 READY, 3 NOT_RUN, 2 unreadable input.

The verdict is pure: every REQUIRED check must be ok. In guest mode that is: the image
record equals the profile's pins (PRTA revision, image digests, mint version); the
three runner files are the ones the record names (the entrypoint checks itself); the
pinned images and the provisioned client overlay are present at their digests;
/dev/kvm is usable and the CPU exposes vmx/svm (nested KVM — without it the inner
VMs would crawl and the lab is NOT_RUN, never silently TCG); memory and scratch above
the floors; the binaries and the venv's modules present; the provisioned client holds
openssh-server and curl (what the targeted tests drive it with). A workstation is
never READY: the lab runs only inside the image.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
from glob import glob

SCHEMA = "amperstrand-prta-preflight/v1"
OPT = "/opt/prta"
RECORD = "/etc/ci-jobvm/prta"
VENV_PY = f"{OPT}/home.golden/.tollgate-test-venv/bin/python"
RUNNERS = ("prta-lab.sh", "prta-receipt.py", "prta-preflight.py")
MODULES = ("pytest", "coincurve", "cbor2", "requests", "paramiko", "yaml", "httpx")
REQUIRED_CLIENT_PACKAGES = ("openssh-server", "curl")
ALL_CLIENT_PACKAGES = ("openssh-server", "curl", "iputils-ping", "iproute2", "chromium", "python3-pip")
HEX64 = re.compile(r"^[0-9a-f]{64}$")
HEX128 = re.compile(r"^[0-9a-f]{128}$")


def sha(path: str, algo: str) -> str:
    h = hashlib.new(algo)
    with open(path, "rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def read_kv(path: str) -> dict[str, str]:
    out: dict[str, str] = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.rstrip("\n")
            if line.startswith("#") or "=" not in line:
                continue
            k, v = line.split("=", 1)
            out[k.strip()] = v.strip()
    return out


def read_pins(profile: str) -> dict[str, str]:
    """The profile's PRTA_* lines, unquoted."""
    pins: dict[str, str] = {}
    for k, v in read_kv(profile).items():
        if k.startswith("PRTA_"):
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            pins[k] = v
    return pins


def check(checks: list, name: str, ok: bool, detail: str, required: bool = True) -> None:
    checks.append({"name": name, "ok": bool(ok), "detail": detail, "required": required})


def run(cmd: list[str], timeout: int = 60) -> tuple[int, str]:
    try:
        p = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
    except (OSError, subprocess.TimeoutExpired) as e:
        return 127, str(e)
    return p.returncode, (p.stdout + p.stderr).strip()


REC_TO_PIN = {"prta_revision": "PRTA_REVISION", "openwrt_version": "PRTA_OPENWRT_VERSION", "openwrt_image": "PRTA_OPENWRT_IMAGE",
              "openwrt_image_sha256": "PRTA_OPENWRT_IMAGE_SHA256", "debian_snapshot": "PRTA_DEBIAN_SNAPSHOT", "debian_image": "PRTA_DEBIAN_IMAGE",
              "debian_image_sha512": "PRTA_DEBIAN_IMAGE_SHA512", "cdk_mintd_version": "PRTA_CDK_MINTD_VERSION", "test_plan": "PRTA_TEST_PLAN",
              "required_tests": "PRTA_REQUIRED_TESTS", "min_mem_mb": "PRTA_MIN_MEM_MB", "scratch_min_gb": "PRTA_SCRATCH_MIN_GB"}


def pins_from_record(rec: dict[str, str]) -> dict[str, str]:
    return {pin: rec[k] for k, pin in REC_TO_PIN.items() if k in rec}


def guest_checks(pins: dict[str, str], rec: dict[str, str], root: str, compare_record: bool) -> list:
    checks: list = []
    opt = root + OPT
    if compare_record:
        # the record must say what the profile says (a host-side check; inside the guest the
        # pins ARE the record's, and what is checked there is the files against the record)
        for rk, pk in REC_TO_PIN.items():
            if rk in rec:
                check(checks, f"record.{rk}", rec.get(rk) == pins.get(pk), f"record {rec.get(rk)!r} vs pin {pins.get(pk)!r}")
    # the entrypoints are the ones the record names (the preflight checks itself too)
    for name in RUNNERS:
        p = f"{opt}/bin/{name}"
        want = rec.get(f"runner_sha256_{name}", "")
        have = sha(p, "sha256") if os.path.isfile(p) else ""
        check(checks, f"runner.{name}", have != "" and have == want, f"{have[:12]} vs record {want[:12]}")
    # images at their digests, the provisioned client overlay as the build left it
    oi, di = f"{opt}/images/{pins.get('PRTA_OPENWRT_IMAGE', '')}", f"{opt}/images/{pins.get('PRTA_DEBIAN_IMAGE', '')}"
    cp = f"{opt}/images/client-provisioned.qcow2"
    check(checks, "image.openwrt", os.path.isfile(oi) and sha(oi, "sha256") == pins.get("PRTA_OPENWRT_IMAGE_SHA256"), oi)
    check(checks, "image.debian", os.path.isfile(di) and sha(di, "sha512") == pins.get("PRTA_DEBIAN_IMAGE_SHA512"), di)
    check(checks, "image.client_provisioned", os.path.isfile(cp) and sha(cp, "sha256") == rec.get("client_provisioned_sha256"), cp)
    # nested KVM: usable /dev/kvm and a CPU that exposes vmx/svm
    kvm = os.access(root + "/dev/kvm", os.R_OK | os.W_OK) if root == "" else os.path.isfile(root + "/dev/kvm")
    flags = ""
    try:
        with open(root + "/proc/cpuinfo", encoding="utf-8") as f:
            for line in f:
                if line.startswith("flags") or line.startswith("Features"):
                    flags = line
                    break
    except OSError:
        pass
    check(checks, "kvm.device", kvm, "/dev/kvm usable")
    check(checks, "kvm.nested_cpu", bool(re.search(r"\b(vmx|svm)\b", flags)), "cpu flags carry vmx/svm")
    # floors (the work order's envelope for one lab: 4 vCPU / 8 GiB; the lab's own minimum is 2048 MB)
    min_mem = int(pins.get("PRTA_MIN_MEM_MB", "3072"))
    avail = 0
    try:
        with open(root + "/proc/meminfo", encoding="utf-8") as f:
            for line in f:
                if line.startswith("MemAvailable:"):
                    avail = int(line.split()[1]) // 1024
    except OSError:
        pass
    check(checks, "memory.available", avail >= min_mem, f"{avail} MB available, floor {min_mem} MB")
    try:
        free_gb = shutil.disk_usage(opt).free // (1 << 30)
    except OSError:
        free_gb = -1
    check(checks, "scratch.free", free_gb >= int(pins.get("PRTA_SCRATCH_MIN_GB", "6")), f"{free_gb} GB free under {opt}, floor {pins.get('PRTA_SCRATCH_MIN_GB', '6')} GB")
    # tools, the mint, the venv's modules
    for tool in ("qemu-system-x86_64", "qemu-img", "genisoimage", "sshpass", "jq", "ip", "iptables", "dnsmasq"):
        check(checks, f"tool.{tool}", shutil.which(tool) is not None, shutil.which(tool) or "absent")
    mint = root + "/opt/cdk-mintd/cdk-mintd"
    rc, out = run([mint, "--version"]) if (root == "" and os.path.isfile(mint)) else (1, "not run here")
    check(checks, "mint.version", rc == 0 and pins.get("PRTA_CDK_MINTD_VERSION", "") in out, out[:120])
    check(checks, "mint.digest", os.path.isfile(mint) and sha(mint, "sha256") == rec.get("cdk_mintd_sha256"), rec.get("cdk_mintd_sha256", "")[:12])
    if root == "":
        rc, out = run([VENV_PY, "-c", "import " + ", ".join(MODULES)], timeout=120)
    else:
        rc, out = 1, "not run against a fake root"
    check(checks, "venv.modules", rc == 0, out[:160])
    # PRTA at the pinned commit, clean
    prta = root + OPT + "/prta"
    if root == "":
        rc, out = run(["git", "-C", prta, "rev-parse", "HEAD"])
        clean_rc, _ = run(["git", "-C", prta, "status", "--porcelain"])
    else:
        rc, out, clean_rc = 1, "not run against a fake root", 1
    check(checks, "prta.checkout", rc == 0 and out == pins.get("PRTA_REVISION") and clean_rc == 0, f"{out[:12]} clean={clean_rc == 0}")
    # the provisioned client holds what the targeted tests drive it with
    for pkg in ALL_CLIENT_PACKAGES:
        have = rec.get(f"client_package_{pkg}", "")
        check(checks, f"client.{pkg}", have == "present", have or "not recorded", required=pkg in REQUIRED_CLIENT_PACKAGES)
    return checks


def decide(checks: list, mode: str) -> tuple[str, list[str]]:
    reasons = [f"{c['name']}: {c['detail']}" for c in checks if c["required"] and not c["ok"]]
    if mode != "guest":
        return "NOT_RUN", ["a workstation is never READY: the lab runs only inside a prta image"] + reasons
    return ("READY" if not reasons else "NOT_RUN"), reasons


def build(mode: str, pins: dict[str, str], rec: dict[str, str], root: str, compare_record: bool) -> dict:
    checks = guest_checks(pins, rec, root, compare_record) if mode == "guest" else []
    verdict, reasons = decide(checks, mode)
    return {"schema": SCHEMA, "mode": mode, "verdict": verdict, "reasons": reasons,
            "pins": pins, "record": {k: v for k, v in rec.items() if not k.startswith("client_package_")},
            "plan": pins.get("PRTA_TEST_PLAN", "").split(),
            "required_tests": pins.get("PRTA_REQUIRED_TESTS", "").split(),
            "warnings": [f"{c['name']}: {c['detail']}" for c in checks if not c["required"] and not c["ok"]],
            "checks": checks}


def print_text(report: dict) -> None:
    print(f"prta-preflight [{report['mode']}]: {report['verdict']}")
    for c in report["checks"]:
        print(f"  {'ok  ' if c['ok'] else ('FAIL' if c['required'] else 'warn')} {c['name']}: {c['detail']}")
    for r in report["reasons"]:
        print(f"  reason: {r}")


def main(argv: list[str] | None = None) -> int:
    argv = sys.argv[1:] if argv is None else list(argv)
    if argv and argv[0] == "preflight":      # `prta.sh preflight …` hands the word over with the rest
        argv = argv[1:]
    ap = argparse.ArgumentParser(prog="prta-preflight")
    ap.add_argument("--mode", choices=("workstation", "guest"), default=os.environ.get("PRTA_PREFLIGHT_MODE") or ("guest" if os.path.isdir(OPT) else "workstation"))
    ap.add_argument("--format", choices=("json", "text"), default="text")
    ap.add_argument("--profile", default=None, help="the profile (workstation, or to hold a guest's record to it)")
    ap.add_argument("--root", default="", help=argparse.SUPPRESS)   # tests: a fake image root
    a = ap.parse_args(argv)
    try:
        if a.mode == "guest":
            rec = read_kv(a.root + RECORD)
            if a.profile:
                pins, compare = read_pins(a.profile), True
            else:
                pins, compare = pins_from_record(rec), False
        else:
            rec, pins, compare = {}, read_pins(a.profile or os.path.join(os.path.dirname(os.path.abspath(__file__)), "prta.sh")), False
    except OSError as e:
        print(f"prta-preflight: unreadable input: {e}", file=sys.stderr)
        return 2
    report = build(a.mode, pins, rec, a.root, compare)
    if a.format == "json":
        print(json.dumps(report, indent=1, sort_keys=True))
    else:
        print_text(report)
    return 0 if report["verdict"] == "READY" else 3


if __name__ == "__main__":
    sys.exit(main())
