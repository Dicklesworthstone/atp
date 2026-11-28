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
check 2 '{"metrics":{"committed":true}}'
check 2 '{"event":"unrelated","committed":true}'
check 2 '[]'
check 2 'broken'

report=$(mktemp)
trap 'rm -f "$report"' EXIT
python3 -c 'import json; print(json.dumps({"event":"atp_receive","committed":True,"committed_paths":["long-path"]*20000}))' > "$report"
"$checker" "$report" >/dev/null
"$checker" - < "$report" >/dev/null
echo 'transfer report checks passed'
