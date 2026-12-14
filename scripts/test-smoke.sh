#!/usr/bin/env bash
# Exercise failure paths that a successful real-binary loopback cannot cover.
set -eu
smoke="$(cd "$(dirname "$0")/.." && pwd)/skills/atp/scripts/smoke.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export TEST_DIR="$work"
mock="$work/test atp"
cat > "$mock" <<'MOCK'
#!/usr/bin/env bash
set -eu
args=" $* "
if [[ $TEST_MODE == probe-version && $1 == --version ]] ||
   [[ $TEST_MODE == probe-keygen && $1 == rq-keygen ]] ||
   [[ $TEST_MODE == probe-help && ${2:-} == --help ]]; then
  printf '%s\n' "$$" > "$TEST_DIR/probe.pid"
  exec sleep 60
fi
case "$args" in
  *' --transport tcp '*) tier=tcp; listener=tcp ;;
  *' --transport quic '*) tier=quic; listener=quic ;;
  *' --transport rq '*) tier=rq; listener='rq control' ;;
esac
if [[ ${2:-} == --help ]]; then
  echo '  --allow-plaintext    allow TCP on this interface'
  exit 0
fi
if [[ $1 == recv || $1 == send ]]; then
  if [[ $tier == quic && ${TEST_QUIC_RESYNC:-0} == 1 ]]; then
    [[ $args == *' --quic-delta-chunks '* && $args != *' --no-delta '* ]]
    [[ $args == *' --rq-auth-key-stdin '* && $args == *' --max-bytes 3145728 '* ]]
    [[ $args != *' --rq-delta-chunks '* && $args != *' --rq-round0-loss-pct '* ]]
    [[ -z ${ATP_RQ_AUTH_KEY_HEX+x} && $args != *"$(printf '%064d' 1)"* ]]
    IFS= read -r key
    [[ $key == "$(printf '%064d' 1)" ]]
    if [[ $1 == send ]]; then
      [[ $args == *' --compress off '* ]]
    else
      [[ $args != *' --compress '* ]]
    fi
  else
    [[ $args != *' --quic-delta-chunks '* ]]
    if [[ $tier != rq ]]; then [[ $args != *' --rq-auth-key-stdin '* ]]; fi
  fi
  if [[ $tier == rq && ${TEST_STRICT_RQ:-0} == 1 ]]; then
    [[ $args == *' --rq-authenticated-control '* && $args != *' --no-delta '* ]]
    [[ $args == *' --rq-auth-key-stdin '* && $args == *' --rq-round0-loss-pct 1 '* ]]
    [[ -z ${ATP_RQ_AUTH_KEY_HEX+x} && $args != *"$(printf '%064d' 1)"* ]]
    IFS= read -r key
    [[ $key == "$(printf '%064d' 1)" ]]
    if [[ $TEST_MODE == *resync* ]]; then
      [[ $args == *' --rq-delta-chunks '* ]]
    fi
    if [[ $TEST_MODE == peer-strict-legacy && $1 == recv ]]; then
      printf x >> "$TEST_DIR/legacy-attempts"
      echo 'unknown option --rq-authenticated-control' >&2
      exit 2
    fi
  else
    [[ $args != *' --rq-authenticated-control '* ]]
    if [[ $tier == rq ]]; then
      [[ ${ATP_RQ_AUTH_KEY_HEX:-} == "$(printf '%064d' 1)" ]]
    fi
  fi
fi

# Each listener announces a fresh port. A sender accidentally reusing a
# previous port, or a second receiver using a fresh destination, must fail.
phase_info() {
  phase=1
  if [[ -e "$1/done1" ]]; then phase=2; fi
  if [[ -e "$1/done2" ]]; then phase=3; fi
  port=$((6542 + phase))
  symbols=1
  # QUIC can deliver the baseline over an encrypted reliable stream.
  if [[ $tier == quic ]]; then symbols=0; fi
  bytes=3145728
  if (( phase == 2 )); then symbols=0; bytes=1048564; fi
  if (( phase == 3 )); then symbols=0; bytes=0; fi
  case "$TEST_MODE-$phase" in
    *resync-fallback-2) bytes=3145728 ;;
    *resync-nochange-2) bytes=0 ;;
    *resync-repeat-3) bytes=1048564 ;;
    *resync-udp-2) symbols=1 ;;
  esac
}
case "$1" in
  --version) echo 'atp test' ;;
  rq-keygen) printf '%064d\n' 1 ;;
  recv)
    [[ $args == *' --listen 127.0.0.1:0 '* && $args == *' --once '* ]]
    case $tier in
      quic) [[ $args == *' --server-cert '* && $args == *' --server-key '* ]] ;;
    esac
    phase_info "$2"
    printf '%s\n' "$$" > "$TEST_DIR/receiver.pid"
    printf '%s\n' "$2" > "$TEST_DIR/destination"
    echo "atp: $listener listening on 127.0.0.1:$port, dest $2" >&2
    if [[ $TEST_MODE == timeout ]]; then exec sleep 60; fi
    # Like a real receiver, stay alive until the sender has delivered data.
    # Exiting immediately after the listening line races startup observation.
    while [[ ! -e "$2/done$phase" ]]; do sleep 0.05; done
    accepted=$symbols
    if [[ $TEST_MODE == peer-no-udp || $TEST_MODE == no-udp ]]; then accepted=0; fi
    if [[ $TEST_MODE == *resync-mismatch && $phase == 2 ]]; then bytes=42; fi
    extra=''
    if [[ $TEST_MODE == *resync-proof-error && $phase == 3 ]]; then extra=',"receipt_error":"proof failed"'; fi
    printf '{"event":"atp_receive","transport":"%s","transfer_id":"test%s","symbols_accepted":%s,"committed":true,"files":1,"bytes_received":%s%s}\n' "$tier" "$phase" "$accepted" "$bytes" "$extra" ;;
  send)
    dest=$(cat "$TEST_DIR/destination")
    phase_info "$dest"
    [[ $3 == "127.0.0.1:$port" ]]
    case $tier in
      quic) [[ $args == *' --ca '* && $args == *' --server-name localhost '* ]] ;;
    esac
    if [[ $TEST_MODE == peer* ]]; then
      [[ $args == *' --max-bytes 3145728 '* ]]
      if [[ $tier == tcp || ( $tier == rq && ${TEST_STRICT_RQ:-0} != 1 ) || ( $tier == quic && ${TEST_QUIC_RESYNC:-0} != 1 ) ]]; then
        [[ $args == *' --no-delta '* ]]
      fi
      case $tier in
        rq) [[ $args == *' --rq-round0-loss-pct 1 '* ]] ;;
        tcp) [[ $args == *' --allow-plaintext '* ]] ;;
      esac
    fi
    printf '%s\n' "$$" > "$TEST_DIR/sender.pid"
    if [[ $TEST_MODE == timeout ]]; then exec sleep 60; fi
    if (( phase == 2 )); then
      [[ $(cmp -l "$2" "$dest/payload.bin" | wc -l) -eq 1 ]]
    fi
    if (( phase == 3 )); then
      cmp -s "$2" "$dest/payload.bin"
    elif [[ $TEST_MODE != *resync-stale || $phase != 2 ]]; then
      cp "$2" "$dest/payload.bin"
    fi
    if [[ $TEST_MODE == peer-corrupt ]]; then printf x >> "$dest/payload.bin"; fi
    touch "$dest/done$phase"
    merkle=true
    if [[ $tier == rq && $TEST_MODE == bad_merkle ]]; then merkle=false; fi
    printf '{"event":"atp_send","transport":"%s","transfer_id":"test%s","symbols_sent":%s,"committed":true,"sha_ok":true,"merkle_ok":%s,"files":1,"bytes_sent":%s}\n' "$tier" "$phase" "$symbols" "$merkle" "$bytes" ;;
esac
MOCK
chmod +x "$mock"

if TEST_MODE=bad_merkle "$smoke" "$mock" >"$work/out" 2>&1; then
  echo 'smoke accepted an invalid sender receipt' >&2; exit 1
fi
grep -Fq 'FAIL: endpoint receipts' "$work/out"
if TEST_MODE=timeout ATP_SMOKE_TIMEOUT=3 "$smoke" "$mock" >"$work/out" 2>&1; then
  echo 'smoke accepted a stalled transfer' >&2; exit 1
fi
grep -Fq 'transfer timed out' "$work/out"
for role in receiver sender; do
  pid=$(cat "$work/$role.pid")
  if [[ ! $pid =~ ^[1-9][0-9]*$ ]]; then
    echo "timed out $role did not record a valid PID" >&2; exit 1
  fi
  if kill -0 "$pid" 2>/dev/null; then
    echo "timed out $role still running" >&2; exit 1
  fi
done
if "$smoke" --transport udp "$mock" > "$work/out" 2>&1; then
  echo 'smoke accepted an unknown transport' >&2; exit 1
fi
TEST_MODE=success TEST_STRICT_RQ=1 "$smoke" --rq-authenticated-control "$mock" >"$work/out" 2>&1
grep -Fq 'loopback rq transfer committed' "$work/out"
if TEST_MODE=no-udp TEST_STRICT_RQ=1 "$smoke" --rq-authenticated-control "$mock" >"$work/out" 2>&1; then
  echo 'strict loopback smoke accepted no UDP symbol delivery' >&2; exit 1
fi
grep -Fq 'requires a positive symbols_accepted count' "$work/out"
for tier in tcp quic; do
  if "$smoke" --transport "$tier" --rq-authenticated-control /must-not-run >"$work/out" 2>&1; then
    echo 'strict RQ smoke accepted another transport' >&2; exit 1
  fi
  grep -Fq -- '--rq-authenticated-control requires --transport rq or all' "$work/out"
done
for tier in tcp quic; do
  if "$smoke" --transport "$tier" --rq-resync /must-not-run >"$work/out" 2>&1; then
    echo 'RQ resync smoke accepted another transport' >&2; exit 1
  fi
  grep -Fq -- '--rq-resync requires --transport rq' "$work/out"
done
for tier in tcp rq; do
  if "$smoke" --transport "$tier" --quic-resync /must-not-run >"$work/out" 2>&1; then
    echo 'QUIC resync smoke accepted another transport' >&2; exit 1
  fi
  grep -Fq -- '--quic-resync requires --transport quic or all' "$work/out"
done
TEST_MODE=resync TEST_STRICT_RQ=1 "$smoke" --rq-resync "$mock" >"$work/out" 2>&1
grep -Fq 'OK: authenticated RQ resync verified (baseline=3145728, changed=1048564, unchanged=0 payload bytes)' "$work/out"
for mode in fallback nochange repeat udp mismatch stale; do
  if TEST_MODE=resync-$mode TEST_STRICT_RQ=1 "$smoke" --rq-resync "$mock" >"$work/out" 2>&1; then
    echo "loopback resync unexpectedly passed $mode" >&2; exit 1
  fi
  case $mode in
    mismatch) grep -Fq 'totals differ' "$work/out" ;;
    stale) grep -Fq 'committed bytes differ from source' "$work/out" ;;
    *) grep -Fq 'FAIL: authenticated RQ resync evidence' "$work/out" ;;
  esac
done
echo 'Authenticated RQ baseline, changed-chunk and unchanged receipt checks passed'
if command -v openssl >/dev/null; then
  quic_opts=(--transport quic --quic-resync)
  quic_success='OK: authenticated QUIC resync verified (baseline=3145728, changed=1048564, unchanged=0 payload bytes)'
  TEST_MODE=resync TEST_QUIC_RESYNC=1 "$smoke" "${quic_opts[@]}" "$mock" >"$work/out" 2>&1
  grep -Fq "$quic_success" "$work/out"
  for mode in fallback nochange repeat udp proof-error; do
    if TEST_MODE=resync-$mode TEST_QUIC_RESYNC=1 "$smoke" "${quic_opts[@]}" "$mock" >"$work/out" 2>&1; then
      echo "QUIC loopback resync unexpectedly passed $mode" >&2; exit 1
    fi
    grep -Fq 'FAIL: authenticated QUIC resync evidence' "$work/out"
  done
  TEST_MODE=resync TEST_STRICT_RQ=1 TEST_QUIC_RESYNC=1 "$smoke" --transport all --rq-resync --quic-resync "$mock" >"$work/out" 2>&1
  grep -Fq "$quic_success" "$work/out"
  grep -Fq 'authenticated RQ resync verified' "$work/out"
  grep -Fq 'loopback tcp transfer committed' "$work/out"
  echo 'Authenticated QUIC baseline, changed-chunk and unchanged receipt checks passed'
  if TEST_MODE=bad_merkle "$smoke" --transport all "$mock" >"$work/out" 2>&1; then
    echo 'matrix accepted a failed RQ transfer' >&2; exit 1
  fi
  grep -Fq 'loopback tcp transfer committed' "$work/out"
  grep -Fq 'FAIL: rq loopback' "$work/out"
  grep -Fq 'loopback quic transfer committed' "$work/out"
  TEST_MODE=success TEST_STRICT_RQ=1 "$smoke" --transport all --rq-authenticated-control "$mock" >"$work/out" 2>&1
  for tier in tcp rq quic; do
    grep -Fq "loopback $tier transfer committed" "$work/out"
  done
fi
echo 'loopback smoke failure checks passed'

# Run the actual peer bootstrap through a local shell standing in for SSH.
mkdir "$work/bin"
cat > "$work/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -eu
[[ -z ${ATP_RQ_AUTH_KEY_HEX+x} && $* != *"$(printf '%064d' 1)"* ]]
[[ " $* " == *' -o StrictHostKeyChecking=yes '* && " $* " == *' -o ForwardAgent=no '* ]]
while [[ ${1:-} != -- ]]; do shift; done
shift
[[ $# == 2 && $1 == smoke-host ]]
exec bash -c "$2"
SSH
chmod +x "$work/bin/ssh"
export PATH="$work/bin:$PATH"
peer_args=(--peer smoke-host --address 127.0.0.1 --remote-atp "$mock")
if command -v openssl >/dev/null; then
  ATP_RQ_AUTH_KEY_HEX=unrelated TEST_MODE=peer-resync TEST_QUIC_RESYNC=1 "$smoke" "${peer_args[@]}" --transport all --quic-resync "$mock" >"$work/out" 2>&1
  grep -Fq 'quic transfer to smoke-host (127.0.0.1:6545), SHA-256' "$work/out"
  grep -Fq 'rq transfer to smoke-host (127.0.0.1:6543), SHA-256' "$work/out"
  grep -Fq "$quic_success" "$work/out"
  if grep -Fq "$(printf '%064d' 1)" "$work/out"; then echo 'leaked QUIC key' >&2; exit 1; fi
  if TEST_MODE=peer-resync-stale TEST_QUIC_RESYNC=1 "$smoke" "${peer_args[@]}" "${quic_opts[@]}" "$mock" >"$work/out" 2>&1; then
    echo 'QUIC peer resync accepted stale bytes after the edit' >&2; exit 1
  fi
  grep -Fq 'committed payload SHA-256 differs' "$work/out"
  if TEST_MODE=peer-resync-mismatch TEST_QUIC_RESYNC=1 "$smoke" "${peer_args[@]}" "${quic_opts[@]}" "$mock" >"$work/out" 2>&1; then
    echo 'QUIC peer resync accepted incorrect remote byte totals' >&2; exit 1
  fi
  grep -Fq 'totals differ' "$work/out"
fi
ATP_RQ_AUTH_KEY_HEX=unrelated TEST_MODE=peer-resync TEST_STRICT_RQ=1 "$smoke" "${peer_args[@]}" --rq-resync "$mock" >"$work/out" 2>&1
grep -Fq 'rq transfer to smoke-host (127.0.0.1:6545), SHA-256' "$work/out"
grep -Fq 'OK: authenticated RQ resync verified (baseline=3145728, changed=1048564, unchanged=0 payload bytes)' "$work/out"
if grep -Fq "$(printf '%064d' 1)" "$work/out"; then echo 'leaked RQ key' >&2; exit 1; fi
if TEST_MODE=peer-resync-stale TEST_STRICT_RQ=1 "$smoke" "${peer_args[@]}" --rq-resync "$mock" >"$work/out" 2>&1; then
  echo 'peer resync accepted stale bytes after the edit' >&2; exit 1
fi
grep -Fq 'committed payload SHA-256 differs' "$work/out"
if TEST_MODE=peer-resync-mismatch TEST_STRICT_RQ=1 "$smoke" "${peer_args[@]}" --rq-resync "$mock" >"$work/out" 2>&1; then
  echo 'peer resync accepted incorrect remote byte totals' >&2; exit 1
fi
grep -Fq 'totals differ' "$work/out"
TEST_MODE=peer "$smoke" "${peer_args[@]}" --transport rq "$mock" >"$work/out" 2>&1
grep -Fq 'rq transfer to smoke-host (127.0.0.1:6543), SHA-256' "$work/out"
TEST_MODE=peer TEST_STRICT_RQ=1 "$smoke" "${peer_args[@]}" --rq-authenticated-control "$mock" >"$work/out" 2>&1
grep -Fq 'rq transfer to smoke-host (127.0.0.1:6543), SHA-256' "$work/out"
if TEST_MODE=peer-strict-legacy TEST_STRICT_RQ=1 "$smoke" "${peer_args[@]}" --rq-authenticated-control "$mock" >"$work/out" 2>&1; then
  echo 'strict RQ smoke accepted an unsupported receiver' >&2; exit 1
fi
grep -Fq 'unknown option --rq-authenticated-control' "$work/out"
[[ $(cat "$work/legacy-attempts") == x ]] || { echo 'strict RQ smoke retried with legacy control' >&2; exit 1; }
if TEST_MODE=peer-corrupt "$smoke" "${peer_args[@]}" --transport tcp "$mock" >"$work/out" 2>&1; then
  echo 'peer smoke accepted corrupt destination bytes' >&2; exit 1
fi
grep -Fq 'committed payload' "$work/out"
if TEST_MODE=peer-no-udp "$smoke" "${peer_args[@]}" --transport rq "$mock" >"$work/out" 2>&1; then
  echo 'peer smoke accepted no UDP symbol delivery' >&2; exit 1
fi
grep -Fq 'requires a positive symbols_accepted count' "$work/out"
echo 'SSH peer setup, receipts and remote file checks passed'

# A stalled executable or TLS helper must not escape ATP_SMOKE_TIMEOUT simply
# because it blocks before the receiver is launched. The outer timeout makes
# regressions fail instead of hanging this test suite indefinitely.
cat > "$work/bin/openssl" <<'OPENSSL'
#!/usr/bin/env bash
set -eu
printf '%s\n' "$$" > "$TEST_DIR/probe.pid"
exec sleep 60
OPENSSL
chmod +x "$work/bin/openssl"
python3 - "$smoke" "$mock" "$work" <<'PROBES'
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

smoke, binary, work = sys.argv[1:]
cases = (
    ("probe-version", [], "version probe timed out"),
    ("probe-keygen", [], "rq-keygen timed out"),
    ("probe-help", ["--transport", "tcp", "--peer", "smoke-host", "--address", "127.0.0.1"],
     "sender option probe timed out"),
    ("probe-tls", ["--transport", "quic"], "TLS CA generation timed out"),
)
for mode, arguments, expected in cases:
    environment = dict(os.environ, TEST_MODE=mode, ATP_SMOKE_TIMEOUT="2")
    process = subprocess.Popen(["bash", smoke, *arguments, binary], env=environment,
                               stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                               start_new_session=True)
    try:
        output, errors = process.communicate(timeout=6)
    except subprocess.TimeoutExpired:
        os.killpg(process.pid, signal.SIGKILL)
        process.communicate()
        raise AssertionError(f"{mode}: smoke deadline did not bound the probe") from None
    assert process.returncode != 0, (mode, output, errors)
    assert expected.encode() in errors, (mode, output, errors)
    child = int((Path(work) / "probe.pid").read_text())
    try:
        os.kill(child, 0)
    except ProcessLookupError:
        pass
    else:
        raise AssertionError(f"{mode}: probe process {child} still alive")

# An operator interruption must use the same owned-child cleanup, even before
# any receiver exists. Wait for the helper's own PID witness before signalling.
interrupt = Path(work) / "interrupt"
interrupt.mkdir()
environment = dict(os.environ, TEST_DIR=str(interrupt), TEST_MODE="probe-version", ATP_SMOKE_TIMEOUT="60")
process = subprocess.Popen(["bash", smoke, binary], env=environment,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                           start_new_session=True)
try:
    deadline = time.monotonic() + 5
    child = None
    while child is None:
        assert process.poll() is None, "interrupted smoke exited before its probe"
        assert time.monotonic() < deadline, "interrupted smoke never reached its probe"
        try:
            witness = (interrupt / "probe.pid").read_text().strip()
        except FileNotFoundError:
            witness = ""
        if witness.isdigit() and int(witness) > 1:
            child = int(witness)
            break
        time.sleep(0.02)
    process.terminate()
    output, errors = process.communicate(timeout=5)
    assert process.returncode == 143, (process.returncode, output, errors)
    try:
        os.kill(child, 0)
    except ProcessLookupError:
        pass
    else:
        raise AssertionError(f"interrupted smoke left probe process {child} alive")
finally:
    if process.poll() is None:
        os.killpg(process.pid, signal.SIGKILL)
        process.communicate()
print("Smoke preflight deadlines and interruption terminate and reap stalled ATP and TLS helpers")
PROBES
