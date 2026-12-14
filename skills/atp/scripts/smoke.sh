#!/usr/bin/env bash
# Exercise ATP with a fresh payload and verify both endpoint reports.
set -eu
usage() {
  echo 'usage: smoke.sh [--transport rq|tcp|quic|all] [--rq-authenticated-control] [--rq-resync] [--quic-resync] [--peer SSH_HOST --address IP [--port PORT] [--remote-atp PATH|@installed] [--remote-python python|python3]] [path-to-atp-binary]'
  echo '  --rq-resync    Verify authenticated RQ full, changed-chunk and unchanged transfers (rq or all)'
  echo '  --quic-resync  Verify encrypted QUIC full, changed-chunk and unchanged transfers (quic or all)'
}
bad_usage() { usage >&2; exit 2; }
transport=rq
rq_authenticated_control=0
rq_resync=0
quic_resync=0
peer=''
address=''
port=0
remote_atp=''
remote_python=python3
peer_options=()
while [[ $# -gt 0 ]]; do
  case $1 in
    --help|-h) usage; exit 0 ;;
    --transport)
      case ${2:-} in tcp|rq|quic|all) transport=$2 ;; *) bad_usage ;; esac
      shift 2 ;;
    --rq-authenticated-control) rq_authenticated_control=1; shift ;;
    --rq-resync) rq_resync=1; rq_authenticated_control=1; shift ;;
    --quic-resync) quic_resync=1; shift ;;
    --peer|--address|--port|--remote-atp|--remote-python)
      [[ -n ${2:-} ]] || bad_usage
      peer_options+=("$1" "$2")
      case $1 in
        --peer) peer=$2 ;;
        --address) address=$2 ;;
        --port) port=$2 ;;
        --remote-atp) remote_atp=$2 ;;
        --remote-python) remote_python=$2 ;;
      esac
      shift 2 ;;
    --) shift; break ;;
    -*) bad_usage ;;
    *) break ;;
  esac
done
(( $# <= 1 )) || bad_usage
if (( rq_resync )) && [[ $transport != rq && $transport != all ]]; then
  echo 'FAIL: --rq-resync requires --transport rq or all' >&2
  exit 2
fi
if (( quic_resync )) && [[ $transport != quic && $transport != all ]]; then
  echo 'FAIL: --quic-resync requires --transport quic or all' >&2
  exit 2
fi
if (( rq_authenticated_control )) && [[ $transport != rq && $transport != all ]]; then
  echo 'FAIL: --rq-authenticated-control requires --transport rq or all' >&2
  exit 2
fi
endpoint=127.0.0.1
location=loopback
# Use a throwaway key. Keep the operator's credentials out of probes, SSH
# and unrelated transports.
unset ATP_RQ_AUTH_KEY_HEX
if [[ -n ${peer_options[0]:-} ]]; then
  [[ -n $peer && $peer != -* && $peer != *[[:space:]]* && -n $address ]] || bad_usage
  [[ $remote_python == python3 || $remote_python == python ]] || bad_usage
  [[ $port =~ ^(0|[1-9][0-9]{0,4})$ ]] && (( port <= 65535 )) || bad_usage
  endpoint=$(python3 - "$address" <<'IP'
import ipaddress
import sys

ip = ipaddress.ip_address(sys.argv[1])
if ip.is_unspecified or ip.is_multicast or "%" in sys.argv[1]:
    sys.exit("use a unicast IP address reachable on the receiver")
print(f"[{ip}]" if ip.version == 6 else ip)
IP
  ) || exit 2
  location=peer
fi
ATP=${1:-atp}
command -v "$ATP" >/dev/null || { echo "FAIL: '$ATP' not found (run install.sh)" >&2; exit 2; }
SCRIPTS=$(cd "$(dirname "$0")" && pwd)
CHECKER="$SCRIPTS/check-report.sh"
TIMEOUT=${ATP_SMOKE_TIMEOUT:-60}
[[ $TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'FAIL: invalid ATP_SMOKE_TIMEOUT' >&2; exit 2; }

if [[ $transport == all ]]; then
  status=0
  for tier in tcp rq quic; do
    echo "Testing $tier"
    tier_options=()
    if [[ $tier == rq ]] && (( rq_resync )); then
      tier_options+=(--rq-resync)
    elif [[ $tier == rq ]] && (( rq_authenticated_control )); then
      tier_options+=(--rq-authenticated-control)
    elif [[ $tier == quic ]] && (( quic_resync )); then
      tier_options+=(--quic-resync)
    fi
    if ! bash "$0" --transport "$tier" ${tier_options[@]+"${tier_options[@]}"} ${peer_options[@]+"${peer_options[@]}"} -- "$ATP"; then
      echo "FAIL: $tier $location" >&2
      status=1
    fi
  done
  exit "$status"
fi

umask 077
WORK=$(mktemp -d)
RECV_PID=''
SEND_PID=''
PROBE_PID=''
cleanup() {
  # These are children of this shell. Reap them before removing their files.
  for pid in "$PROBE_PID" "$SEND_PID" "$RECV_PID"; do
    if [[ -n $pid ]]; then
      kill -KILL "$pid" 2>/dev/null || :
      wait "$pid" 2>/dev/null || :
    fi
  done
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
fail() {
  echo "FAIL: $*" >&2
  for log in "$WORK/probe.err" "$WORK/send.err" "$WORK/recv.err"; do
    if [[ -f $log ]]; then tail -5 "$log" >&2; fi
  done
  exit 1
}

# Binary probes and certificate generation share the transfer deadline. Keep
# their PIDs in this shell so timeout and signal cleanup can reap them too;
# command substitution around a blocking probe would lose that ownership.
bounded_command() {
  local label=$1 output=$2 pid
  shift 2
  (( SECONDS < deadline )) || fail "$label timed out"
  "$@" > "$output" 2> "$WORK/probe.err" &
  PROBE_PID=$!
  while kill -0 "$PROBE_PID" 2>/dev/null; do
    (( SECONDS < deadline )) || fail "$label timed out"
    sleep 0.1
  done
  pid=$PROBE_PID
  PROBE_PID=''
  wait "$pid"
}

mkdir -p "$WORK/in" "$WORK/out"
dd if=/dev/urandom of="$WORK/in/payload.bin" bs=1048576 count=3 2>/dev/null || fail 'payload generation'
[[ $(wc -c < "$WORK/in/payload.bin") -eq 3145728 ]] || fail 'incomplete test payload'
deadline=$((SECONDS + TIMEOUT))
if bounded_command 'version probe' "$WORK/version" "$ATP" --version; then
  echo "atp: $(cat "$WORK/version")"
else
  echo 'atp: version unknown'
fi
recv_args=(--transport "$transport" --once)
send_args=(--transport "$transport")
transfers=1
resync=$((rq_resync || quic_resync))
stdin_key=$((rq_authenticated_control || quic_resync))
# The pinned QUIC chunk protocol uses a shared proof key in addition to TLS.
if [[ $transport == rq ]] || (( quic_resync )); then
  bounded_command 'rq-keygen' "$WORK/key" "$ATP" rq-keygen || fail 'rq-keygen'
  python3 - "$WORK/key" <<'KEY' || fail 'invalid rq-keygen output'
from pathlib import Path
import re
import sys

path = Path(sys.argv[1])
key = path.read_bytes()
if not re.fullmatch(rb"[A-Fa-f0-9]{64}(?:\r?\n)?", key):
    sys.exit(1)
path.write_bytes(key[:64] + b"\n")
KEY
fi
if (( stdin_key )); then
  recv_args+=(--rq-auth-key-stdin)
  send_args+=(--rq-auth-key-stdin)
fi
if (( resync )); then
  transfers=3
  recv_args+=("--$transport-delta-chunks" --max-bytes 3145728)
  send_args+=("--$transport-delta-chunks")
  # Keep the same logical filename. Only the middle fixed chunk changes.
  python3 - "$WORK" <<'EDIT'
from pathlib import Path
import sys

root = Path(sys.argv[1])
data = bytearray((root / "in" / "payload.bin").read_bytes())
data[len(data) // 2] ^= 1
(root / "edited").mkdir()
(root / "edited" / "payload.bin").write_bytes(data)
EDIT
fi
case $transport in
  rq)
    if (( rq_authenticated_control )); then
      recv_args+=(--rq-authenticated-control --rq-round0-loss-pct 1)
      send_args+=(--rq-authenticated-control)
    fi
    # The zero-loss default can carry RQ payloads on the reliable stream.
    if [[ -n $peer ]] || (( rq_authenticated_control )); then send_args+=(--rq-round0-loss-pct 1); fi
    listener='rq control' ;;
  tcp)
    listener=tcp
    if [[ -n $peer ]]; then
      bounded_command 'sender option probe' "$WORK/help" "$ATP" send --help || fail 'cannot inspect sender options'
      help=$(cat "$WORK/help")
      if [[ " $help " =~ [[:space:]]--allow-plaintext[[:space:]] ]]; then
        send_args+=(--allow-plaintext)
      fi
    fi ;;
  quic)
    command -v openssl >/dev/null || fail 'QUIC smoke requires openssl'
    if (( quic_resync )); then send_args+=(--compress off); fi
    # Give only this sender an ephemeral trust anchor for the localhost leaf.
    cat > "$WORK/tls.cnf" <<'CERT'
[req]
distinguished_name = dn
[dn]
[ca]
basicConstraints = critical,CA:TRUE
keyUsage = critical,keyCertSign
[server]
basicConstraints = critical,CA:FALSE
keyUsage = critical,digitalSignature
extendedKeyUsage = serverAuth
subjectAltName = DNS:localhost
CERT
    if ! {
      bounded_command 'TLS CA generation' "$WORK/cert.out" \
        openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -config "$WORK/tls.cnf" -extensions ca -subj '/CN=ATP loopback CA' -days 1 \
        -keyout "$WORK/ca.key" -out "$WORK/ca.pem" &&
      bounded_command 'TLS certificate request' "$WORK/cert.out" \
        openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -config "$WORK/tls.cnf" -subj /CN=localhost -keyout "$WORK/server.key" -out "$WORK/server.csr" &&
      bounded_command 'TLS certificate signing' "$WORK/cert.out" \
        openssl x509 -req -in "$WORK/server.csr" -CA "$WORK/ca.pem" -CAkey "$WORK/ca.key" -set_serial 1 \
        -extfile "$WORK/tls.cnf" -extensions server -days 1 -out "$WORK/server.pem"
    }; then
      fail 'loopback certificate generation'
    fi
    recv_args+=(--server-cert "$WORK/server.pem" --server-key "$WORK/server.key")
    send_args+=(--ca "$WORK/ca.pem" --server-name localhost)
    listener=quic ;;
esac
# Always called in a background subshell. Exec keeps the ATP PID under the
# deadline and limits legacy environment credentials to ATP itself.
local_atp() {
  if (( stdin_key )); then
    exec "$ATP" "$@" < "$WORK/key"
  elif [[ $transport == rq ]]; then
    IFS= read -r ATP_RQ_AUTH_KEY_HEX < "$WORK/key"
    export ATP_RQ_AUTH_KEY_HEX
  fi
  exec "$ATP" "$@"
}

: > "$WORK/recv.err"
if [[ -n $peer ]] || (( resync )); then
  send_args+=(--max-bytes 3145728)
fi
if [[ -n $peer ]]; then
  # Authenticated RQ control and QUIC resync both require delta negotiation.
  if (( ! stdin_key )); then send_args+=(--no-delta); fi
  # Send configuration and helper over SSH stdin. The transfer itself goes
  # directly to the requested address. Only the receiver gets the leaf key.
  python3 - "$WORK" "$transport" "$endpoint:$port" "$TIMEOUT" "$remote_atp" "$rq_authenticated_control" "$resync" > "$WORK/request" <<'CONFIG'
import hashlib
from pathlib import Path
import sys

work, transport, listen, timeout, binary, strict_rq, resync = sys.argv[1:]
root = Path(work)
digest = hashlib.sha256((root / "in" / "payload.bin").read_bytes()).hexdigest()
config = dict(transport=transport, listen=listen, timeout=int(timeout), binary=binary, sha256=digest)
if transport == "rq" or resync == "1":
    config["rq_key"] = (root / "key").read_text(encoding="ascii").strip()
if resync == "1":
    digest = hashlib.sha256((root / "edited" / "payload.bin").read_bytes()).hexdigest()
    config["edited_sha256"] = digest
if transport == "rq":
    config["rq_authenticated_control"] = strict_rq == "1"
elif transport == "quic":
    config["cert"] = (root / "server.pem").read_text()
    config["key"] = (root / "server.key").read_text()
(root / "digest").write_text(digest, encoding="ascii")
# ascii() emits a Python literal, including quoting and escaping paths and PEMs.
print("cfg = " + ascii(config))
CONFIG
  cat "$SCRIPTS/peer-recv.py" >> "$WORK/request"
  ssh -T -o BatchMode=yes -o ConnectTimeout=8 -o StrictHostKeyChecking=yes -o ForwardAgent=no -- "$peer" \
    "$remote_python -u -" \
    < "$WORK/request" > "$WORK/recv.1.json" 2>"$WORK/recv.err" &
  RECV_PID=$!
fi
for ((phase=1; phase<=transfers; phase++)); do
  (( SECONDS < deadline )) || fail 'transfer timed out'
  source_file="$WORK/in/payload.bin"
  if (( phase > 1 )); then source_file="$WORK/edited/payload.bin"; fi
  if [[ -z $peer ]]; then
    local_atp recv "$WORK/out" --listen 127.0.0.1:0 "${recv_args[@]}" > "$WORK/recv.$phase.json" 2>>"$WORK/recv.err" &
    RECV_PID=$!
  fi
  # One new listener per phase. A TCP readiness probe consumes the only
  # connection accepted by --once, so wait for its own port announcement.
  while :; do
    PORT=$(sed -n "s/^atp: $listener listening on [^ ]*:\\([0-9][0-9]*\\)[, ].*/\\1/p" "$WORK/recv.err" | sed -n "${phase}p")
    [[ -z $PORT ]] || break
    kill -0 "$RECV_PID" 2>/dev/null || fail 'receiver exited before listening'
    (( SECONDS < deadline )) || fail 'receiver startup timed out'
    sleep 0.1
  done
  [[ $PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( PORT <= 65535 )) || fail 'invalid receiver port'
  [[ $port == 0 || $port == "$PORT" ]] || fail 'receiver bound an unexpected port'
  if [[ -n $peer && $phase == 1 ]]; then
    started=$(python3 -c 'import time; print(round(time.monotonic()*1000))')
  fi
  local_atp send "$source_file" "$endpoint:$PORT" "${send_args[@]}" > "$WORK/send.$phase.json" 2>"$WORK/send.err" &
  SEND_PID=$!
  while [[ -n $SEND_PID || -n $RECV_PID ]]; do
    if [[ -n $SEND_PID ]] && ! kill -0 "$SEND_PID" 2>/dev/null; then
      wait "$SEND_PID" || fail 'sender exited nonzero'
      SEND_PID=''
    fi
    if [[ -n $RECV_PID ]] && ! kill -0 "$RECV_PID" 2>/dev/null; then
      wait "$RECV_PID" || fail 'receiver exited nonzero'
      RECV_PID=''
      if [[ -n $peer ]] && (( phase < transfers )); then fail 'peer stopped before resync'; fi
    fi
    # One SSH connection owns the remote directory until all checks finish.
    if [[ -z $SEND_PID && -n $peer ]] && (( phase < transfers )); then break; fi
    [[ -n $SEND_PID || -n $RECV_PID ]] || break
    (( SECONDS < deadline )) || fail 'transfer timed out'
    sleep 0.1
  done
  if [[ -z $peer ]]; then
    cmp -s "$source_file" "$WORK/out/payload.bin" || fail 'committed bytes differ from source'
  fi
done

if [[ -n $peer ]] && (( resync )); then
  python3 - "$WORK" <<'SPLIT' || fail 'peer resync receipts'
from pathlib import Path
import sys

root = Path(sys.argv[1])
records = (root / "recv.1.json").read_bytes().splitlines()
if len(records) != 3:
    sys.exit("expected exactly three peer receipts")
for phase, record in enumerate(records, 1):
    (root / f"recv.{phase}.json").write_bytes(record)
SPLIT
fi
for ((phase=1; phase<=transfers; phase++)); do
  "$CHECKER" --pair "$transport" "$WORK/send.$phase.json" "$WORK/recv.$phase.json" || fail 'endpoint receipts'
done
if [[ $transport == rq ]] && { [[ -n $peer ]] || (( rq_authenticated_control )); }; then
  python3 - "$WORK" <<'SYMBOLS' || fail 'RQ transfer lacks UDP symbol evidence'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
for name, field in (("send.1.json", "symbols_sent"), ("recv.1.json", "symbols_accepted")):
    count = json.loads((root / name).read_bytes()).get(field)
    if type(count) is not int or count <= 0:
        sys.exit(f"{name} requires a positive {field} count")
    print(f"{field}={count}")
SYMBOLS
fi
if (( resync )); then
  label=RQ
  if (( quic_resync )); then label=QUIC; fi
  python3 - "$WORK" "$label" <<'RESYNC' || fail "authenticated $label resync evidence"
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
size = 3145728
for role, counter, symbols in (("send", "bytes_sent", "symbols_sent"),
                               ("recv", "bytes_received", "symbols_accepted")):
    full, edit, retry = [json.loads((root / f"{role}.{i}.json").read_bytes()) for i in range(1, 4)]
    if any(report.get("files") != 1 for report in (full, edit, retry)):
        sys.exit(f"{role}: expected one file in each transfer")
    for report in (full, edit, retry):
        if any(report.get(field) is not None for field in ("receipt_error", "cleanup_error", "post_receive_error")):
            sys.exit(f"{role}: endpoint reported a post-transfer error")
    if full.get(counter) != size:
        sys.exit(f"{role}: expected a full baseline")
    changed = edit.get(counter)
    if changed is None or not 0 < changed < size:
        sys.exit(f"{role}: expected a partial changed-chunk transfer")
    # Changed chunks and no-op proofs travel on the authenticated control
    # stream. A fallback to another full UDP spray is a failed resync.
    if retry.get(counter) != 0 or edit.get(symbols) != 0 or retry.get(symbols) != 0:
        sys.exit(f"{role}: expected zero retry payload and no UDP symbols after baseline")
print(f"OK: authenticated {sys.argv[2]} resync verified (baseline={size}, changed={changed}, unchanged=0 payload bytes)")
RESYNC
fi
if [[ -z $peer ]]; then
  echo "OK: 3 MiB loopback $transport transfer committed and byte-identical (port $PORT)"
else
  ended=$(python3 -c 'import time; print(round(time.monotonic()*1000))')
  echo "OK: 3 MiB $transport transfer to $peer ($endpoint:$PORT), SHA-256 $(cat "$WORK/digest"), $((ended-started)) ms from send start through verification"
fi
