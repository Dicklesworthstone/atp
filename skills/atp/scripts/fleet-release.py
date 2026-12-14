"""Verify, prepare permissions, and activate a checksum release over SSH stdin."""

import base64
import binascii
from contextlib import contextmanager
import hashlib
import json
import os
import re
import secrets
import signal
import stat
import sys
import unicodedata


MAX_MANIFEST_BYTES = 8 * 1024 * 1024
MAX_REQUEST_BYTES = 16 * 1024 * 1024
MAX_SAFE_INTEGER = 9007199254740991
CHUNK_BYTES = 1024 * 1024


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate JSON field " + key)
        result[key] = value
    return result


def valid_directory(path):
    return (isinstance(path, str) and path.startswith("/")
            and not re.search(r"[\\\x00-\x1f\x7f]", path)
            and (path == "/" or all(part not in ("", ".", "..")
                                    for part in path[1:].split("/"))))


def portable_name_key(name):
    key = unicodedata.normalize("NFC", unicodedata.normalize("NFC", name).upper())
    stem = key.split(".", 1)[0].rstrip(" ")
    if (re.search(r'[<>:"|?*]|[ .]$', name)
            or re.fullmatch(r"CON|PRN|AUX|NUL|CLOCK\$|CONIN\$|CONOUT\$|(?:COM|LPT)[0-9¹²³]", stem)
            or key == ".ASUPERSYNC-ATP-DELTA-V1"
            or key.startswith(".ASUPERSYNC-ATP-DELTA-PACKAGE-")
            or re.match(r"\.ATP-(?:RQ-|QUIC-)?STAGING-", key)):
        raise ValueError("reserved or unsafe checksum path component")
    return key


def validate_request(request):
    fields = {"version", "operation", "directory", "checksums_base64",
              "checksums_sha256", "max_bytes", "nonce"}
    if isinstance(request, dict) and "file_modes" in request:
        fields.add("file_modes")
    if isinstance(request, dict) and request.get("operation") == "activate":
        fields.update(("link", "expected_current", "expected_target", "expected_bytes"))
    if not isinstance(request, dict) or set(request) != fields:
        raise ValueError("expected one complete release verification request")
    if (type(request["version"]) is not int or request["version"] != 1
            or request["operation"] not in ("verify", "prepare", "activate")):
        raise ValueError("unsupported release verification request")
    if not valid_directory(request["directory"]):
        raise ValueError("directory must be an absolute POSIX path without dot components")
    request["directory"].encode("utf-8", "strict")
    if request["operation"] == "activate":
        if (request["directory"] == "/" or not valid_directory(request["link"])
                or request["link"] == "/"
                or len(os.path.basename(request["link"]).encode("utf-8", "strict")) > 255):
            raise ValueError("activation requires a release directory and an absolute symlink path")
        if request["expected_current"] is not None:
            if (not isinstance(request["expected_current"], str) or not request["expected_current"]
                    or re.search(r"[\x00-\x1f\x7f]", request["expected_current"])):
                raise ValueError("expected_current must be null or a literal symlink target without controls")
            request["expected_current"].encode("utf-8", "strict")
        if overlaps(request["directory"], request["link"]):
            raise ValueError("activation link must be outside and independent of the release directory")
        if not valid_directory(request["expected_target"]):
            raise ValueError("expected_target must be the canonical absolute directory from verification")
        request["expected_target"].encode("utf-8", "strict")
        if (type(request["expected_bytes"]) is not int
                or not 0 <= request["expected_bytes"] <= MAX_SAFE_INTEGER):
            raise ValueError("expected_bytes must be a nonnegative safe integer")
    for field in ("checksums_sha256", "nonce"):
        if not isinstance(request[field], str) or not re.fullmatch(r"[0-9a-f]{64}", request[field]):
            raise ValueError(field + " requires 64 lowercase hexadecimal characters")
    if type(request["max_bytes"]) is not int or not 0 <= request["max_bytes"] <= MAX_SAFE_INTEGER:
        raise ValueError("max_bytes must be a nonnegative safe integer")
    if not isinstance(request["checksums_base64"], str):
        raise ValueError("checksums_base64 must contain the original manifest bytes")
    try:
        manifest = base64.b64decode(request["checksums_base64"], validate=True)
    except (ValueError, binascii.Error) as error:
        raise ValueError("invalid checksum manifest encoding") from error
    if len(manifest) > MAX_MANIFEST_BYTES:
        raise ValueError("checksum manifest exceeds 8 MiB")
    if hashlib.sha256(manifest).hexdigest() != request["checksums_sha256"]:
        raise ValueError("checksum manifest does not match its pinned SHA-256")
    # Match the controller's UTF-8 TextDecoder, including an optional BOM.
    text = manifest.decode("utf-8-sig", "strict")
    # Share prefix nodes instead of materializing every full directory prefix.
    # Each node holds the original component spelling and either its children
    # or None for a file. Portable aliases must agree at every directory level.
    paths, entries = {}, []
    for number, line in enumerate(re.split(r"\r?\n", text), 1):
        if not line:
            continue
        match = re.fullmatch(r"([a-fA-F0-9]{64}) [ *]([^\\\x00-\x1f\x7f]+)", line)
        if not match:
            raise ValueError("invalid checksum row at line " + str(number))
        digest, name = match.groups()
        if name.startswith("./"):
            name = name[2:]
        if len(name.encode("utf-8")) > 4095:
            raise ValueError("checksum relative path exceeds 4095 bytes at line " + str(number))
        components = name.split("/")
        children = paths
        for index, component in enumerate(components):
            if component in ("", ".", "..") or len(component.encode("utf-8")) > 255:
                raise ValueError("unsafe checksum path component at line " + str(number))
            key = portable_name_key(component)
            leaf = index == len(components) - 1
            node = children.get(key)
            if node is None:
                node = (component, None if leaf else {})
                children[key] = node
            else:
                if node[0] != component:
                    raise ValueError("duplicate checksum portable path at line " + str(number))
                if leaf and node[1] is None:
                    raise ValueError("duplicate checksum destination at line " + str(number))
                if leaf or node[1] is None:
                    raise ValueError("checksum file/directory conflict at line " + str(number))
            children = node[1]
        entries.append({"name": name, "sha256": digest.lower()})
    if not entries:
        raise ValueError("checksum manifest contains no files")
    if "file_modes" in request:
        modes = request["file_modes"]
        if (not isinstance(modes, list) or len(modes) != len(entries)
                or not any(mode is not None for mode in modes)):
            raise ValueError("file_modes must select at least one mode in checksum manifest order")
        for mode in modes:
            if mode is not None and (type(mode) is not int or not 0 <= mode <= 0o777
                                     or not mode & 0o400 or mode & 0o002):
                raise ValueError("file_modes require owner-readable permission bits without special or world-write bits")
    elif request["operation"] == "prepare":
        raise ValueError("permission preparation requires file_modes")
    return entries


def policy_evidence(request):
    if "file_modes" not in request:
        return {}
    encoded = json.dumps(request["file_modes"], separators=(",", ":")).encode("ascii")
    return {"operation": request["operation"], "file_modes_sha256": hashlib.sha256(encoded).hexdigest()}


def identity(info):
    # Reading updates atime on some filesystems. Content, inode, permissions,
    # size, and change times must remain stable throughout verification.
    return (info.st_dev, info.st_ino, info.st_mode, info.st_size,
            info.st_mtime_ns, info.st_ctime_ns)


def detail(error):
    return str(error).encode("utf-8", "replace")[:512].decode("utf-8", "replace")


def directory_flags():
    if os.name != "posix" or not hasattr(os, "O_NOFOLLOW") or not hasattr(os, "O_DIRECTORY"):
        raise ValueError("release verification requires POSIX no-follow directory access")
    return os.O_RDONLY | os.O_NOFOLLOW | os.O_DIRECTORY | getattr(os, "O_CLOEXEC", 0)


def overlaps(left, right):
    return left == right or left.startswith(right.rstrip("/") + "/") or right.startswith(left.rstrip("/") + "/")


def check_directory(path, descriptor, follow_symlinks=False):
    original = os.fstat(descriptor)
    current = os.stat(path, follow_symlinks=follow_symlinks)
    if not stat.S_ISDIR(current.st_mode) or (current.st_dev, current.st_ino) != (original.st_dev, original.st_ino):
        raise ValueError("release or activation directory changed while verifying")


@contextmanager
def entry_parent(directory_fd, name, directories, remember):
    # A no-follow open of "a/b" protects only b. Open each directory component
    # relative to its predecessor, retaining the release root and at most two
    # additional handles even for deep trees. Shared observation nodes record
    # inode identity without keeping a descriptor per directory or per file.
    parent_fd = directory_fd
    try:
        for component in name.split("/")[:-1]:
            child_fd = os.open(component, directory_flags(), dir_fd=parent_fd)
            if parent_fd != directory_fd:
                os.close(parent_fd)
            parent_fd = child_fd
            info = os.fstat(parent_fd)
            observed = directories.get(component)
            current = (info.st_dev, info.st_ino)
            if observed is None and remember:
                observed = (current, {})
                directories[component] = observed
            if observed is None or observed[0] != current:
                raise ValueError("release subdirectory changed while verifying")
            directories = observed[1]
        yield parent_fd
    finally:
        if parent_fd != directory_fd:
            os.close(parent_fd)


@contextmanager
def entry_file(directory_fd, entry, directories, remember):
    descriptor = None
    try:
        with entry_parent(directory_fd, entry["name"], directories, remember=remember) as parent_fd:
            descriptor = os.open(entry["name"].rsplit("/", 1)[-1],
                                 os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
                                 | getattr(os, "O_CLOEXEC", 0), dir_fd=parent_fd)
        yield descriptor
    finally:
        if descriptor is not None:
            os.close(descriptor)


def verify_open_file(descriptor, entry, max_bytes, expected_mode=None, report_mode=False):
    before = os.fstat(descriptor)
    if not stat.S_ISREG(before.st_mode):
        raise ValueError("checksum destination is not a regular file")
    if before.st_size > max_bytes:
        raise ValueError("file exceeds max_bytes " + str(max_bytes))
    digest, size = hashlib.sha256(), 0
    while True:
        block = os.read(descriptor, min(CHUNK_BYTES, max_bytes - size + 1))
        if not block:
            break
        size += len(block)
        if size > max_bytes:
            raise ValueError("file grew beyond max_bytes while verifying")
        digest.update(block)
    if size != before.st_size or identity(before) != identity(os.fstat(descriptor)):
        raise ValueError("file changed while verifying")
    if digest.hexdigest() != entry["sha256"]:
        raise ValueError("file SHA-256 does not match the pinned artifact")
    mode = stat.S_IMODE(before.st_mode)
    if expected_mode is not None and mode != expected_mode:
        raise ValueError("file mode " + format(mode, "04o")
                         + " does not match requested " + format(expected_mode, "04o"))
    return ({**entry, "status": "verified", "bytes": size,
             **({"mode": mode} if report_mode else {})}, identity(before))


def verify_entry(directory_fd, entry, max_bytes, directories, expected_mode=None, report_mode=False):
    try:
        with entry_file(directory_fd, entry, directories, remember=True) as descriptor:
            return verify_open_file(descriptor, entry, max_bytes, expected_mode, report_mode)
    except FileNotFoundError:
        return {**entry, "status": "missing"}, None
    except (OSError, ValueError) as error:
        return {**entry, "status": "failed", "error": detail(error)}, None


def check_observations(directory_fd, entries, observations, results):
    # A later file may take minutes to hash. Recheck earlier observations
    # before claiming that a complete release is still available. Rewalk the
    # entire no-follow chain so even a new parent holding the same leaf inode
    # cannot substitute for the directories observed while hashing.
    files, directories = observations
    for index, observed in enumerate(files):
        if observed is None:
            continue
        try:
            name = entries[index]["name"]
            with entry_parent(directory_fd, name, directories, remember=False) as parent_fd:
                current = os.stat(name.rsplit("/", 1)[-1], dir_fd=parent_fd, follow_symlinks=False)
            if identity(current) != observed:
                raise ValueError("file changed before release verification finished")
        except (OSError, ValueError) as error:
            results[index] = {**entries[index], "status": "failed", "error": detail(error)}


def verify_directory(request, entries, directory_fd, enforce_modes=True):
    results, files, directories = [], [], {}
    modes = request.get("file_modes")
    for index, entry in enumerate(entries):
        expected_mode = modes[index] if modes is not None and enforce_modes else None
        result, observed = verify_entry(directory_fd, entry, request["max_bytes"], directories,
                                        expected_mode, modes is not None)
        results.append(result)
        files.append(observed)
    observations = (files, directories)
    check_observations(directory_fd, entries, observations, results)
    check_directory(request["directory"], directory_fd)
    return results, observations


def verify_release(request, entries):
    directory_fd = None
    try:
        try:
            directory_fd = os.open(request["directory"], directory_flags())
        except FileNotFoundError:
            return ([{**entry, "status": "missing"} for entry in entries],
                    os.path.realpath(request["directory"]))
        canonical = os.path.realpath(request["directory"])
        check_directory(canonical, directory_fd)
        results, _observations = verify_directory(request, entries, directory_fd)
        check_directory(canonical, directory_fd)
        return results, canonical
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def verification_report(request, entries, results, canonical):
    verified = [row for row in results if row["status"] == "verified"]
    size = sum(row["bytes"] for row in verified)
    if size > MAX_SAFE_INTEGER:
        raise ValueError("verified release byte total exceeds an exact JSON integer")
    return {"event": "atp_fleet_release_verified", "version": 1,
            "status": "verified" if len(verified) == len(entries) else "incomplete",
            "directory": request["directory"], "canonical_directory": canonical,
            "checksums_sha256": request["checksums_sha256"],
            "files": len(entries), "verified_files": len(verified),
            "missing": sum(row["status"] == "missing" for row in results),
            "failed": sum(row["status"] == "failed" for row in results),
            "bytes": size, "nonce": request["nonce"], "results": results, **policy_evidence(request)}


def verify(request):
    entries = validate_request(request)
    if request["operation"] != "verify":
        raise ValueError("verification requires an explicit verify operation")
    results, canonical = verify_release(request, entries)
    return verification_report(request, entries, results, canonical)


def require_complete(results, stage):
    for row in results:
        if row["status"] != "verified":
            raise ValueError("release is incomplete " + stage + " at " + row["name"]
                             + ": " + row.get("error", row["status"]))


def check_mode_candidate(descriptor, observed, mode):
    current = os.fstat(descriptor)
    if identity(current) != observed:
        raise ValueError("file changed before permission preparation")
    if stat.S_IMODE(current.st_mode) != mode and current.st_nlink != 1:
        raise ValueError("permission changes require a file without hardlink aliases")
    return current


def prepare(request):
    entries = validate_request(request)
    if request["operation"] != "prepare":
        raise ValueError("permission preparation requires an explicit prepare operation")
    directory_fd = None
    try:
        directory_fd = os.open(request["directory"], directory_flags())
        canonical = os.path.realpath(request["directory"])
        check_directory(canonical, directory_fd)
        results, observations = verify_directory(request, entries, directory_fd, enforce_modes=False)
        require_complete(results, "before permission preparation")
        files, directories = observations
        modes = request["file_modes"]

        # Check every needed change before the first chmod. A hardlink late in
        # the manifest must not leave earlier files partially prepared. Keep
        # descriptors bounded by reopening and comparing the recorded inode.
        for index, mode in enumerate(modes):
            if mode is not None and mode != results[index]["mode"]:
                with entry_file(directory_fd, entries[index], directories, remember=False) as descriptor:
                    check_mode_candidate(descriptor, files[index], mode)
        check_observations(directory_fd, entries, observations, results)
        require_complete(results, "before permission preparation")
        check_directory(request["directory"], directory_fd)
        check_directory(canonical, directory_fd)

        changed = 0
        for index, mode in enumerate(modes):
            if mode is None:
                continue
            with entry_file(directory_fd, entries[index], directories, remember=False) as descriptor:
                current = check_mode_candidate(descriptor, files[index], mode)
                if stat.S_IMODE(current.st_mode) != mode:
                    os.fchmod(descriptor, mode)
                    # chmod changes ctime. Hash the same retained inode again
                    # before replacing its observation; refreshing metadata
                    # alone could conceal a concurrent content modification.
                    result, observed = verify_open_file(descriptor, entries[index], request["max_bytes"],
                                                        mode, report_mode=True)
                    if os.fstat(descriptor).st_nlink != 1:
                        raise ValueError("file gained a hardlink alias during permission preparation")
                    results[index], files[index] = result, observed
                    changed += 1
                # Sync even already-correct selected files. A previous attempt
                # may have changed the mode and lost its receipt before fsync.
                os.fsync(descriptor)

        check_observations(directory_fd, entries, observations, results)
        require_complete(results, "after permission preparation")
        check_directory(request["directory"], directory_fd)
        check_directory(canonical, directory_fd)
        return {**verification_report(request, entries, results, canonical), "modes_changed": changed}
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def current_target(parent_fd, name):
    try:
        before = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    except FileNotFoundError:
        return None
    if not stat.S_ISLNK(before.st_mode):
        raise ValueError("activation path is not a symlink or absent")
    target = os.readlink(name, dir_fd=parent_fd)
    after = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    if identity(before) != identity(after):
        raise ValueError("active symlink changed during inspection")
    return target


def check_lock(parent_fd, name, descriptor):
    original = os.fstat(descriptor)
    current = os.stat(name, dir_fd=parent_fd, follow_symlinks=False)
    if (not stat.S_ISREG(current.st_mode) or current.st_nlink != 1
            or (current.st_dev, current.st_ino) != (original.st_dev, original.st_ino)):
        raise ValueError("activation lock changed while held")


def activate(request):
    import fcntl

    entries = validate_request(request)
    if request["operation"] != "activate":
        raise ValueError("activation requires an explicit activate operation")
    directory_fd = parent_fd = lock_fd = None
    temporary = temporary_identity = None
    published = False
    try:
        raw_parent, name = os.path.split(request["link"])
        parent = os.path.realpath(raw_parent)
        parent_fd = os.open(parent, directory_flags())
        # Keep the lock inode after releasing flock. Unlinking it would let
        # waiting and new controllers lock different files at the same path.
        lock_key = unicodedata.normalize("NFC", unicodedata.normalize("NFC", name).upper())
        lock_name = ".atp-activate-" + hashlib.sha256(lock_key.encode("utf-8")).hexdigest()[:32] + ".lock"
        lock_fd = os.open(lock_name, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW | os.O_NONBLOCK
                          | getattr(os, "O_CLOEXEC", 0), 0o600, dir_fd=parent_fd)
        lock_info = os.fstat(lock_fd)
        if not stat.S_ISREG(lock_info.st_mode) or lock_info.st_nlink != 1:
            raise ValueError("activation lock must be a regular private file")
        fcntl.flock(lock_fd, fcntl.LOCK_EX)
        check_lock(parent_fd, lock_name, lock_fd)
        check_directory(raw_parent, parent_fd, follow_symlinks=True)

        directory_fd = os.open(request["directory"], directory_flags())
        target = os.path.realpath(request["directory"])
        check_directory(target, directory_fd)
        if target != request["expected_target"]:
            raise ValueError("canonical release target differs from expected_target")
        if overlaps(target, os.path.join(parent, name)):
            raise ValueError("activation link must be outside and independent of the canonical release directory")
        previous = current_target(parent_fd, name)
        if previous != target and previous != request["expected_current"]:
            raise ValueError("active symlink does not match expected_current")

        results, observations = verify_directory(request, entries, directory_fd)
        verified = verification_report(request, entries, results, target)
        if verified["status"] != "verified":
            failed = next(row for row in results if row["status"] != "verified")
            raise ValueError("release is incomplete at " + failed["name"] + ": "
                             + failed.get("error", failed["status"]))
        if verified["bytes"] != request["expected_bytes"]:
            raise ValueError("verified release byte total differs from expected_bytes")
        report = {"event": "atp_fleet_activation", "version": 1,
                  "status": "already_active" if previous == target else "activated",
                  "directory": request["directory"], "link": request["link"],
                  "previous_target": previous, "target": target,
                  "checksums_sha256": request["checksums_sha256"], "files": len(entries),
                  "bytes": verified["bytes"], "nonce": request["nonce"], "published": True, "durable": True,
                  **policy_evidence(request)}
        if previous != target:
            for _attempt in range(16):
                candidate = ".atp-activate-" + secrets.token_hex(16) + ".tmp"
                candidate_key = unicodedata.normalize("NFC", candidate.upper())
                if candidate_key in (lock_key, lock_name.upper()):
                    continue
                try:
                    os.symlink(target, candidate, dir_fd=parent_fd)
                except FileExistsError:
                    continue
                temporary = candidate
                temp_info = os.stat(temporary, dir_fd=parent_fd, follow_symlinks=False)
                temporary_identity = (temp_info.st_dev, temp_info.st_ino)
                break
            else:
                raise ValueError("could not reserve a private activation symlink")

        # These checks share the lock with other activations. Release data and
        # parent directories still require exclusive control from other writers.
        check_observations(directory_fd, entries, observations, results)
        if any(row["status"] != "verified" for row in results):
            raise ValueError("release changed before activation")
        check_directory(request["directory"], directory_fd)
        check_directory(target, directory_fd)
        check_directory(raw_parent, parent_fd, follow_symlinks=True)
        check_directory(parent, parent_fd)
        check_lock(parent_fd, lock_name, lock_fd)
        if current_target(parent_fd, name) != previous:
            raise ValueError("active symlink changed before activation")
        if temporary is not None:
            os.replace(temporary, name, src_dir_fd=parent_fd, dst_dir_fd=parent_fd)
            temporary = None
        published = True
        try:
            # This records durability of the pointer's directory entry. The
            # verified artifact bytes retain their existing transfer semantics.
            os.fsync(parent_fd)
        except OSError as error:
            return {**report, "status": "uncertain", "durable": False,
                    "error": "active pointer is visible but its directory could not be synced: " + detail(error)}
        return report
    finally:
        try:
            if temporary is not None and temporary_identity is not None and not published:
                try:
                    current = os.stat(temporary, dir_fd=parent_fd, follow_symlinks=False)
                except FileNotFoundError:
                    pass
                else:
                    if stat.S_ISLNK(current.st_mode) and (current.st_dev, current.st_ino) == temporary_identity:
                        os.unlink(temporary, dir_fd=parent_fd)
        finally:
            for descriptor in (directory_fd, lock_fd, parent_fd):
                if descriptor is not None:
                    os.close(descriptor)


def interrupted(signum, _frame):
    raise SystemExit(128 + signum)


def main():
    os.umask(0o077)
    for name in ("SIGHUP", "SIGTERM", "SIGINT"):
        if hasattr(signal, name):
            signal.signal(getattr(signal, name), interrupted)
    payload = sys.stdin.buffer.read(MAX_REQUEST_BYTES + 1)
    if len(payload) > MAX_REQUEST_BYTES:
        raise ValueError("release request exceeds 16 MiB")
    request = json.loads(payload.decode("utf-8", "strict"), object_pairs_hook=unique_object)
    operation = request.get("operation") if isinstance(request, dict) else None
    action = {"activate": activate, "prepare": prepare}.get(operation, verify)
    report = action(request)
    print(json.dumps(report, ensure_ascii=False, separators=(",", ":")), flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError) as error:
        sys.exit("FAIL: fleet release verification: " + detail(error))
