#!/usr/bin/env bash
# Check one ATP transfer report from a file or stdin.
# Exit 0 = committed, 1 = failed transfer/integrity, 2 = unreadable/unknown report.
if (( $# > 1 )); then
  echo 'usage: check-report.sh [report.json | -]' >&2
  exit 2
fi
if [[ $# == 1 && $1 != - ]]; then
  exec 3<"$1" || exit 2
else
  exec 3<&0
fi
exec python3 - <<'PY'
import json
import sys


def verdict(code, detail):
    status = ("PASS", "FAIL", "UNKNOWN")[code]
    print(f"VERDICT: {status} — {detail}")
    sys.exit(code)


try:
    with open(3, "rb") as stream:
        report = json.load(stream)
except (OSError, ValueError, RecursionError) as exc:
    verdict(2, f"cannot read JSON report: {exc}")

if not isinstance(report, dict):
    verdict(2, "expected a transfer report object")

# For a bonded pull, only the receiver decides publication. Surviving donors
# can finish the transfer even when individual donor legs report failures.
event = report.get("event")
if event == "atp_bond_pull":
    if "error" in report:
        verdict(1, "bonded receive failed")
    report = report.get("receiver")
    if not isinstance(report, dict) or report.get("event") != "atp_bond_receive":
        verdict(2, "missing bonded receiver report")
    event = report["event"]

send_events = ("atp_send", "atp_bond_donate")
if event is None and "committed" not in report and isinstance(report.get("receipt"), dict):
    report = report["receipt"]
elif event is not None and event not in (*send_events, "atp_receive", "atp_bond_receive"):
    verdict(2, "unrecognized transfer event")

if report.get("committed") is False:
    verdict(1, "receiver did not commit")
if report.get("committed") is not True:
    verdict(2, "missing or invalid committed flag")

# The sender/donor carries both integrity flags. A receiver or an SSH delta
# no-op can legitimately report a commit without separate integrity flags.
require_integrity = event in send_events and not (
    event == "atp_send" and report.get("delta_mode") == "already_in_sync"
)
flags = ("sha_ok", "merkle_ok")
for field in flags:
    if report.get(field) is False:
        verdict(1, f"committed=true but {field}=false")
for field in flags:
    if (require_integrity or field in report) and report.get(field) is not True:
        verdict(2, f"missing or invalid {field}")

details = ["committed"]
details.extend(f"{field}=true" for field in flags if field in report)
if "feedback_rounds" in report:
    details.append(f"feedback_rounds={report['feedback_rounds']}")
verdict(0, ", ".join(details))
PY
