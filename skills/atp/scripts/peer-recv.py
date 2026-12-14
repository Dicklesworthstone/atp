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
    if not binary or binary == "@installed":
        name = "atp.exe" if os.name == "nt" else "atp"
        installed = Path.home() / ".local" / "bin" / name
        if installed.is_file() and os.access(installed, os.X_OK):
            binary = str(installed)
        elif binary == "@installed":
            raise ValueError("expected executable in ~/.local/bin")
        else:
            binary = name

    transport = config["transport"]
    if transport not in ("tcp", "rq", "quic"):
        raise ValueError("unknown transport")
    strict_rq = config.get("rq_authenticated_control", False)
    if type(strict_rq) is not bool or (strict_rq and transport != "rq"):
        raise ValueError("rq_authenticated_control must be a boolean and requires RQ")
    if not re.fullmatch("[0-9a-fA-F]{64}", config["sha256"]):
        raise ValueError("expected the sender's SHA-256 digest")
    digests = [config["sha256"].lower()]
    resync = "edited_sha256" in config
    if resync:
        edited = config["edited_sha256"]
        if not (strict_rq or transport == "quic"):
            raise ValueError("resync requires authenticated RQ or QUIC")
        if not isinstance(edited, str) or not re.fullmatch("[0-9a-fA-F]{64}", edited):
            raise ValueError("resync requires an edited SHA-256 digest")
        if edited.lower() == digests[0]:
            raise ValueError("resync must change the payload")
        digests.extend([edited.lower(), edited.lower()])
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
        if strict_rq:
            args.append("--rq-authenticated-control")
        elif not resync:
            args.append("--no-delta")
        if resync:
            args.append(f"--{transport}-delta-chunks")
        receiver_input = {"stdin": subprocess.DEVNULL}
        if transport == "rq" or resync:
            proof_key = config.get("rq_key")
            if not isinstance(proof_key, str) or not re.fullmatch("[0-9a-fA-F]{64}", proof_key):
                raise ValueError("expected a 32-byte shared authentication key")
            if strict_rq or resync:
                args.append("--rq-auth-key-stdin")
                receiver_input = {"input": (proof_key + "\n").encode("ascii")}
            else:
                env["ATP_RQ_AUTH_KEY_HEX"] = proof_key
        if transport == "tcp":
            # Older release binaries accept public binds without this option.
            help_text = subprocess.run(
                [binary, "recv", "--help"], env=env, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                check=True, timeout=max(0, deadline - time.monotonic()),
            ).stdout
            if b"--allow-plaintext" in help_text.split():
                args.append("--allow-plaintext")
        elif transport == "rq":
            args.extend(["--rq-round0-loss-pct", "1"])
        else:
            cert, key = root / "server.pem", root / "server.key"
            cert.write_text(config["cert"], encoding="ascii")
            key.write_text(config["key"], encoding="ascii")
            args.extend(["--server-cert", str(cert), "--server-key", str(key)])

        # Keep one private destination across the three one-shot receivers.
        # Check each publication before allowing the next receiver to bind.
        for digest in digests:
            receipt = subprocess.run(
                args, env=env, stdout=subprocess.PIPE, check=True,
                timeout=max(0, deadline - time.monotonic()), **receiver_input,
            ).stdout
            payload = out / "payload.bin"
            info = payload.lstat()
            if not stat.S_ISREG(info.st_mode) or info.st_size != PAYLOAD_SIZE:
                raise ValueError("committed payload is missing, incomplete, or not a regular file")
            if hashlib.sha256(payload.read_bytes()).hexdigest() != digest:
                raise ValueError("committed payload SHA-256 differs from source")
            if resync:
                records = receipt.splitlines()
                if len(records) != 1 or not records[0].strip():
                    raise ValueError("expected one compact resync receipt per receiver")
                receipt = records[0] + b"\n"
            sys.stdout.buffer.write(receipt)
            sys.stdout.buffer.flush()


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
