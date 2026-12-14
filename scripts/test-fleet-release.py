#!/usr/bin/env python3
"""Exercise whole-release verification against real files and SSH wire requests."""

import base64
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import threading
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

    def activation_request(self, **changes):
        return {**self.request, "operation": "activate", "link": str(self.root / "current"),
                "expected_current": None,
                "expected_target": os.path.realpath(changes.get("directory", self.directory)),
                "expected_bytes": sum(len(data) for _name, data in self.contents), **changes}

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
        self.assertEqual(report["canonical_directory"], str(self.directory))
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

    def test_nested_release_verifies_repeated_basenames_empty_files_and_dot_prefixes(self):
        contents = [("bin/application", b"executable payload"),
                    ("share/application", b"different payload"),
                    ("share/café/empty", b"")]
        for name, content in contents:
            path = self.directory / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
        request = self.request_for([("./" + name, content) for name, content in contents])
        process = self.invoke(request)
        self.assertEqual(process.returncode, 0, process.stderr.decode())
        report = json.loads(process.stdout)
        self.assertEqual(report["status"], "verified")
        self.assertEqual((report["files"], report["verified_files"], report["missing"], report["failed"]),
                         (3, 3, 0, 0))
        self.assertEqual([row["name"] for row in report["results"]], [name for name, _ in contents])
        self.assertEqual(report["bytes"], sum(len(data) for _, data in contents))
        self.assertEqual(report["checksums_sha256"], request["checksums_sha256"])

    def test_deep_shared_directories_use_bounded_descriptors(self):
        prefix = "/".join(["deep"] * 180)
        contents = [(prefix + "/one", b"first"), (prefix + "/two", b"second")]
        target = self.directory / prefix
        target.mkdir(parents=True)
        for name, content in contents:
            (self.directory / name).write_bytes(content)
        original_open, original_close = os.open, os.close
        descriptors = set()
        peak = 0

        def opened(*args, **kwargs):
            nonlocal peak
            descriptor = original_open(*args, **kwargs)
            descriptors.add(descriptor)
            peak = max(peak, len(descriptors))
            return descriptor

        def closed(descriptor):
            original_close(descriptor)
            descriptors.remove(descriptor)

        with mock.patch.object(release.os, "open", side_effect=opened):
            with mock.patch.object(release.os, "close", side_effect=closed):
                report = release.verify(self.request_for(contents))
                prepared = release.prepare({**self.request_for(contents), "operation": "prepare",
                                            "file_modes": [0o755, None]})
        self.assertEqual(report["status"], "verified")
        self.assertEqual(prepared["status"], "verified")
        self.assertLessEqual(peak, 3, "tree depth must not consume one descriptor per ancestor")
        self.assertEqual(descriptors, set())

    def test_nested_paths_report_missing_parents_and_refuse_links_or_nondirectories(self):
        outside = self.root / "outside"
        outside.mkdir()
        (outside / "payload").write_bytes(b"same bytes")
        inside = self.directory / "inside"
        inside.mkdir()
        (inside / "payload").write_bytes(b"same bytes")
        (self.directory / "escape").symlink_to(outside, target_is_directory=True)
        (self.directory / "alias").symlink_to(inside, target_is_directory=True)
        (self.directory / "ordinary").write_bytes(b"not a directory")
        (inside / "symbolic").symlink_to(outside / "payload")
        names = ["missing/payload", "escape/payload", "alias/payload", "ordinary/payload",
                 "inside/symbolic", "inside/payload"]
        report = release.verify(self.request_for([(name, b"same bytes") for name in names]))
        self.assertEqual([row["status"] for row in report["results"]],
                         ["missing", "failed", "failed", "failed", "failed", "verified"])
        self.assertEqual((outside / "payload").read_bytes(), b"same bytes")
        self.assertFalse((self.directory / "missing").exists())

    def test_absent_directory_reports_all_files_missing(self):
        request = {**self.request, "directory": str(self.root / "missing" / "release")}
        report = release.verify(request)
        self.assertEqual((report["status"], report["missing"], report["failed"]), ("incomplete", 2, 0))
        self.assertEqual(report["canonical_directory"], request["directory"])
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
        self.assertEqual(report["canonical_directory"], str(self.directory))

    def test_manifest_pin_and_structure_are_validated_before_remote_files(self):
        bad = {**self.request, "checksums_sha256": "00" * 32,
               "directory": str(self.root / "missing")}
        self.assertNotEqual(self.invoke(bad).returncode, 0)
        for name in ("../outside", "/absolute", "a//b", "a/./b", "a/../b", "a/", "./", "././a",
                     "a\\b", ".", "..", "CON.txt", "x.", "x ", "x:stream",
                     ".atp-rq-staging-one", ".asupersync-atp-delta-v1", "a/CON/file",
                     "a/.atp-quic-staging-one/file", "x" * 256, "a/" + "é" * 128,
                     "/".join(["a"] * 2049)):
            with self.subTest(name=name):
                process = self.invoke(self.request_for([(name, b"data")]))
                self.assertNotEqual(process.returncode, 0)
                self.assertEqual(process.stdout, b"")
        for names in (("STRASSE", "straße"), ("café", "CAFE\u0301")):
            process = self.invoke(self.request_for([(name, b"data") for name in names]))
            self.assertNotEqual(process.returncode, 0)
            self.assertIn(b"duplicate checksum", process.stderr)

    def test_all_directory_prefixes_reject_portable_aliases_and_file_conflicts_before_io(self):
        conflicts = [("a", "a/b"), ("a/b", "a"), ("a/b", "a/b/c"),
                     ("Tree/a", "tree/b"), ("café/a", "cafe\u0301/b"),
                     ("a/STRASSE/one", "a/straße/two"), ("a/b", "./a/b")]
        for names in conflicts:
            with self.subTest(names=names):
                request = self.request_for([(name, b"payload") for name in names])
                with mock.patch.object(release.os, "open", side_effect=AssertionError("filesystem touched")):
                    with self.assertRaises(ValueError):
                        release.verify(request)
                    with self.assertRaises(ValueError):
                        release.activate({**self.activation_request(), **request, "operation": "activate"})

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

    def test_cli_prepares_and_binds_selected_modes_through_verification_and_activation(self):
        first, second = [self.directory / name for name, _ in self.contents]
        first.chmod(0o400)
        second.chmod(0o640)
        modes = [0o755, None]
        digest = hashlib.sha256(b"[493,null]").hexdigest()
        process = self.invoke({**self.request, "operation": "prepare", "file_modes": modes})
        self.assertEqual(process.returncode, 0, process.stderr.decode())
        prepared = json.loads(process.stdout)
        self.assertEqual(prepared["status"], "verified")
        self.assertEqual(prepared["operation"], "prepare")
        self.assertEqual(prepared["file_modes_sha256"], digest)
        self.assertEqual(prepared["modes_changed"], 1)
        self.assertEqual([row["mode"] for row in prepared["results"]], [0o755, 0o640])
        self.assertEqual([stat.S_IMODE(path.stat().st_mode) for path in (first, second)], [0o755, 0o640])
        self.assertEqual([path.read_bytes() for path in (first, second)], [data for _, data in self.contents])
        verified = release.verify({**self.request, "file_modes": modes})
        self.assertEqual((verified["status"], verified["operation"], verified["file_modes_sha256"]),
                         ("verified", "verify", digest))
        activated = release.activate(self.activation_request(file_modes=modes))
        self.assertEqual((activated["status"], activated["operation"], activated["file_modes_sha256"]),
                         ("activated", "activate", digest))
        self.assertEqual(os.readlink(self.root / "current"), str(self.directory))

    def test_permission_policy_validation_finishes_before_filesystem_access(self):
        bad_policies = [None, [], [None, None], [0o644], [0o644, None, None],
                        ["0644", None], [True, None], [0o666, None], [0o4755, None],
                        [0o333, None], [-1, None], [0, None], {"mode": 0o644}]
        for policy in bad_policies:
            with self.subTest(policy=policy):
                with mock.patch.object(release.os, "open", side_effect=AssertionError("filesystem touched")):
                    with self.assertRaises(ValueError):
                        release.prepare({**self.request, "operation": "prepare", "file_modes": policy})
                    with self.assertRaises(ValueError):
                        release.verify({**self.request, "file_modes": policy})
        with mock.patch.object(release.os, "open", side_effect=AssertionError("filesystem touched")):
            with self.assertRaisesRegex(ValueError, "requires file_modes"):
                release.prepare({**self.request, "operation": "prepare"})

    def test_prepare_is_idempotent_and_syncs_only_selected_files_on_every_retry(self):
        first, second = [self.directory / name for name, _ in self.contents]
        first.chmod(0o400)
        second.chmod(0o640)
        request = {**self.request, "operation": "prepare", "file_modes": [0o644, None]}
        original_sync = os.fsync
        synced = []

        def sync(descriptor):
            synced.append(os.fstat(descriptor).st_ino)
            return original_sync(descriptor)

        with mock.patch.object(release.os, "fsync", side_effect=sync):
            self.assertEqual(release.prepare(request)["modes_changed"], 1)
            with mock.patch.object(release.os, "fchmod", side_effect=AssertionError("redundant chmod")):
                self.assertEqual(release.prepare(request)["modes_changed"], 0)
        self.assertEqual(synced, [first.stat().st_ino] * 2)
        self.assertEqual(stat.S_IMODE(second.stat().st_mode), 0o640)

    def test_incomplete_content_blocks_all_permission_changes(self):
        first, second = [self.directory / name for name, _ in self.contents]
        second.write_bytes(b"corrupted release")
        first.chmod(0o400)
        second.chmod(0o400)
        request = {**self.request, "operation": "prepare", "file_modes": [0o644, 0o755]}
        with mock.patch.object(release.os, "fchmod", side_effect=AssertionError("premature chmod")):
            with self.assertRaisesRegex(ValueError, "incomplete before permission preparation"):
                release.prepare(request)
            second.rename(self.root / "missing-second")
            with self.assertRaisesRegex(ValueError, "incomplete before permission preparation"):
                release.prepare(request)
        self.assertEqual(stat.S_IMODE(first.stat().st_mode), 0o400)

    def test_hardlink_preflight_refuses_the_entire_mutation_before_changing_any_mode(self):
        first, second = [self.directory / name for name, _ in self.contents]
        for path in (first, second):
            path.chmod(0o400)
        alias = self.root / "outside-alias"
        os.link(second, alias)
        request = {**self.request, "operation": "prepare", "file_modes": [0o644, 0o755]}
        with mock.patch.object(release.os, "fchmod", side_effect=AssertionError("hardlink preflight was late")):
            with self.assertRaisesRegex(ValueError, "hardlink aliases"):
                release.prepare(request)
            # An alias needs no mutation when its requested mode already agrees.
            report = release.prepare({**request, "file_modes": [0o400, 0o400]})
        self.assertEqual(report["modes_changed"], 0)
        self.assertEqual([stat.S_IMODE(path.stat().st_mode) for path in (first, second, alias)], [0o400] * 3)

    def test_apply_failure_leaves_no_success_receipt_and_a_retry_completes_remaining_modes(self):
        first, second = [self.directory / name for name, _ in self.contents]
        for path in (first, second):
            path.chmod(0o400)
        second_inode = second.stat().st_ino
        request = {**self.request, "operation": "prepare", "file_modes": [0o644, 0o755]}
        original_chmod = os.fchmod

        def fail_second(descriptor, mode):
            if os.fstat(descriptor).st_ino == second_inode:
                raise OSError("injected chmod failure")
            original_chmod(descriptor, mode)

        with mock.patch.object(release.os, "fchmod", side_effect=fail_second):
            with self.assertRaisesRegex(OSError, "injected chmod failure"):
                release.prepare(request)
        self.assertEqual([stat.S_IMODE(path.stat().st_mode) for path in (first, second)], [0o644, 0o400])
        with self.assertRaisesRegex(ValueError, "release is incomplete"):
            release.activate(self.activation_request(file_modes=request["file_modes"]))
        self.assertFalse(os.path.lexists(self.root / "current"))
        recovered = release.prepare(request)
        self.assertEqual((recovered["status"], recovered["modes_changed"]), ("verified", 1))
        self.assertEqual([stat.S_IMODE(path.stat().st_mode) for path in (first, second)], [0o644, 0o755])

    def test_content_changed_during_chmod_is_rehashed_before_success(self):
        first = self.directory / self.contents[0][0]
        first.chmod(0o400)
        before = first.stat()
        request = {**self.request, "operation": "prepare", "file_modes": [0o644, None]}
        original_chmod = os.fchmod

        def chmod_and_corrupt(descriptor, mode):
            original_chmod(descriptor, mode)
            first.write_bytes(b"x" * before.st_size)
            os.utime(first, ns=(before.st_atime_ns, before.st_mtime_ns))

        with mock.patch.object(release.os, "fchmod", side_effect=chmod_and_corrupt):
            with self.assertRaisesRegex(ValueError, "SHA-256 does not match"):
                release.prepare(request)
        self.assertEqual(first.stat().st_size, before.st_size)
        self.assertEqual(first.stat().st_mtime_ns, before.st_mtime_ns)

    def test_unselected_file_mutation_during_preparation_invalidates_the_release(self):
        first, second = [self.directory / name for name, _ in self.contents]
        first.chmod(0o400)
        request = {**self.request, "operation": "prepare", "file_modes": [0o644, None]}
        original_chmod = os.fchmod

        def chmod_and_corrupt_unselected(descriptor, mode):
            original_chmod(descriptor, mode)
            second.write_bytes(b"changed unselected content")

        with mock.patch.object(release.os, "fchmod", side_effect=chmod_and_corrupt_unselected):
            with self.assertRaisesRegex(ValueError, "incomplete after permission preparation"):
                release.prepare(request)

    def test_retained_file_descriptor_does_not_chmod_a_replaced_parent_tree(self):
        branch = self.directory / "branch"
        branch.mkdir()
        (branch / "payload").write_bytes(b"payload")
        (branch / "payload").chmod(0o400)
        replacement = self.root / "replacement"
        replacement.mkdir()
        (replacement / "payload").write_bytes(b"payload")
        (replacement / "payload").chmod(0o400)
        original = self.root / "original"
        request = {**self.request_for([("branch/payload", b"payload")]),
                   "operation": "prepare", "file_modes": [0o644]}
        original_chmod = os.fchmod

        def swap_then_chmod(descriptor, mode):
            branch.rename(original)
            replacement.rename(branch)
            original_chmod(descriptor, mode)

        with mock.patch.object(release.os, "fchmod", side_effect=swap_then_chmod):
            with self.assertRaisesRegex(ValueError, "incomplete after permission preparation"):
                release.prepare(request)
        self.assertEqual(stat.S_IMODE((original / "payload").stat().st_mode), 0o644)
        self.assertEqual(stat.S_IMODE((branch / "payload").stat().st_mode), 0o400)

    def test_prepare_sync_failure_is_not_success_and_retry_syncs_the_already_correct_mode(self):
        first = self.directory / self.contents[0][0]
        first.chmod(0o400)
        request = {**self.request, "operation": "prepare", "file_modes": [0o644, None]}
        with mock.patch.object(release.os, "fsync", side_effect=OSError("injected mode sync failure")):
            with self.assertRaisesRegex(OSError, "mode sync failure"):
                release.prepare(request)
        self.assertEqual(stat.S_IMODE(first.stat().st_mode), 0o644)
        with mock.patch.object(release.os, "fsync", wraps=os.fsync) as sync:
            recovered = release.prepare(request)
        self.assertEqual((recovered["status"], recovered["modes_changed"]), ("verified", 0))
        self.assertEqual(sync.call_count, 1)

    def test_verify_and_activate_only_report_mode_mismatch_without_fixing_it(self):
        first = self.directory / self.contents[0][0]
        first.chmod(0o400)
        request = {**self.request, "file_modes": [0o755, None]}
        with mock.patch.object(release.os, "fchmod", side_effect=AssertionError("read-only mode changed")):
            report = release.verify(request)
            with self.assertRaisesRegex(ValueError, "file mode 0400 does not match requested 0755"):
                release.activate(self.activation_request(file_modes=request["file_modes"]))
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual([row["status"] for row in report["results"]], ["failed", "verified"])
        self.assertEqual(stat.S_IMODE(first.stat().st_mode), 0o400)
        self.assertFalse(os.path.lexists(self.root / "current"))

    def test_mode_drift_after_activation_hashing_prevents_the_pointer_switch(self):
        first, second = [self.directory / name for name, _ in self.contents]
        first.chmod(0o755)
        second.chmod(0o644)
        request = self.activation_request(file_modes=[0o755, 0o644])
        original_symlink = os.symlink

        def create_then_drift(*args, **kwargs):
            original_symlink(*args, **kwargs)
            first.chmod(0o600)

        with mock.patch.object(release.os, "symlink", side_effect=create_then_drift):
            with self.assertRaisesRegex(ValueError, "release changed before activation"):
                release.activate(request)
        self.assertFalse(os.path.lexists(self.root / "current"))
        self.assertEqual(list(self.root.glob(".atp-activate-*.tmp")), [])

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

    def test_nested_directory_replacement_is_detected_even_with_the_same_leaf_inode(self):
        branch = self.directory / "branch"
        branch.mkdir()
        first = branch / "payload"
        first.write_bytes(b"identical inode")
        replacement = self.root / "replacement"
        replacement.mkdir()
        os.link(first, replacement / "payload")
        before = release.identity(first.stat())
        second = self.directory / self.contents[1][0]
        second_inode = second.stat().st_ino
        original_read = os.read
        changed = False

        def read_and_swap(descriptor, size):
            nonlocal changed
            block = original_read(descriptor, size)
            if not changed and os.fstat(descriptor).st_ino == second_inode:
                changed = True
                branch.rename(self.root / "original-branch")
                replacement.rename(branch)
            return block

        request = self.request_for([("branch/payload", b"identical inode"), self.contents[1]])
        with mock.patch.object(release.os, "read", side_effect=read_and_swap):
            report = release.verify(request)
        self.assertTrue(changed)
        self.assertEqual(release.identity(first.stat()), before, "the leaf alone cannot reveal this swap")
        self.assertEqual([row["status"] for row in report["results"]], ["failed", "verified"])
        self.assertIn("subdirectory changed", report["results"][0]["error"])

    def test_intermediate_symlink_inserted_during_hashing_never_verifies(self):
        branch = self.directory / "branch"
        branch.mkdir()
        leaf = branch / "payload"
        leaf.write_bytes(b"payload")
        original_read = os.read
        changed = False

        def read_and_redirect(descriptor, size):
            nonlocal changed
            block = original_read(descriptor, size)
            if not changed:
                changed = True
                original = self.root / "original-branch"
                branch.rename(original)
                branch.symlink_to(original, target_is_directory=True)
            return block

        with mock.patch.object(release.os, "read", side_effect=read_and_redirect):
            report = release.verify(self.request_for([("branch/payload", b"payload")]))
        self.assertTrue(changed)
        self.assertEqual(report["status"], "incomplete")
        self.assertEqual(report["results"][0]["status"], "failed")

    def test_nested_activation_verifies_all_files_before_switching(self):
        contents = [("bin/application", b"application"), ("data/application", b"data"), ("data/empty", b"")]
        for name, content in contents:
            path = self.directory / name
            path.parent.mkdir(parents=True, exist_ok=True)
            path.write_bytes(content)
        previous = "releases/previous"
        pointer = self.root / "current"
        pointer.symlink_to(previous)
        request = {**self.activation_request(), **self.request_for(contents), "operation": "activate",
                   "expected_current": previous, "expected_bytes": sum(len(data) for _, data in contents)}
        process = self.invoke(request)
        self.assertEqual(process.returncode, 0, process.stderr.decode())
        report = json.loads(process.stdout)
        self.assertEqual(report["status"], "activated")
        self.assertEqual((report["files"], report["bytes"]), (3, request["expected_bytes"]))
        self.assertEqual(os.readlink(pointer), str(self.directory))
        self.assertEqual(release.activate(request)["status"], "already_active")
        (self.directory / "data/application").write_bytes(b"damage")
        with self.assertRaisesRegex(ValueError, "release is incomplete"):
            release.activate(request)
        self.assertEqual(os.readlink(pointer), str(self.directory))

    def test_nested_parent_swap_after_hashing_cannot_activate(self):
        branch = self.directory / "branch"
        branch.mkdir()
        leaf = branch / "payload"
        leaf.write_bytes(b"same inode")
        replacement = self.root / "replacement"
        replacement.mkdir()
        os.link(leaf, replacement / "payload")
        before = release.identity(leaf.stat())
        pointer = self.root / "current"
        pointer.symlink_to("previous")
        request = {**self.activation_request(), **self.request_for([("branch/payload", b"same inode")]),
                   "operation": "activate", "expected_current": "previous", "expected_bytes": 10}
        original_symlink = os.symlink

        def publish_then_swap(*args, **kwargs):
            original_symlink(*args, **kwargs)
            branch.rename(self.root / "original-branch")
            replacement.rename(branch)

        with mock.patch.object(release.os, "symlink", side_effect=publish_then_swap):
            with self.assertRaisesRegex(ValueError, "release changed before activation"):
                release.activate(request)
        self.assertEqual(release.identity(leaf.stat()), before)
        self.assertEqual(os.readlink(pointer), "previous")
        self.assertEqual(list(self.root.glob(".atp-activate-*.tmp")), [])

    def test_activation_creates_a_canonical_pointer_and_reconciles_a_lost_receipt(self):
        alias = self.root / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        request = self.activation_request(directory=str(alias / self.directory.name),
                                          link=str(alias / "current"))
        first = self.invoke(request)
        self.assertEqual(first.returncode, 0, first.stderr.decode())
        report = json.loads(first.stdout)
        self.assertEqual(report["event"], "atp_fleet_activation")
        self.assertEqual(report["status"], "activated")
        self.assertEqual(report["target"], str(self.directory))
        self.assertEqual(report["directory"], request["directory"])
        self.assertIsNone(report["previous_target"])
        self.assertTrue(report["published"] and report["durable"])
        self.assertEqual(os.readlink(self.root / "current"), str(self.directory))
        lock = next(self.root.glob(".atp-activate-*.lock"))
        first_inode = lock.stat().st_ino
        again = self.invoke(request)
        self.assertEqual(again.returncode, 0, again.stderr.decode())
        self.assertEqual(json.loads(again.stdout)["status"], "already_active")
        self.assertEqual(lock.stat().st_ino, first_inode, "locking must reuse one persistent inode")
        self.assertEqual(list(self.root.glob(".atp-activate-*.tmp")), [])
        (self.directory / self.contents[0][0]).write_bytes(b"changed after publication")
        damaged = self.invoke(request)
        self.assertNotEqual(damaged.returncode, 0)
        self.assertEqual(damaged.stdout, b"")
        self.assertEqual(os.readlink(self.root / "current"), str(self.directory))

    def test_activation_switches_only_the_explicit_expected_symlink(self):
        pointer = self.root / "current"
        old = str(self.root / "previous-version")
        pointer.symlink_to(old)
        refused = self.invoke(self.activation_request(expected_current=str(self.root / "stale-version")))
        self.assertNotEqual(refused.returncode, 0)
        self.assertEqual(os.readlink(pointer), old)
        accepted = self.invoke(self.activation_request(expected_current=old))
        self.assertEqual(accepted.returncode, 0, accepted.stderr.decode())
        self.assertEqual(json.loads(accepted.stdout)["previous_target"], old)
        self.assertEqual(os.readlink(pointer), str(self.directory))

    def test_activation_accepts_the_literal_relative_previous_target(self):
        pointer = self.root / "current"
        pointer.symlink_to("releases/old build")
        result = self.invoke(self.activation_request(expected_current="releases/old build"))
        self.assertEqual(result.returncode, 0, result.stderr.decode())
        self.assertEqual(json.loads(result.stdout)["previous_target"], "releases/old build")
        self.assertEqual(os.readlink(pointer), str(self.directory))

    def test_activation_requires_the_verified_target_and_byte_count_even_when_already_active(self):
        pointer = self.root / "current"
        wrong = ({"expected_target": str(self.root / "another-release")},
                 {"expected_bytes": 0})
        for change in wrong:
            with self.subTest(change=change):
                result = self.invoke(self.activation_request(**change))
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, b"")
                self.assertFalse(os.path.lexists(pointer))
        accepted = self.invoke(self.activation_request())
        self.assertEqual(accepted.returncode, 0, accepted.stderr.decode())
        for change in wrong:
            with self.subTest(already_active=change):
                result = self.invoke(self.activation_request(**change))
                self.assertNotEqual(result.returncode, 0)
                self.assertEqual(result.stdout, b"")
                self.assertEqual(os.readlink(pointer), str(self.directory))
        for change in ({"expected_bytes": True}, {"expected_bytes": -1},
                       {"expected_bytes": 9007199254740992}, {"expected_target": "relative"}):
            self.assertNotEqual(self.invoke(self.activation_request(**change)).returncode, 0)

    def test_parent_alias_reroute_after_verification_cannot_change_the_activation_target(self):
        alternate = self.root / "alternate"
        alternate.mkdir()
        copy = alternate / self.directory.name
        copy.mkdir()
        for name, content in self.contents:
            (copy / name).write_bytes(content)
        alias = self.root / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        directory = str(alias / self.directory.name)
        verified = release.verify({**self.request, "directory": directory})
        self.assertEqual(verified["canonical_directory"], str(self.directory))
        replacement = self.root / "redirected-alias"
        replacement.symlink_to(alternate, target_is_directory=True)
        os.replace(replacement, alias)
        request = self.activation_request(directory=directory,
                                          expected_target=verified["canonical_directory"],
                                          expected_bytes=verified["bytes"])
        result = self.invoke(request)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn(b"expected_target", result.stderr)
        self.assertFalse(os.path.lexists(self.root / "current"))

    def test_activation_refuses_incomplete_content_and_nonlink_active_paths(self):
        first = self.directory / self.contents[0][0]
        first.write_bytes(b"local conflict")
        process = self.invoke(self.activation_request())
        self.assertNotEqual(process.returncode, 0)
        self.assertFalse(os.path.lexists(self.root / "current"))
        first.write_bytes(self.contents[0][1])
        for leaf, directory in (("ordinary-file", False), ("ordinary-directory", True)):
            with self.subTest(leaf=leaf):
                path = self.root / leaf
                if directory:
                    path.mkdir()
                else:
                    path.write_bytes(b"do not overwrite")
                process = self.invoke(self.activation_request(link=str(path)))
                self.assertNotEqual(process.returncode, 0)
                self.assertFalse(path.is_symlink())
                if not directory:
                    self.assertEqual(path.read_bytes(), b"do not overwrite")
        self.assertEqual(list(self.root.glob(".atp-activate-*.tmp")), [])

    def test_activation_rejects_destination_link_overlap_through_aliases(self):
        alias = self.root / "alias"
        alias.symlink_to(self.directory, target_is_directory=True)
        for change in ({"link": str(self.directory)},
                       {"link": str(self.directory / "current")},
                       {"link": str(alias / "current")},
                       {"directory": "/"},
                       {"link": str(self.root), "directory": str(self.root / "child")}):
            with self.subTest(change=change):
                process = self.invoke(self.activation_request(**change))
                self.assertNotEqual(process.returncode, 0)
                self.assertEqual(process.stdout, b"")
        self.assertFalse(os.path.lexists(self.directory / "current"))

    def test_activation_preserves_an_external_pointer_change_during_hashing(self):
        pointer = self.root / "current"
        old, external = str(self.root / "old"), str(self.root / "external")
        pointer.symlink_to(old)
        original_read = os.read
        changed = False

        def read_and_change(descriptor, size):
            nonlocal changed
            block = original_read(descriptor, size)
            if not changed:
                changed = True
                replacement = self.root / "external-pointer"
                replacement.symlink_to(external)
                os.replace(replacement, pointer)
            return block

        with mock.patch.object(release.os, "read", side_effect=read_and_change):
            with self.assertRaisesRegex(ValueError, "active symlink changed"):
                release.activate(self.activation_request(expected_current=old))
        self.assertEqual(os.readlink(pointer), external)
        self.assertEqual(list(self.root.glob(".atp-activate-*.tmp")), [])

    def test_activation_reports_published_uncertainty_if_directory_sync_fails(self):
        request = self.activation_request()
        with mock.patch.object(release.os, "fsync", side_effect=OSError("injected storage failure")):
            report = release.activate(request)
        self.assertEqual(report["status"], "uncertain")
        self.assertTrue(report["published"])
        self.assertFalse(report["durable"])
        self.assertEqual(os.readlink(self.root / "current"), str(self.directory))
        self.assertEqual(list(self.root.glob(".atp-activate-*.tmp")), [])
        recovered = release.activate(request)
        self.assertEqual(recovered["status"], "already_active")
        self.assertTrue(recovered["durable"])

    def test_two_processes_serialize_competing_expected_current_updates(self):
        second = self.root / "another release"
        second.mkdir()
        for name, content in self.contents:
            (second / name).write_bytes(content)
        alias = self.root / "alias"
        alias.symlink_to(self.root, target_is_directory=True)
        requests = [self.activation_request(), self.activation_request(directory=str(second), link=str(alias / "current"))]
        outputs = [None, None]

        def run(index):
            outputs[index] = self.invoke(requests[index])

        workers = [threading.Thread(target=run, args=(index,)) for index in range(2)]
        for worker in workers:
            worker.start()
        for worker in workers:
            worker.join(15)
            self.assertFalse(worker.is_alive())
        self.assertEqual(sorted(process.returncode for process in outputs), [0, 1])
        winner = next(json.loads(process.stdout) for process in outputs if process.returncode == 0)
        self.assertEqual(os.readlink(self.root / "current"), winner["target"])
        self.assertEqual(len(list(self.root.glob(".atp-activate-*.lock"))), 1)
        self.assertEqual(list(self.root.glob(".atp-activate-*.tmp")), [])

    def test_temporary_name_cannot_publish_directly_at_the_active_path(self):
        token = "aa" * 16
        name = ".atp-activate-" + token + ".tmp"
        request = self.activation_request(link=str(self.root / name))
        original_symlink = os.symlink
        created = []

        def create(target, path, **options):
            created.append(path)
            self.assertNotEqual(path.upper(), name.upper(), "staging must never expose the active pointer")
            return original_symlink(target, path, **options)

        with mock.patch.object(release.secrets, "token_hex", side_effect=[token, "bb" * 16]):
            with mock.patch.object(release.os, "symlink", side_effect=create):
                report = release.activate(request)
        self.assertEqual(report["status"], "activated")
        self.assertEqual(created, [".atp-activate-" + "bb" * 16 + ".tmp"])
        self.assertEqual(os.readlink(self.root / name), str(self.directory))

    def test_exhausted_temporary_names_never_change_the_existing_pointer(self):
        token = "cc" * 16
        blocked = self.root / (".atp-activate-" + token + ".tmp")
        blocked.write_text("other operation")
        request = self.activation_request()
        with mock.patch.object(release.secrets, "token_hex", return_value=token):
            with self.assertRaisesRegex(ValueError, "private activation symlink"):
                release.activate(request)
        self.assertFalse(os.path.lexists(self.root / "current"))
        self.assertEqual(blocked.read_text(), "other operation")


if __name__ == "__main__":
    unittest.main()
