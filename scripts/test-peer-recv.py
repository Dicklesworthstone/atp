#!/usr/bin/env python3
"""Exercise the script and stdin protocol used on an SSH peer."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest


HELPER = (Path(__file__).resolve().parents[1] / "skills/atp/scripts/peer-recv.py").read_bytes()
SIZE = 3145728
EXPECTED = hashlib.sha256(b"a" * SIZE).hexdigest()
FAKE_RECEIVER = """\
#!/usr/bin/env python3
from pathlib import Path
import os
import sys
import time

args = sys.argv[1:]
if args == ["recv", "--help"]:
    if os.environ.get("OLD_ATP"):
        print("Usage: atp recv")
    else:
        print("  --allow-plaintext    permit TCP on a non-loopback address")
    sys.exit(0)
assert args[0] == "recv"
out = Path(args[1])
transport = args[args.index("--transport") + 1]
assert args[args.index("--listen") + 1] == "127.0.0.1:0"
assert args[args.index("--max-bytes") + 1] == "3145728"
strict = os.environ.get("STRICT_RQ") == "1"
quic_resync = os.environ.get("QUIC_RESYNC") == "1"
assert "--once" in args
assert ("--no-delta" in args) == (not strict and not quic_resync)
assert ("--rq-authenticated-control" in args) == strict
assert ("--quic-delta-chunks" in args) == quic_resync
if strict:
    assert transport == "rq"
    if os.environ.get("OLD_ATP"):
        print("unknown option --rq-authenticated-control", file=sys.stderr)
        sys.exit(2)
assert ("--allow-plaintext" in args) == (transport == "tcp" and not os.environ.get("OLD_ATP"))
if transport == "rq" or quic_resync:
    assert "ab" * 32 not in args
    if strict or quic_resync:
        assert "ATP_RQ_AUTH_KEY_HEX" not in os.environ
        assert "--rq-auth-key-stdin" in args
        assert sys.stdin.buffer.read() == b"ab" * 32 + b"\\n"
    else:
        assert os.environ["ATP_RQ_AUTH_KEY_HEX"] == "ab" * 32
        assert "--rq-auth-key-stdin" not in args
if transport == "quic":
    assert Path(args[args.index("--server-cert") + 1]).read_text() == "test certificate"
    key = Path(args[args.index("--server-key") + 1])
    assert key.read_text() == "test key" and key.stat().st_mode & 0o077 == 0
    assert "test key" not in args
    if quic_resync and os.environ.get("OLD_ATP"):
        print("unknown option --quic-delta-chunks", file=sys.stderr)
        sys.exit(2)
print("atp: listening", file=sys.stderr, flush=True)
Path(os.environ["PID_FILE"]).write_text(str(os.getpid()))
if os.environ["RESULT"] == "timeout":
    time.sleep(90)
byte = b"b" if os.environ["RESULT"] == "corrupt" else b"a"
if quic_resync and (out / "payload.bin").exists():
    byte = b"b"
(out / "payload.bin").write_bytes(byte * 3145728)
print('{"verified": true}')
"""


@unittest.skipUnless(os.name == "posix", "fake receiver uses an executable Python shebang")
class PeerReceiverTests(unittest.TestCase):
    def run_receiver(self, transport, result="success", old=False, strict=False, quic_resync=False):
        with tempfile.TemporaryDirectory() as work:
            root = Path(work)
            tmp = root / "work"
            tmp.mkdir()
            binary = root / "fake atp"
            binary.write_text(FAKE_RECEIVER)
            binary.chmod(0o755)
            pid_file = root / "receiver.pid"
            config = dict(binary=str(binary), transport=transport, listen="127.0.0.1:0",
                          timeout=2 if result == "timeout" else 15, sha256=EXPECTED,
                          rq_key="ab" * 32 if transport == "rq" else "",
                          rq_authenticated_control=strict,
                          cert="test certificate", key="test key")
            if quic_resync:
                config.update(rq_key="ab" * 32, edited_sha256=hashlib.sha256(b"b" * SIZE).hexdigest())
            env = dict(os.environ, TMPDIR=str(tmp), PID_FILE=str(pid_file), RESULT=result,
                       OLD_ATP="1" if old else "", STRICT_RQ="1" if strict else "",
                       QUIC_RESYNC="1" if quic_resync else "", ATP_RQ_AUTH_KEY_HEX="unrelated")
            run = subprocess.run(
                [sys.executable, "-u", "-"],
                input=("cfg = " + ascii(config) + "\n").encode("ascii") + HELPER,
                stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=25,
            )
            self.assertEqual(list(tmp.iterdir()), [])
            if old and (strict or quic_resync):
                self.assertFalse(pid_file.exists())
            else:
                self.assertIn(b"atp: listening", run.stderr)
            if result == "timeout":
                with self.assertRaises(ProcessLookupError):
                    os.kill(int(pid_file.read_text()), 0)
            return run

    def test_receivers(self):
        for transport, old in [("tcp", False), ("tcp", True), ("rq", False), ("quic", False)]:
            with self.subTest(transport=transport, old=old):
                run = self.run_receiver(transport, old=old)
                self.assertEqual(run.returncode, 0, run.stderr)
                self.assertEqual(json.loads(run.stdout), {"verified": True})

    def test_strict_rq_receiver(self):
        run = self.run_receiver("rq", strict=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual(json.loads(run.stdout), {"verified": True})

    def test_quic_resync_replays_private_key_stdin_and_preserves_destination(self):
        run = self.run_receiver("quic", quic_resync=True)
        self.assertEqual(run.returncode, 0, run.stderr)
        self.assertEqual([json.loads(row) for row in run.stdout.splitlines()], [{"verified": True}] * 3)

    def test_quic_resync_does_not_fall_back_to_an_old_binary(self):
        run = self.run_receiver("quic", quic_resync=True, old=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(run.stdout, b"")
        self.assertIn(b"unknown option --quic-delta-chunks", run.stderr)

    def test_resync_requires_a_distinct_pin_and_a_shared_key_before_listening(self):
        for transport, edited, key, reason in (
            ("quic", "bc" * 32, "", b"shared authentication key"),
            ("quic", "bc" * 32, "ab" * 31, b"shared authentication key"),
            ("quic", EXPECTED, "ab" * 32, b"must change the payload"),
            ("quic", "invalid", "ab" * 32, b"edited SHA-256"),
            ("tcp", "bc" * 32, "ab" * 32, b"requires authenticated RQ or QUIC"),
            ("rq", "bc" * 32, "ab" * 32, b"requires authenticated RQ or QUIC"),
        ):
            with self.subTest(transport=transport, reason=reason):
                config = dict(binary="/must-not-run", transport=transport, listen="127.0.0.1:0",
                              timeout=10, sha256=EXPECTED, edited_sha256=edited, rq_key=key)
                run = subprocess.run(
                    [sys.executable, "-u", "-"],
                    input=("cfg = " + ascii(config) + "\n").encode("ascii") + HELPER,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5,
                )
                self.assertNotEqual(run.returncode, 0)
                self.assertEqual(run.stdout, b"")
                self.assertIn(reason, run.stderr)

    def test_installed_receiver_never_uses_path_fallback(self):
        with tempfile.TemporaryDirectory() as home:
            config = dict(binary="@installed", transport="rq", listen="127.0.0.1:0",
                          timeout=10, sha256=EXPECTED, rq_key="ab" * 32)
            request = ("cfg = " + ascii(config) + "\n").encode("ascii") + HELPER
            root = Path(home)
            env = dict(os.environ, HOME=home, PATH=home + os.pathsep + os.environ["PATH"],
                       PID_FILE=str(root / "receiver.pid"), RESULT="success")
            fallback = root / "atp"
            fallback.write_text(FAKE_RECEIVER)
            fallback.chmod(0o755)
            run = subprocess.run([sys.executable, "-u", "-"], input=request,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=15)
            self.assertNotEqual(run.returncode, 0)
            self.assertIn(b"expected executable", run.stderr)
            self.assertFalse(Path(env["PID_FILE"]).exists())
            target = root / ".local/bin/atp"
            target.parent.mkdir(parents=True)
            target.write_text(FAKE_RECEIVER)
            target.chmod(0o755)
            run = subprocess.run([sys.executable, "-u", "-"], input=request,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, env=env, timeout=15)
            self.assertEqual(run.returncode, 0, run.stderr)
            self.assertEqual(json.loads(run.stdout), {"verified": True})

    def test_strict_rq_never_downgrades_for_an_old_binary(self):
        run = self.run_receiver("rq", strict=True, old=True)
        self.assertNotEqual(run.returncode, 0)
        self.assertEqual(run.stdout, b"")
        self.assertIn(b"unknown option --rq-authenticated-control", run.stderr)

    def test_invalid_strict_mode_fails_before_starting_a_binary(self):
        for transport, strict in [("tcp", True), ("quic", True), ("rq", "true"), ("rq", 1)]:
            with self.subTest(transport=transport, strict=strict):
                config = dict(binary="/must-not-run", transport=transport,
                              rq_authenticated_control=strict)
                run = subprocess.run(
                    [sys.executable, "-u", "-"],
                    input=("cfg = " + ascii(config) + "\n").encode("ascii") + HELPER,
                    stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5,
                )
                self.assertNotEqual(run.returncode, 0)
                self.assertEqual(run.stdout, b"")
                self.assertIn(b"rq_authenticated_control must be a boolean and requires RQ", run.stderr)

    def test_corrupt_committed_bytes(self):
        run = self.run_receiver("rq", result="corrupt")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"SHA-256 differs", run.stderr)
        self.assertEqual(run.stdout, b"")

    def test_timeout_reaps_listener(self):
        run = self.run_receiver("tcp", result="timeout")
        self.assertNotEqual(run.returncode, 0)
        self.assertIn(b"timed out", run.stderr)


if __name__ == "__main__":
    unittest.main()
