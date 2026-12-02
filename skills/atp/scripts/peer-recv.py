"""Receive and verify the bounded SSH peer smoke transfer (configuration on stdin)."""

import hashlib
import os
from pathlib import Path
import re
import signal
import stat
import subprocess
import sys
import tempfile
import time


PAYLOAD_SIZE = 3 * 1024 * 1024


def receive(config):
    binary = config["binary"]
    if not binary:
        name = "atp.exe" if os.name == "nt" else "atp"
        installed = Path.home() / ".local" / "bin" / name
        binary = str(installed) if installed.is_file() and os.access(installed, os.X_OK) else name

    transport = config["transport"]
    if transport not in ("tcp", "rq", "quic"):
        raise ValueError("unknown transport")
    strict_rq = config.get("rq_authenticated_control", False)
    if type(strict_rq) is not bool or (strict_rq and transport != "rq"):
        raise ValueError("rq_authenticated_control must be a boolean and requires RQ")
    if not re.fullmatch("[0-9a-fA-F]{64}", config["sha256"]):
        raise ValueError("expected the sender's SHA-256 digest")
    if type(config["timeout"]) is not int or config["timeout"] <= 0:
        raise ValueError("timeout must be a positive number of seconds")
    deadline = time.monotonic() + config["timeout"]
    env = os.environ.copy()
    env.pop("ATP_RQ_AUTH_KEY_HEX", None)

    with tempfile.TemporaryDirectory(prefix="atp-peer-") as work:
        root = Path(work).resolve()
        out = root / "out"
        out.mkdir()
        args = [binary, "recv", str(out), "--transport", transport, "--listen", config["listen"],
                "--once", "--max-bytes", str(PAYLOAD_SIZE)]
        args.append("--rq-authenticated-control" if strict_rq else "--no-delta")
        if transport == "tcp":
            # Older release binaries accept public binds without this option.
            help_text = subprocess.run(
                [binary, "recv", "--help"], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                check=True, timeout=max(0, deadline - time.monotonic()),
            ).stdout
            if b"--allow-plaintext" in help_text.split():
                args.append("--allow-plaintext")
        elif transport == "rq":
            if not re.fullmatch("[0-9a-fA-F]{64}", config["rq_key"]):
                raise ValueError("expected a 32-byte RQ authentication key")
            env["ATP_RQ_AUTH_KEY_HEX"] = config["rq_key"]
            args.extend(["--rq-round0-loss-pct", "1"])
        else:
            cert, key = root / "server.pem", root / "server.key"
            cert.write_text(config["cert"], encoding="ascii")
            key.write_text(config["key"], encoding="ascii")
            args.extend(["--server-cert", str(cert), "--server-key", str(key)])

        receipt = subprocess.run(
            args, env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
            check=True, timeout=max(0, deadline - time.monotonic()),
        ).stdout
        payload = out / "payload.bin"
        info = payload.lstat()
        if not stat.S_ISREG(info.st_mode) or info.st_size != PAYLOAD_SIZE:
            raise ValueError("committed payload is missing, incomplete, or not a regular file")
        if hashlib.sha256(payload.read_bytes()).hexdigest() != config["sha256"].lower():
            raise ValueError("committed payload SHA-256 differs from source")
        sys.stdout.buffer.write(receipt)


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


if __name__ == "__main__":
    os.umask(0o077)
    if hasattr(signal, "SIGHUP"):
        signal.signal(signal.SIGHUP, interrupted)
    signal.signal(signal.SIGTERM, interrupted)
    try:
        receive(cfg)
    except subprocess.TimeoutExpired:
        sys.exit("FAIL: peer receiver timed out")
    except (KeyError, OSError, ValueError, subprocess.CalledProcessError) as error:
        sys.exit("FAIL: peer receiver: " + str(error))
