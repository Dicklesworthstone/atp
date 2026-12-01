#!/usr/bin/env bash
# Exit 0 = committed, 1 = failed or mismatched, 2 = unreadable/unknown report.
usage() {
  echo 'usage: check-report.sh [report.json | -] | --pair tcp|rq|quic SENDER.json RECEIVER.json' >&2
  exit 2
}

tier=''
if [[ ${1:-} == --pair ]]; then
  (( $# == 4 )) || usage
  case $2 in tcp|rq|quic) tier=$2 ;; *) usage ;; esac
  exec 3<"$3" 4<"$4" || exit 2
else
  (( $# <= 1 )) || usage
  if [[ $# == 1 && $1 != - ]]; then
    exec 3<"$1" || exit 2
  else
    exec 3<&0
  fi
fi

exec python3 - "$tier" <<'PY'
import json
import sys


def verdict(code, detail):
    status = ("PASS", "FAIL", "UNKNOWN")[code]
    print(f"VERDICT: {status} — {detail}")
    sys.exit(code)


def read_report(fd, label):
    try:
        with open(fd, "rb") as stream:
            report = json.load(stream)
    except (OSError, ValueError, RecursionError) as exc:
        verdict(2, f"{label}: cannot read JSON report: {exc}")
    if not isinstance(report, dict):
        verdict(2, f"{label}: expected a transfer report object")
    return report


def check_report(report, label, live_sender=False):
    event = report.get("event")
    if event == "atp_bond_pull":
        # Surviving donors can finish after another donor has failed.
        if "error" in report:
            verdict(1, f"{label}: bonded receive failed")
        report = report.get("receiver")
        if not isinstance(report, dict) or report.get("event") != "atp_bond_receive":
            verdict(2, f"{label}: missing bonded receiver report")
        event = report["event"]

    send_events = ("atp_send", "atp_bond_donate")
    nested_receipt = (
        event is None and "committed" not in report and isinstance(report.get("receipt"), dict)
    )
    if nested_receipt:
        report = report["receipt"]
    elif event is not None and event not in (*send_events, "atp_receive", "atp_bond_receive"):
        verdict(2, f"{label}: unrecognized transfer event")

    if report.get("committed") is False:
        verdict(1, f"{label}: receiver did not commit")
    if report.get("committed") is not True:
        verdict(2, f"{label}: missing or invalid committed flag")

    # The native SendReport's nested ReceiveReceipt has both integrity flags.
    # An SSH already-in-sync result and a CLI receiver report can omit them.
    already_in_sync = event == "atp_send" and report.get("delta_mode") == "already_in_sync"
    if live_sender and already_in_sync:
        verdict(2, "sender: already-in-sync report has no live receiver")
    require_integrity = nested_receipt or (event in send_events and not already_in_sync)
    flags = ("sha_ok", "merkle_ok")
    for field in flags:
        if report.get(field) is False:
            verdict(1, f"{label}: committed=true but {field}=false")
    for field in flags:
        if (require_integrity or field in report) and report.get(field) is not True:
            verdict(2, f"{label}: missing or invalid {field}")

    details = ["committed"]
    details.extend(f"{field}=true" for field in flags if field in report)
    if "feedback_rounds" in report:
        details.append(f"feedback_rounds={report['feedback_rounds']}")
    return ", ".join(details)


tier = sys.argv[1]
if not tier:
    verdict(0, check_report(read_report(3, "report"), "report"))

transfer_ids = []
for fd, role, event in ((3, "sender", "atp_send"), (4, "receiver", "atp_receive")):
    report = read_report(fd, role)
    if report.get("event") != event:
        verdict(2, f"{role}: expected {event} report")
    check_report(report, role, live_sender=role == "sender")
    if not isinstance(report.get("transport"), str):
        verdict(2, f"{role}: missing or invalid transport")
    if report["transport"] != tier:
        verdict(1, f"{role}: expected selected transport {tier}")
    transfer_id = report.get("transfer_id")
    if not isinstance(transfer_id, str) or not transfer_id:
        verdict(2, f"{role}: missing or invalid transfer_id")
    transfer_ids.append(transfer_id)
if transfer_ids[0] != transfer_ids[1]:
    verdict(1, "sender and receiver transfer IDs differ")
verdict(0, f"both endpoints committed the same {tier} transfer")
PY
