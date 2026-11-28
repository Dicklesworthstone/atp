#!/usr/bin/env bash
# Loopback transfer: both receipts must pass and the bytes must match.
# Usage: smoke.sh [--transport rq|tcp|quic|all] [path-to-atp-binary]
set -eu
usage() { echo "usage: smoke.sh [--transport rq|tcp|quic|all] [path-to-atp-binary]"; }
transport=rq
case ${1:-} in
  --help|-h) usage; exit 0 ;;
  --transport)
    case ${2:-} in tcp|rq|quic|all) transport=$2 ;; *) usage >&2; exit 2 ;; esac
    shift 2 ;;
esac
(( $# <= 1 )) || { usage >&2; exit 2; }
ATP=${1:-atp}
command -v "$ATP" >/dev/null || { echo "FAIL: '$ATP' not found (run install.sh)" >&2; exit 2; }
CHECKER="$(cd "$(dirname "$0")" && pwd)/check-report.sh"
TIMEOUT=${ATP_SMOKE_TIMEOUT:-60}
[[ $TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'FAIL: invalid ATP_SMOKE_TIMEOUT' >&2; exit 2; }

if [[ $transport == all ]]; then
  status=0
  for tier in tcp rq quic; do
    echo "Testing $tier"
    if ! bash "$0" --transport "$tier" "$ATP"; then
      echo "FAIL: $tier loopback" >&2
      status=1
    fi
  done
  exit "$status"
fi

umask 077
WORK=$(mktemp -d)
RECV_PID=''
SEND_PID=''
cleanup() {
  # These are children of this shell. Reap them before removing their files.
  for pid in "$SEND_PID" "$RECV_PID"; do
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
  for log in "$WORK/send.err" "$WORK/recv.err"; do
    if [[ -f $log ]]; then tail -5 "$log" >&2; fi
  done
  exit 1
}

mkdir -p "$WORK/in" "$WORK/out"
dd if=/dev/urandom of="$WORK/in/payload.bin" bs=1048576 count=3 2>/dev/null || fail 'payload generation'
[[ $(wc -c < "$WORK/in/payload.bin") -eq 3145728 ]] || fail 'incomplete test payload'
echo "atp: $("$ATP" --version 2>/dev/null || echo 'version unknown')"
recv_args=(--transport "$transport" --once)
send_args=(--transport "$transport")
case $transport in
  rq)
    KEY=$("$ATP" rq-keygen) || fail 'rq-keygen'
    recv_args+=(--rq-auth-key-hex "$KEY")
    send_args+=(--rq-auth-key-hex "$KEY")
    listener='rq control' ;;
  tcp) listener=tcp ;;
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
    if ! (
      cd "$WORK"
      openssl req -new -x509 -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -config tls.cnf -extensions ca -subj '/CN=ATP loopback CA' -days 1 -keyout ca.key -out ca.pem &&
      openssl req -new -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 -nodes \
        -config tls.cnf -subj /CN=localhost -keyout server.key -out server.csr &&
      openssl x509 -req -in server.csr -CA ca.pem -CAkey ca.key -set_serial 1 \
        -extfile tls.cnf -extensions server -days 1 -out server.pem
    ) > "$WORK/cert.log" 2>&1; then
      cat "$WORK/cert.log" >&2
      fail 'loopback certificate generation'
    fi
    recv_args+=(--server-cert "$WORK/server.pem" --server-key "$WORK/server.key")
    send_args+=(--ca "$WORK/ca.pem" --server-name localhost)
    listener=quic ;;
esac
deadline=$((SECONDS + TIMEOUT))
: > "$WORK/recv.err"
"$ATP" recv "$WORK/out" --listen 127.0.0.1:0 "${recv_args[@]}" > "$WORK/recv.json" 2>"$WORK/recv.err" &
RECV_PID=$!
# Wait for ATP to announce its bound port. A TCP readiness probe would
# consume the one connection accepted by --once.
while :; do
  PORT=$(sed -n "s/^atp: $listener listening on 127\\.0\\.0\\.1:\\([0-9][0-9]*\\)[, ].*/\\1/p" "$WORK/recv.err")
  [[ -z $PORT ]] || break
  kill -0 "$RECV_PID" 2>/dev/null || fail 'receiver exited before listening'
  (( SECONDS < deadline )) || fail 'receiver startup timed out'
  sleep 0.1
done

"$ATP" send "$WORK/in/payload.bin" "127.0.0.1:$PORT" "${send_args[@]}" > "$WORK/send.json" 2>"$WORK/send.err" &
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

"$CHECKER" "$WORK/send.json" || fail 'sender report'
"$CHECKER" "$WORK/recv.json" || fail 'receiver report'
cmp -s "$WORK/in/payload.bin" "$WORK/out/payload.bin" || fail 'committed bytes differ from source'
echo "OK: 3 MiB loopback $transport transfer committed and byte-identical (port $PORT)"
