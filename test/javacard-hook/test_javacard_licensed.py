"""ci-jobvm-licensed — the tool the javacard image bakes in to take a licensed
input off the VM's seed disc (tools/ci-jobvm-profiles/hooks/javacard.sh) — run
with sh and with bash, as a normal user, on a directory that stands for the
disc and on an ISO made the way make_seed makes one. No root, no VM, no Oracle
file: the "kit" is a directory of two files, one of them with a space in its
name and its executable bit set.
Run: python3 -m unittest discover -s test/javacard-hook
"""
import os
import pathlib
import shutil
import subprocess
import tarfile
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
HOOK = ROOT / "tools" / "ci-jobvm-profiles" / "hooks" / "javacard.sh"
BAKE_START = "cat > /usr/local/bin/ci-jobvm-licensed <<'CI_JOBVM_LICENSED'"
BAKE_MARK = "CI_JOBVM_LICENSED"
BAKE_END = "chmod 755 /usr/local/bin/ci-jobvm-licensed"
SHELLS = ["sh", "bash"]          # dash, as the image's /bin/sh; and bash
HAS_ISO = all(shutil.which(c) for c in ("genisoimage", "xorriso"))


def baked_tool():
    """The lines the hook bakes the tool from: between its cat and its marker."""
    lines = HOOK.read_text().split("\n")
    starts = [i for i, line in enumerate(lines) if line == BAKE_START]
    if len(starts) != 1:
        raise AssertionError("the hook bakes ci-jobvm-licensed %d times, not once" % len(starts))
    start = starts[0]
    try:
        end = lines.index(BAKE_MARK, start + 1)
    except ValueError:
        raise AssertionError("the heredoc that bakes ci-jobvm-licensed is never closed")
    body = lines[start + 1:end]
    after = lines[end + 1] if end + 1 < len(lines) else ""
    return body, after


STEP_OPEN = "run_step 'ci-jobvm-licensed: takes an entry off a disc' as_runner sh -c '"


def baked_step():
    """The script of the hook's build-time check of the tool: the lines from its
    run_step to the one that closes its single quote (the quote is the line's last
    character — the body keeps the rest of that line)."""
    lines = HOOK.read_text().split("\n")
    starts = [i for i, line in enumerate(lines) if line == STEP_OPEN]
    if len(starts) != 1:
        raise AssertionError("the hook checks ci-jobvm-licensed at build time %d times, not once" % len(starts))
    start = starts[0]
    end = next((i for i in range(start + 1, len(lines)) if lines[i].endswith("'")), None)
    if end is None:
        raise AssertionError("the sh -c of the hook's build-time check is never closed")
    return lines[start + 1:end] + [lines[end][:-1]]


class TestLicensed(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="javacard-licensed-")
        self.addCleanup(tmp.cleanup)
        self.tmp = pathlib.Path(tmp.name)
        body, after = baked_tool()
        self.assertEqual(after, BAKE_END)
        self.assertNotIn(BAKE_MARK, body)
        self.tool = self.tmp / "ci-jobvm-licensed"
        self.tool.write_text("\n".join(body) + "\n")
        self.assertTrue(body[0].startswith("#!"), "the tool begins with no shebang")
        # the disc, as make_seed would carry it: a directory as one tar stream
        # (staged by licensed_stage: entries from the top, root's owner), a file
        # as itself, and the proxy file the factory writes on every seed
        kit = self.tmp / "kit with a space"
        (kit / "sim" / "runtime" / "bin").mkdir(parents=True)
        (kit / "sim" / "runtime" / "bin" / "jcsl").write_bytes(b"not a simulator\n")
        (kit / "sim" / "runtime" / "bin" / "jcsl").chmod(0o755)
        (kit / "README").write_bytes(b"kit\n")
        self.disc = self.tmp / "disc"
        self.disc.mkdir()
        with tarfile.open(self.disc / "jcdk.tar", "w") as tf:
            tf.add(kit, arcname=".")
        with tarfile.open(self.disc / "jcdk.tar") as tf:
            self.assertEqual(sorted(m.name for m in tf.getmembers()),
                             [".", "./README", "./sim", "./sim/runtime", "./sim/runtime/bin", "./sim/runtime/bin/jcsl"])
        (self.disc / "lic.txt").write_bytes(b"a licensed file\n")
        (self.disc / "ci-jobvm-proxy").write_bytes(b"http://10.0.2.100:3128\n")
        self.out = self.tmp / "out"
        self.env = {"PATH": "/usr/bin:/bin", "HOME": str(self.tmp)}

    def run_tool(self, shell, args, seed=None, dest=None):
        env = dict(self.env)
        if seed is not None:
            env["CI_JOBVM_SEED"] = str(seed)
        if dest is not None:
            env["CI_JOBVM_LICENSED_DIR"] = str(dest)
        return subprocess.run([shell, str(self.tool)] + args, env=env, cwd=str(self.tmp),
                              capture_output=True, text=True, timeout=60)

    def iso(self):
        """An ISO made the way make_seed makes one, from the disc directory."""
        iso = self.tmp / "seed.iso"
        r = subprocess.run(["genisoimage", "-quiet", "-output", str(iso), "-volid", "cidata", "-joliet", "-rock",
                            "jcdk.tar", "lic.txt", "ci-jobvm-proxy"], cwd=str(self.disc), capture_output=True, text=True)
        self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
        return iso

    def check_unpacked(self, path):
        self.assertTrue((path / "sim" / "runtime" / "bin" / "jcsl").is_file())
        self.assertEqual((path / "sim" / "runtime" / "bin" / "jcsl").read_bytes(), b"not a simulator\n")
        self.assertEqual((path / "README").read_bytes(), b"kit\n")
        # the executable bit survives the stream; nothing else is written
        self.assertEqual(oct((path / "sim" / "runtime" / "bin" / "jcsl").stat().st_mode & 0o777), "0o755")
        self.assertEqual(sorted(p.name for p in path.iterdir()), ["README", "sim"])

    def test_tool_parses(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                self.assertEqual(subprocess.run([shell, "-n", str(self.tool)]).returncode, 0)

    def test_directory_source_end_to_end(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                r = self.run_tool(shell, ["jcdk"], seed=self.disc, dest=self.out)
                self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
                self.assertEqual(r.stdout, "%s/jcdk\n" % self.out)
                self.check_unpacked(self.out / "jcdk")
                # a plain file is copied, root's private (mode 600) whatever
                # came off the disc
                r = self.run_tool(shell, ["lic.txt"], seed=self.disc, dest=self.out)
                self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
                self.assertEqual(r.stdout, "%s/lic.txt\n" % self.out)
                self.assertEqual((self.out / "lic.txt").read_bytes(), b"a licensed file\n")
                self.assertEqual(oct((self.out / "lic.txt").stat().st_mode & 0o777), "0o600")
                # nothing half-made is left beside the two entries
                self.assertEqual(sorted(p.name for p in self.out.iterdir()), ["jcdk", "lic.txt"])

    def test_a_second_take_replaces_the_first(self):
        r = self.run_tool("sh", ["jcdk"], seed=self.disc, dest=self.out)
        self.assertEqual(r.returncode, 0, r.stderr)
        (self.out / "jcdk" / "leftover").write_bytes(b"of an earlier take\n")
        r = self.run_tool("sh", ["jcdk"], seed=self.disc, dest=self.out)
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertFalse((self.out / "jcdk" / "leftover").exists())

    def test_positional_dest_and_to_self(self):
        for shell in SHELLS:
            with self.subTest(shell=shell):
                user = subprocess.run(["id", "-un"], capture_output=True, text=True).stdout.strip()
                r = self.run_tool(shell, ["--to", user, "jcdk", str(self.out)], seed=self.disc)
                self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
                self.assertEqual(r.stdout, "%s/jcdk\n" % self.out)
                self.assertEqual(self.out.joinpath("jcdk").stat().st_uid, os.getuid())
                r = self.run_tool(shell, ["--to", user, "lic.txt"], seed=self.disc, dest=self.out)
                self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)

    @unittest.skipUnless(HAS_ISO, "genisoimage and xorriso are needed for an ISO source")
    def test_iso_source_not_root(self):
        iso = self.iso()
        for shell in SHELLS:
            with self.subTest(shell=shell):
                r = self.run_tool(shell, ["jcdk"], seed=iso, dest=self.out)
                self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
                self.check_unpacked(self.out / "jcdk")
                r = self.run_tool(shell, ["lic.txt"], seed=iso, dest=self.out)
                self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
                self.assertEqual((self.out / "lic.txt").read_bytes(), b"a licensed file\n")
                # the proxy file the factory writes: the slot service reads it
                # with the same tool
                r = self.run_tool(shell, ["ci-jobvm-proxy"], seed=iso, dest=self.out)
                self.assertEqual((r.returncode, r.stderr), (0, ""), r.stdout)
                self.assertEqual((self.out / "ci-jobvm-proxy").read_bytes(), b"http://10.0.2.100:3128\n")

    def test_missing_name_fails(self):
        seeds = [self.disc] + ([self.iso()] if HAS_ISO else [])
        for seed in seeds:
            for shell in SHELLS:
                with self.subTest(shell=shell, seed=seed.name):
                    r = self.run_tool(shell, ["nope"], seed=seed, dest=self.out)
                    self.assertEqual(r.returncode, 1)
                    self.assertEqual(r.stdout, "")
                    self.assertIn("nope is not on the seed disc", r.stderr)
                    # the destination is made, and holds nothing
                    self.assertEqual(list(self.out.iterdir()), [])

    def test_name_that_is_not_a_token_fails(self):
        for name in ("a/b", "..", ".", "a b", "x=y"):
            with self.subTest(name=name):
                r = self.run_tool("sh", [name], seed=self.disc, dest=self.out)
                self.assertEqual(r.returncode, 1)
                self.assertEqual(r.stdout, "")
                self.assertIn("not a name: %s" % name, r.stderr)
        for args in ([], ["-x"], ["--to"]):
            with self.subTest(args=args):
                r = self.run_tool("sh", args, seed=self.disc, dest=self.out)
                self.assertEqual(r.returncode, 1)
                self.assertEqual(r.stdout, "")
                self.assertIn("FAIL", r.stderr)
        self.assertFalse(self.out.exists())

    def test_no_seed_fails(self):
        r = self.run_tool("sh", ["jcdk"], seed=self.tmp / "no-such-disc", dest=self.out)
        self.assertEqual(r.returncode, 1)
        self.assertIn("no seed at", r.stderr)
        env = dict(self.env, CI_JOBVM_LICENSED_DIR=str(self.out))
        env.pop("CI_JOBVM_SEED", None)
        r = subprocess.run(["sh", str(self.tool), "jcdk"], env=env, capture_output=True, text=True)
        # a machine with no disc labelled cidata: said, and nothing made
        self.assertEqual(r.returncode, 1)
        self.assertEqual(r.stdout, "")

    def test_broken_stream_leaves_nothing(self):
        (self.disc / "jcdk.tar").write_bytes(b"not a tar stream\n")
        r = self.run_tool("sh", ["jcdk"], seed=self.disc, dest=self.out)
        self.assertEqual(r.returncode, 1)
        self.assertIn("could not unpack", r.stderr)
        self.assertFalse((self.out / "jcdk").exists())
        self.assertEqual([p.name for p in self.out.iterdir()], [])

    def test_the_hook_checks_it_at_build_time(self):
        text = HOOK.read_text()
        self.assertIn("run_step 'ci-jobvm-licensed: sh -n' sh -n /usr/local/bin/ci-jobvm-licensed", text)
        self.assertIn(STEP_OPEN, text)


class TheHooksBuildTimeCheck(unittest.TestCase):
    """The step the javacard hook runs in the build VM, run HERE as it is written —
    against the tool as it is baked — with only the two absolute paths it names
    (the tool's place in the image, its own scratch) pointed at this test's.
    The first real build (2026-12-28, the HP) stopped at this step: it had
    written a plain file as jcdk.tar and expected a copy, where the tool
    unpacks a NAME.tar — the tool's own tests above assert the refusal, and
    nothing had run the step itself."""

    def test_the_step_passes_against_the_tool_as_baked(self):
        body, _ = baked_tool()
        step = baked_step()
        script = "\n".join(step) + "\n"
        self.assertIn("/usr/local/bin/ci-jobvm-licensed", script)
        self.assertIn("/tmp/ci-jobvm-licensed-test", script)
        for shell in SHELLS:
            with self.subTest(shell=shell):
                tmp = tempfile.TemporaryDirectory(prefix="javacard-step-")
                self.addCleanup(tmp.cleanup)
                t = pathlib.Path(tmp.name)
                tool = t / "ci-jobvm-licensed"
                tool.write_text("\n".join(body) + "\n")
                tool.chmod(0o755)
                scratch = t / "scratch"
                here = script.replace("/usr/local/bin/ci-jobvm-licensed", str(tool)).replace("/tmp/ci-jobvm-licensed-test", str(scratch))
                r = subprocess.run([shell, "-c", here], capture_output=True, text=True)
                self.assertEqual(r.returncode, 0, r.stderr)
                self.assertEqual(r.stdout.splitlines(), ["took jcdk off the disc: %s/out/jcdk" % scratch,
                                                        "took note off the disc: %s/out/note" % scratch])
                self.assertFalse(scratch.exists())


if __name__ == "__main__":
    unittest.main()
