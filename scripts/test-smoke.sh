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
if [[ ${2:-} == --help ]]; then
  echo '  --allow-plaintext    allow TCP on this interface'
  exit 0
fi
case "$1" in
  --version) echo 'atp test' ;;
  rq-keygen) printf '%064d\n' 1 ;;
  recv)
    [[ $args == *' --listen 127.0.0.1:0 '* && $args == *' --once '* ]]
    case $tier in
      rq) [[ ${ATP_RQ_AUTH_KEY_HEX:-} =~ ^[[:xdigit:]]{64}$ ]] ;;
      quic) [[ $args == *' --server-cert '* && $args == *' --server-key '* ]] ;;
    esac
    printf '%s\n' "$$" > "$TEST_DIR/receiver.pid"
    printf '%s\n' "$2" > "$TEST_DIR/destination"
    echo "atp: $listener listening on 127.0.0.1:6543, dest $2" >&2
    if [[ $TEST_MODE == timeout ]]; then exec sleep 60; fi
    if [[ $TEST_MODE == peer* ]]; then
      # The SSH helper checks the committed bytes as soon as recv exits.
      while [[ ! -e "$2/done" ]]; do sleep 0.05; done
    fi
    accepted=1
    if [[ $TEST_MODE == peer-no-udp ]]; then accepted=0; fi
    printf '{"event":"atp_receive","transport":"%s","transfer_id":"test","symbols_accepted":%s,"committed":true}\n' "$tier" "$accepted" ;;
  send)
    [[ $3 == 127.0.0.1:6543 ]]
    case $tier in
      rq) [[ ${ATP_RQ_AUTH_KEY_HEX:-} =~ ^[[:xdigit:]]{64}$ ]] ;;
      quic) [[ $args == *' --ca '* && $args == *' --server-name localhost '* ]] ;;
    esac
    if [[ $TEST_MODE == peer* ]]; then
      [[ $args == *' --no-delta '* && $args == *' --max-bytes 3145728 '* ]]
      case $tier in
        rq) [[ $args == *' --rq-round0-loss-pct 1 '* ]] ;;
        tcp) [[ $args == *' --allow-plaintext '* ]] ;;
      esac
    fi
    printf '%s\n' "$$" > "$TEST_DIR/sender.pid"
    if [[ $TEST_MODE == timeout ]]; then exec sleep 60; fi
    cp "$2" "$(cat "$TEST_DIR/destination")/payload.bin"
    if [[ $TEST_MODE == peer* ]]; then
      dest=$(cat "$TEST_DIR/destination")
      if [[ $TEST_MODE == peer-corrupt ]]; then printf x >> "$dest/payload.bin"; fi
      touch "$dest/done"
    fi
    merkle=true
    if [[ $tier == rq && $TEST_MODE == bad_merkle ]]; then merkle=false; fi
    printf '{"event":"atp_send","transport":"%s","transfer_id":"test","symbols_sent":1,"committed":true,"sha_ok":true,"merkle_ok":%s}\n' "$tier" "$merkle" ;;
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
if command -v openssl >/dev/null; then
  if TEST_MODE=bad_merkle "$smoke" --transport all "$mock" >"$work/out" 2>&1; then
    echo 'matrix accepted a failed RQ transfer' >&2; exit 1
  fi
  grep -Fq 'loopback tcp transfer committed' "$work/out"
  grep -Fq 'FAIL: rq loopback' "$work/out"
  grep -Fq 'loopback quic transfer committed' "$work/out"
fi
echo 'loopback smoke failure checks passed'

# Run the actual peer bootstrap through a local shell standing in for SSH.
mkdir "$work/bin"
cat > "$work/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -eu
while [[ ${1:-} != -- ]]; do shift; done
shift
[[ $# == 2 && $1 == smoke-host ]]
exec bash -c "$2"
SSH
chmod +x "$work/bin/ssh"
export PATH="$work/bin:$PATH"
peer_args=(--peer smoke-host --address 127.0.0.1 --remote-atp "$mock")
TEST_MODE=peer "$smoke" "${peer_args[@]}" --transport rq "$mock" >"$work/out" 2>&1
grep -Fq 'rq transfer to smoke-host (127.0.0.1:6543), SHA-256' "$work/out"
if TEST_MODE=peer-corrupt "$smoke" "${peer_args[@]}" --transport tcp "$mock" >"$work/out" 2>&1; then
  echo 'peer smoke accepted corrupt destination bytes' >&2; exit 1
fi
grep -Fq 'committed payload' "$work/out"
if TEST_MODE=peer-no-udp "$smoke" "${peer_args[@]}" --transport rq "$mock" >"$work/out" 2>&1; then
  echo 'peer smoke accepted no UDP symbol delivery' >&2; exit 1
fi
grep -Fq 'requires a positive symbols_accepted count' "$work/out"
echo 'SSH peer setup, receipts and remote file checks passed'
