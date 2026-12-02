#!/usr/bin/env bash
# Exercise ATP with a fresh payload and verify both endpoint reports.
set -eu
usage() {
  echo 'usage: smoke.sh [--transport rq|tcp|quic|all] [--rq-authenticated-control] [--peer SSH_HOST --address IP [--port PORT] [--remote-atp PATH] [--remote-python python|python3]] [path-to-atp-binary]'
}
bad_usage() { usage >&2; exit 2; }
transport=rq
rq_authenticated_control=0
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
if (( rq_authenticated_control )) && [[ $transport != rq && $transport != all ]]; then
  echo 'FAIL: --rq-authenticated-control requires --transport rq or all' >&2
  exit 2
fi
endpoint=127.0.0.1
location=loopback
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
    if [[ $tier == rq ]] && (( rq_authenticated_control )); then
      tier_options+=(--rq-authenticated-control)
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
case $transport in
  rq)
    bounded_command 'rq-keygen' "$WORK/key" "$ATP" rq-keygen || fail 'rq-keygen'
    KEY=$(cat "$WORK/key")
    [[ $KEY =~ ^[[:xdigit:]]{64}$ ]] || fail 'invalid rq-keygen output'
    export ATP_RQ_AUTH_KEY_HEX="$KEY"
    if (( rq_authenticated_control )); then
      recv_args+=(--rq-authenticated-control)
      send_args+=(--rq-authenticated-control)
    fi
    # The zero-loss default can carry RQ payloads on the reliable stream.
    if [[ -n $peer ]]; then send_args+=(--rq-round0-loss-pct 1); fi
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
: > "$WORK/recv.err"
if [[ -z $peer ]]; then
  "$ATP" recv "$WORK/out" --listen 127.0.0.1:0 "${recv_args[@]}" > "$WORK/recv.json" 2>"$WORK/recv.err" &
else
  send_args+=(--max-bytes 3145728)
  # Strict RQ control uses the authenticated delta handshake even for a full
  # transfer. Its fresh destination cannot select matching-file reuse.
  if (( ! rq_authenticated_control )); then send_args+=(--no-delta); fi
  # Send configuration and helper over SSH stdin. The transfer itself goes
  # directly to the requested address. Only the receiver gets the leaf key.
  python3 - "$WORK" "$transport" "$endpoint:$port" "$TIMEOUT" "$remote_atp" "$rq_authenticated_control" > "$WORK/request" <<'CONFIG'
import hashlib
import os
from pathlib import Path
import sys

work, transport, listen, timeout, binary, strict_rq = sys.argv[1:]
root = Path(work)
digest = hashlib.sha256((root / "in" / "payload.bin").read_bytes()).hexdigest()
(root / "digest").write_text(digest, encoding="ascii")
config = dict(transport=transport, listen=listen, timeout=int(timeout), binary=binary, sha256=digest)
if transport == "rq":
    config["rq_key"] = os.environ["ATP_RQ_AUTH_KEY_HEX"]
    config["rq_authenticated_control"] = strict_rq == "1"
elif transport == "quic":
    config["cert"] = (root / "server.pem").read_text()
    config["key"] = (root / "server.key").read_text()
# ascii() emits a Python literal, including quoting and escaping paths and PEMs.
print("cfg = " + ascii(config))
CONFIG
  cat "$SCRIPTS/peer-recv.py" >> "$WORK/request"
  ssh -T -o BatchMode=yes -o ConnectTimeout=8 -- "$peer" \
    "$remote_python -u -" \
    < "$WORK/request" > "$WORK/recv.json" 2>"$WORK/recv.err" &
fi
RECV_PID=$!
# Wait for ATP to announce its bound port. A TCP readiness probe would
# consume the one connection accepted by --once.
while :; do
  PORT=$(sed -n "s/^atp: $listener listening on [^ ]*:\\([0-9][0-9]*\\)[, ].*/\\1/p" "$WORK/recv.err")
  [[ -z $PORT ]] || break
  kill -0 "$RECV_PID" 2>/dev/null || fail 'receiver exited before listening'
  (( SECONDS < deadline )) || fail 'receiver startup timed out'
  sleep 0.1
done

[[ $PORT =~ ^[1-9][0-9]{0,4}$ ]] && (( PORT <= 65535 )) || fail 'invalid receiver port'
[[ $port == 0 || $port == "$PORT" ]] || fail 'receiver bound an unexpected port'
if [[ -n $peer ]]; then
  started=$(python3 -c 'import time; print(round(time.monotonic()*1000))')
fi
"$ATP" send "$WORK/in/payload.bin" "$endpoint:$PORT" "${send_args[@]}" > "$WORK/send.json" 2>"$WORK/send.err" &
SEND_PID=$!
while [[ -n $SEND_PID || -n $RECV_PID ]]; do
  if [[ -n $SEND_PID ]] && ! kill -0 "$SEND_PID" 2>/dev/null; then
    wait "$SEND_PID" || fail 'sender exited nonzero'
    SEND_PID=''
  fi
  if [[ -n $RECV_PID ]] && ! kill -0 "$RECV_PID" 2>/dev/null; then
    wait "$RECV_PID" || fail 'receiver exited nonzero'
    RECV_PID=''
  fi
  [[ -n $SEND_PID || -n $RECV_PID ]] || break
  (( SECONDS < deadline )) || fail 'transfer timed out'
  sleep 0.1
done

"$CHECKER" --pair "$transport" "$WORK/send.json" "$WORK/recv.json" || fail 'endpoint receipts'
if [[ $transport == rq ]] && { [[ -n $peer ]] || (( rq_authenticated_control )); }; then
  python3 - "$WORK" <<'SYMBOLS' || fail 'RQ transfer lacks UDP symbol evidence'
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
for name, field in (("send.json", "symbols_sent"), ("recv.json", "symbols_accepted")):
    count = json.loads((root / name).read_bytes()).get(field)
    if type(count) is not int or count <= 0:
        sys.exit(f"{name} requires a positive {field} count")
    print(f"{field}={count}")
SYMBOLS
fi
if [[ -z $peer ]]; then
  cmp -s "$WORK/in/payload.bin" "$WORK/out/payload.bin" || fail 'committed bytes differ from source'
  echo "OK: 3 MiB loopback $transport transfer committed and byte-identical (port $PORT)"
else
  ended=$(python3 -c 'import time; print(round(time.monotonic()*1000))')
  echo "OK: 3 MiB $transport transfer to $peer ($endpoint:$PORT), SHA-256 $(cat "$WORK/digest"), $((ended-started)) ms from send start through verification"
fi
