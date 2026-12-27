"""javacard-kit-check — the kit check the javacard image bakes in
(tools/ci-jobvm-profiles/hooks/javacard.sh) — run with sh and with bash on
temporary kit directories: a good kit passes; one byte changed fails; a
missing file fails; a required-but-absent kit fails; an absent kit that is
not required passes. No network, no VM and no Oracle file: a "good kit" is
random bytes, and the check's digest list is replaced, in the copy under
test, by their digests — the shipped list is pinned by a test of its own.
Run: python3 -m unittest discover -s test/javacard-hook
"""
import hashlib
import os
import pathlib
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOOK = ROOT / "tools" / "ci-jobvm-profiles" / "hooks" / "javacard.sh"
BAKE_START = "cat > /usr/local/bin/javacard-kit-check <<'JAVACARD_KIT_CHECK'"
BAKE_MARK = "JAVACARD_KIT_CHECK"
BAKE_END = "chmod 755 /usr/local/bin/javacard-kit-check"
LIST_OPEN = "<<'DIGESTS'"
LIST_CLOSE = "DIGESTS"

# kit.json's own: Amperstrand/amperstrand-ops reports/javacard-farm/
# kit.json — its nine files (the six a lane uses and the bundled 32-bit
# OpenSSL jcsl loads), then its two archives, verbatim. The same eleven
# were read back from the staged kit on ai-legion (2026-12-27).
KIT_JSON = [
    ("sim/runtime/bin/jcsl",
     "d66e66bb3ac5c6f477404cc8df16f4c90febe325b210bdbce59affb64d34913a"),
    ("sim/runtime/bin/jcsl-configured",
     "9ca756b1398ad18a8f5984663774a56f74bfbc6a049e275d88b2145e0be850b6"),
    ("sim/drivers/IFDHandler/libjcsdkifdh.so",
     "83b04ffa07a40151020b36b639e0588e689ebd447bf9d8dcdeffe105deadeb26"),
    ("sim/client/COMService/socketprovider.jar",
     "89ab2d43f6f2e6a6e561cec19201faa4236070c79ba291084aabf25c24e86c60"),
    ("sim/client/AMService/amservice.jar",
     "df73c8cdf88e55a29b85e86468c3a45f5f582b8079d5a1234fce7b38d651b8e7"),
    ("sim/tools/Configurator.jar",
     "f9d402cd9d1ef7a9a874a1849c9801a1fc9982e572f784ef8bad8d00fe8defbf"),
    ("sim/runtime/bin/libcrypto.so.3",
     "1db701616f4f1f5672855a58cc60db998a8c9d50c83c049ba1957c3b6c886871"),
    ("sim/runtime/bin/libssl.so.3",
     "1e6f45d6fe0c7ab2c5fb1106161d508ef5b25eb47d7520dd45082f6f586cf5ec"),
    ("sim/runtime/bin/legacy.so",
     "f29a0f52d76edbc82239b63296762b6f3ebff48ba96ad1e3605b860db8dbd203"),
    ("java_card_devkit_simulator-linux-bin-v26.1-b_921-02-NOV-2026.tar.gz",
     "1a66f9d543d5c4967493dff56d3ace5a8fa4cea301f0a8254c8e3b17a32a06ec"),
    ("java_card_devkit_tools-bin-v26.1-b_857-02-NOV-2026.zip",
     "daf58641246807ec554553aa85182db97c4c0c6f1c57610e39b1e6162e2d92e1"),
]
SHELLS = ["sh", "bash"]          # dash, as the image's /bin/sh; and bash


def sha256(data):
    return hashlib.sha256(data).hexdigest()


def baked_check():
    """(the lines the hook bakes in, the line that follows the marker)."""
    lines = HOOK.read_text().split("\n")
    starts = [i for i, line in enumerate(lines) if line == BAKE_START]
    if len(starts) != 1:
        raise AssertionError("the hook bakes the check %d times, not once" % len(starts))
    start = starts[0]
    try:
        end = lines.index(BAKE_MARK, start + 1)
    except ValueError:
        raise AssertionError("the heredoc that bakes the check is never closed")
    return lines[start + 1:end], (lines[end + 1] if end + 1 < len(lines) else "")


def list_bounds(lines):
    """Where the digest list is in a check's lines: its opener (the line the
    heredoc is read on) and its closer."""
    lo = next((i for i, line in enumerate(lines) if line.endswith(LIST_OPEN)), None)
    if lo is None:
        raise AssertionError("the check has no digest list")
    try:
        return lo, lines.index(LIST_CLOSE, lo + 1)
    except ValueError:
        raise AssertionError("the digest list is never closed")


def with_list(body, entries):
    """The check as baked, its digest list replaced by `entries`."""
    lo, hi = list_bounds(body)
    listed = ["%s %s" % (rel, want) for rel, want in entries]
    return "\n".join(body[:lo + 1] + listed + body[hi:]) + "\n"


def shipped_list():
    lines = baked_check()[0]
    lo, hi = list_bounds(lines)
    return lines[lo + 1:hi]


class TestJavacardHook(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="javacard-hook-")
        self.addCleanup(tmp.cleanup)
        self.tmp = pathlib.Path(tmp.name)
        # a space in the name: the kit's path is quoted everywhere or nowhere
        self.kit = self.tmp / "kit with a space"
        self.content = {}
        for rel, _ in KIT_JSON:
            data = os.urandom(64 + len(rel))
            path = self.kit / rel
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(data)
            self.content[rel] = data
        body, after = baked_check()
        self.assertEqual(after, BAKE_END)
        self.assertNotIn(BAKE_MARK, body)
        self.write_check([(rel, sha256(data)) for rel, data in self.content.items()])

    def write_check(self, entries):
        self.script = self.tmp / "check"
        self.script.write_text(with_list(baked_check()[0], entries))

    def run_check(self, shell, kit=None, required=None):
        env = {"PATH": "/usr/bin:/bin", "HOME": str(self.tmp)}
        if kit is not None:
            env["JAVACARD_KIT"] = str(kit)
        if required is not None:
            env["JAVACARD_KIT_REQUIRED"] = required
        return subprocess.run([shell, str(self.script)], env=env, cwd=str(self.tmp),
                              capture_output=True, text=True, timeout=60)

    def test_shipped_list_is_kit_json(self):
        self.assertEqual(shipped_list(), ["%s %s" % (rel, dig) for rel, dig in KIT_JSON])

    def test_good_kit_passes(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                r = self.run_check(shell, kit=self.kit)
                self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
                self.assertEqual(r.stdout, "javacard kit: ok %s\n" % self.kit.resolve())

    def test_one_byte_changed_fails(self):
        rel = "sim/runtime/bin/jcsl"
        data = bytearray(self.content[rel])
        data[0] ^= 1
        (self.kit / rel).write_bytes(bytes(data))
        for shell in SHELLS:
            with self.subTest(shell=shell):
                r = self.run_check(shell, kit=self.kit)
                self.assertEqual(r.returncode, 1)
                self.assertIn("javacard kit: FAIL %s: sha256 %s, want %s\n"
                              % (rel, sha256(bytes(data)), sha256(self.content[rel])), r.stdout)
                self.assertIn("is not the kit the bench measured", r.stdout)

    def test_missing_file_fails(self):
        rel = "sim/drivers/IFDHandler/libjcsdkifdh.so"
        (self.kit / rel).unlink()
        for shell in SHELLS:
            with self.subTest(shell=shell):
                r = self.run_check(shell, kit=self.kit)
                self.assertEqual(r.returncode, 1)
                self.assertIn("javacard kit: FAIL %s: missing\n" % rel, r.stdout)

    def test_every_reason_is_reported(self):
        broken = "sim/client/AMService/amservice.jar"
        gone = "java_card_devkit_tools-bin-v26.1-b_857-02-NOV-2026.zip"
        (self.kit / broken).write_bytes(b"not the jar")
        (self.kit / gone).unlink()
        r = self.run_check("sh", kit=self.kit)
        self.assertEqual(r.returncode, 1)
        self.assertIn("javacard kit: FAIL %s: sha256 %s, want %s\n"
                      % (broken, sha256(b"not the jar"), sha256(self.content[broken])), r.stdout)
        self.assertIn("javacard kit: FAIL %s: missing\n" % gone, r.stdout)
        # two reasons and one verdict, nothing less
        self.assertEqual(r.stdout.count("javacard kit: FAIL "), 3, r.stdout)

    def test_required_but_absent_fails(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                r = self.run_check(shell, required="1")
                self.assertEqual(r.returncode, 1)
                self.assertIn("javacard kit: FAIL JAVACARD_KIT_REQUIRED=1", r.stdout)

    def test_absent_and_not_required_passes(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                r = self.run_check(shell)
                self.assertEqual((r.returncode, r.stderr), (0, ""))
                self.assertEqual(r.stdout, "javacard kit: absent (JAVACARD_KIT is not set)\n")

    def test_absent_with_required_false_passes(self):
        for value in ("0", "no", "false"):
            with self.subTest(value=value):
                r = self.run_check("sh", required=value)
                self.assertEqual((r.returncode, r.stdout), (0, "javacard kit: absent (JAVACARD_KIT is not set)\n"))

    def test_not_a_directory_fails(self):
        r = self.run_check("sh", kit=self.tmp / "no-such-kit")
        self.assertEqual(r.returncode, 1)
        self.assertIn("is not a directory", r.stdout)

    def test_a_short_list_passes_nothing(self):
        # seven entries that all match, and the other files left alone: the
        # check reads its own list back, and a short one is a broken check
        self.write_check([(rel, sha256(self.content[rel])) for rel, _ in KIT_JSON[:7]])
        r = self.run_check("sh", kit=self.kit)
        self.assertEqual(r.returncode, 1)
        self.assertEqual(r.stdout,
                         "javacard kit: FAIL the digest list is 7 entries, not 11 — "
                         "the check is broken; nothing of the kit is used\n")


if __name__ == "__main__":
    unittest.main()
