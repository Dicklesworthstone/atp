#!/usr/bin/env bash
# Authenticated RQ loopback: both receipts must pass and the bytes must match.
# Usage: smoke.sh [path-to-atp-binary]. ATP_SMOKE_TIMEOUT sets a limit in seconds.
set -eu
ATP=${1:-atp}
command -v "$ATP" >/dev/null || { echo "FAIL: '$ATP' not found (run install.sh)" >&2; exit 2; }
CHECKER="$(cd "$(dirname "$0")" && pwd)/check-report.sh"
TIMEOUT=${ATP_SMOKE_TIMEOUT:-60}
[[ $TIMEOUT =~ ^[1-9][0-9]{0,5}$ ]] || { echo 'FAIL: invalid ATP_SMOKE_TIMEOUT' >&2; exit 2; }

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
KEY=$("$ATP" rq-keygen) || fail 'rq-keygen'
deadline=$((SECONDS + TIMEOUT))
: > "$WORK/recv.err"
"$ATP" recv "$WORK/out" --listen 127.0.0.1:0 --transport rq --once \
  --rq-auth-key-hex "$KEY" > "$WORK/recv.json" 2>"$WORK/recv.err" &
RECV_PID=$!
# Wait for ATP to announce its bound port. A TCP readiness probe would
# consume the one connection accepted by --once.
while :; do
  PORT=$(sed -n 's/.*rq control listening on 127\.0\.0\.1:\([0-9][0-9]*\) .*/\1/p' "$WORK/recv.err")
  [[ -z $PORT ]] || break
  kill -0 "$RECV_PID" 2>/dev/null || fail 'receiver exited before listening'
  (( SECONDS < deadline )) || fail 'receiver startup timed out'
  sleep 0.1
done

"$ATP" send "$WORK/in/payload.bin" "127.0.0.1:$PORT" --transport rq \
  --rq-auth-key-hex "$KEY" > "$WORK/send.json" 2>"$WORK/send.err" &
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
echo "OK: 3 MiB loopback rq transfer committed and byte-identical (port $PORT)"
