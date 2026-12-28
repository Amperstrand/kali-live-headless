#!/usr/bin/env python3
"""javacard_sim.kit: the pinned simulator kit, verified before anything starts.

The Oracle Java Card Development Kit Simulator 26.1 is proprietary. It lives outside git, where
the owner accepted the OTN licence (ai-legion, /opt/bench/jcdk-sim-26.1, PROVENANCE and
SHA256SUMS beside it). This module holds only the digests and the relative paths, so that a lane
refuses to start on an altered, partial or missing kit rather than test against something else
and call it the simulator.

  Kit()                the kit at $JAVACARD_SIM_KIT or the default path
  .verify()            [(relative path, expected, actual)] for every file that differs or is missing
  .require()           raises KitError unless the kit is complete and unaltered
  .derive_binary()     a private copy of the simulator with its own SCP03 key set, made with
                       Oracle's Configurator at run time (never kept, never committed)

`jcsl-configured` in the kit is itself a derived binary: the pristine `jcsl` after Configurator
injected the public GlobalPlatform default test key set under KVN 0x20. The pristine simulator
answers every INITIALIZE UPDATE with "Binary is not configured with initial SCP keys".
"""
import hashlib
import os
import shutil
import subprocess
from pathlib import Path

DEFAULT_KIT = "/opt/bench/jcdk-sim-26.1"

# Oracle JCDK Simulator 26.1 (b_921, 2 Nov 2026): sha256 of the files a lane uses.
# Source: SHA256SUMS beside the kit, written at download against Oracle's published .sha files
# for the two archives and against the extracted files for the rest (amperstrand-ops PR #347).
PINS = {
    "sim/runtime/bin/jcsl": "d66e66bb3ac5c6f477404cc8df16f4c90febe325b210bdbce59affb64d34913a",
    "sim/runtime/bin/jcsl-configured": "9ca756b1398ad18a8f5984663774a56f74bfbc6a049e275d88b2145e0be850b6",
    "sim/drivers/IFDHandler/libjcsdkifdh.so": "83b04ffa07a40151020b36b639e0588e689ebd447bf9d8dcdeffe105deadeb26",
    "sim/client/COMService/socketprovider.jar": "89ab2d43f6f2e6a6e561cec19201faa4236070c79ba291084aabf25c24e86c60",
    "sim/client/AMService/amservice.jar": "df73c8cdf88e55a29b85e86468c3a45f5f582b8079d5a1234fce7b38d651b8e7",
    "sim/tools/Configurator.jar": "f9d402cd9d1ef7a9a874a1849c9801a1fc9982e572f784ef8bad8d00fe8defbf",
}

# The reference GlobalPlatformPro of the bench (ai-legion /usr/local/bin/gp -> this jar).
GP_JAR = "/usr/local/share/ccid-bench/gp.jar"
GP_JAR_SHA256_PIN = None  # filled by the runner's evidence, not enforced: GlobalPlatformPro is public and replaceable

# The public GlobalPlatform default test key set (GP 2.2.1 Amendment D, a published vector):
# not a secret, and the only key set a factory-fresh kit simulator knows (KVN 0x20).
DEFAULT_TEST_KEY = bytes.fromhex("404142434445464748494A4B4C4D4E4F")


class KitError(RuntimeError):
    """The kit is missing, partial or altered: nothing may start."""


def sha256_file(path, _chunk=1 << 20):
    h = hashlib.sha256()
    with open(path, "rb") as f:
        while True:
            b = f.read(_chunk)
            if not b:
                break
            h.update(b)
    return h.hexdigest()


class Kit:
    def __init__(self, root=None):
        self.root = Path(root or os.environ.get("JAVACARD_SIM_KIT") or DEFAULT_KIT)

    def path(self, rel):
        return self.root / rel

    @property
    def simulator(self):
        return self.path("sim/runtime/bin/jcsl-configured")

    @property
    def simulator_bin_dir(self):
        return self.path("sim/runtime/bin")

    @property
    def ifd_handler(self):
        return self.path("sim/drivers/IFDHandler/libjcsdkifdh.so")

    def verify(self):
        """Every file of PINS that is missing or differs: [(rel, expected, actual-or-None)]."""
        bad = []
        for rel, want in PINS.items():
            p = self.path(rel)
            got = sha256_file(p) if p.is_file() else None
            if got != want:
                bad.append((rel, want, got))
        return bad

    def require(self):
        bad = self.verify()
        if bad:
            lines = ["kit at %s is not the pinned kit:" % self.root]
            lines += ["  %s: expected %s, found %s" % (rel, want[:16], (got or "missing")[:16]) for rel, want, got in bad]
            raise KitError("\n".join(lines))
        return self

    def derive_binary(self, out_dir, kvn, enc, mac, dek, name=None):
        """A private simulator binary with its own SCP03 key set (simulator-only test credentials).

        Oracle's Configurator injects the key set into a copy of the pristine `jcsl`. The copy is
        written under out_dir (a scratch directory): it is derived material of a proprietary
        binary and is never committed. Returns its path.
        """
        self.require()
        out_dir = Path(out_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        name = name or ("jcsl-kvn%02x" % kvn)
        out = out_dir / name
        shutil.copyfile(self.path("sim/runtime/bin/jcsl"), out)
        out.chmod(0o755)
        cmd = ["java", "-Xmx128m", "-jar", str(self.path("sim/tools/Configurator.jar")), "-binary", str(out), "-force",
               "-SCP-keyset", "%02x" % kvn, enc.hex(), mac.hex(), dek.hex()]
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=120)
        if r.returncode != 0:
            raise KitError("Configurator failed (%d): %s%s" % (r.returncode, r.stdout[-400:], r.stderr[-400:]))
        return out
