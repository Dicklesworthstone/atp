#!/usr/bin/env python3
"""Exercise whole-release verification against real files and SSH wire requests."""

import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


HELPER = Path(__file__).resolve().parents[1] / "skills/atp/scripts/fleet-release.py"
SPEC = importlib.util.spec_from_file_location("fleet_release", HELPER)
release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release)


@unittest.skipUnless(os.name == "posix", "release verification requires POSIX")
class ReleaseVerification(unittest.TestCase):
    def setUp(self):
        self.workspace = tempfile.TemporaryDirectory(prefix="atp-release-test-")
        self.addCleanup(self.workspace.cleanup)
        self.root = Path(self.workspace.name).resolve()
        self.directory = self.root / "release's files"
        self.directory.mkdir()
        self.contents = [("application's binary", b"\x00\xff\x00payload"), ("café.txt", b"hello\n")]
        for name, data in self.contents:
            (self.directory / name).write_bytes(data)
        self.request = self.request_for(self.contents)

    def request_for(self, contents):
        manifest = "".join(hashlib.sha256(data).hexdigest() + "  " + name + "\n"
                           for name, data in contents).encode("utf-8")
        return {"version": 1, "operation": "verify", "directory": str(self.directory),
                "checksums_base64": base64.b64encode(manifest).decode("ascii"),
                "checksums_sha256": hashlib.sha256(manifest).hexdigest(),
                "max_bytes": 4294967296, "nonce": "ab" * 32}

    def invoke(self, request=None, payload=None):
        if payload is None:
            payload = json.dumps(self.request if request is None else request).encode("utf-8")
        return subprocess.run([sys.executable, str(HELPER)], input=payload, stdout=subprocess.PIPE,
                              stderr=subprocess.PIPE, timeout=10, check=False)

    def test_cli_verifies_every_file_and_binds_the_original_manifest_and_request(self):
        # An unrelated file remains outside the selected checksum manifest.
        (self.directory / "unlisted").write_text("leave this alone")
        process = self.invoke()
        self.assertEqual(process.returncode, 0, process.stderr.decode())
        report = json.loads(process.stdout)
        self.assertEqual(report["event"], "atp_fleet_release_verified")
        self.assertEqual(report["status"], "verified")
        self.assertEqual((report["files"], report["verified_files"], report["missing"], report["failed"]),
                         (2, 2, 0, 0))
        self.assertEqual(report["bytes"], sum(len(data) for _, data in self.contents))
        self.assertEqual(report["nonce"], self.request["nonce"])
        self.assertEqual(report["checksums_sha256"], self.request["checksums_sha256"])
        self.assertEqual([row["name"] for row in report["results"]], [name for name, _ in self.contents])
        self.assertEqual(len(process.stdout.splitlines()), 1)
        self.assertEqual((self.directory / "unlisted").read_text(), "leave this alone")

    def test_missing_corrupt_and_healthy_files_are_all_reported_without_writes(self):
        manifest = self.contents + [("missing", b"missing bytes"), ("damaged", b"expected")]
        (self.directory / "damaged").write_bytes(b"locally edited")
        process = self.invoke(self.request_for(manifest))
        self.assertEqual(process.returncode, 0, process.stderr.decode())
        report = json.loads(process.stdout)
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual((report["verified_files"], report["missing"], report["failed"]), (2, 1, 1))
        self.assertEqual([row["status"] for row in report["results"]],
                         ["verified", "verified", "missing", "failed"])
        self.assertFalse((self.directory / "missing").exists())
        self.assertEqual((self.directory / "damaged").read_bytes(), b"locally edited")

    def test_absent_directory_reports_all_files_missing(self):
        request = {**self.request, "directory": str(self.root / "missing" / "release")}
        report = release.verify(request)
        self.assertEqual((report["status"], report["missing"], report["failed"]), ("incomplete", 2, 0))
        self.assertFalse((self.root / "missing").exists())

    def test_final_directory_links_and_nonregular_entries_are_rejected(self):
        linked = self.root / "linked-release"
        linked.symlink_to(self.directory, target_is_directory=True)
        process = self.invoke({**self.request, "directory": str(linked)})
        self.assertNotEqual(process.returncode, 0)
        self.assertEqual(process.stdout, b"")
        (self.directory / "symbolic").symlink_to(self.directory / self.contents[0][0])
        (self.directory / "folder").mkdir()
        os.mkfifo(self.directory / "pipe")
        rows = [("symbolic", self.contents[0][1]), ("folder", b""), ("pipe", b"")]
        process = self.invoke(self.request_for(rows))
        self.assertEqual(process.returncode, 0, process.stderr.decode())
        self.assertEqual([row["status"] for row in json.loads(process.stdout)["results"]], ["failed"] * 3)

    def test_parent_symlink_is_compatible_with_platform_temp_paths(self):
        alias = self.root / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        report = release.verify({**self.request, "directory": str(alias / self.directory.name)})
        self.assertEqual(report["status"], "verified")

    def test_manifest_pin_and_structure_are_validated_before_remote_files(self):
        bad = {**self.request, "checksums_sha256": "00" * 32,
               "directory": str(self.root / "missing")}
        self.assertNotEqual(self.invoke(bad).returncode, 0)
        for name in ("../outside", "/absolute", "a/b", "a\\b", ".", "..", "CON.txt", "x.",
                     "x ", "x:stream", ".atp-rq-staging-one", ".asupersync-atp-delta-v1"):
            with self.subTest(name=name):
                process = self.invoke(self.request_for([(name, b"data")]))
                self.assertNotEqual(process.returncode, 0)
                self.assertEqual(process.stdout, b"")
        for names in (("STRASSE", "straße"), ("café", "CAFE\u0301")):
            process = self.invoke(self.request_for([(name, b"data") for name in names]))
            self.assertNotEqual(process.returncode, 0)
            self.assertIn(b"duplicate checksum", process.stderr)

    def test_crlf_binary_rows_and_utf8_bom_bind_their_original_bytes(self):
        raw = base64.b64decode(self.request["checksums_base64"])
        raw = b"\xef\xbb\xbf" + raw.replace(b"  ", b" *").replace(b"\n", b"\r\n")
        request = {**self.request, "checksums_base64": base64.b64encode(raw).decode("ascii"),
                   "checksums_sha256": hashlib.sha256(raw).hexdigest()}
        self.assertEqual(release.verify(request)["status"], "verified")
        with self.assertRaisesRegex(ValueError, "pinned SHA-256"):
            release.verify({**request, "checksums_sha256": self.request["checksums_sha256"]})

    def test_byte_limits_and_empty_files(self):
        report = release.verify({**self.request, "max_bytes": len(self.contents[1][1])})
        self.assertEqual([row["status"] for row in report["results"]], ["failed", "verified"])
        (self.directory / "empty").write_bytes(b"")
        request = {**self.request_for([("empty", b"")]), "max_bytes": 0}
        self.assertEqual(release.verify(request)["status"], "verified")
        self.assertEqual(release.verify(request)["bytes"], 0)

    def test_request_types_unknown_fields_and_duplicate_fields_fail_closed(self):
        for change in ({"version": True}, {"max_bytes": True}, {"max_bytes": -1},
                       {"max_bytes": 9007199254740992}, {"nonce": "x"}, {"checksums_base64": "*"},
                       {"operation": "write"}, {"unexpected": 1}, {"directory": "/tmp/../release"}):
            with self.subTest(change=change):
                process = self.invoke({**self.request, **change})
                self.assertNotEqual(process.returncode, 0)
                self.assertEqual(process.stdout, b"")
        payload = json.dumps(self.request)[:-1] + ', "version": 1}'
        process = self.invoke(payload=payload.encode())
        self.assertNotEqual(process.returncode, 0)
        self.assertIn(b"duplicate JSON field", process.stderr)

    def test_growth_during_read_never_passes_verification_or_byte_limit(self):
        target = self.directory / self.contents[0][0]
        inode = target.stat().st_ino
        original_read = os.read
        changed = False

        def read_and_grow(descriptor, size):
            nonlocal changed
            block = original_read(descriptor, size)
            if not changed and os.fstat(descriptor).st_ino == inode:
                changed = True
                with target.open("ab") as output:
                    output.write(b"extra bytes")
            return block

        with mock.patch.object(release.os, "read", side_effect=read_and_grow):
            report = release.verify({**self.request, "max_bytes": len(self.contents[0][1])})
        self.assertTrue(changed)
        self.assertEqual(report["results"][0]["status"], "failed")
        self.assertEqual(report["results"][1]["status"], "verified")

    def test_earlier_file_replacement_during_later_hash_is_detected(self):
        first = self.directory / self.contents[0][0]
        second_inode = (self.directory / self.contents[1][0]).stat().st_ino
        original_read = os.read
        changed = False

        def read_and_replace(descriptor, size):
            nonlocal changed
            block = original_read(descriptor, size)
            if not changed and os.fstat(descriptor).st_ino == second_inode:
                changed = True
                replacement = self.root / "changed"
                replacement.write_bytes(b"new content")
                os.replace(replacement, first)
            return block

        with mock.patch.object(release.os, "read", side_effect=read_and_replace):
            report = release.verify(self.request)
        self.assertTrue(changed)
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["results"][0]["status"], "failed")
        self.assertEqual(report["results"][1]["status"], "verified")


if __name__ == "__main__":
    unittest.main()
