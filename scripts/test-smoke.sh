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
case "$args" in
  *' --transport tcp '*) tier=tcp; listener=tcp ;;
  *' --transport quic '*) tier=quic; listener=quic ;;
  *' --transport rq '*) tier=rq; listener='rq control' ;;
esac
case "$1" in
  --version) echo 'atp test' ;;
  rq-keygen) printf '%064d\n' 1 ;;
  recv)
    [[ $args == *' --listen 127.0.0.1:0 '* && $args == *' --once '* ]]
    case $tier in
      rq) [[ $args == *' --rq-auth-key-hex '* ]] ;;
      quic) [[ $args == *' --server-cert '* && $args == *' --server-key '* ]] ;;
    esac
    printf '%s\n' "$$" > "$TEST_DIR/receiver.pid"
    printf '%s\n' "$2" > "$TEST_DIR/destination"
    echo "atp: $listener listening on 127.0.0.1:6543, dest $2" >&2
    if [[ $TEST_MODE == timeout ]]; then exec sleep 60; fi
    printf '{"event":"atp_receive","transport":"%s","transfer_id":"test","committed":true}\n' "$tier" ;;
  send)
    [[ $3 == 127.0.0.1:6543 ]]
    case $tier in
      rq) [[ $args == *' --rq-auth-key-hex '* ]] ;;
      quic) [[ $args == *' --ca '* && $args == *' --server-name localhost '* ]] ;;
    esac
    printf '%s\n' "$$" > "$TEST_DIR/sender.pid"
    if [[ $TEST_MODE == timeout ]]; then exec sleep 60; fi
    cp "$2" "$(cat "$TEST_DIR/destination")/payload.bin"
    merkle=true
    if [[ $tier == rq && $TEST_MODE == bad_merkle ]]; then merkle=false; fi
    printf '{"event":"atp_send","transport":"%s","transfer_id":"test","committed":true,"sha_ok":true,"merkle_ok":%s}\n' "$tier" "$merkle" ;;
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
  if kill -0 "$pid" 2>/dev/null; then
    echo "timed out $role still running" >&2; exit 1
  fi
done
if "$smoke" --transport udp "$mock" > "$work/out" 2>&1; then
  echo 'smoke accepted an unknown transport' >&2; exit 1
fi
if command -v openssl >/dev/null; then
  if TEST_MODE=bad_merkle "$smoke" --transport all "$mock" >"$work/out" 2>&1; then
    echo 'matrix accepted a failed RQ transfer' >&2; exit 1
  fi
  grep -Fq 'loopback tcp transfer committed' "$work/out"
  grep -Fq 'FAIL: rq loopback' "$work/out"
  grep -Fq 'loopback quic transfer committed' "$work/out"
fi
echo 'loopback smoke failure checks passed'
