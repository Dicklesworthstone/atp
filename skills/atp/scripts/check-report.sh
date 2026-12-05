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


def unique_object(pairs):
    report = {}
    for key, value in pairs:
        if key in report:
            raise ValueError(f"duplicate JSON field {key!r}")
        report[key] = value
    return report


def invalid_constant(value):
    raise ValueError(f"invalid JSON constant {value}")


def read_report(fd, label):
    try:
        with open(fd, "rb") as stream:
            report = json.load(stream, object_pairs_hook=unique_object, parse_constant=invalid_constant)
    except (OSError, ValueError, RecursionError) as exc:
        verdict(2, f"{label}: cannot read JSON report: {exc}")
    if not isinstance(report, dict):
        verdict(2, f"{label}: expected a transfer report object")
    return report


def check_evidence(report, label):
    # Native receipts represent success with no reason (absent or null).
    # Do not let a commit flag erase an explicit failure, including one on
    # the outer native report before it is unwrapped below.
    for field in ("reason", "error"):
        if field in report and report[field] is not None:
            if not isinstance(report[field], str):
                verdict(2, f"{label}: invalid {field}")
            verdict(1, f"{label}: explicit {field} reported")

    # Match the public u64/u32 counter schemas. In particular, JSON booleans
    # are not counts even though Python considers bool a subclass of int.
    counters = {"bytes_sent": 64, "bytes_received": 64, "files": 32,
                "symbols_sent": 64, "symbols_accepted": 64, "feedback_rounds": 32,
                "decode_count": 64, "decode_micros": 64}
    for field, bits in counters.items():
        if field in report:
            value = report[field]
            if type(value) is not int or not 0 <= value < 2**bits:
                verdict(2, f"{label}: invalid {field}, expected an unsigned {bits}-bit integer")


def compare_totals(sender, receiver, label):
    # These are transfer payload bytes and selected file counts in all three
    # CLI transports and native SendReport/ReceiveReceipt, including delta
    # paths. Never compare them with encoded wire bytes or symbol counters.
    # Omitted counters remain compatible with older minimal reports.
    for sent, received in (("bytes_sent", "bytes_received"), ("files", "files")):
        if sent in sender and received in receiver and sender[sent] != receiver[received]:
            verdict(1, f"{label}: {sent}/{received} totals differ")


def check_report(report, label, live_sender=False):
    check_evidence(report, label)
    event = report.get("event")
    if event == "atp_pull":
        # A local commit may survive a lost receipt or a failed SSH sender.
        # Require the aggregate and both endpoints to confirm the same pull
        # before accepting it as a complete, unambiguous operation.
        for field, expected in (("committed", True), ("remote_exit_ok", True),
                                ("delivery_uncertain", False)):
            if report.get(field) is not expected:
                if type(report.get(field)) is bool:
                    verdict(1, f"{label}: {field}={str(report[field]).lower()}")
                verdict(2, f"{label}: missing or invalid {field}")
        for field, expected in (("path", "ssh"), ("transport", "tcp")):
            if not isinstance(report.get(field), str):
                verdict(2, f"{label}: missing or invalid {field}")
            if report[field] != expected:
                verdict(1, f"{label}: expected pull {field} {expected}")
        return "SSH pull, " + check_pair(report.get("sender"), report.get("receiver"),
                                         "tcp", label)

    if event == "atp_bond_pull":
        # Surviving donors can finish after another donor has failed.
        if "error" in report:
            verdict(1, f"{label}: bonded receive failed")
        report = report.get("receiver")
        if not isinstance(report, dict) or report.get("event") != "atp_bond_receive":
            verdict(2, f"{label}: missing bonded receiver report")
        check_evidence(report, f"{label} receiver")
        event = report["event"]

    send_events = ("atp_send", "atp_bond_donate")
    nested_receipt = (
        event is None and "committed" not in report and isinstance(report.get("receipt"), dict)
    )
    if nested_receipt:
        receipt = report["receipt"]
        check_evidence(receipt, f"{label} receipt")
        compare_totals(report, receipt, f"{label} and receipt")
        report = receipt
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


def check_pair(sender, receiver, tier, label=""):
    transfer_ids = []
    for report, role, event in ((sender, "sender", "atp_send"),
                                (receiver, "receiver", "atp_receive")):
        endpoint_label = f"{label} {role}".strip()
        if not isinstance(report, dict) or report.get("event") != event:
            verdict(2, f"{endpoint_label}: expected {event} report")
        check_report(report, endpoint_label, live_sender=role == "sender")
        if not isinstance(report.get("transport"), str):
            verdict(2, f"{endpoint_label}: missing or invalid transport")
        if report["transport"] != tier:
            verdict(1, f"{endpoint_label}: expected selected transport {tier}")
        transfer_id = report.get("transfer_id")
        if not isinstance(transfer_id, str) or not transfer_id:
            verdict(2, f"{endpoint_label}: missing or invalid transfer_id")
        transfer_ids.append(transfer_id)
    pair_label = f"{label} sender and receiver".strip()
    if transfer_ids[0] != transfer_ids[1]:
        verdict(1, f"{pair_label} transfer IDs differ")
    compare_totals(sender, receiver, pair_label)
    return f"both endpoints committed the same {tier} transfer"


tier = sys.argv[1]
if not tier:
    verdict(0, check_report(read_report(3, "report"), "report"))

verdict(0, check_pair(read_report(3, "sender"), read_report(4, "receiver"), tier))
PY
