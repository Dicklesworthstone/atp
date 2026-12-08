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


def local_commit(expected, report, detail=""):
    result = subprocess.run([checker, "--local-commit", "-"], input=json.dumps(report),
                            text=True, capture_output=True)
    assert result.returncode == expected, (report, result.stdout, result.stderr)
    assert detail in result.stdout, result.stdout


for transport in ("tcp", "rq", "quic"):
    received = dict(event="atp_receive", transport=transport, transfer_id="transfer-1",
                    committed=True, committed_paths=["inbox/empty", "inbox/full"],
                    bytes_received=0, files=2)
    local_commit(0, received, "2 committed paths, 0 transfer payload bytes")
    for field, stage in (("receipt_error", "Proof delivery"), ("cleanup_error", "staging cleanup"),
                         ("post_receive_error", "post-receive work")):
        late = dict(received, error="after commit", **{field: "after commit"})
        single(1, late)
        local_commit(0, late, stage)
        local_commit(1, dict(late, error="different unclassified failure"))
    local_commit(0, dict(received, receipt_error="no Proof", cleanup_error="not removed",
                         error="no Proof"), "Proof delivery, staging cleanup")
    local_commit(1, dict(received, reason="integrity failure"))
    local_commit(1, dict(received, sha_ok=False))
    local_commit(1, dict(received, committed=False))
    for overrides in ({"event": "atp_send"}, {"transport": "unknown"}, {"transfer_id": ""},
                      {"committed_paths": []}, {"committed_paths": [False]}, {"files": True},
                      {"cleanup_error": 1}, {"bytes_received": -1}):
        local_commit(2, dict(received, **overrides))

received = dict(received, transport="tcp")
pull_record = dict(event="atp_pull", path="ssh", transport="tcp", receiver=received,
                   committed=True, remote_exit_ok=False, delivery_uncertain=True, error="SSH exited")
single(1, pull_record)
local_commit(0, pull_record, "SSH pull delivery uncertain")
local_commit(2, dict(pull_record, receiver=dict(received, transport="quic")))
local_commit(2, dict(pull_record, receiver=None))
local_commit(1, dict(pull_record, committed=False))
local_commit(2, dict(pull_record, delivery_uncertain="yes"))
local_commit(1, dict(pull_record, receiver=dict(received, error="integrity check")))
local_commit(0, dict(received, files=0, committed_paths=[]))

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

# The SSH pull envelope can retain a successful local commit after losing its
# receipt or remote sender. Accept only clean aggregate success corroborated
# by two matching live TCP reports, including zero-byte delta re-syncs.
sender = dict(valid, transport="tcp", transfer_id="ssh-pull", bytes_sent=17, files=2)
receiver = dict(event="atp_receive", transport="tcp", transfer_id="ssh-pull",
                committed=True, bytes_received=17, files=2)
pull = dict(event="atp_pull", transport="tcp", path="ssh", committed=True,
            remote_exit_ok=True, delivery_uncertain=False, error=None,
            sender=sender, receiver=receiver)
single(0, pull)
for count in (0, 3):
    single(0, dict(pull, sender=dict(sender, bytes_sent=count),
                   receiver=dict(receiver, bytes_received=count)))
# Preserve compatibility with earlier endpoint schemas that omit counters.
single(0, dict(pull, sender={k: v for k, v in sender.items() if k not in ("files", "bytes_sent")},
               receiver={k: v for k, v in receiver.items() if k not in ("files", "bytes_received")}))

for field, failure in (("committed", False), ("remote_exit_ok", False),
                       ("delivery_uncertain", True)):
    single(1, dict(pull, **{field: failure}))
    single(2, {key: value for key, value in pull.items() if key != field})
    for invalid in (None, 0, 1, "true", "false"):
        single(2, dict(pull, **{field: invalid}))
single(1, dict(pull, error="SSH sender exited unsuccessfully"))
single(1, dict(pull, error="pull receive failed: receipt write interrupted",
               delivery_uncertain=True))
single(1, dict(pull, reason="pull interrupted"))
single(2, dict(pull, error=False))

for field in ("path", "transport"):
    single(2, {key: value for key, value in pull.items() if key != field})
    single(2, dict(pull, **{field: None}))
    single(1, dict(pull, **{field: "unknown"}))

for role, endpoint in (("sender", sender), ("receiver", receiver)):
    single(2, {key: value for key, value in pull.items() if key != role})
    for invalid in (None, [], "committed", 1):
        single(2, dict(pull, **{role: invalid}))
    single(2, dict(pull, **{role: dict(endpoint, event="atp_pull")}))
    single(1, dict(pull, **{role: dict(endpoint, committed=False)}))
    single(1, dict(pull, **{role: dict(endpoint, error="transfer failed")}))
    single(1, dict(pull, **{role: dict(endpoint, transfer_id="different")}))
    single(1, dict(pull, **{role: dict(endpoint, transport="rq")}))
    single(1, dict(pull, **{role: dict(endpoint, files=1)}))
    single(2, dict(pull, **{role: dict(endpoint, files=True)}))
    single(2, dict(pull, **{role: dict(endpoint, transfer_id=None)}))

single(1, dict(pull, sender=dict(sender, bytes_sent=18)))
single(1, dict(pull, receiver=dict(receiver, bytes_received=0)))
for flag in ("sha_ok", "merkle_ok"):
    single(1, dict(pull, sender=dict(sender, **{flag: False})))
    single(2, dict(pull, sender={key: value for key, value in sender.items() if key != flag}))
single(2, dict(pull, sender=dict(sender, delta_mode="already_in_sync")))
# A dry run is planning evidence, never a completed transfer.
single(2, dict(event="atp_pull_plan", path="ssh", transport="tcp", plan={"total_bytes": 17}))

# Schema v1 of atpd_live::{report_json,completion_event} and pull::finish.
# In both directions the actual data sender receives Proof; the actual data
# receiver durably publishes and writes Proof without a peer acknowledgement.
receipt = dict(bytes=17, epochs=2, stream_nonce="12"*32, chain="34"*32, sha256="56"*32)
transfer = dict(status="complete", receipt=receipt, flushed_prefix_bytes=17, sink_written_bytes=0)
sent = dict(schema_version=1, event="send_result", final_proof_direction="received",
            transfer=transfer)
received = dict(schema_version=1, event="completion", final_proof_direction="written_not_peer_acknowledged",
                transfer=dict(transfer, sink_written_bytes=17),
                publication=dict(state="durable", error=False, filename="received"))
finished = dict(succeeded=True, worker_retired=True, worker_join_ok=True,
                runtime_drained=True, profile="atp-live-pull/1")
source = dict(sent, event="source_result", publication=None, **finished)
pull = dict(received, event="pull_result", **finished)
for sender, receiver in ((sent, received), (source, pull)):
    single(0, sender)
    single(0, receiver)
    paired(0, "live", sender, receiver)
    for field in ("stream_nonce", "chain", "sha256"):
        changed = dict(receipt, **{field: "ff"*32})
        paired(1, "live", sender, dict(receiver, transfer=dict(receiver["transfer"], receipt=changed)))
        single(2, dict(sender, transfer=dict(transfer, receipt=dict(receipt, **{field: "invalid"}))))
    for state in ("published", "committing", "staged"):
        single(1, dict(receiver, publication=dict(state=state, error=False)))
    single(2, dict(receiver, publication=None))
    single(1, dict(receiver, publication=dict(state="durable", error=True)))
    single(2, dict(sender, final_proof_direction="written_not_peer_acknowledged"))
    single(1, dict(receiver, transfer=dict(receiver["transfer"], status="committed_without_proof")))
    single(1, dict(sender, transfer=dict(transfer, status="commit_unconfirmed")))
    single(1, dict(receiver, transfer=dict(status="join_failed")))
    single(2, dict(sender, transfer=dict(transfer, status="unknown")))
    single(1, dict(receiver, transfer=dict(transfer)))
    single(1, dict(sender, transfer=dict(transfer, flushed_prefix_bytes=16)))
    single(2, dict(sender, transfer=dict(transfer, receipt=dict(receipt, bytes=True))))
    single(2, dict(sender, schema_version=True))
    single(2, dict(sender, schema_version=2))
    single(1, dict(sender, committed=False))
    single(2, dict(sender, transfer=dict(transfer, receipt=None)))
    empty = dict(transfer, receipt=dict(receipt, bytes=0, epochs=0), flushed_prefix_bytes=0)
    paired(0, "live", dict(sender, transfer=empty), dict(receiver, transfer=empty))
for endpoint in (source, pull):
    for field in ("succeeded", "worker_retired", "worker_join_ok", "runtime_drained"):
        single(1, dict(endpoint, **{field: False}))
        single(2, dict(endpoint, **{field: 1}))
    single(2, dict(endpoint, profile="atp-live/1"))
paired(2, "live", source, received)
paired(2, "live", received, sent)
paired(2, "tcp", sent, received)
single(1, dict(sent, transfer=dict(transfer, receipt=dict(receipt, epochs=0))))
paired(1, "live", sent, dict(received, transfer=dict(received["transfer"], receipt=dict(receipt, epochs=1))))

# Continuous service and one-shot pull output contain lifecycle records.
# Readiness or shutdown alone must never count as completed delivery.
push_ready = dict(event="ready", schema_version=1, profile="atp-live/1", application_commit=True)
pull_ready = dict(event="ready", schema_version=1, profile="atp-live-pull/1",
                  one_attempt=True, remote_path_selection=False)
stopped = dict(event="stopped", schema_version=1, drained=True)
for events, expected in (
    ([push_ready, received, received, stopped], 0),
    ([pull_ready, source, stopped], 0),
    ([pull, stopped], 0),
    ([pull_ready, stopped], 2),
    ([push_ready, dict(received, transfer=dict(status="tls_failed")), received, stopped], 1),
    ([dict(pull_ready, remote_path_selection=True), source, stopped], 1),
    ([sent, dict(stopped, drained=False)], 1),
    ([dict(push_ready, merkle_ok=False), sent], 1),
    ([sent, dict(stopped, sha_ok=False)], 1),
    ([sent, dict(stopped, committed=True)], 2),
    ([sent, dict(stopped, drained=1)], 2),
    ([dict(push_ready, profile="different"), sent], 2),
    ([dict(event="status_result", schema_version=1, succeeded=True), stopped], 2),
):
    result = subprocess.run([checker, "--stream"], input="".join(json.dumps(e)+"\n" for e in events),
                            capture_output=True, text=True)
    assert result.returncode == expected, (events, result.stdout, result.stderr)
PY

# Persistent receivers produce compact JSON records independently. Exercise
# streaming verdicts, sticky failures, shutdown evidence, and bounded recovery.
python3 - "$checker" "$work" <<'PY'
import json
import os
from pathlib import Path
import select
import subprocess
import sys
import time

checker, directory = sys.argv[1:]
root = Path(directory)
limit = 1024 * 1024
received = dict(event="atp_receive", transport="tcp", transfer_id="stream-1",
                committed=True, bytes_received=17, files=1)
stopped = dict(event="atp_serve_stopped", transport="tcp",
               listen_address="127.0.0.1:8472", aborted_receives=0)


def encode(report):
    return json.dumps(report, separators=(",", ":")).encode("utf-8")


def stream(expected, records=None, body=None, source=None, options=()):
    if body is None:
        body = b"".join(encode(report) + b"\n" for report in records)
    args = [checker, "--stream", *options]
    if source == "file":
        path = root / "stream.ndjson"
        path.write_bytes(body)
        args.append(str(path))
        body = None
    elif source == "stdin":
        args.append("-")
    result = subprocess.run(args, input=body, capture_output=True, timeout=10)
    assert result.returncode == expected, (expected, result.returncode, result.stdout, result.stderr)
    return result.stdout


for tier in ("tcp", "rq", "quic"):
    for source in (None, "stdin", "file"):
        stream(0, [dict(received, transport=tier), dict(stopped, transport=tier)], source=source)
output = stream(0, body=b"\n \r\n" + encode(received) + b"\r\n\n" + encode(received))
assert b"line 3:" in output and b"line 5:" in output, output
for body in (b"", b" \n\t\r\n"):
    stream(2, body=body)

# Default mode still accepts pretty JSON and rejects multiple whole documents.
pretty = json.dumps(received, indent=2).encode("utf-8")
for body, expected in ((pretty, 0), (encode(received) + b"\n" + encode(received), 2)):
    result = subprocess.run([checker], input=body, capture_output=True, timeout=10)
    assert result.returncode == expected, (result.returncode, result.stdout, result.stderr)
stream(2, body=pretty + b"\n")

failed = dict(received, committed=False)
stream(1, [failed, received])
invalid_records = (
    b"broken", b'{"event":', b"[]", b"\xff",
    b'{"event":"atp_receive","committed":false,"committed":true}',
    b'{"event":"atp_receive","committed":true,"bytes_received":NaN}',
    encode(dict(received, files=True)), encode(dict(received, event="unknown")),
)
for invalid in invalid_records:
    output = stream(2, body=encode(received) + b"\n" + invalid + b"\n" + encode(received) + b"\n")
    assert output.count(b"VERDICT: PASS") == 2, output
stream(2, body=encode(received) + b'\n{"event":')
for first, last in ((b"broken", encode(failed)), (encode(failed), b"broken")):
    stream(1, body=first + b"\n" + last + b"\n" + encode(received) + b"\n")

# A clean shutdown is status, not evidence that a transfer was committed.
stream(2, [stopped])
stream(2, [received, dict(stopped, committed=True)])
stream(0, [received, stopped])
stream(1, [received, dict(stopped, sha_ok=False), received])
for aborted in (1, 2, 2**64 - 1):
    stream(1, [received, dict(stopped, aborted_receives=aborted), received])
result = subprocess.run([checker], input=encode(stopped), capture_output=True, timeout=10)
assert result.returncode == 2, (result.returncode, result.stdout, result.stderr)
for field in ("transport", "listen_address", "aborted_receives"):
    stream(2, [received, {key: value for key, value in stopped.items() if key != field}])
for invalid in (True, -1, 2**64, None, "0", 0.0):
    stream(2, [received, dict(stopped, aborted_receives=invalid)])
for field, invalid in (("transport", "auto"), ("transport", None),
                       ("listen_address", ""), ("listen_address", 123)):
    stream(2, [received, dict(stopped, **{field: invalid})])

sent = dict(event="atp_send", transport="tcp", transfer_id="stream-1", committed=True,
            sha_ok=True, merkle_ok=True, bytes_sent=17, files=1)
pull = dict(event="atp_pull", transport="tcp", path="ssh", committed=True,
            remote_exit_ok=True, delivery_uncertain=False, error=None,
            sender=sent, receiver=received)
stream(0, [sent, pull])
stream(1, [received, dict(pull, delivery_uncertain=True), received])
stream(2, [dict(sent, sha_ok=None)])

# The byte budget is per record; a rejected record must be drained to its LF.
paths = [f"destination/project-{i:05d}/artifacts/validated/payload.bin" for i in range(22000)]
tree_receipt = dict(received, files=len(paths), committed_paths=paths)
assert limit < len(encode(tree_receipt)) < 2 * limit
stream(2, [tree_receipt])
large = ("--max-record-mib", "2")
stream(0, [tree_receipt, stopped], options=large, source="file")
stream(1, [dict(tree_receipt, committed=False)], options=large)
output = stream(2, body=b"x" * (2 * limit + 1) + b"\n" + encode(received), options=large)
assert output.count(b"VERDICT: PASS") == 1 and b"line 2:" in output, output
for invalid in ("0", "65", "-1", "1.5", "unlimited"):
    stream(2, [received], options=("--max-record-mib", invalid))

base = encode(dict(received, padding=""))
exact = encode(dict(received, padding="x" * (limit - len(base))))
assert len(exact) == limit
stream(0, body=exact + b"\n" + exact + b"\r\n")
unicode_record = encode(received)[:-1] + b',"padding":"' + "é".encode("utf-8") * (limit // 2) + b'"}'
for oversized in (exact + b" ", b"x" * (3 * limit + 1), unicode_record):
    output = stream(2, body=oversized + b"\n" + encode(received) + b"\n")
    assert output.count(b"VERDICT: PASS") == 1 and b"line 2:" in output, output
stream(2, body=exact + b" ")
output = stream(2, body=b"x" * (limit + 2) + encode(received) + b"\n" + encode(received) + b"\n")
assert output.count(b"VERDICT: PASS") == 1 and b"line 2:" in output, output

# Keep stdin open while waiting for each verdict. Reading only after communicate()
# would miss accidental buffering of the whole input until the receiver exits.
process = subprocess.Popen([checker, "--stream"], stdin=subprocess.PIPE,
                           stdout=subprocess.PIPE, stderr=subprocess.PIPE)
buffer = b""
try:
    for number, (report, verdict) in enumerate(((received, b"PASS"), (failed, b"FAIL"),
                                               (received, b"PASS")), 1):
        process.stdin.write(encode(report) + b"\n")
        process.stdin.flush()
        deadline = time.monotonic() + 10
        while b"\n" not in buffer:
            remaining = deadline - time.monotonic()
            assert remaining > 0, "no per-record verdict before EOF"
            ready, _, _ = select.select([process.stdout], [], [], remaining)
            assert ready, "no per-record verdict before EOF"
            chunk = os.read(process.stdout.fileno(), 4096)
            assert chunk, "checker exited before stdin closed"
            buffer += chunk
        line, buffer = buffer.split(b"\n", 1)
        assert line.startswith(b"VERDICT: " + verdict) and f"line {number}:".encode() in line, line
        assert process.poll() is None, "checker stopped before stdin closed"
    process.stdin.close()
    process.stdin = None
    stdout, stderr = process.communicate(timeout=10)
    assert process.returncode == 1, (process.returncode, stdout, stderr)
finally:
    if process.poll() is None:
        process.kill()
        process.communicate()
PY
echo 'transfer report checks passed'
