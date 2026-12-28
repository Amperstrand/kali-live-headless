"""The javacard image's slot service — the copy of amperstrand-ops'
tools/javacard-sim-runner under tools/javacard-sim, its one edit, the slot.py
this repository adds, the unit, the farm's manifest and the requirements
pysatochip is installed from — with no root, no network, no VM and no Oracle
file: the lane, GlobalPlatformPro, the CAP parser and the kit check are
stand-ins, and every CAP is random bytes hashed into a copy of the manifest.
Run: python3 -m unittest discover -s test/javacard-hook
"""
import argparse
import hashlib
import json
import os
import pathlib
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
import types
import unittest

sys.dont_write_bytecode = True
ROOT = pathlib.Path(__file__).resolve().parents[2]
TOOLS = ROOT / "tools"
SIM = TOOLS / "javacard-sim"
PKG = SIM / "javacard_sim"
MANIFEST = SIM / "slots" / "vjc-satochip-0.16-0.2.json"
UNIT = SIM / "javacard-slot.service"
REQS = TOOLS / "ci-jobvm-profiles" / "javacard" / "requirements-pysatochip.txt"
sys.path.insert(0, str(SIM))

from javacard_sim import lane, slot  # noqa: E402

# amperstrand-ops tools/javacard-sim-runner @ 78872c4 (2026-12-27): the source
# of truth, and what every file here is, byte for byte, but for one line.
UPSTREAM = {
    "__init__.py": "26f348d140fa6a52314fd675e6a50b8b2790ce6acad49dcd8533699cccf5b459",
    "caps.py": "bdfc5693b7bbe1324b030897768e1b7c7da4b9c6b333cbe916c79f060522a8a6",
    "gp.py": "be05a6aac72c7c7487c9fba725371bd553567a7a97e4ecb8f2f276f4e8fbefaf",
    "kit.py": "db3b3a55249dbce206366e0bc093eda7f9ec1588d725cefff9ce70a7d9291e98",
    "lane.py": "7f4779c8271ff4cb1693a7cb9b2979dbf8b47dc8b21fe1c7780590676d8d2eed",
    "scenario.py": "4072adf953f02d9d93d680b3f2e46ee3e5d1cb7c0228ece216e242ac69cbf40e",
    "scenarios/__init__.py": "dd12af8d9bffb9a6144001dc0981e5e57e7f0d022aa74ab97b27bceaf5204c16",
    "scenarios/lifecycle.py": "da4416b9b02c1823e88378ef94679ae5ec354c05175ebc116c9deec3693bd441",
}
LANES_ROOT_THERE = b'LANES_ROOT = Path("/run/pcscd-lane-jcdk")\n'
LANES_ROOT_HERE = b'LANES_ROOT = Path(os.environ.get("JAVACARD_SIM_LANES_ROOT") or "/run/pcscd-lane-jcdk")\n'
# amperstrand-ops reports/javacard-farm/slots/vjc-satochip-0.16-0.2.json, tools/javacard-farm @ 7dd7ca4
MANIFEST_SHA256 = "926a89cb1b9de766fcdfe6c4f97add497a5fd03799222c9ba418dfccfe3cf58c"


def sha256(data):
    return hashlib.sha256(data).hexdigest()


class CopyOfTheRunner(unittest.TestCase):
    def test_every_file_is_upstreams_but_one_line_of_lane(self):
        for rel, want in UPSTREAM.items():
            data = (PKG / rel).read_bytes()
            if rel == "lane.py":
                self.assertEqual(data.count(LANES_ROOT_HERE), 1, "the copy's one edit is not there once")
                data = data.replace(LANES_ROOT_HERE, LANES_ROOT_THERE)
            self.assertEqual(sha256(data), want, "%s is not amperstrand-ops' file at 78872c4" % rel)

    def test_the_package_is_the_eight_and_slot_nothing_else(self):
        files = sorted(str(p.relative_to(PKG)) for p in PKG.rglob("*") if p.is_file())
        self.assertEqual(files, sorted(UPSTREAM) + ["slot.py"])

    def test_slot_is_this_repositorys_and_compiles_with_the_rest(self):
        for p in PKG.rglob("*.py"):
            compile(p.read_text(), str(p), "exec")
        self.assertEqual(sha256((PKG / "slot.py").read_bytes()) in UPSTREAM.values(), False)

    def test_the_lane_module_reads_its_root_once_at_import(self):
        src = (PKG / "lane.py").read_text()
        self.assertEqual(src.count("JAVACARD_SIM_LANES_ROOT"), 1)
        self.assertIn("def assert_lane_socket(sock):", src)


class Manifest(unittest.TestCase):
    def setUp(self):
        self.doc, self.digest = slot.load_manifest(MANIFEST)

    def test_the_default_manifest_is_the_farms_byte_for_byte(self):
        self.assertEqual(self.digest, MANIFEST_SHA256)
        self.assertEqual(self.doc["id"], MANIFEST.stem)
        self.assertEqual(self.doc["backend"], "oracle-jcdk-26.1")
        caps = slot.manifest_caps(self.doc)
        self.assertEqual([c[0] for c in caps], ["4a3d2ef537eebed8aaadc31c2fdaeef9fd42db0e08b65c4355940d0dba715a40"])
        self.assertTrue(caps[0][1].startswith("https://github.com/Toporin/SatochipApplet/releases/download/"))
        self.assertEqual(slot._ids(self.doc), (["5361746F43686970"], ["5361746F4368697000", "5361746F4368697001"]))

    def refuse(self, mutate, words, name=None):
        doc = json.loads(json.dumps(self.doc))
        mutate(doc)
        with tempfile.TemporaryDirectory() as d:
            path = pathlib.Path(d) / ("%s.json" % (name or self.doc["id"]))
            path.write_text(json.dumps(doc))
            with self.assertRaisesRegex(slot.SlotError, words):
                slot.load_manifest(path)

    def test_refusals(self):
        self.refuse(lambda d: d.pop("url", None) or d["applets"][0]["cap"].pop("url"), "names no https url")
        self.refuse(lambda d: d["applets"][0]["cap"].update(url="http://x/cap", local="/a/b"), "names no https url")
        self.refuse(lambda d: d.update(gp={"keys": "another-set"}), "only globalplatform-default-test is known")
        self.refuse(lambda d: d.update(backend="some-other-sim"), "backend .* is not oracle-jcdk-26.1")
        self.refuse(lambda d: d.update(schema="amperstrand.javacard.slot/v2"), "schema .* is not")
        self.refuse(lambda d: d.update(kind="multi"), "kind multi takes two or more applet")
        self.refuse(lambda d: d.update(kind="blank"), "kind blank takes 0 applet")
        self.refuse(lambda d: d.update(applets=[]), "kind single takes 1 applet")
        self.refuse(lambda d: d["applets"][0]["instances"][0].update(aid="5361746F4368697ZZ"), "not an even-length hex AID")
        self.refuse(lambda d: d["applets"][0]["instances"][0].update(aid="A000000151000000"), "not under the package RID")
        self.refuse(lambda d: d["applets"][0]["cap"].update(sha256="4A3D" * 16), "not 64 lower-case hex digits")
        self.refuse(lambda d: d["applets"][0].pop("instances"), "missing instances")
        self.refuse(lambda d: d.update(card={}), "card.persistent must be stated")
        self.refuse(lambda d: d.update(consumers="specte-rs"), "consumers must be a list")
        self.refuse(lambda d: d.update(status="proven-in-vm", evidence=["a#b"]), "", name="another-id")  # id != stem

    def test_id_is_the_file_name(self):
        self.refuse(lambda d: None, "differs from the file name", name="another-id")
        with tempfile.TemporaryDirectory() as d:
            path = pathlib.Path(d) / "x.json"
            path.write_text("{not json")
            with self.assertRaisesRegex(slot.SlotError, "is not JSON"):
                slot.load_manifest(path)
            with self.assertRaisesRegex(slot.SlotError, "cannot be read"):
                slot.load_manifest(pathlib.Path(d) / "gone.json")


class FakeCurl:
    """A curl on the PATH that writes what it is told to the -o path, and records its words.

    The served bytes go in a data file the script cats out (binary CAPs survive
    no other way); a nonzero rc is an exit before anything is written."""

    def __init__(self, path, content=b"", rc=0):
        self.calls = pathlib.Path(path) / "curl.calls"
        data = pathlib.Path(path) / "curl.data"
        data.write_bytes(content)
        script = ('#!/bin/sh\n'
                  'printf "%%s\\n" "$*" >> %s\n'
                  'out=\n'
                  'while [ $# -gt 0 ]; do [ "$1" = -o ] && { out=$2; shift; }; shift; done\n'
                  '%s'
                  'exit %d\n') % (shlex.quote(str(self.calls)),
                                  ('cat %s > "$out"\n' % shlex.quote(str(data))) if rc == 0 else "",
                                  rc)
        (pathlib.Path(path) / "curl").write_text(script)
        (pathlib.Path(path) / "curl").chmod(0o755)


class Cap(unittest.TestCase):
    GOOD = b"a CAP, random bytes standing in for one\n"

    def run_case(self, content_on_the_server=None, rc=0, there=None):
        d = tempfile.mkdtemp()
        self.addCleanup(shutil.rmtree, d)
        FakeCurl(d, self.GOOD if content_on_the_server is None else content_on_the_server, rc)
        dest = pathlib.Path(d) / "caps" / (sha256(self.GOOD) + ".cap")
        dest.parent.mkdir()
        if there is not None:
            dest.write_bytes(there)
        seen = []

        def runner(cmd, **kw):
            seen.append(cmd)
            env = dict(os.environ, PATH=d + os.pathsep + os.environ["PATH"])
            return subprocess.run(cmd, env=env, **kw)

        return d, self.GOOD, dest, runner, seen

    def test_a_cap_is_fetched_verified_and_installed(self):
        d, good, dest, runner, seen = self.run_case()
        out = slot.fetch_cap("https://x/satochip.cap", sha256(good), dest, "http://10.0.2.2:3128", runner)
        self.assertEqual(out, dest)
        self.assertEqual(dest.read_bytes(), good)
        self.assertEqual(stat.S_IMODE(dest.stat().st_mode), 0o644)
        self.assertEqual(sorted(p.name for p in dest.parent.iterdir()), [dest.name])
        words = pathlib.Path(d, "curl.calls").read_text()
        self.assertIn(f"-o {dest.with_suffix('.part')}", words)
        self.assertIn("--proxy http://10.0.2.2:3128 --noproxy  https://x/satochip.cap", words)
        self.assertIn("--retry 3 --retry-delay 2 --max-time 60", words)

    def test_a_cap_that_differs_is_removed_never_installed(self):
        d, good, dest, runner, seen = self.run_case(b"another card's bytes\n")
        with self.assertRaisesRegex(slot.SlotError, "sha256 .* is not the manifest's"):
            slot.fetch_cap("https://x/satochip.cap", sha256(good), dest, None, runner)
        self.assertEqual(list(dest.parent.iterdir()), [])
        self.assertEqual(seen[0][0], "curl")
        self.assertEqual(seen[0][-1], "https://x/satochip.cap")  # the words reached curl
        self.assertNotIn("--proxy", seen[0])  # no proxy, none named

    def test_a_download_that_fails_leaves_nothing(self):
        d, good, dest, runner, seen = self.run_case(b"", rc=7)
        with self.assertRaisesRegex(slot.SlotError, r"download failed \(curl 7\)"):
            slot.fetch_cap("https://x/satochip.cap", sha256(good), dest, None, runner)
        self.assertEqual(list(dest.parent.iterdir()), [])

    def test_a_cap_already_there_and_right_is_not_fetched_again(self):
        d, good, dest, runner, seen = self.run_case(b"never asked for\n", there=self.GOOD)
        slot.fetch_cap("https://x/satochip.cap", sha256(good), dest, None, runner)
        self.assertEqual(seen, [])
        self.assertFalse(pathlib.Path(d, "curl.calls").exists())

    def test_a_stale_file_that_differs_is_replaced(self):
        d, good, dest, runner, seen = self.run_case(there=b"stale\n")
        slot.fetch_cap("https://x/satochip.cap", sha256(good), dest, None, runner)
        self.assertEqual(dest.read_bytes(), good)
        self.assertEqual(len(seen), 1)


class LaneFacts(unittest.TestCase):
    def test_the_reader_file_and_the_reader_name(self):
        self.assertEqual(lane.reader_conf("JCDK Simulator", 9025, "/k/sim/drivers/IFDHandler/libjcsdkifdh.so"),
                         'FRIENDLYNAME "JCDK Simulator"\nDEVICENAME 127.0.0.1:9025\nLIBPATH /k/sim/drivers/IFDHandler/libjcsdkifdh.so\nCHANNELID 1\n')
        a_lane = lane.SimLane("vjc-satochip-0.16-0.2", workdir=pathlib.Path("/run/javacard/vjc-satochip-0.16-0.2"))
        self.assertEqual(a_lane.reader_name, "JCDK Simulator 00 00")
        self.assertEqual(a_lane.socket, pathlib.Path("/run/javacard/vjc-satochip-0.16-0.2/pcscd.comm"))
        self.assertTrue(a_lane.isolated)

    def test_a_lane_socket_outside_the_roots_is_refused(self):
        with self.assertRaises(lane.LaneError):
            lane.assert_lane_socket("/run/javacard/x/pcscd.comm")
        with self.assertRaises(lane.LaneError):
            lane.assert_lane_socket("/run/pcscd/pcscd.comm")

    def test_lane_module_sets_the_root_before_the_import_and_refuses_another(self):
        code = ("import sys; sys.path.insert(0, %r); from javacard_sim import slot\n"
                "lm = slot.lane_module('/run/javacard')\n"
                "assert str(lm.LANES_ROOT) == '/run/javacard', lm.LANES_ROOT\n"
                "import os; assert os.environ['JAVACARD_SIM_LANES_ROOT'] == '/run/javacard'\n"
                "try:\n"
                "    slot.lane_module('/run/other')\n"
                "except slot.SlotError as e:\n"
                "    print('refused:', e)\n" % str(SIM))
        out = subprocess.run([sys.executable, "-c", code], capture_output=True, text=True, env=dict(os.environ, PYTHONDONTWRITEBYTECODE="1"))
        self.assertEqual(out.returncode, 0, out.stderr)
        self.assertIn("refused: javacard_sim.lane was imported with LANES_ROOT /run/javacard, not /run/other", out.stdout)


class Status(unittest.TestCase):
    def test_status_json_is_written_whole_and_world_readable(self):
        with tempfile.TemporaryDirectory() as d:
            slots = pathlib.Path(d)
            slot.write_status(slots, "vjc-satochip-0.16-0.2", {"ready": True, "slot": "vjc-satochip-0.16-0.2"})
            p = slots / "vjc-satochip-0.16-0.2" / "status.json"
            self.assertEqual(stat.S_IMODE(p.stat().st_mode), 0o644)
            self.assertEqual(slot.read_status(slots, "vjc-satochip-0.16-0.2")["ready"], True)
            self.assertEqual([q.name for q in p.parent.iterdir()], ["status.json"])
            slot.write_status(slots, "vjc-satochip-0.16-0.2", {"ready": False, "reason": "x"})
            self.assertEqual(slot.read_status(slots, "vjc-satochip-0.16-0.2")["ready"], False)
        self.assertIsNone(slot.read_status("/no/such/dir", "x"))


class UnitAndRequirements(unittest.TestCase):
    def test_the_unit_orders_itself_between_cloud_init_stages_and_final(self):
        text = UNIT.read_text()
        directives = "\n".join(l for l in text.splitlines() if not l.lstrip().startswith("#"))
        self.assertIn("After=cloud-init-local.service cloud-init.service network-online.target\n", text)
        self.assertIn("Wants=network-online.target\n", text)
        self.assertIn("Before=cloud-final.service\n", text)
        self.assertNotIn("Requires=", directives)  # a failed oneshot holds nothing back
        self.assertIn("ExecStart=/usr/bin/python3 -m javacard_sim.slot --manifest ${JAVACARD_SLOT_MANIFEST} start\n", text)
        self.assertIn("ExecStop=/usr/bin/python3 -m javacard_sim.slot --manifest ${JAVACARD_SLOT_MANIFEST} stop\n", text)
        self.assertIn("Environment=JAVACARD_SLOT_MANIFEST=/usr/share/javacard-slots/vjc-satochip-0.16-0.2.json\n", text)
        self.assertIn("Environment=JAVACARD_KIT=/run/ci-jobvm-licensed/jcdk\n", text)
        # the card wait ends inside the factory's boot window (120 s): a card that does not
        # come up must leave its reason in status.json before the VM is ended
        self.assertIn("Environment=JAVACARD_SLOT_TIMEOUT=45\n", text)
        self.assertIn("RuntimeDirectory=ci-jobvm-licensed\n", text)
        self.assertIn("Type=oneshot\nRemainAfterExit=yes\n", text)
        self.assertNotIn("\r", text)  # the file is text, whole — no CRLF
        self.assertTrue(text.endswith("WantedBy=multi-user.target\n"))

    def test_the_requirements_are_pinned_by_version_and_hash_every_one(self):
        text = REQS.read_text()
        reqs = {}
        for line in text.replace("\\\n", " ").splitlines():
            if not line.strip() or line.lstrip().startswith("#"):
                continue
            m = re.match(r"^(?P<name>[A-Za-z0-9_.-]+)==(?P<ver>[0-9][^ ]*)\s+(?P<hashes>(--hash=sha256:[0-9a-f]{64}\s*)+)$", line)
            self.assertIsNotNone(m, line)
            reqs[m.group("name")] = (m.group("ver"), m.group("hashes").split())
        self.assertEqual(sorted(reqs), sorted(["pysatochip", "pyscard", "pyaes", "cryptography", "pyOpenSSL", "pycryptodomex", "certifi"]))
        self.assertEqual(reqs["pysatochip"][0], "0.18.10")
        self.assertEqual(reqs["pysatochip"][1], ["--hash=sha256:9a1ea1eff06b3d26fc1818562f904703547983970f25b94d3aa8dc2be60bc927"])
        self.assertEqual(reqs["pycryptodomex"][1], ["--hash=sha256:e340408a601003f235b50117cd16f87b2a5b4760765aafe93340eeaadeb0414d"])
        for name, (ver, hashes) in reqs.items():
            self.assertGreater(len(hashes), 0, name)
        self.assertIn("#111", text)


# --- the orchestration, with stand-ins for everything but the card -------------------

PKG_AID, APPLET_AIDS = "5361746F43686970", ["5361746F4368697000", "5361746F4368697001"]


class FakeLane:
    """What slot.py needs of javacard_sim.lane.SimLane: a workdir, a socket, up, down."""

    class LaneError(RuntimeError):
        pass

    log = []
    up_fails = None

    def __init__(self, name, kit=None, workdir=None):
        self.name, self.workdir = name, pathlib.Path(workdir)
        self.socket = self.workdir / "pcscd.comm"
        self.reader_name = "JCDK Simulator 00 00"
        self.ready_after = 0.5

    def up(self, timeout=30.0):
        FakeLane.log.append(("up", self.name, timeout))
        # as the real up() does: the workdir 0700, root's, with the lane's log — before
        # anything is started, so a lane that fails leaves exactly this behind
        self.workdir.mkdir(mode=0o700, parents=True, exist_ok=True)
        (self.workdir / "lane.log").write_text("pcscd: a stand-in\n")
        if FakeLane.up_fails:
            raise FakeLane.up_fails
        return self

    def down(self):
        FakeLane.log.append(("down", self.name))


class FakeGP:
    """GlobalPlatformPro answering as the card does — or, when told, as a broken card does."""

    DEFAULT_TEST_KEY = "404142434445464748494A4B4C4D4E4F"
    load_sw = "9000"
    create_sw = "9000"
    listed = [PKG_AID] + APPLET_AIDS
    calls = []

    @staticmethod
    def is_apdu(apdu, ins, p1=None):
        cmd = apdu[0]
        return len(cmd) >= 8 and cmd[2:4] == ins and (p1 is None or cmd[4:6] == p1)

    @staticmethod
    def installed(result):
        return re.findall(r"^(?:ISD|APP|PKG|SD):\s*([0-9A-Fa-f]+)", result.text, flags=re.M)

    @staticmethod
    def gp(a_lane, *args, timeout=300):
        FakeGP.calls.append((a_lane.name,) + args)
        r = types.SimpleNamespace(rc=0, apdus=[], text="")
        if args[0] == "--load":
            r.apdus = [("80E6000000", "9000"), ("80E2000000", "data %s" % FakeGP.load_sw), ("80E2000000", "9000")]
            if FakeGP.load_sw != "9000":
                r.rc = 1
        elif "--create" in args:
            r.apdus = [("80E60C0000", "%s" % FakeGP.create_sw)]
        elif args[:2] == ("-l", "-v"):
            r.text = "ISD: A000000151000000\n" + "\n".join("PKG: %s" % a if a == PKG_AID else "APP: %s" % a for a in FakeGP.listed) + "\n"
        return r


class FakeCaps:
    package = PKG_AID

    @staticmethod
    def parse_cap(path):
        return FakeCaps.package, [(a, "org.satochip.applet.X") for a in APPLET_AIDS]


class Start(unittest.TestCase):
    def setUp(self):
        self.d = tempfile.TemporaryDirectory()
        self.addCleanup(self.d.cleanup)
        base = pathlib.Path(self.d.name)
        self.slots = base / "slots"
        self.kit = base / "kit"
        self.kit.mkdir()
        self.cap = bytes(range(256)) * 40 + b"a CAP of random bytes\n"
        self.doc = json.loads(MANIFEST.read_text())
        self.doc["applets"][0]["cap"]["sha256"] = sha256(self.cap)
        self.manifest = base / (self.doc["id"] + ".json")
        self.manifest.write_text(json.dumps(self.doc))
        (base / "proxy").write_text("http://10.0.2.2:3128\n")
        FakeCurl(str(base), self.cap)
        FakeLane.log, FakeGP.calls, FakeLane.up_fails = [], [], None
        FakeGP.load_sw = FakeGP.create_sw = "9000"
        FakeGP.listed = [PKG_AID] + APPLET_AIDS
        FakeCaps.package = PKG_AID
        self.kit_checks, self.exposed, self.ran = [], [], []

        def runner(cmd, **kw):
            self.ran.append(cmd)
            env = dict(kw.pop("env", os.environ))
            env["PATH"] = self.d.name + os.pathsep + env["PATH"]
            if cmd[0] == slot.LICENSED and cmd[1] == "jcdk":
                if self.kit_on_disc:
                    return subprocess.CompletedProcess(cmd, 0, str(self.kit) + "\n", "")
                return subprocess.CompletedProcess(cmd, 1, "", "ci-jobvm-licensed: FAIL jcdk is not on the seed disc\n")
            if cmd[0] == slot.LICENSED and cmd[1] == "ci-jobvm-proxy":
                return subprocess.CompletedProcess(cmd, 0, str(base / "proxy") + "\n", "")
            return subprocess.run(cmd, env=env, **kw)

        self.runner = runner
        self.kit_on_disc = True
        self.args = argparse.Namespace(manifest=str(self.manifest), kit=None, slots_dir=str(self.slots), proxy=None, timeout=7)

    def start(self, env=None, kit_check=None):
        def check(kit_dir, _runner):
            self.kit_checks.append(kit_dir)
            if isinstance(kit_check, Exception):
                raise kit_check
        return slot.start(self.args, env or {}, self.runner, types.SimpleNamespace(SimLane=FakeLane, LaneError=FakeLane.LaneError),
                          FakeGP, FakeCaps, check, lambda a_lane, user: self.exposed.append((a_lane.name, user)))

    def status(self):
        return slot.read_status(self.slots, self.doc["id"])

    def test_a_slot_is_lent(self):
        self.assertEqual(self.start(env={"JAVACARD_SLOT_REQUIRED": "1"}), 0)
        said = self.status()
        self.assertIs(said["ready"], True)
        self.assertEqual(said["slot"], "vjc-satochip-0.16-0.2")
        self.assertEqual(said["reader"], "JCDK Simulator 00 00")
        self.assertEqual(said["pcsc_socket"], str(self.slots / "vjc-satochip-0.16-0.2" / "pcscd.comm"))
        self.assertEqual(said["manifest_sha256"], sha256(self.manifest.read_bytes()))
        self.assertEqual(said["cap_sha256"], sha256(self.cap))
        self.assertEqual(said["gp_list"], ["ISD: A000000151000000", "PKG: " + PKG_AID] + ["APP: " + a for a in APPLET_AIDS])
        self.assertEqual(said["backend"], "oracle-jcdk-26.1")
        self.assertEqual([(n, u) for n, u in self.exposed], [("vjc-satochip-0.16-0.2", "runner")])
        self.assertEqual(FakeLane.log, [("up", "vjc-satochip-0.16-0.2", 7)])
        self.assertEqual(self.kit_checks, [self.kit])
        # the kit and the proxy off the disc; the CAP from its url by curl, through the proxy
        self.assertEqual(self.ran[0][:2], [slot.LICENSED, "jcdk"])
        self.assertEqual(self.ran[1][:2], [slot.LICENSED, "ci-jobvm-proxy"])
        self.assertEqual(self.ran[2][self.ran[2].index("--proxy") + 1], "http://10.0.2.2:3128")
        self.assertEqual(self.ran[2][-1], self.doc["applets"][0]["cap"]["url"])
        self.assertEqual((self.slots / "caps" / (sha256(self.cap) + ".cap")).read_bytes(), self.cap)
        # the proven form: load, then one create per instance of the manifest, then the list
        self.assertEqual(FakeGP.calls[0][1:3], ("--load", self.slots / "caps" / (sha256(self.cap) + ".cap")))
        self.assertEqual([c[1:4] for c in FakeGP.calls[1:]], [("-F", "-k", FakeGP.DEFAULT_TEST_KEY), ("-F", "-k", FakeGP.DEFAULT_TEST_KEY), ("-l", "-v")])
        self.assertEqual([c[-5] for c in FakeGP.calls[1:3]], APPLET_AIDS)  # the instance's aid, the manifest's
        self.assertEqual([c[-2] for c in FakeGP.calls[1:3]], ["--applet", "--applet"])
        self.assertEqual([c[-3] for c in FakeGP.calls[1:3]], [PKG_AID, PKG_AID])

    def test_a_named_proxy_is_used_as_it_is_and_the_disc_is_not_asked(self):
        a = argparse.Namespace(**dict(vars(self.args), proxy="http://10.0.2.2:9999"))
        self.assertEqual(slot.start(a, {}, self.runner, types.SimpleNamespace(SimLane=FakeLane, LaneError=FakeLane.LaneError),
                                    FakeGP, FakeCaps, lambda k, r: None, lambda l, u: None), 0)
        self.assertEqual(self.status()["ready"], True)
        # only the kit off the disc — the proxy was named, the CAPs went through it as it is
        self.assertEqual([c[:2] for c in self.ran if c[0] == slot.LICENSED], [[slot.LICENSED, "jcdk"]])
        self.assertEqual(self.ran[1][self.ran[1].index("--proxy") + 1], "http://10.0.2.2:9999")
        self.assertIn("--noproxy  " + self.doc["applets"][0]["cap"]["url"], pathlib.Path(self.d.name, "curl.calls").read_text())

    def test_no_kit_is_nothing_to_lent_exit_0_unless_required(self):
        self.kit_on_disc = False
        self.assertEqual(self.start(), 0)
        said = self.status()
        self.assertIs(said["ready"], False)
        self.assertIn("jcdk is not on the seed disc", said["reason"])
        self.assertEqual(FakeLane.log, [])
        self.assertEqual(self.start(env={"JAVACARD_SLOT_REQUIRED": "1"}), 1)
        self.assertEqual(self.kit_checks, [])

    def test_a_kit_that_fails_the_check_stops_before_anything_starts(self):
        self.assertEqual(self.start(kit_check=slot.SlotError("javacard-kit-check refused the kit")), 1)
        said = self.status()
        self.assertIs(said["ready"], False)
        self.assertIn("javacard-kit-check refused the kit", said["reason"])
        self.assertEqual(FakeLane.log, [])
        self.assertEqual(FakeGP.calls, [])

    def test_a_cap_that_is_not_the_manifests_is_refused_before_the_lane(self):
        FakeCurl(self.d.name, b"not the CAP\n")
        self.assertEqual(self.start(), 1)
        said = self.status()
        self.assertIn("sha256", said["reason"])
        self.assertEqual(FakeLane.log, [])
        self.assertEqual(list((self.slots / "caps").iterdir()), [])

    def test_a_lane_that_does_not_come_up_is_down_and_said(self):
        FakeLane.up_fails = FakeLane.LaneError("lane: card not ready")
        self.assertEqual(self.start(), 1)
        said = self.status()
        self.assertIs(said["ready"], False)
        self.assertIn("LaneError: lane: card not ready", said["reason"])
        self.assertEqual(FakeLane.log[-1], ("down", "vjc-satochip-0.16-0.2"))
        self.assertEqual(FakeGP.calls, [])
        # ... and the job can READ it: the lane's workdir (0700 from up()) is the slot's
        # directory; it is opened, the verdict is 0644, the lane's own files stay 0600
        slot_dir = self.slots / "vjc-satochip-0.16-0.2"
        self.assertEqual(stat.S_IMODE(slot_dir.stat().st_mode), 0o755)
        self.assertEqual(stat.S_IMODE((slot_dir / "status.json").stat().st_mode), 0o644)
        self.assertEqual(stat.S_IMODE((slot_dir / "lane.log").stat().st_mode), 0o600)

    def test_a_load_that_is_not_9000_installs_nothing_and_goes_down(self):
        FakeGP.load_sw = "6A80"
        self.assertEqual(self.start(), 1)
        said = self.status()
        self.assertIn("load", said["reason"])
        self.assertIn("6A80", said["reason"])
        self.assertEqual([c[1] for c in FakeGP.calls], ["--load"])        # no create was tried
        self.assertEqual(FakeLane.log[-1], ("down", "vjc-satochip-0.16-0.2"))

    def test_an_install_that_is_not_9000_goes_down(self):
        FakeGP.create_sw = "6A80"
        self.assertEqual(self.start(), 1)
        self.assertIn("install 5361746F4368697000", self.status()["reason"])
        self.assertEqual(FakeLane.log[-1][0], "down")

    def test_an_aid_not_listed_afterwards_is_not_a_slot(self):
        FakeGP.listed = [PKG_AID, APPLET_AIDS[0]]
        self.assertEqual(self.start(), 1)
        self.assertIn("not listed after the install: %s" % APPLET_AIDS[1], self.status()["reason"])

    def test_a_cap_of_another_package_than_the_manifests_is_refused_before_gp(self):
        FakeCaps.package = "A0000001515400000"
        self.assertEqual(self.start(), 1)
        self.assertIn("the CAP's package AID is A0000001515400000, the manifest's", self.status()["reason"])
        self.assertEqual(FakeGP.calls, [])

    def test_any_other_error_is_not_a_slot_either(self):
        self.assertEqual(self.start(kit_check=KeyError("boom")), 1)
        self.assertIn("KeyError: 'boom'", self.status()["reason"])

    def test_the_stale_directory_of_an_earlier_slot_is_removed_first(self):
        old = self.slots / self.doc["id"]
        old.mkdir(parents=True)
        (old / "status.json").write_text('{"ready": true}')
        self.assertEqual(self.start(), 0)
        self.assertEqual(self.status()["ready"], True)

    def test_stop_and_status(self):
        lm = types.SimpleNamespace(SimLane=FakeLane, LaneError=FakeLane.LaneError)
        a = argparse.Namespace(manifest=str(self.manifest), slots_dir=str(self.slots))
        self.assertEqual(slot.start(self.args, {}, self.runner_nop, lm, FakeGP, FakeCaps, lambda k, r: None, lambda l, u: None), 0)
        FakeLane.log = []
        self.assertEqual(slot.stop(a, {}, lm), 0)
        self.assertEqual(FakeLane.log, [("down", "vjc-satochip-0.16-0.2")])
        self.assertEqual(slot.read_status(self.slots, self.doc["id"]), {"ready": False, "slot": "vjc-satochip-0.16-0.2", "reason": "stopped"})

    def runner_nop(self, cmd, **kw):
        if cmd[:2] == [slot.LICENSED, "jcdk"]:
            return subprocess.CompletedProcess(cmd, 0, str(self.kit) + "\n", "")
        env = dict(kw.pop("env", os.environ))
        env["PATH"] = self.d.name + os.pathsep + env["PATH"]
        return subprocess.run(cmd, env=env, **kw)  # the CAP's curl: the fake one on the PATH


if __name__ == "__main__":
    unittest.main()
