"""Offline tests of the prta venue: profile/hook contract, preflight verdict logic,
the job validator, and the receipt's build + independent verify with its negative
fixtures. Nothing here needs root, KVM, a network or an HP: run `python3 -m unittest
tests.test_prta_profile` from the repository root.
"""
from __future__ import annotations

import hashlib
import json
import os
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest
from unittest import mock

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(HERE)
PROF_DIR = os.path.join(ROOT, "tools", "ci-jobvm-profiles")
PROFILE = os.path.join(PROF_DIR, "prta.sh")
HOOK = os.path.join(PROF_DIR, "hooks", "prta.sh")
LAB = os.path.join(PROF_DIR, "prta-lab.sh")
ALLOW = os.path.join(PROF_DIR, "prta-allow.list")
DEFAULT_ALLOW = os.path.join(ROOT, "tools", "ci-jobvm-allow.list")
FACTORY = os.path.join(ROOT, "tools", "ci-jobvm.sh")

import importlib.util  # noqa: E402


def _load(name: str):
    spec = importlib.util.spec_from_file_location(name.replace("-", "_"), os.path.join(PROF_DIR, name))
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    return mod


receipt = _load("prta-receipt.py")
preflight = _load("prta-preflight.py")


def run(cmd, **kw):
    return subprocess.run(cmd, capture_output=True, text=True, **kw)


def pins_of(path: str) -> dict[str, str]:
    out = {}
    for line in open(path, encoding="utf-8"):
        m = re.match(r"^(PRTA_[A-Z0-9_]+)=(.*)$", line.rstrip("\n"))
        if m:
            v = m.group(2)
            if len(v) >= 2 and v[0] == v[-1] and v[0] in "\"'":
                v = v[1:-1]
            out[m.group(1)] = v
    return out


def sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


class ProfileContract(unittest.TestCase):
    def test_first_meaningful_line_is_profile_name(self):
        first = next(l for l in open(PROFILE, encoding="utf-8") if l.strip() and not l.startswith("#"))
        self.assertEqual(first.strip(), "PROFILE_NAME=prta")

    def test_sourced_as_a_profile_it_declares_and_prints_nothing(self):
        p = run(["bash", "-c", 'set -e; . "$1"; echo "hook=$PROFILE_BUILD_HOOK layer=$PROFILE_LAYER"', "ci-jobvm.sh", PROFILE])
        self.assertEqual(p.returncode, 0, p.stderr)
        self.assertEqual(p.stdout.strip(), "hook=tools/ci-jobvm-profiles/hooks/prta.sh layer=project")
        self.assertEqual(p.stderr, "")

    def test_run_as_a_program_it_is_the_preflight(self):
        p = run(["sh", PROFILE, "preflight", "--format", "json"])
        self.assertEqual(p.returncode, 3, p.stderr)          # a workstation is never READY
        report = json.loads(p.stdout)
        self.assertEqual(report["schema"], "amperstrand-prta-preflight/v1")
        self.assertEqual(report["verdict"], "NOT_RUN")
        self.assertEqual(report["pins"]["PRTA_REVISION"], pins_of(PROFILE)["PRTA_REVISION"])

    def test_hook_parses_and_repeats_the_pins(self):
        self.assertEqual(run(["sh", "-n", HOOK]).returncode, 0)
        prof, hook = pins_of(PROFILE), pins_of(HOOK)
        repeated = {k for k in prof if k in hook}
        self.assertGreaterEqual(len(repeated), 10)
        for k in repeated:
            self.assertEqual(prof[k], hook[k], f"{k} differs between the profile and the hook")
        # the hook names nothing the profile does not
        self.assertEqual(set(hook) - set(prof), set())
        # and the runner digests are the files' own
        for key, name in (("PRTA_RUNNER_SHA256_LAB", "prta-lab.sh"), ("PRTA_RUNNER_SHA256_RECEIPT", "prta-receipt.py"),
                          ("PRTA_RUNNER_SHA256_PREFLIGHT", "prta-preflight.py")):
            self.assertEqual(prof[key], sha256(open(os.path.join(PROF_DIR, name), "rb").read()), f"{name} moved: re-pin {key}")
        self.assertNotIn("__PRTA_", open(HOOK).read() + open(PROFILE).read())

    def test_every_prepare_image_call_passes_the_pinned_openwrt_version(self):
        """PRTA's DEFAULT_OPENWRT_VERSION is 24.10.1 at the pin and the image file name derives from
        the version: a prepare-image without the flag would look for the 24.10 image and miss the
        pinned one. Every call — the build hook's and the guest entrypoint's — names the pin."""
        invocation = re.compile(r'virtual-lab\.py["\']?\s+prepare-image\b')
        for path in (HOOK, LAB):
            with self.subTest(file=os.path.relpath(path, ROOT)):
                calls = [l.rstrip("\n") for l in open(path, encoding="utf-8")
                         if not l.lstrip().startswith("#") and invocation.search(l)]
                self.assertTrue(calls, "no prepare-image call found")
                for call in calls:
                    self.assertIn("--openwrt-version", call, call)
                    self.assertIn("PRTA_OPENWRT_VERSION", call, call)

    def test_openwrt_version_is_at_least_the_d110_floor(self):
        """D-110 (amperstrand-ops #291): OpenWrt 25.12.7 is the minimum supported series; 24.10.x
        is out of interest. A pin below the floor is a 24.10-era router with an .ipk-era lab."""
        floor = (25, 12, 7)
        for path in (PROFILE, HOOK):
            with self.subTest(file=os.path.relpath(path, ROOT)):
                version = pins_of(path)["PRTA_OPENWRT_VERSION"]
                self.assertRegex(version, r"^\d+(\.\d+)+$", "PRTA_OPENWRT_VERSION is not a dotted version")
                parsed = tuple(int(p) for p in version.split("."))
                self.assertGreaterEqual(parsed, floor,
                                        f"PRTA_OPENWRT_VERSION={version} is below the D-110 floor "
                                        f"{'.'.join(map(str, floor))} (amperstrand-ops #291)")

    def test_allowlist_only_adds(self):
        default = {l.strip() for l in open(DEFAULT_ALLOW) if l.strip() and not l.startswith("#")}
        ours = {l.strip() for l in open(ALLOW) if l.strip() and not l.startswith("#")}
        self.assertTrue(default <= ours, default - ours)
        self.assertEqual(ours - default, {"downloads.openwrt.org", "cloud.debian.org"})

    def test_required_tests_are_the_plan_and_exist_at_the_pin(self):
        pins = pins_of(PROFILE)
        plan_files, required = pins["PRTA_TEST_PLAN"].split(), pins["PRTA_REQUIRED_TESTS"].split()
        self.assertEqual({r.split("::")[0] for r in required}, set(plan_files))
        self.assertEqual(len(required), 19)
        for r in required:
            self.assertRegex(r, receipt.TEST_ID)

    def test_rendered_build_script_parses(self):
        p = run([FACTORY, "image", "script", "--profile", PROFILE])
        if p.returncode != 0:
            self.skipTest(f"image script needs the factory host: {p.stderr.strip()[:120]}")
        self.assertEqual(run(["sh", "-n"], input=p.stdout).returncode, 0)
        self.assertIn("run_step 'prta: clone'", p.stdout)
        self.assertIn("client: first boot (persistent mode)", p.stdout)
        self.assertIn("NOPASSWD: /opt/prta/bin/prta-lab", p.stdout)


class ShellOptions(unittest.TestCase):
    """The factory extension: refused before anything is made, saying which and why."""

    def check(self, args, needle):
        p = run([FACTORY] + args)
        self.assertIn(needle, p.stderr, p.stderr)

    def test_refusals(self):
        P = ["shell", "--profile", PROFILE]
        self.check(P + ["--no-egress"], "--no-egress and --evidence are for a shell with a command")
        self.check(P + ["--evidence", "evidence", "--", "true"], "must be absolute")
        self.check(P + ["--evidence", "/evidence/../x", "--", "true"], "must be a plain path")
        self.check(P + ["--evidence-out", "/tmp/x", "--", "true"], "--evidence-out is for a shell with --evidence")
        self.check(["run", "--repo", "a/b", "--no-egress"], "--no-egress is an option of shell")
        self.check(["run", "--repo", "a/b", "--evidence", "/e"], "--evidence is an option of shell")

    def test_the_guest_script_carries_the_export_only_when_asked(self):
        src = open(FACTORY, encoding="utf-8").read()
        self.assertIn("guest_evidence_export", src)
        self.assertIn("evidence_keep", src)
        # the no-egress shell never starts the proxy
        body = src[src.index("cmd_shell() {"):src.index("\nstatus_cmd() {") if "\nstatus_cmd() {" in src else len(src)]
        self.assertRegex(body, r'if \[ -z "\$SHELL_NO_EGRESS" \]; then\n\s+prepare_allowlist')


class JobInput(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="prta-job-")
        self.job = os.path.join(self.tmp, "job")
        os.makedirs(os.path.join(self.job, "inputs"))
        self.art = b"fake-ipk-" + os.urandom(16)
        self.sha = sha256(self.art)
        open(os.path.join(self.job, "inputs", "tollgate-wrt.ipk"), "wb").write(self.art)
        open(os.path.join(self.job, "inputs", "SHA256SUMS"), "w").write(f"{self.sha}  tollgate-wrt.ipk\n")
        self.meta = {"schema": "amperstrand-prta-job/v1", "run_id": "prta-20261230T210000Z-0a1b2c3d",
                     "artifact": {"name": "tollgate-wrt.ipk", "sha256": self.sha},
                     "prta_revision": pins_of(PROFILE)["PRTA_REVISION"], "required_tests": pins_of(PROFILE)["PRTA_REQUIRED_TESTS"].split()}
        self.write_meta()

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write_meta(self, **over):
        m = {**self.meta, **over}
        if "artifact" in over and "name" in over["artifact"] and "sha256" not in over["artifact"]:
            m["artifact"] = {**self.meta["artifact"], **over["artifact"]}
        open(os.path.join(self.job, "job.json"), "w").write(json.dumps(m))

    def test_valid_job(self):
        j = receipt.read_job(self.job)
        self.assertEqual(j["job"]["artifact"]["name"], "tollgate-wrt.ipk")
        self.assertEqual(os.path.relpath(j["artifact_path"], self.job), "inputs/tollgate-wrt.ipk")

    def test_refuses_traversal_and_odd_names(self):
        for name in ("../x.ipk", "inputs/y.ipk", "a b.ipk", "x.exe", "/abs.ipk", "x.ipk\n"):
            with self.subTest(name=name):
                self.write_meta(artifact={"name": name})
                with self.assertRaises(receipt.Invalid):
                    receipt.read_job(self.job)

    def test_refuses_a_digest_the_sums_do_not_bind(self):
        open(os.path.join(self.job, "inputs", "SHA256SUMS"), "w").write(f"{'0' * 64}  tollgate-wrt.ipk\n")
        with self.assertRaises(receipt.Invalid):
            receipt.read_job(self.job)

    def test_refuses_foreign_test_ids_and_bad_run_id(self):
        self.write_meta(required_tests=["tests/api/test_x.py::test_y", "lib/deploy.py::evil"])
        with self.assertRaises(receipt.Invalid):
            receipt.read_job(self.job)
        self.write_meta(required_tests=self.meta["required_tests"], run_id="prta-lab")
        with self.assertRaises(receipt.Invalid):
            receipt.read_job(self.job)


JUNIT = textwrap.dedent("""\
    <?xml version="1.0" encoding="utf-8"?>
    <testsuites><testsuite name="pytest" errors="{errors}" failures="{failures}" skipped="{skipped}" tests="{n}" time="1.0">
    {cases}</testsuite></testsuites>
    """)


def junit_for(ids, outcomes):
    cases, err, fail, skip = [], 0, 0, 0
    for tid in ids:
        f, name = tid.split("::")
        cls = f[:-3].replace("/", ".")
        out = outcomes.get(tid, "passed")
        inner = ""
        if out == "failure":
            inner, fail = "<failure message='x'>x</failure>", fail + 1
        elif out == "error":
            inner, err = "<error message='x'>x</error>", err + 1
        elif out in ("skipped", "xfail"):
            inner, skip = "<skipped type='pytest.skip' message='s'>s</skipped>", skip + 1
        cases.append(f'<testcase classname="{cls}" name="{name.split("::")[-1]}" time="0.1">{inner}</testcase>')
    return JUNIT.format(errors=err, failures=fail, skipped=skip, n=len(ids), cases="\n".join(cases))


class ReceiptRoundTrip(unittest.TestCase):
    """build (as the guest) → tamper → verify (as the host)."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="prta-receipt-")
        self.pins = pins_of(PROFILE)
        self.art = b"artifact-bytes-" + os.urandom(8)
        self.sha = sha256(self.art)
        os.makedirs(os.path.join(self.tmp, "job", "inputs"))
        open(os.path.join(self.tmp, "job", "inputs", "tollgate-wrt.ipk"), "wb").write(self.art)
        open(os.path.join(self.tmp, "job", "inputs", "SHA256SUMS"), "w").write(f"{self.sha}  tollgate-wrt.ipk\n")
        self.required = self.pins["PRTA_REQUIRED_TESTS"].split()
        json.dump({"schema": "amperstrand-prta-job/v1", "run_id": "prta-20263012T000000Z-00000000",
                   "artifact": {"name": "tollgate-wrt.ipk", "sha256": self.sha}, "prta_revision": self.pins["PRTA_REVISION"],
                   "required_tests": self.required}, open(os.path.join(self.tmp, "job", "job.json"), "w"))
        self.job = os.path.join(self.tmp, "job")
        self.ev = os.path.join(self.tmp, "ev")
        os.makedirs(os.path.join(self.ev, "junit"))
        self.jdir = os.path.join(self.ev, "junit")
        self.metrics = os.path.join(self.tmp, "metrics.json"); open(self.metrics, "w").write('{"peak_qemu_rss_mb": 1500}')
        self.timings = os.path.join(self.tmp, "timings.json")
        open(self.timings, "w").write(json.dumps({k: 1.5 for k in ("job", "preflight", "prepare", "start_poc", "install", "isolation", "tests", "stop_poc", "teardown", "cold_to_tests", "total")}))
        self.rec = os.path.join(self.tmp, "prta-record")
        rec = {"prta_revision": self.pins["PRTA_REVISION"], "openwrt_version": self.pins["PRTA_OPENWRT_VERSION"],
               "openwrt_image_sha256": self.pins["PRTA_OPENWRT_IMAGE_SHA256"], "debian_snapshot": self.pins["PRTA_DEBIAN_SNAPSHOT"],
               "debian_image_sha512": self.pins["PRTA_DEBIAN_IMAGE_SHA512"], "cdk_mintd_version": self.pins["PRTA_CDK_MINTD_VERSION"],
               "cdk_mintd_sha256": "c" * 64}
        for name, key in (("prta-lab.sh", "PRTA_RUNNER_SHA256_LAB"), ("prta-receipt.py", "PRTA_RUNNER_SHA256_RECEIPT"), ("prta-preflight.py", "PRTA_RUNNER_SHA256_PREFLIGHT")):
            rec[f"runner_sha256_{name}"] = self.pins[key]
        open(self.rec, "w").write("".join(f"{k}={v}\n" for k, v in rec.items()))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def build(self, outcomes=None, isolation="PASS", blockers="", junit=True):
        if junit:
            open(os.path.join(self.jdir, "suite.xml"), "w").write(junit_for(self.required, outcomes or {}))
        orig = receipt.read_record
        with mock.patch.object(receipt, "read_record", lambda path=None: orig(self.rec)):
            return receipt.cmd_build(["--job-dir", self.job, "--evidence", self.ev, "--junit-dir", self.jdir,
                                      "--metrics", self.metrics, "--timings", self.timings, "--isolation", isolation, "--blockers", blockers])

    def verify(self):
        import contextlib, io
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            rc = receipt.cmd_verify(["--evidence", self.ev, "--job-dir", self.job, "--profile", PROFILE])
        return rc, json.loads(out.getvalue())

    def test_pass_round_trip(self):
        self.assertEqual(self.build(), 0)
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (0, "PASS"), report["reasons"])
        guest = json.load(open(os.path.join(self.ev, "receipt.json")))
        self.assertEqual(guest["verdict"]["overall"], "PASS")
        self.assertEqual(len(guest["tests"]), 19)

    def test_one_required_test_missing_is_blocked(self):
        self.build()
        # remove one testcase from the junit: the plan's inventory no longer complete
        x = open(os.path.join(self.jdir, "suite.xml")).read()
        x = re.sub(r'<testcase classname="tests.api.test_edge_tokens" name="test_garbage_token_rejected"[^>]*>(<failure[^>]*>.*?</failure>|<error[^>]*>.*?</error>|<skipped.*?</skipped>)?</testcase>', "", x, flags=re.S)
        x = re.sub(r'<testcase classname="tests.api.test_edge_tokens" name="test_garbage_token_rejected"[^>]*/>', "", x)
        open(os.path.join(self.jdir, "suite.xml"), "w").write(x)
        # the guest rebuilds its receipt from the same files: it says missing too — and the host agrees on BLOCKED
        self.assertEqual(self.build(junit=False), 2)
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))
        self.assertTrue(any("missing" in r for r in report["reasons"]))

    def test_skipped_or_xfailed_required_test_is_not_run(self):
        self.build({self.required[7]: "skipped"})
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (3, "NOT_RUN"), report["reasons"])

    def test_a_failing_required_test_is_fail(self):
        self.build({self.required[8]: "failure"})
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (1, "FAIL"), report["reasons"])

    def test_forged_pass_is_blocked(self):
        self.build({self.required[16]: "error"})
        rj = os.path.join(self.ev, "receipt.json")
        r = json.load(open(rj)); r["verdict"] = {"lab": "PASS", "tests": "PASS", "isolation": "PASS", "overall": "PASS"}; r["tests"] = {t: "passed" for t in self.required}
        json.dump(r, open(rj, "w"))
        # the forger re-signed nothing: SHA256SUMS no longer covers receipt.json
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))
        self.assertTrue(any("SHA256SUMS" in r for r in report["reasons"]))

    def test_forged_pass_with_matching_sums_is_still_refused(self):
        """A forger who also rewrites SHA256SUMS: the host re-derives from the junit, never from the
        receipt — and a PASS it cannot derive is an integrity problem, so the verdict is BLOCKED, fail-closed."""
        self.build({self.required[16]: "error"})
        rj = os.path.join(self.ev, "receipt.json")
        r = json.load(open(rj)); r["verdict"] = {"lab": "PASS", "tests": "PASS", "isolation": "PASS", "overall": "PASS"}; r["tests"] = {t: "passed" for t in self.required}
        json.dump(r, open(rj, "w"))
        sums = []
        for root, _d, files in os.walk(self.ev):
            for fn in files:
                p = os.path.join(root, fn)
                if fn != "SHA256SUMS":
                    sums.append(f"{sha256(open(p, 'rb').read())}  {os.path.relpath(p, self.ev)}")
        open(os.path.join(self.ev, "SHA256SUMS"), "w").write("\n".join(sorted(sums)) + "\n")
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))
        self.assertTrue(any("forged or stale" in r for r in report["reasons"]))
        self.assertTrue(any("test_edge_tokens" in r and "error" in r for r in report["reasons"]))

    def test_swapped_artifact_is_blocked(self):
        self.build()
        open(os.path.join(self.job, "inputs", "tollgate-wrt.ipk"), "wb").write(b"other")
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))
        self.assertTrue(any("artifact" in r for r in report["reasons"]))

    def test_receipt_binding_another_artifact_is_blocked(self):
        self.build()
        rj = os.path.join(self.ev, "receipt.json")
        r = json.load(open(rj)); r["job"]["artifact"]["sha256"] = "f" * 64
        json.dump(r, open(rj, "w"))
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))

    def test_altered_evidence_file_is_blocked(self):
        self.build()
        open(os.path.join(self.jdir, "suite.xml"), "a").write("<!-- tampered -->")
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))
        self.assertTrue(any("digest differs" in r for r in report["reasons"]))

    def test_pin_drift_is_blocked(self):
        """The image was built from another revision than the profile says: the host holds the receipt to the profile."""
        self.build()
        rec = dict(l.rstrip("\n").split("=", 1) for l in open(self.rec) if "=" in l)
        rec["prta_revision"] = "0" * 40
        open(self.rec, "w").write("".join(f"{k}={v}\n" for k, v in rec.items()))
        self.build()
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))
        self.assertTrue(any("work.prta_revision" in r for r in report["reasons"]))

    def test_dirty_runner_is_blocked(self):
        """The entrypoint in the image is not the one the profile pins (a dirty evaluator)."""
        self.build()
        rec = dict(l.rstrip("\n").split("=", 1) for l in open(self.rec) if "=" in l)
        rec["runner_sha256_prta-lab.sh"] = "d" * 64
        open(self.rec, "w").write("".join(f"{k}={v}\n" for k, v in rec.items()))
        self.build()
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))
        self.assertTrue(any("runner_sha256" in r for r in report["reasons"]))

    def test_isolation_not_pass_cannot_pass(self):
        self.build(isolation="FAIL")
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))

    def test_missing_junit_is_blocked(self):
        shutil.rmtree(self.jdir)
        os.makedirs(self.jdir)
        self.assertEqual(self.build(junit=False), 2)
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))

    def test_lab_blocker_cannot_pass(self):
        self.build(blockers="start-poc failed")
        rc, report = self.verify()
        self.assertEqual((rc, report["verdict"]), (2, "BLOCKED"))


class PreflightVerdict(unittest.TestCase):
    """The guest checks against a fake image root; the verdict is pure."""

    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="prta-root-")
        self.pins = pins_of(PROFILE)
        rec = {"prta_revision": self.pins["PRTA_REVISION"], "openwrt_version": self.pins["PRTA_OPENWRT_VERSION"],
               "openwrt_image": self.pins["PRTA_OPENWRT_IMAGE"], "openwrt_image_sha256": self.pins["PRTA_OPENWRT_IMAGE_SHA256"],
               "debian_snapshot": self.pins["PRTA_DEBIAN_SNAPSHOT"], "debian_image": self.pins["PRTA_DEBIAN_IMAGE"],
               "debian_image_sha512": self.pins["PRTA_DEBIAN_IMAGE_SHA512"], "cdk_mintd_version": self.pins["PRTA_CDK_MINTD_VERSION"],
               "test_plan": self.pins["PRTA_TEST_PLAN"], "required_tests": self.pins["PRTA_REQUIRED_TESTS"],
               "min_mem_mb": "3072", "scratch_min_gb": "6"}
        opt = os.path.join(self.tmp, "opt", "prta")
        os.makedirs(os.path.join(opt, "bin")); os.makedirs(os.path.join(opt, "images")); os.makedirs(os.path.join(self.tmp, "etc", "ci-jobvm"))
        os.makedirs(os.path.join(self.tmp, "opt", "cdk-mintd"))
        for name in preflight.RUNNERS:
            data = open(os.path.join(PROF_DIR, name), "rb").read()
            open(os.path.join(opt, "bin", name), "wb").write(data)
            rec[f"runner_sha256_{name}"] = sha256(data)
        ow = b"openwrt-image"; open(os.path.join(opt, "images", self.pins["PRTA_OPENWRT_IMAGE"]), "wb").write(ow)
        rec["openwrt_image_sha256"] = sha256(ow)
        deb = b"debian-image"; open(os.path.join(opt, "images", self.pins["PRTA_DEBIAN_IMAGE"]), "wb").write(deb)
        rec["debian_image_sha512"] = hashlib.sha512(deb).hexdigest()
        cl = b"client-overlay"; open(os.path.join(opt, "images", "client-provisioned.qcow2"), "wb").write(cl)
        rec["client_provisioned_sha256"] = sha256(cl)
        mint = f"#!/bin/sh\necho cdk-mintd {self.pins['PRTA_CDK_MINTD_VERSION']}\n"
        open(os.path.join(self.tmp, "opt", "cdk-mintd", "cdk-mintd"), "w").write(mint)
        os.chmod(os.path.join(self.tmp, "opt", "cdk-mintd", "cdk-mintd"), 0o755)
        rec["cdk_mintd_sha256"] = sha256(mint.encode())
        for p in ("openssh-server", "curl", "iputils-ping", "iproute2"):
            rec[f"client_package_{p}"] = "present"
        rec["client_package_chromium"] = "absent"; rec["client_package_python3-pip"] = "absent"
        self.rec_path = os.path.join(self.tmp, "etc", "ci-jobvm", "prta")
        self.write_rec(rec)
        self.pin_file = os.path.join(self.tmp, "pins")
        open(self.pin_file, "w").write("".join(f"{k}={v}\n" for k, v in self.pins.items() if "TEST" not in k))

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    def write_rec(self, rec):
        open(self.rec_path, "w").write("".join(f"{k}={v}\n" for k, v in rec.items()))

    def report(self):
        """Guest mode as the lab runs it: the pins ARE the record's; the files are checked against them."""
        pins = preflight.pins_from_record(preflight.read_kv(self.rec_path))
        with mock.patch.object(preflight.shutil, "which", lambda t: "/usr/bin/" + t), \
             mock.patch.object(preflight, "run", lambda cmd, timeout=60: (0, "cdk-mintd " + self.pins["PRTA_CDK_MINTD_VERSION"]) if "cdk-mintd" in cmd[0] else (0, "ok")), \
             mock.patch.object(preflight, "VENV_PY", "/bin/true"):
            return preflight.build("guest", pins, preflight.read_kv(self.rec_path), self.tmp, False)

    def test_workstation_is_never_ready(self):
        r = preflight.build("workstation", preflight.read_pins(PROFILE), {}, "", False)
        self.assertEqual(r["verdict"], "NOT_RUN")

    def test_fake_root_reports_its_gaps_not_ready(self):
        """Against a bare fake root (no /dev/kvm, no cpuinfo, no meminfo) every missing thing is a reason — never READY."""
        r = self.report()
        self.assertEqual(r["verdict"], "NOT_RUN")
        names = {c["name"] for c in r["checks"] if not c["ok"]}
        self.assertTrue({"kvm.device", "kvm.nested_cpu", "memory.available"} <= names, names)
        # what the record and the files agree on is ok
        oks = {c["name"] for c in r["checks"] if c["ok"]}
        self.assertTrue({"image.openwrt", "image.debian", "image.client_provisioned", "runner.prta-lab.sh", "client.curl", "client.openssh-server"} <= oks, oks)
        self.assertTrue(any("chromium" in w for w in r["warnings"]))

    def test_digest_mismatch_and_missing_client_package(self):
        rec = preflight.read_kv(self.rec_path)
        rec["client_package_curl"] = "absent"
        self.write_rec(rec)
        r = self.report()
        bad = {c["name"] for c in r["checks"] if c["required"] and not c["ok"]}
        self.assertIn("client.curl", bad)
        open(os.path.join(self.tmp, "opt", "prta", "images", self.pins["PRTA_OPENWRT_IMAGE"]), "wb").write(b"replaced")
        r = self.report()
        bad = {c["name"] for c in r["checks"] if c["required"] and not c["ok"]}
        self.assertIn("image.openwrt", bad)


if __name__ == "__main__":
    unittest.main()
