#!/usr/bin/env bash
# Deterministic contracts for verdicts consumed by transfer automation.
set -eu
dir=$(cd "$(dirname "$0")/.." && pwd)
checker="$dir/skills/atp/scripts/check-report.sh"

check() {
  local expected=$1 status=0
  shift
  printf '%s\n' "$1" | "$checker" >/dev/null || status=$?
  if [[ $status != "$expected" ]]; then
    printf 'expected %s, got %s for %s\n' "$expected" "$status" "$1" >&2
    exit 1
  fi
}

check 0 '{"event":"atp_send","committed":true,"sha_ok":true,"merkle_ok":true}'
check 1 '{"event":"atp_send","committed":true,"sha_ok":true,"merkle_ok":false}'
check 1 '{"event":"atp_bond_donate","committed":true,"sha_ok":false,"merkle_ok":true}'
check 2 '{"event":"atp_send","committed":true,"sha_ok":true}'
check 2 '{"event":"atp_send","committed":true,"sha_ok":1,"merkle_ok":true}'
check 0 '{"event":"atp_send","delta_mode":"already_in_sync","committed":true}'
check 0 '{"event":"atp_receive","committed":true}'
check 1 '{"event":"atp_receive","committed":false,"metrics":{"committed":true}}'
check 0 '{"event":"atp_bond_pull","receiver":{"event":"atp_bond_receive","committed":true},"donors":[{"exit_ok":false}]}'
check 1 '{"event":"atp_bond_pull","error":"receive failed","donors":[{"report":{"committed":true}}]}'
check 2 '{"event":"atp_bond_pull","donors":[{"report":{"committed":true}}]}'
check 0 '{"receipt":{"committed":true,"sha_ok":true,"merkle_ok":true}}'
check 2 '{"receipt":{"committed":true}}'
check 2 '{"receipt":{"committed":true,"sha_ok":true}}'
check 2 '{"metrics":{"committed":true}}'
check 2 '{"event":"unrelated","committed":true}'
check 2 '[]'
check 2 'broken'

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
report="$work/report"
python3 -c 'import json; print(json.dumps({"event":"atp_receive","committed":True,"committed_paths":["long-path"]*20000}))' > "$report"
"$checker" "$report" >/dev/null
"$checker" - < "$report" >/dev/null
pair() {
  local expected=$1 tier=$2 status=0
  printf '%s\n' "$3" > "$work/send.json"
  printf '%s\n' "$4" > "$work/recv.json"
  "$checker" --pair "$tier" "$work/send.json" "$work/recv.json" >/dev/null || status=$?
  if [[ $status != "$expected" ]]; then
    printf 'pair expected %s, got %s for %s and %s\n' "$expected" "$status" "$3" "$4" >&2
    exit 1
  fi
}
for tier in tcp rq quic; do
  common="\"transport\":\"$tier\",\"transfer_id\":\"tid-1\",\"committed\":true"
  send="{\"event\":\"atp_send\",\"sha_ok\":true,\"merkle_ok\":true,$common}"
  recv="{\"event\":\"atp_receive\",$common}"
  pair 0 "$tier" "$send" "$recv"
done
pair 2 quic "$recv" "$send"
pair 1 quic "$send" "${recv/tid-1/tid-2}"
pair 1 quic "$send" "${recv/quic/tcp}"
pair 1 tcp "$send" "$recv"
pair 1 quic "${send/true/false}" "$recv"
pair 1 quic "$send" "${recv/true/false}"
pair 2 quic "$send" "${recv/tid-1/}"
pair 2 quic "$send" '{"event":"atp_receive","transport":"quic","committed":true}'
pair 2 quic '{"event":"atp_send","delta_mode":"already_in_sync","committed":true}' "$recv"
echo 'transfer report checks passed'
