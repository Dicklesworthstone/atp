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
case "$1" in
  --version) echo 'atp test' ;;
  rq-keygen) printf '%064d\n' 1 ;;
  recv)
    printf '%s\n' "$$" > "$TEST_DIR/receiver.pid"
    printf '%s\n' "$2" > "$TEST_DIR/destination"
    echo 'atp: rq control listening on 127.0.0.1:6543 (udp on 127.0.0.1)' >&2
    if [[ $TEST_MODE == timeout ]]; then exec sleep 60; fi
    echo '{"event":"atp_receive","committed":true}' ;;
  send)
    printf '%s\n' "$$" > "$TEST_DIR/sender.pid"
    if [[ $TEST_MODE == timeout ]]; then exec sleep 60; fi
    cp "$2" "$(cat "$TEST_DIR/destination")/payload.bin"
    echo '{"event":"atp_send","committed":true,"sha_ok":true,"merkle_ok":false}' ;;
esac
MOCK
chmod +x "$mock"

if TEST_MODE=bad_merkle "$smoke" "$mock" >"$work/out" 2>&1; then
  echo 'smoke accepted an invalid sender receipt' >&2; exit 1
fi
grep -Fq 'FAIL: sender report' "$work/out"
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
echo 'loopback smoke failure checks passed'
