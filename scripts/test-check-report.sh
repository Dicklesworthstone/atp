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

# Receipts may omit old optional counters, but supplied evidence must never
# contradict a successful verdict. Delta counters describe transferred bytes,
# not the size of the reconstructed file or compressed/symbol wire traffic.
python3 - "$checker" "$work" <<'PY'
import json
from pathlib import Path
import subprocess
import sys

checker, directory = sys.argv[1:]
root = Path(directory)


def single(expected, report):
    body = report if isinstance(report, str) else json.dumps(report)
    result = subprocess.run([checker], input=body, text=True, capture_output=True)
    assert result.returncode == expected, (body, result.returncode, result.stdout, result.stderr)


def paired(expected, tier, sender, receiver):
    paths = [root / "sender.json", root / "receiver.json"]
    for path, report in zip(paths, (sender, receiver)):
        path.write_text(json.dumps(report), encoding="utf-8")
    result = subprocess.run([checker, "--pair", tier, *map(str, paths)], capture_output=True, text=True)
    assert result.returncode == expected, (sender, receiver, result.returncode, result.stdout, result.stderr)


valid = dict(event="atp_send", committed=True, sha_ok=True, merkle_ok=True)
for reason in ("destination integrity failed", ""):
    single(1, dict(valid, reason=reason))
    single(1, {"receipt": dict(committed=True, sha_ok=True, merkle_ok=True, reason=reason)})
single(0, dict(valid, reason=None))
single(2, dict(valid, reason=False))
single(1, dict(valid, error="transfer failed"))
single(2, dict(valid, error=0))
single(0, dict(valid, error=None))
# A native receipt cannot hide conflicting evidence in its containing report.
single(1, {"reason": "transfer failed", "receipt": dict(committed=True, sha_ok=True, merkle_ok=True)})
single(1, {"error": "transfer failed", "receipt": dict(committed=True, sha_ok=True, merkle_ok=True)})

for field in ("bytes_sent", "bytes_received", "files", "symbols_sent", "symbols_accepted",
              "feedback_rounds", "decode_count", "decode_micros"):
    for invalid in (-1, True, "1", 1.0, None):
        single(2, dict(valid, **{field: invalid}))
        single(2, {"receipt": dict(committed=True, sha_ok=True, merkle_ok=True, **{field: invalid})})
for field, maximum in (("bytes_sent", 2**64 - 1), ("files", 2**32 - 1)):
    single(0, dict(valid, **{field: maximum}))
    single(2, dict(valid, **{field: maximum + 1}))
single(2, '{"event":"atp_receive","committed":false,"committed":true}')
single(2, '{"event":"atp_receive","committed":true,"bytes_received":NaN}')

native = dict(committed=True, sha_ok=True, merkle_ok=True, bytes_received=17, files=2)
single(0, dict(bytes_sent=17, files=2, receipt=native))
single(1, dict(bytes_sent=18, files=2, receipt=native))
single(1, dict(bytes_sent=17, files=1, receipt=native))
single(2, dict(bytes_sent=True, receipt=native))
single(0, {"receipt": dict(native, reason=None)})

for tier in ("tcp", "rq", "quic"):
    sender = dict(valid, transport=tier, transfer_id="counts", bytes_sent=17, files=2)
    receiver = dict(event="atp_receive", transport=tier, transfer_id="counts",
                    committed=True, bytes_received=17, files=2)
    paired(0, tier, sender, receiver)
    paired(1, tier, sender, dict(receiver, bytes_received=0))
    paired(1, tier, sender, dict(receiver, files=1))
    paired(2, tier, sender, dict(receiver, files=True))
    paired(1, tier, sender, dict(receiver, reason="verification failed"))
    # Live no-op/chunk-delta receipts still count the full selected file set;
    # no-op sends have zero bytes, and encoded symbol traffic is independent.
    for count in (0, 3):
        paired(0, tier, dict(sender, bytes_sent=count, symbols_sent=20),
               dict(receiver, bytes_received=count, symbols_accepted=18))
    # Old schemas without one or both totals remain usable.
    paired(0, tier, sender, {k: v for k, v in receiver.items() if k not in ("files", "bytes_received")})
    paired(0, tier, {k: v for k, v in sender.items() if k not in ("files", "bytes_sent")}, receiver)

# Bonded completion is the aggregate receiver's evidence. Failed donors and
# independently counted encoded traffic do not invalidate an honest commit.
single(0, dict(event="atp_bond_pull", receiver=dict(event="atp_bond_receive", committed=True,
               files=1, bytes_received=100), donors=[dict(exit_ok=False, error="donor disconnected")]))
single(1, dict(event="atp_bond_pull", receiver=dict(event="atp_bond_receive", committed=True,
               reason="commit failed")))
single(2, dict(event="atp_bond_pull", receiver=dict(event="atp_bond_receive", committed=True,
               files=-1)))
PY
echo 'transfer report checks passed'
