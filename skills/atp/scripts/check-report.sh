#!/usr/bin/env bash
# Exit 0 = committed, 1 = failed or mismatched, 2 = unreadable/unknown report.
usage() {
  echo 'usage: check-report.sh [report.json | -] | --local-commit [receiver.json | -] | --stream [--max-record-mib 1..64] [reports.ndjson | -] | --pair tcp|rq|quic|live SENDER.json RECEIVER.json' >&2
  exit 2
}

mode=single
tier=''
max_record_mib=1
if [[ ${1:-} == --pair ]]; then
  (( $# == 4 )) || usage
  mode=pair
  case $2 in tcp|rq|quic|live) tier=$2 ;; *) usage ;; esac
  exec 3<"$3" 4<"$4" || exit 2
else
  if [[ ${1:-} == --local-commit ]]; then
    mode=local_commit
    shift
  elif [[ ${1:-} == --stream ]]; then
    mode=stream
    shift
    if [[ ${1:-} == --max-record-mib ]]; then
      [[ ${2:-} =~ ^[1-9][0-9]?$ ]] && (( $2 <= 64 )) || usage
      max_record_mib=$2
      shift 2
    fi
  fi
  (( $# <= 1 )) || usage
  if [[ $# == 1 && $1 != - ]]; then
    exec 3<"$1" || exit 2
  else
    exec 3<&0
  fi
fi

exec python3 - "$mode" "$tier" "$max_record_mib" <<'PY'
import json
import re
import sys


class ReportVerdict(Exception):
    def __init__(self, code, detail):
        super().__init__(detail)
        self.code = code
        self.detail = detail


def emit_verdict(code, detail):
    status = ("PASS", "FAIL", "UNKNOWN")[code]
    print(f"VERDICT: {status} — {detail}", flush=True)


def verdict(code, detail):
    raise ReportVerdict(code, detail)


def unique_object(pairs):
    report = {}
    for key, value in pairs:
        if key in report:
            raise ValueError(f"duplicate JSON field {key!r}")
        report[key] = value
    return report


def invalid_constant(value):
    raise ValueError(f"invalid JSON constant {value}")


def parse_report(data, label):
    try:
        report = json.loads(data, object_pairs_hook=unique_object, parse_constant=invalid_constant)
    except (ValueError, RecursionError) as exc:
        verdict(2, f"{label}: cannot read JSON report: {exc}")
    if not isinstance(report, dict):
        verdict(2, f"{label}: expected a transfer report object")
    return report


def read_report(fd, label):
    try:
        with open(fd, "rb") as stream:
            return parse_report(stream.read(), label)
    except OSError as exc:
        verdict(2, f"{label}: cannot read JSON report: {exc}")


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


LIVE_RESULTS = ("send_result", "completion", "source_result", "pull_result")
LIVE_RECEIPT_FIELDS = ("bytes", "epochs", "stream_nonce", "chain", "sha256")


def live_schema(report, label):
    if type(report.get("schema_version")) is not int or report["schema_version"] != 1:
        verdict(2, f"{label}: unknown live report schema")
    # Live events carry role-specific Proof evidence. Mixed-in legacy flags
    # cannot override it or conceal an explicit failure on lifecycle records.
    for field in ("committed", "sha_ok", "merkle_ok"):
        if field in report:
            verdict(1 if report[field] is False else 2,
                    f"{label}: unexpected {field} on live event")


def live_flag(report, field, expected, label):
    if type(report.get(field)) is not bool:
        verdict(2, f"{label}: missing or invalid {field}")
    if report[field] != expected:
        verdict(1, f"{label}: {field}={str(report[field]).lower()}")


def check_live_result(report, label):
    live_schema(report, label)
    event = report["event"]
    receiving = event in ("completion", "pull_result")
    if event in ("pull_result", "source_result"):
        if report.get("profile") != "atp-live-pull/1":
            verdict(2, f"{label}: unknown live pull profile")
        for field in ("succeeded", "worker_retired", "worker_join_ok", "runtime_drained"):
            live_flag(report, field, True, label)

    transfer = report.get("transfer")
    if not isinstance(transfer, dict):
        verdict(2, f"{label}: missing live transfer report")
    status = transfer.get("status")
    if status in ("committed_without_proof", "commit_unconfirmed", "commit_failed",
                  "cancelled", "timeout", "tls_failed", "size_refused", "retention_refused",
                  "transfer_failed", "join_failed"):
        verdict(1, f"{label}: live transfer {status}")
    if status != "complete":
        verdict(2, f"{label}: unknown live transfer status")
    direction = "written_not_peer_acknowledged" if receiving else "received"
    if report.get("final_proof_direction") != direction:
        verdict(2, f"{label}: missing or invalid final Proof direction")

    receipt = transfer.get("receipt")
    if not isinstance(receipt, dict):
        verdict(2, f"{label}: missing live receipt")
    for field in LIVE_RECEIPT_FIELDS[2:]:
        if not isinstance(receipt.get(field), str) or not re.fullmatch("[0-9a-f]{64}", receipt[field]):
            verdict(2, f"{label}: invalid live receipt {field}")
    for obj, field in ((receipt, "bytes"), (receipt, "epochs"),
                       (transfer, "flushed_prefix_bytes"), (transfer, "sink_written_bytes")):
        if type(obj.get(field)) is not int or not 0 <= obj[field] < 2**64:
            verdict(2, f"{label}: missing or invalid live {field}")
    size = receipt["bytes"]
    epochs = receipt["epochs"]
    if bool(epochs) != bool(size) or epochs > size:
        verdict(1, f"{label}: live byte and epoch totals disagree")
    if transfer["flushed_prefix_bytes"] != size or transfer["sink_written_bytes"] != (size if receiving else 0):
        verdict(1, f"{label}: live progress and receipt totals disagree")
    if receiving:
        publication = report.get("publication")
        if not isinstance(publication, dict):
            verdict(2, f"{label}: missing live publication")
        live_flag(publication, "error", False, f"{label} publication")
        if publication.get("state") in ("published", "committing", "staged"):
            verdict(1, f"{label}: live publication is not durable")
        if publication.get("state") != "durable":
            verdict(2, f"{label}: missing or invalid live publication state")
        return f"published {size} verified bytes durably; final Proof written"
    return f"received final Proof for {size} verified bytes"


def check_report(report, label, live_sender=False):
    check_evidence(report, label)
    event = report.get("event")
    if event in LIVE_RESULTS:
        return check_live_result(report, label)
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


def check_local_commit(report):
    # The SSH pull envelope retains the receiver's own report even if SSH
    # exited unsuccessfully or the peer did not confirm delivery.
    pull = report.get("event") == "atp_pull"
    if pull:
        if report.get("path") != "ssh" or report.get("transport") != "tcp":
            verdict(2, "unrecognized SSH pull envelope")
        if report.get("committed") is False:
            verdict(1, "pull did not report complete local publication")
        if (report.get("committed") is not True
                or type(report.get("remote_exit_ok")) is not bool
                or type(report.get("delivery_uncertain")) is not bool):
            verdict(2, "incomplete SSH pull result")
        if report.get("error") is not None and not isinstance(report["error"], str):
            verdict(2, "invalid SSH pull error")
        uncertain = (report["delivery_uncertain"] or not report["remote_exit_ok"]
                     or report.get("error") is not None)
        report = report.get("receiver")
        if not isinstance(report, dict) or report.get("transport") != "tcp":
            verdict(2, "pull has no matching local TCP receiver report")

    if report.get("event") != "atp_receive" or report.get("transport") not in ("tcp", "rq", "quic"):
        verdict(2, "expected a TCP, RQ or QUIC receiver report")
    if report.get("committed") is False:
        verdict(1, "receiver did not report complete local publication")
    identifier = report.get("transfer_id")
    if not isinstance(identifier, str) or not identifier.strip():
        verdict(2, "missing receiver transfer ID")
    if "files" not in report or "bytes_received" not in report:
        verdict(2, "missing receiver counters")
    paths = report.get("committed_paths")
    if not isinstance(paths, list) or any(not isinstance(p, str) or not p for p in paths):
        verdict(2, "missing or invalid committed paths")

    # The ordinary CLI copies its first terminal error into 'error'. Only
    # discount it when the report independently identifies that exact error as
    # occurring after publication. Preserve all integrity and failure checks.
    stages = []
    messages = []
    for field, stage in (("receipt_error", "Proof delivery"),
                         ("cleanup_error", "staging cleanup"),
                         ("post_receive_error", "post-receive work")):
        if report.get(field) is not None:
            if not isinstance(report[field], str) or not report[field]:
                verdict(2, f"invalid receiver {field}")
            stages.append(stage)
            messages.append(report[field])
    evidence = report
    if messages and report.get("error") == messages[0]:
        evidence = report.copy()
        del evidence["error"]
    check_report(evidence, "receiver")
    if report["files"] and not paths:
        verdict(2, "receiver reports files without a committed path")
    detail = (f"{report['transport']} receiver reported local publication; "
              f"{len(paths)} committed paths, {report['bytes_received']} transfer payload bytes")
    if stages:
        detail += "; later failure in " + ", ".join(stages)
    if pull and uncertain:
        detail += "; SSH pull delivery uncertain"
    return detail


def check_pair(sender, receiver, tier, label=""):
    if tier == "live":
        roles = sender.get("event"), receiver.get("event")
        if roles not in (("send_result", "completion"), ("source_result", "pull_result")):
            verdict(2, "expected live sender/receiver results for the same workflow")
        check_report(sender, "sender")
        check_report(receiver, "receiver")
        sent = sender["transfer"]["receipt"]
        received = receiver["transfer"]["receipt"]
        for field in LIVE_RECEIPT_FIELDS:
            if sent[field] != received[field]:
                verdict(1, f"sender and receiver live receipts disagree on {field}")
        return f"receiver durably published {sent['bytes']} bytes and sender received matching final Proof"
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


def check_stopped(report, label):
    check_evidence(report, label)
    if report.get("transport") not in ("tcp", "rq", "quic"):
        verdict(2, f"{label}: missing or invalid shutdown transport")
    address = report.get("listen_address")
    if not isinstance(address, str) or not address.strip():
        verdict(2, f"{label}: missing or invalid shutdown listen_address")
    aborted = report.get("aborted_receives")
    if type(aborted) is not int or not 0 <= aborted < 2**64:
        verdict(2, f"{label}: invalid aborted_receives, expected an unsigned 64-bit integer")
    if aborted:
        verdict(1, f"{label}: server stopped with {aborted} aborted receives")
    for field in ("committed", "sha_ok", "merkle_ok"):
        if field in report:
            verdict(1 if report[field] is False else 2,
                    f"{label}: unexpected transfer flag {field} in shutdown status")
    return "server stopped; no shutdown-aborted receives reported"


def check_stream(fd, limit):
    # ATP emits one compact JSON object per line. Bound individual records as
    # well as total retained state; a server may keep this pipe open forever.
    # Drain a rejected line before parsing another, so its tail cannot become
    # a counterfeit report. Do not close a live server's pipe on a bad record.
    committed = failed = unknown = line_number = 0
    try:
        with open(fd, "rb") as stream:
            while True:
                raw = stream.readline(limit + 2)
                if not raw:
                    break
                line_number += 1
                label = f"line {line_number}"
                data = raw[:-1] if raw.endswith(b"\n") else raw
                if raw.endswith(b"\r\n"):
                    data = data[:-1]
                if len(data) > limit:
                    unknown += 1
                    emit_verdict(2, f"{label}: report exceeds {limit} bytes")
                    while raw and not raw.endswith(b"\n"):
                        raw = stream.readline(65536)
                    continue
                if not data.strip():
                    continue
                try:
                    report = parse_report(data, label)
                    event = report.get("event")
                    if event in ("ready", "stopped"):
                        check_evidence(report, label)
                        live_schema(report, label)
                        if event == "stopped":
                            live_flag(report, "drained", True, label)
                            detail = "live runtime drained"
                        else:
                            profile = report.get("profile")
                            if profile == "atp-live/1":
                                live_flag(report, "application_commit", True, label)
                            elif profile == "atp-live-pull/1":
                                live_flag(report, "one_attempt", True, label)
                                live_flag(report, "remote_path_selection", False, label)
                            else:
                                verdict(2, f"{label}: unknown live ready profile")
                            detail = f"{profile} listener ready"
                    elif event == "atp_serve_stopped":
                        detail = check_stopped(report, label)
                    else:
                        detail = check_report(report, label)
                        committed += 1
                    emit_verdict(0, f"{label}: {detail}")
                except ReportVerdict as result:
                    failed += result.code == 1
                    unknown += result.code == 2
                    emit_verdict(result.code, result.detail)
    except OSError as exc:
        unknown += 1
        emit_verdict(2, f"stream: cannot read reports: {exc}")

    summary = f"{committed} observed transfer reports committed"
    if failed or unknown:
        # Explicit failure evidence takes precedence over inconclusive records.
        verdict(1 if failed else 2, f"{summary}; {failed} failed, {unknown} unknown records")
    if not committed:
        verdict(2, "no transfer reports observed")
    verdict(0, summary)


try:
    mode, tier, max_record_mib = sys.argv[1:]
    if mode == "stream":
        check_stream(3, int(max_record_mib) * 1024 * 1024)
    if mode == "local_commit":
        verdict(0, check_local_commit(read_report(3, "receiver")))
    if mode == "single":
        verdict(0, check_report(read_report(3, "report"), "report"))
    verdict(0, check_pair(read_report(3, "sender"), read_report(4, "receiver"), tier))
except ReportVerdict as result:
    emit_verdict(result.code, result.detail)
    sys.exit(result.code)
PY
