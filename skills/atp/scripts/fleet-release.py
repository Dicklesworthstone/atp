"""Verify a checksum release on an SSH peer using a bounded request on stdin."""

import base64
import binascii
import hashlib
import json
import os
import re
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
        raise ValueError("reserved or unsafe checksum basename")
    return key


def validate_request(request):
    fields = {"version", "operation", "directory", "checksums_base64",
              "checksums_sha256", "max_bytes", "nonce"}
    if not isinstance(request, dict) or set(request) != fields:
        raise ValueError("expected one complete release verification request")
    if type(request["version"]) is not int or request["version"] != 1 or request["operation"] != "verify":
        raise ValueError("unsupported release verification request")
    if not valid_directory(request["directory"]):
        raise ValueError("directory must be an absolute POSIX path without dot components")
    request["directory"].encode("utf-8", "strict")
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
    names, entries = set(), []
    for number, line in enumerate(re.split(r"\r?\n", text), 1):
        if not line:
            continue
        match = re.fullmatch(r"([a-fA-F0-9]{64}) [ *]([^/\\\x00-\x1f\x7f]+)", line)
        if not match:
            raise ValueError("invalid checksum row at line " + str(number))
        digest, name = match.groups()
        if name in (".", "..") or len(name.encode("utf-8")) > 255:
            raise ValueError("unsafe checksum basename at line " + str(number))
        key = portable_name_key(name)
        if key in names:
            raise ValueError("duplicate checksum destination at line " + str(number))
        names.add(key)
        entries.append({"name": name, "sha256": digest.lower()})
    if not entries:
        raise ValueError("checksum manifest contains no files")
    return entries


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


def verify_entry(directory_fd, entry, max_bytes):
    descriptor = None
    try:
        descriptor = os.open(entry["name"], os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK
                             | getattr(os, "O_CLOEXEC", 0), dir_fd=directory_fd)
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
        return {**entry, "status": "verified", "bytes": size}, identity(before)
    except FileNotFoundError:
        return {**entry, "status": "missing"}, None
    except (OSError, ValueError) as error:
        return {**entry, "status": "failed", "error": detail(error)}, None
    finally:
        if descriptor is not None:
            os.close(descriptor)


def verify_release(request, entries):
    directory_fd = None
    try:
        try:
            directory_fd = os.open(request["directory"], directory_flags())
        except FileNotFoundError:
            return [{**entry, "status": "missing"} for entry in entries]
        original = os.fstat(directory_fd)
        results, observations = [], []
        for entry in entries:
            result, observed = verify_entry(directory_fd, entry, request["max_bytes"])
            results.append(result)
            observations.append(observed)
        # A later file may take minutes to hash. Recheck earlier observations
        # before claiming that a complete release is still available.
        for index, observed in enumerate(observations):
            if observed is None:
                continue
            try:
                current = os.stat(entries[index]["name"], dir_fd=directory_fd, follow_symlinks=False)
                if identity(current) != observed:
                    raise ValueError("file changed before release verification finished")
            except (OSError, ValueError) as error:
                results[index] = {**entries[index], "status": "failed", "error": detail(error)}
        current = os.stat(request["directory"], follow_symlinks=False)
        if not stat.S_ISDIR(current.st_mode) or (current.st_dev, current.st_ino) != (original.st_dev, original.st_ino):
            raise ValueError("release directory changed while verifying")
        return results
    finally:
        if directory_fd is not None:
            os.close(directory_fd)


def verify(request):
    entries = validate_request(request)
    results = verify_release(request, entries)
    verified = [row for row in results if row["status"] == "verified"]
    size = sum(row["bytes"] for row in verified)
    if size > MAX_SAFE_INTEGER:
        raise ValueError("verified release byte total exceeds an exact JSON integer")
    return {"event": "atp_fleet_release_verified", "version": 1,
            "status": "verified" if len(verified) == len(entries) else "incomplete",
            "directory": request["directory"], "checksums_sha256": request["checksums_sha256"],
            "files": len(entries), "verified_files": len(verified),
            "missing": sum(row["status"] == "missing" for row in results),
            "failed": sum(row["status"] == "failed" for row in results),
            "bytes": size, "nonce": request["nonce"], "results": results}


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
    report = verify(request)
    print(json.dumps(report, ensure_ascii=False, separators=(",", ":")), flush=True)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError) as error:
        sys.exit("FAIL: fleet release verification: " + detail(error))
