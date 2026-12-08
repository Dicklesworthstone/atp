#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
INSTALLER="$REPO_ROOT/install.sh"
BASH_BIN="${BASH_BIN:-/bin/bash}"
ORIGINAL_PATH="$PATH"
TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/atp-install-tests.XXXXXX")
PASS_COUNT=0

cleanup() {
  if [ "${KEEP_TEST_TMP:-0}" = "1" ]; then
    printf 'kept test workspace: %s\n' "$TEST_TMP"
  else
    rm -rf "$TEST_TMP"
  fi
}
trap cleanup EXIT

fail() {
  printf 'FAIL: %s\n' "$*" >&2
  if [ -n "${LAST_OUTPUT:-}" ] && [ -f "$LAST_OUTPUT" ]; then
    printf '%s\n' '--- installer output ---' >&2
    sed -n '1,160p' "$LAST_OUTPUT" >&2
  fi
  exit 1
}

pass() {
  PASS_COUNT=$((PASS_COUNT + 1))
  printf 'ok %02d - %s\n' "$PASS_COUNT" "$1"
}

expect_rc() {
  local expected="$1"
  local label="$2"
  [ "$LAST_RC" -eq "$expected" ] || fail "$label: expected rc=$expected, got rc=$LAST_RC"
}

assert_contains() {
  local needle="$1"
  local file="$2"
  grep -F -- "$needle" "$file" >/dev/null 2>&1 || fail "missing '$needle' in $file"
}

assert_not_exists() {
  [ ! -e "$1" ] || fail "unexpected path exists: $1"
}

assert_no_network() {
  [ ! -s "$LAST_NETWORK_LOG" ] || fail "unexpected curl call in offline test: $(cat "$LAST_NETWORK_LOG")"
}

sha256_file() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{print $1}'
  else
    shasum -a 256 "$1" | awk '{print $1}'
  fi
}

make_binary() {
  local path="$1"
  local version="$2"
  local rq_status="$3"
  cat > "$path" <<EOF
#!/bin/sh
case "\${1:-}" in
  --version) printf '%s\n' 'atp $version' ;;
  rq-keygen) printf '%064d\n' 1; exit $rq_status ;;
  *) exit 0 ;;
esac
EOF
  chmod 0755 "$path"
}

NO_NETWORK_BIN="$TEST_TMP/no-network-bin"
mkdir -p "$NO_NETWORK_BIN"
cat > "$NO_NETWORK_BIN/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${NETWORK_LOG:?}"
exit 22
EOF
chmod 0755 "$NO_NETWORK_BIN/curl"

RUN_HOME=""
RUN_PATH=""
RUN_WORKDIR=""
RUN_ARTIFACT_URL=""
RUN_FALLBACK_ARCHIVE=""
RUN_SOURCE_PIN=""
RUN_SOURCE_HEAD=""
RUN_SOURCE_CONFIG=""
RUN_SOURCE_CARGO_STATUS=0
RUN_CARGO_HOME=""
RUN_ATP_BUILD_CARGO_HOME=""
RUN_XDG_CACHE_HOME=""
RUN_CARGO_TARGET_DIR=""
RUN_CARGO_BUILD_TARGET=""
RUN_RUSTUP_TOOLCHAIN=""
RUN_CHECKSUM_FIXTURE_DIR=""
LAST_RC=0
LAST_OUTPUT=""
LAST_NETWORK_LOG=""
LAST_SOURCE_LOG=""

run_installer() {
  local name="$1"
  shift
  local home="${RUN_HOME:-$TEST_TMP/home-$name}"
  local run_tmp="$TEST_TMP/tmp-$name"
  local run_path="${RUN_PATH:-$NO_NETWORK_BIN:$ORIGINAL_PATH}"
  local run_workdir="${RUN_WORKDIR:-$PWD}"
  mkdir -p "$home" "$run_tmp"
  LAST_OUTPUT="$TEST_TMP/$name.out"
  LAST_NETWORK_LOG="$TEST_TMP/$name.network"
  LAST_SOURCE_LOG="$TEST_TMP/$name.source"
  : > "$LAST_NETWORK_LOG"
  : > "$LAST_SOURCE_LOG"

  set +e
  (cd "$run_workdir" && env \
    HOME="$home" \
    CODEX_HOME="$home/.codex" \
    TMPDIR="$run_tmp" \
    PATH="$run_path" \
    NETWORK_LOG="$LAST_NETWORK_LOG" \
    FALLBACK_ARCHIVE="$RUN_FALLBACK_ARCHIVE" \
    SOURCE_LOG="$LAST_SOURCE_LOG" \
    SOURCE_PIN="$RUN_SOURCE_PIN" \
    SOURCE_HEAD="$RUN_SOURCE_HEAD" \
    SOURCE_CONFIG="$RUN_SOURCE_CONFIG" \
    SOURCE_CARGO_STATUS="$RUN_SOURCE_CARGO_STATUS" \
    SOURCE_TEST_ROOT="$TEST_TMP" \
    CARGO_HOME="$RUN_CARGO_HOME" \
    ATP_BUILD_CARGO_HOME="$RUN_ATP_BUILD_CARGO_HOME" \
    XDG_CACHE_HOME="$RUN_XDG_CACHE_HOME" \
    CARGO_TARGET_DIR="$RUN_CARGO_TARGET_DIR" \
    CARGO_BUILD_TARGET="$RUN_CARGO_BUILD_TARGET" \
    RUSTUP_TOOLCHAIN="$RUN_RUSTUP_TOOLCHAIN" \
    CHECKSUM_FIXTURE_DIR="$RUN_CHECKSUM_FIXTURE_DIR" \
    VERSION="" CHECKSUM="" ARTIFACT_URL="$RUN_ARTIFACT_URL" \
    HTTPS_PROXY="" HTTP_PROXY="" \
    "$BASH_BIN" "$INSTALLER" --no-gum "$@") > "$LAST_OUTPUT" 2>&1
  LAST_RC=$?
  set -e

  RUN_HOME=""
  RUN_PATH=""
  RUN_WORKDIR=""
  RUN_ARTIFACT_URL=""
  RUN_FALLBACK_ARCHIVE=""
  RUN_SOURCE_PIN=""
  RUN_SOURCE_HEAD=""
  RUN_SOURCE_CONFIG=""
  RUN_SOURCE_CARGO_STATUS=0
  RUN_CARGO_HOME=""
  RUN_ATP_BUILD_CARGO_HOME=""
  RUN_XDG_CACHE_HOME=""
  RUN_CARGO_TARGET_DIR=""
  RUN_CARGO_BUILD_TARGET=""
  RUN_RUSTUP_TOOLCHAIN=""
  RUN_CHECKSUM_FIXTURE_DIR=""
}

FIXTURES="$TEST_TMP/fixtures"
mkdir -p "$FIXTURES/valid" "$FIXTURES/fail-self-test" "$FIXTURES/nested/pkg" \
  "$FIXTURES/duplicate/pkg" "$FIXTURES/nonregular" "$FIXTURES/hardlink" "$FIXTURES/fifo"

make_binary "$FIXTURES/valid/atp" "1.2.3" 0
printf '%s\n' 'fixture license' > "$FIXTURES/valid/LICENSE"
tar -C "$FIXTURES/valid" -czf "$FIXTURES/valid.tar.gz" atp LICENSE
VALID_SUM=$(sha256_file "$FIXTURES/valid.tar.gz")

make_binary "$FIXTURES/fail-self-test/atp" "1.2.3" 42
tar -C "$FIXTURES/fail-self-test" -czf "$FIXTURES/fail-self-test.tar.gz" atp
FAIL_SELF_TEST_SUM=$(sha256_file "$FIXTURES/fail-self-test.tar.gz")

cat > "$FIXTURES/unusable-existing" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "$0.invoked"
exit 42
EOF
chmod 0755 "$FIXTURES/unusable-existing"

cp "$FIXTURES/valid/atp" "$FIXTURES/nested/pkg/atp"
tar -C "$FIXTURES/nested" -czf "$FIXTURES/nested.tar.gz" pkg/atp
NESTED_SUM=$(sha256_file "$FIXTURES/nested.tar.gz")

cp "$FIXTURES/valid/atp" "$FIXTURES/duplicate/atp"
cp "$FIXTURES/valid/atp" "$FIXTURES/duplicate/pkg/atp"
tar -C "$FIXTURES/duplicate" -czf "$FIXTURES/duplicate.tar.gz" atp pkg/atp
DUPLICATE_SUM=$(sha256_file "$FIXTURES/duplicate.tar.gz")

ln -s ../valid/atp "$FIXTURES/nonregular/atp"
tar -C "$FIXTURES/nonregular" -czf "$FIXTURES/nonregular.tar.gz" atp
NONREGULAR_SUM=$(sha256_file "$FIXTURES/nonregular.tar.gz")

cp "$FIXTURES/valid/atp" "$FIXTURES/hardlink/original"
ln "$FIXTURES/hardlink/original" "$FIXTURES/hardlink/atp"
tar -C "$FIXTURES/hardlink" -czf "$FIXTURES/hardlink.tar.gz" original atp
HARDLINK_SUM=$(sha256_file "$FIXTURES/hardlink.tar.gz")

mkfifo "$FIXTURES/fifo/atp"
tar -C "$FIXTURES/fifo" -czf "$FIXTURES/fifo.tar.gz" atp
FIFO_SUM=$(sha256_file "$FIXTURES/fifo.tar.gz")

set +e
env -u HOME "$BASH_BIN" "$INSTALLER" --help > "$TEST_TMP/help-without-home.out" 2>&1
help_without_home_rc=$?
set -e
[ "$help_without_home_rc" -eq 0 ] || fail "--help requires HOME"
assert_contains "Usage: install.sh" "$TEST_TMP/help-without-home.out"
pass "help is available when HOME is unset"

for option in --version --dest --offline --checksum; do
  name="missing-${option#--}"
  run_installer "$name" "$option"
  expect_rc 2 "$option missing operand"
  assert_contains "$option requires a value" "$LAST_OUTPUT"
  assert_no_network
done
run_installer missing-before-next-option --checksum --quiet
expect_rc 2 "missing operand before another option"
assert_contains "--checksum requires a value" "$LAST_OUTPUT"
assert_no_network
pass "value-taking options reject missing operands with exit 2"

dest="$TEST_TMP/dest-missing-checksum"
run_installer missing-checksum --offline "$FIXTURES/valid.tar.gz" --dest "$dest" --force
expect_rc 1 "missing checksum"
assert_contains "No checksum found" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
pass "offline install fails closed when checksum is missing"

dest="$TEST_TMP/dest-malformed-checksum"
run_installer malformed-checksum --offline "$FIXTURES/valid.tar.gz" --checksum bad --dest "$dest" --force
expect_rc 2 "malformed checksum"
assert_contains "--checksum requires exactly 64 hexadecimal characters" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
pass "malformed checksum is rejected"

dest="$TEST_TMP/dest-wrong-checksum"
run_installer wrong-checksum --offline "$FIXTURES/valid.tar.gz" \
  --checksum 0000000000000000000000000000000000000000000000000000000000000000 \
  --dest "$dest" --force
expect_rc 1 "wrong checksum"
assert_contains "Checksum verification FAILED" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
pass "well-formed checksum mismatch is rejected"
bundle="$TEST_TMP/offline bundle"
mkdir -p "$bundle"
bundle_name="arch with spaces.tar.gz"
bundle_tar="$bundle/$bundle_name"
cp "$FIXTURES/valid.tar.gz" "$bundle_tar"
dest="$TEST_TMP/dest-bundle"
for style in text binary; do
  marker=' '
  [ "$style" = text ] || marker='*'
  printf '%s  other.tar.gz\n%s %s%s\r\n' "$VALID_SUM" "$VALID_SUM" "$marker" "$bundle_name" > "$bundle/SHA256SUMS"
  run_installer "bundle-$style" --offline "$bundle_tar" --dest "$dest" --force
  expect_rc 0 "offline $style manifest"
  assert_no_network
done
before=$(sha256_file "$dest/atp")
printf '%s  %s\n%s *%s\n' "$VALID_SUM" "$bundle_name" "$VALID_SUM" "$bundle_name" > "$bundle/SHA256SUMS"
run_installer bundle-duplicate --offline "$bundle_tar" --dest "$dest" --force
expect_rc 1 "duplicate manifest entry"
assert_contains "Expected exactly one checksum" "$LAST_OUTPUT"
printf '%s  other.tar.gz\n' "$VALID_SUM" > "$bundle/SHA256SUMS"
run_installer bundle-missing --offline "$bundle_tar" --dest "$dest" --force
expect_rc 1 "missing manifest entry"
assert_contains "Expected exactly one checksum" "$LAST_OUTPUT"
printf '%s *%s\n' "$VALID_SUM" "$bundle_name" > "$bundle/SHA256SUMS"
printf '%s *other.tar.gz\n' "$VALID_SUM" > "$bundle_tar.sha256"
run_installer sidecar-wrong-name --offline "$bundle_tar" --dest "$dest" --force
expect_rc 1 "sidecar names another archive"
assert_contains "Expected exactly one checksum" "$LAST_OUTPUT"
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "failed bundle verification replaced installed binary"
for style in bare named; do
  printf '%s\n' "$VALID_SUM" > "$bundle_tar.sha256"
  if [ "$style" = named ]; then printf '%s *%s\n' "$VALID_SUM" "$bundle_name" > "$bundle_tar.sha256"; fi
  run_installer "sidecar-$style" --offline "$bundle_tar" --dest "$dest" --force
  expect_rc 0 "offline $style sidecar"
  assert_no_network
done
pass "offline bundles verify exactly one named archive against SHA256SUMS or its sidecar"

ONLINE_BIN="$TEST_TMP/online-bin"
mkdir -p "$ONLINE_BIN"
cat > "$ONLINE_BIN/uname" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -s) printf '%s\n' Linux ;;
  -m) printf '%s\n' x86_64 ;;
  *) exec /usr/bin/uname "$@" ;;
esac
EOF
cat > "$ONLINE_BIN/curl" <<'EOF'
#!/bin/sh
output=""
url=""
head_only=0
write_code=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) output="$2"; shift 2 ;;
    -w) write_code=1; shift 2 ;;
    -I) head_only=1; shift ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "${NETWORK_LOG:?}"
if [ "$head_only" -eq 1 ]; then
  [ "$write_code" -eq 0 ] || printf '200'
  exit 0
fi
case "$url" in
  */SHA256SUMS) file="${CHECKSUM_FIXTURE_DIR:?}/SHA256SUMS" ;;
  */atp-v1.2.3-checksums.sha256) file="${CHECKSUM_FIXTURE_DIR:?}/dsr.sha256" ;;
  *.tar.gz.sha256) file="${CHECKSUM_FIXTURE_DIR:?}/archive.sha256" ;;
  *.tar.gz) file="${FALLBACK_ARCHIVE:?}" ;;
  *) exit 22 ;;
esac
[ -f "$file" ] || exit 22
if [ -n "$output" ]; then cp "$file" "$output"; else cat "$file"; fi
EOF
chmod 0755 "$ONLINE_BIN/uname" "$ONLINE_BIN/curl"
online_asset="atp-x86_64-unknown-linux-musl.tar.gz"
online_dest="$TEST_TMP/dest-online-checksums"

for metadata in primary dsr sidecar; do
  for style in text binary; do
    online_fixture="$TEST_TMP/online-$metadata-$style"
    mkdir -p "$online_fixture"
    case "$metadata" in
      primary) metadata_file="$online_fixture/SHA256SUMS" ;;
      dsr) metadata_file="$online_fixture/dsr.sha256" ;;
      sidecar) metadata_file="$online_fixture/archive.sha256" ;;
    esac
    marker=' '
    [ "$style" = text ] || marker='*'
    printf '%s %s%s\r\n' "$VALID_SUM" "$marker" "$online_asset" > "$metadata_file"
    RUN_PATH="$ONLINE_BIN:$ORIGINAL_PATH"
    RUN_FALLBACK_ARCHIVE="$FIXTURES/valid.tar.gz"
    RUN_CHECKSUM_FIXTURE_DIR="$online_fixture"
    run_installer "online-$metadata-$style" --version v1.2.3 --dest "$online_dest" --force --no-skill
    expect_rc 0 "online $metadata $style checksum"
    [ "$("$online_dest/atp" --version)" = "atp 1.2.3" ] || fail "online archive did not install"
  done
  pass "online $metadata checksums support exact text and binary-mode CRLF records"
done

online_before=$(sha256_file "$online_dest/atp")
for metadata in primary dsr sidecar; do
  for corruption in duplicate conflicting malformed wrong-name; do
    online_fixture="$TEST_TMP/online-$metadata-$corruption"
    mkdir -p "$online_fixture"
    # Valid lower-priority metadata must never rescue a malformed file that
    # was downloaded successfully from a higher-priority source.
    printf '%s\n' "$VALID_SUM" > "$online_fixture/archive.sha256"
    case "$metadata" in
      primary)
        printf '%s  %s\n' "$VALID_SUM" "$online_asset" > "$online_fixture/dsr.sha256"
        metadata_file="$online_fixture/SHA256SUMS" ;;
      dsr) metadata_file="$online_fixture/dsr.sha256" ;;
      sidecar) metadata_file="$online_fixture/archive.sha256" ;;
    esac
    case "$corruption" in
      duplicate) printf '%s  %s\n%s *%s\n' "$VALID_SUM" "$online_asset" "$VALID_SUM" "$online_asset" > "$metadata_file" ;;
      conflicting) printf '%s  %s\n%064d  %s\n' "$VALID_SUM" "$online_asset" 0 "$online_asset" > "$metadata_file" ;;
      malformed) printf '%s  %s\ninvalid  %s\n' "$VALID_SUM" "$online_asset" "$online_asset" > "$metadata_file" ;;
      wrong-name) printf '%s  unrelated.tar.gz\n' "$VALID_SUM" > "$metadata_file" ;;
    esac
    RUN_PATH="$ONLINE_BIN:$ORIGINAL_PATH"
    RUN_FALLBACK_ARCHIVE="$FIXTURES/valid.tar.gz"
    RUN_CHECKSUM_FIXTURE_DIR="$online_fixture"
    run_installer "online-$metadata-$corruption" --version v1.2.3 --dest "$online_dest" --force --no-skill
    expect_rc 1 "online $metadata $corruption checksum"
    assert_contains "Expected exactly one checksum" "$LAST_OUTPUT"
    [ "$(sha256_file "$online_dest/atp")" = "$online_before" ] || fail "invalid online metadata replaced the installation"
  done
  pass "online $metadata rejects ambiguous, malformed, and incorrectly named checksums without fallback"
done

online_fixture="$TEST_TMP/online-bare-sidecar"
mkdir -p "$online_fixture"
printf '%s\r\n' "$VALID_SUM" > "$online_fixture/archive.sha256"
RUN_PATH="$ONLINE_BIN:$ORIGINAL_PATH"
RUN_FALLBACK_ARCHIVE="$FIXTURES/valid.tar.gz"
RUN_CHECKSUM_FIXTURE_DIR="$online_fixture"
run_installer online-bare-sidecar --version v1.2.3 --dest "$online_dest" --force --no-skill
expect_rc 0 "online bare-hash sidecar"
pass "online sidecar fallback retains bare SHA-256 support"

# Explicit acquisition inputs identify bytes, not just a version. They must
# bypass online reuse without --force, including a digest for a normal release.
custom_fixture="$TEST_TMP/same-version-custom"
custom_dest="$TEST_TMP/dest-same-version-custom"
mkdir -p "$custom_fixture/payload" "$custom_dest"
make_binary "$custom_fixture/payload/atp" "1.2.3" 0
printf '# custom build with different compiled features\n' >> "$custom_fixture/payload/atp"
tar -C "$custom_fixture/payload" -czf "$custom_fixture/archive.tar.gz" atp
custom_sum=$(sha256_file "$custom_fixture/archive.tar.gz")
printf '%s\n' "$custom_sum" > "$custom_fixture/archive.sha256"
for acquisition in custom-checksum custom-sidecar release-checksum; do
  make_binary "$custom_dest/atp" "1.2.3" 0
  custom_before=$(sha256_file "$custom_dest/atp")
  for checksum_kind in wrong valid; do
    RUN_PATH="$ONLINE_BIN:$ORIGINAL_PATH"
    RUN_FALLBACK_ARCHIVE="$custom_fixture/archive.tar.gz"
    RUN_CHECKSUM_FIXTURE_DIR="$custom_fixture"
    custom_args=(--version v1.2.3 --dest "$custom_dest" --verify --no-skill)
    if [ "$acquisition" != release-checksum ]; then
      RUN_ARTIFACT_URL="https://example.invalid/custom.tar.gz"
    fi
    if [ "$acquisition" = custom-sidecar ]; then
      if [ "$checksum_kind" = wrong ]; then
        printf '%064d\n' 0 > "$custom_fixture/archive.sha256"
      else
        printf '%s\n' "$custom_sum" > "$custom_fixture/archive.sha256"
      fi
    elif [ "$checksum_kind" = wrong ]; then
      custom_args+=(--checksum 0000000000000000000000000000000000000000000000000000000000000000)
    else
      custom_args+=(--checksum "$custom_sum")
    fi
    run_installer "$acquisition-$checksum_kind" "${custom_args[@]}"
    if [ "$checksum_kind" = wrong ]; then
      expect_rc 1 "$acquisition rejects mismatched bytes at the same version"
      assert_contains "Checksum verification FAILED" "$LAST_OUTPUT"
      [ "$(sha256_file "$custom_dest/atp")" = "$custom_before" ] || fail "$acquisition replaced the binary before checksum verification"
    else
      expect_rc 0 "$acquisition installs selected bytes at the same version"
      cmp "$custom_fixture/payload/atp" "$custom_dest/atp" >/dev/null || fail "$acquisition skipped the selected archive"
      assert_contains "Self-test passed" "$LAST_OUTPUT"
    fi
    [ ! -s "$LAST_SOURCE_LOG" ] || fail "$acquisition substituted a source build"
  done
  pass "$acquisition verifies and installs the selected same-version build without --force"
done

run_installer same-version-wrong-checksum --offline "$bundle_tar" \
  --checksum 0000000000000000000000000000000000000000000000000000000000000000 \
  --version v1.2.3 --dest "$dest" --verify
expect_rc 1 "explicit offline checksum on same-version install"
assert_contains "Checksum verification FAILED" "$LAST_OUTPUT"
[ -f "$bundle_tar" ] || fail "digest mismatch deleted supplied archive"
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "same-version digest mismatch changed installed binary"
assert_no_network
run_installer same-version-no-archive --offline "$bundle/nonexistent.tar.gz" --version v1.2.3 --dest "$dest" --verify
expect_rc 1 "same-version offline install without archive"
assert_contains "Offline tarball not found" "$LAST_OUTPUT"
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "missing archive changed installed binary"
assert_no_network
pass "same-version offline requests reject missing archives and explicit digest mismatches"

same_version_dest="$TEST_TMP/dest-same-version-offline"
mkdir -p "$same_version_dest"
make_binary "$same_version_dest/atp" "1.2.3" 0
same_version_before=$(sha256_file "$same_version_dest/atp")
for corruption in missing malformed duplicate wrong-sidecar wrong-manifest invalid-archive; do
  same_version_bundle="$TEST_TMP/same-version-offline-$corruption"
  mkdir -p "$same_version_bundle"
  same_version_archive="$same_version_bundle/archive.tar.gz"
  cp "$FIXTURES/valid.tar.gz" "$same_version_archive"
  case "$corruption" in
    missing) expected_message="No checksum found" ;;
    malformed)
      printf '%s\n' invalid > "$same_version_archive.sha256"
      expected_message="Invalid SHA-256 checksum" ;;
    duplicate)
      printf '%s  archive.tar.gz\n%s  archive.tar.gz\n' "$VALID_SUM" "$VALID_SUM" > "$same_version_bundle/SHA256SUMS"
      expected_message="Expected exactly one checksum" ;;
    wrong-sidecar)
      printf '%064d\n' 0 > "$same_version_archive.sha256"
      expected_message="Checksum verification FAILED" ;;
    wrong-manifest)
      printf '%064d  archive.tar.gz\n' 0 > "$same_version_bundle/SHA256SUMS"
      expected_message="Checksum verification FAILED" ;;
    invalid-archive)
      cp "$FIXTURES/duplicate.tar.gz" "$same_version_archive"
      printf '%s\n' "$DUPLICATE_SUM" > "$same_version_archive.sha256"
      expected_message="exactly one regular atp binary" ;;
  esac
  run_installer "same-version-offline-$corruption" --offline "$same_version_archive" \
    --version v1.2.3 --dest "$same_version_dest" --verify --no-skill
  expect_rc 1 "same-version offline $corruption"
  assert_contains "$expected_message" "$LAST_OUTPUT"
  [ "$(sha256_file "$same_version_dest/atp")" = "$same_version_before" ] || fail "$corruption changed the same-version installation"
  [ -f "$same_version_archive" ] || fail "$corruption deleted the supplied archive"
  assert_no_network
done
pass "same-version offline requests verify implicit checksums and archive contents before replacement"

same_version_payload="$TEST_TMP/same-version-payload"
mkdir -p "$same_version_payload"
make_binary "$same_version_payload/atp" "1.2.3" 0
for metadata in manifest sidecar; do
  same_version_bundle="$TEST_TMP/same-version-replacement-$metadata"
  mkdir -p "$same_version_bundle"
  same_version_archive="$same_version_bundle/archive.tar.gz"
  printf '# distinct offline build: %s\n' "$metadata" >> "$same_version_payload/atp"
  tar -C "$same_version_payload" -czf "$same_version_archive" atp
  same_version_checksum=$(sha256_file "$same_version_archive")
  if [ "$metadata" = manifest ]; then
    printf '%s  archive.tar.gz\n' "$same_version_checksum" > "$same_version_bundle/SHA256SUMS"
  else
    printf '%s\n' "$same_version_checksum" > "$same_version_archive.sha256"
  fi
  [ "$(sha256_file "$same_version_payload/atp")" != "$(sha256_file "$same_version_dest/atp")" ] || fail "same-version replacement fixture is unchanged"
  run_installer "same-version-replacement-$metadata" --offline "$same_version_archive" \
    --version v1.2.3 --dest "$same_version_dest" --verify --no-skill
  expect_rc 0 "same-version replacement with $metadata"
  cmp "$same_version_payload/atp" "$same_version_dest/atp" >/dev/null || fail "same-version archive did not replace the installed bytes"
  assert_contains "Self-test passed" "$LAST_OUTPUT"
  assert_no_network
done
pass "same-version offline archives install the selected build with a sibling manifest or sidecar"

RUN_ARTIFACT_URL="https://example.invalid/archive.tar.gz"
run_installer pinned-download-failure --dest "$dest" --checksum "$VALID_SUM" --force
expect_rc 1 "download failure with explicit digest"
assert_contains "Cannot satisfy an explicit archive checksum with a source build" "$LAST_OUTPUT"
[ ! -s "$LAST_SOURCE_LOG" ] || fail "pinned download failure attempted a source build"
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "failed pinned download changed installed binary"
pass "failed prebuilt download cannot substitute a source build for an explicit archive digest"


colon_dest="$TEST_TMP/bin:split"
run_installer colon-destination --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" \
  --dest "$colon_dest" --force
expect_rc 2 "colon in destination"
assert_contains "--dest cannot contain ':'" "$LAST_OUTPUT"
assert_not_exists "$colon_dest/atp"
assert_no_network
pass "destinations that cannot be represented in PATH are rejected"

NO_SHA_BIN="$TEST_TMP/no-sha-bin"
mkdir -p "$NO_SHA_BIN"
for command_name in uname tr grep basename dirname df awk mkdir mktemp cp rm cat sleep; do
  ln -s "$(command -v "$command_name")" "$NO_SHA_BIN/$command_name"
done
RUN_PATH="$NO_SHA_BIN"
dest="$TEST_TMP/dest-no-sha"
run_installer no-sha-tool --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" --dest "$dest" --force
expect_rc 1 "missing SHA-256 tool"
assert_contains "No SHA-256 tool found" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
pass "missing SHA-256 tool fails closed"

dest="$TEST_TMP/dest-valid"
run_installer valid-install --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" \
  --version v1.2.3 --dest "$dest" --verify --force
expect_rc 0 "valid install"
[ "$("$dest/atp" --version)" = "atp 1.2.3" ] || fail "valid binary was not installed"
assert_contains "Self-test passed" "$LAST_OUTPUT"
assert_no_network
pass "checksummed archive validates and installs successfully"

signed="$FIXTURES/signed.tar.gz"
cp "$FIXTURES/valid.tar.gz" "$signed"
printf '%s\n' valid > "$signed.minisig"
mkdir -p "$TEST_TMP/minisign-bin"
cat > "$TEST_TMP/minisign-bin/minisign" <<'EOF'
#!/bin/sh
[ "$1" = -Vm ] && [ -s "$2" ] && [ "$3" = -x ] &&
  [ "$5" = -P ] && [ "$6" = RWTQGPeLsnm9G7VFdFWkkcRi3wJK/PqsYxWC+oLNN74W9IjBxRU1Xu70 ] &&
  grep -Fxq valid "$4"
EOF
chmod 0755 "$TEST_TMP/minisign-bin/minisign"
dest="$TEST_TMP/dest-signed"
RUN_PATH="$TEST_TMP/minisign-bin:$NO_NETWORK_BIN:$ORIGINAL_PATH"
run_installer valid-offline-signature --offline "$signed" --checksum "$VALID_SUM" --dest "$dest" --force
expect_rc 0 "valid offline signature"
assert_contains "minisign signature verified" "$LAST_OUTPUT"
assert_no_network
make_binary "$dest/atp" "0.9.0" 0
before=$(sha256_file "$dest/atp")
printf '%s\n' invalid > "$signed.minisig"
RUN_PATH="$TEST_TMP/minisign-bin:$NO_NETWORK_BIN:$ORIGINAL_PATH"
run_installer invalid-offline-signature --offline "$signed" --checksum "$VALID_SUM" --dest "$dest" --force
expect_rc 1 "invalid offline signature"
assert_contains "minisign signature verification FAILED" "$LAST_OUTPUT"
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "invalid signature replaced existing binary"
[ -f "$signed" ] || fail "failed verification removed supplied archive"
assert_no_network
make_binary "$dest/atp" "1.2.3" 0
before=$(sha256_file "$dest/atp")
printf '%s\n' "$VALID_SUM" > "$signed.sha256"
RUN_PATH="$TEST_TMP/minisign-bin:$NO_NETWORK_BIN:$ORIGINAL_PATH"
run_installer same-version-invalid-signature --offline "$signed" \
  --version v1.2.3 --dest "$dest" --verify
expect_rc 1 "invalid signature with matching installed version"
assert_contains "minisign signature verification FAILED" "$LAST_OUTPUT"
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "signature mismatch changed installed binary"
[ "$(sha256_file "$signed")" = "$VALID_SUM" ] || fail "signature mismatch changed supplied archive"
assert_no_network
pass "offline installs verify an available Minisign sidecar even at the same version"

# A standalone installer, like a piped installer, has no adjacent skills/atp.
mkdir -p "$TEST_TMP/standalone"
cp "$INSTALLER" "$TEST_TMP/standalone/install.sh"
dest="$TEST_TMP/dest-offline-skill"
INSTALLER="$TEST_TMP/standalone/install.sh" run_installer offline-missing-skill \
  --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" --dest "$dest" --skill
expect_rc 0 "offline install without bundled skill"
assert_contains "skipping skill install" "$LAST_OUTPUT"
[ -x "$dest/atp" ] || fail "offline skill request prevented binary installation"
assert_no_network
RUN_HOME="$TEST_TMP/home-offline-bundled-skill"
run_installer offline-bundled-skill --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" --dest "$dest" --skill
expect_rc 0 "offline install with bundled skill"
[ -f "$TEST_TMP/home-offline-bundled-skill/.claude/skills/atp/SKILL.md" ] || fail "missing bundled skill"
[ -f "$TEST_TMP/home-offline-bundled-skill/.codex/skills/atp/SKILL.md" ] || fail "missing bundled Codex skill"
assert_no_network
pass "offline skill requests copy a bundled skill or skip it without contacting the network"

for mode in offline force custom checksum; do
  dest="$TEST_TMP/dest-repair-$mode"
  mkdir -p "$dest"
  cp "$FIXTURES/unusable-existing" "$dest/atp"
  before=$(sha256_file "$dest/atp")
  for candidate in fail-self-test valid; do
    case "$candidate" in
      fail-self-test) repair_sum="$FAIL_SELF_TEST_SUM" ;;
      valid) repair_sum="$VALID_SUM" ;;
    esac
    repair_args=(--checksum "$repair_sum" --version v1.2.3 --dest "$dest" --verify --no-skill)
    if [ "$mode" = offline ]; then
      repair_args+=(--offline "$FIXTURES/$candidate.tar.gz")
    else
      if [ "$mode" = force ]; then
        repair_args+=(--force)
      elif [ "$mode" = custom ]; then
        RUN_ARTIFACT_URL="https://example.invalid/$online_asset"
      fi
      RUN_PATH="$ONLINE_BIN:$ORIGINAL_PATH"
      RUN_FALLBACK_ARCHIVE="$FIXTURES/$candidate.tar.gz"
    fi
    run_installer "$mode-repair-$candidate" "${repair_args[@]}"
    if [ "$candidate" = fail-self-test ]; then
      expect_rc 1 "$mode repair rejects a failing candidate"
      assert_contains "existing installation was not replaced" "$LAST_OUTPUT"
      [ "$(sha256_file "$dest/atp")" = "$before" ] || fail "$mode repair installed a failing candidate"
    else
      expect_rc 0 "$mode repair with a valid candidate"
      assert_contains "Self-test passed" "$LAST_OUTPUT"
      cmp "$FIXTURES/valid/atp" "$dest/atp" >/dev/null || fail "$mode repair did not install the selected binary"
    fi
    assert_not_exists "$dest/atp.invoked"
    if [ "$mode" = offline ]; then
      assert_no_network
    else
      assert_contains "$online_asset" "$LAST_NETWORK_LOG"
    fi
  done
  pass "$mode replacement skips the old executable and validates the candidate"
done

dest="$TEST_TMP/dest-directory-target"
mkdir -p "$dest/atp"
printf '%s\n' keep > "$dest/atp/sentinel"
run_installer directory-target --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" \
  --version v1.2.3 --dest "$dest" --force
expect_rc 1 "directory install target"
assert_contains "Install target is a directory" "$LAST_OUTPUT"
[ -f "$dest/atp/sentinel" ] || fail "directory target was mutated"
if compgen -G "$dest/atp/.atp.install.*" >/dev/null; then
  fail "staged binary was moved inside directory target"
fi
assert_no_network
dest="$TEST_TMP/dest-symlink-directory-target"
mkdir -p "$dest/actual-directory"
ln -s actual-directory "$dest/atp"
run_installer symlink-directory-target --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" \
  --version v1.2.3 --dest "$dest" --force
expect_rc 1 "symlink-to-directory install target"
assert_contains "Install target is a directory" "$LAST_OUTPUT"
[ -L "$dest/atp" ] || fail "symlink-to-directory target was replaced"
assert_no_network
pass "directory and symlink-to-directory install targets are rejected"

dest="$TEST_TMP/dest-already-in-path"
mkdir -p "$dest"
RUN_PATH="$dest:$NO_NETWORK_BIN:$ORIGINAL_PATH"
run_installer destination-already-in-path --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" \
  --version v1.2.3 --dest "$dest" --force
expect_rc 0 "destination already in PATH"
[ -x "$dest/atp" ] || fail "PATH-resident destination did not install"
assert_no_network
pass "PATH configuration returns success when no update is needed"

dest="$TEST_TMP/dest-no-verify"
run_installer explicit-no-verify --offline "$FIXTURES/valid.tar.gz" --no-verify --dest "$dest" --force
expect_rc 0 "explicit checksum bypass"
[ -x "$dest/atp" ] || fail "--no-verify did not install"
assert_no_network
pass "explicit --no-verify remains the only checksum bypass"

dest="$TEST_TMP/dest-nested"
run_installer nested-member --offline "$FIXTURES/nested.tar.gz" --checksum "$NESTED_SUM" --dest "$dest" --force
expect_rc 0 "nested archive member"
[ -x "$dest/atp" ] || fail "nested regular atp member was not installed"
assert_no_network
pass "one nested regular atp archive member is accepted"

dest="$TEST_TMP/dest-duplicate"
run_installer duplicate-member --offline "$FIXTURES/duplicate.tar.gz" --checksum "$DUPLICATE_SUM" --dest "$dest" --force
expect_rc 1 "duplicate archive members"
assert_contains "exactly one regular atp binary" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
pass "archives with multiple atp members are rejected"

dest="$TEST_TMP/dest-nonregular"
run_installer nonregular-member --offline "$FIXTURES/nonregular.tar.gz" --checksum "$NONREGULAR_SUM" --dest "$dest" --force
expect_rc 1 "non-regular archive member"
assert_contains "not a regular file" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
pass "non-regular atp archive member is rejected"

dest="$TEST_TMP/dest-hardlink"
run_installer hardlink-member --offline "$FIXTURES/hardlink.tar.gz" --checksum "$HARDLINK_SUM" --dest "$dest" --force
expect_rc 1 "hardlink archive member"
assert_contains "not a regular file" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
if command -v busybox >/dev/null 2>&1; then
  BUSYBOX_TAR_BIN="$TEST_TMP/busybox-tar-bin"
  mkdir -p "$BUSYBOX_TAR_BIN"
  ln -s "$(command -v busybox)" "$BUSYBOX_TAR_BIN/tar"
  RUN_PATH="$BUSYBOX_TAR_BIN:$NO_NETWORK_BIN:$ORIGINAL_PATH"
  dest="$TEST_TMP/dest-hardlink-busybox"
  run_installer hardlink-member-busybox --offline "$FIXTURES/hardlink.tar.gz" \
    --checksum "$HARDLINK_SUM" --dest "$dest" --force
  expect_rc 1 "BusyBox hardlink archive member"
  assert_contains "not a regular file" "$LAST_OUTPUT"
  assert_not_exists "$dest/atp"
  assert_no_network
fi
pass "hardlink atp archive member is rejected"

dest="$TEST_TMP/dest-fifo"
run_installer fifo-member --offline "$FIXTURES/fifo.tar.gz" --checksum "$FIFO_SUM" --dest "$dest" --force
expect_rc 1 "FIFO archive member"
assert_contains "not a regular file" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
pass "FIFO atp archive member is rejected"

dest="$TEST_TMP/dest-version-mismatch"
mkdir -p "$dest"
make_binary "$dest/atp" "9.9.9" 0
cp "$dest/atp" "$TEST_TMP/old-version-binary"
run_installer version-mismatch --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" \
  --version v9.9.9 --dest "$dest"
expect_rc 1 "version mismatch"
assert_contains "Binary version mismatch" "$LAST_OUTPUT"
cmp "$dest/atp" "$TEST_TMP/old-version-binary" >/dev/null || fail "version mismatch replaced existing binary"
assert_no_network
pass "offline candidate version mismatch fails even when the installed version matches"

dest="$TEST_TMP/dest-self-test-failure"
mkdir -p "$dest"
make_binary "$dest/atp" "1.2.3" 0
cp "$dest/atp" "$TEST_TMP/old-self-test-binary"
run_installer self-test-failure --offline "$FIXTURES/fail-self-test.tar.gz" \
  --checksum "$FAIL_SELF_TEST_SUM" --version v1.2.3 --dest "$dest" --verify
expect_rc 1 "requested self-test failure"
assert_contains "existing installation was not replaced" "$LAST_OUTPUT"
cmp "$dest/atp" "$TEST_TMP/old-self-test-binary" >/dev/null || fail "self-test failure replaced existing binary"
if compgen -G "$dest/.atp.install.*" >/dev/null; then
  fail "failed staged install left a temporary binary"
fi
assert_no_network
pass "offline candidate self-test fails nonzero and preserves a healthy same-version binary"

mkdir -p "$FIXTURES/bad-key"
for key_output in '' 'unexpected-output' "$(printf '%064d' 2)z"; do
  cat > "$FIXTURES/bad-key/atp" <<EOF
#!/bin/sh
case "\${1:-}" in
  --version) printf '%s\n' 'atp 1.2.3' ;;
  rq-keygen) printf '%s\n' '$key_output' ;;
esac
EOF
  chmod 0755 "$FIXTURES/bad-key/atp"
  tar -C "$FIXTURES/bad-key" -czf "$FIXTURES/bad-key.tar.gz" atp
  run_installer invalid-key --offline "$FIXTURES/bad-key.tar.gz" \
    --checksum "$(sha256_file "$FIXTURES/bad-key.tar.gz")" --version v1.2.3 --dest "$dest" --verify --force
  expect_rc 1 "invalid rq-keygen output"
  assert_contains "64-digit hexadecimal key" "$LAST_OUTPUT"
  cmp "$dest/atp" "$TEST_TMP/old-self-test-binary" >/dev/null || fail "invalid key replaced existing binary"
  assert_no_network
done
pass "zero-exit key generators must produce exactly one 64-digit hex key"

FAIL_MV_BIN="$TEST_TMP/fail-mv-bin"
mkdir -p "$FAIL_MV_BIN"
cat > "$FAIL_MV_BIN/mv" <<'EOF'
#!/bin/sh
exit 42
EOF
chmod 0755 "$FAIL_MV_BIN/mv"
dest="$TEST_TMP/dest-rename-failure"
mkdir -p "$dest"
make_binary "$dest/atp" "0.9.0" 0
cp "$dest/atp" "$TEST_TMP/old-rename-binary"
RUN_PATH="$FAIL_MV_BIN:$NO_NETWORK_BIN:$ORIGINAL_PATH"
run_installer rename-failure --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" \
  --version v1.2.3 --dest "$dest" --force
expect_rc 1 "atomic rename failure"
assert_contains "Could not atomically replace" "$LAST_OUTPUT"
cmp "$dest/atp" "$TEST_TMP/old-rename-binary" >/dev/null || fail "rename failure damaged existing binary"
if compgen -G "$dest/.atp.install.*" >/dev/null; then
  fail "rename failure left a temporary binary"
fi
assert_no_network
pass "atomic rename failure preserves the existing binary"

RACE_MV_BIN="$TEST_TMP/race-mv-bin"
mkdir -p "$RACE_MV_BIN"
cat > "$RACE_MV_BIN/mv" <<'EOF'
#!/bin/sh
# Replace the destination immediately before the real rename, after the
# installer's final check. Keep the old binary and unrelated directory data.
destination="$3"
case "$destination" in
  "${SOURCE_TEST_ROOT:?}"/*/atp) : ;;
  *) exit 95 ;;
esac
/bin/mv "$destination" "$destination.before-race" || exit 96
mkdir "$destination" || exit 97
printf '%s\n' 'preserve this directory' > "$destination/sentinel"
exec /bin/mv "$@"
EOF
chmod 0755 "$RACE_MV_BIN/mv"
dest="$TEST_TMP/dest-directory-race"
mkdir -p "$dest"
make_binary "$dest/atp" "0.9.0" 0
before=$(sha256_file "$dest/atp")
RUN_PATH="$RACE_MV_BIN:$NO_NETWORK_BIN:$ORIGINAL_PATH"
run_installer directory-race --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" \
  --version v1.2.3 --dest "$dest" --verify --no-skill --force
expect_rc 1 "directory created during atomic rename"
assert_contains "Install target became a directory during replacement" "$LAST_OUTPUT"
[ -d "$dest/atp" ] || fail "concurrent directory was removed"
[ "$(cat "$dest/atp/sentinel")" = 'preserve this directory' ] || fail "concurrent directory data was changed"
[ "$(sha256_file "$dest/atp.before-race")" = "$before" ] || fail "old binary changed during the rename race"
if compgen -G "$dest/atp/.atp.install.*" >/dev/null || compgen -G "$dest/.atp.install.*" >/dev/null; then
  fail "directory race leaked the staged executable"
fi
if grep -F 'atp installed' "$LAST_OUTPUT" >/dev/null; then
  fail "directory race reported a successful installation"
fi
assert_no_network
pass "concurrent directory replacement fails and cleans only the staged executable"

profile_home="$TEST_TMP/profile-home"
dest="$TEST_TMP/bin with space and 'quote' \$literal"
mkdir -p "$profile_home" "$dest"
cp "$FIXTURES/valid/atp" "$dest/atp"
printf '# destination note only: %s' "$dest" > "$profile_home/.bashrc"
cp "$profile_home/.bashrc" "$profile_home/.zshrc"
same_version_before=$(sha256_file "$dest/atp")
RUN_HOME="$profile_home"
RUN_PATH="$ONLINE_BIN:$ORIGINAL_PATH"
run_installer same-version-path --version v1.2.3 --dest "$dest" --verify --easy-mode
expect_rc 0 "same-version integration"
assert_contains "Self-test passed" "$LAST_OUTPUT"
assert_contains "already installed" "$LAST_OUTPUT"
assert_no_network
[ "$(sha256_file "$dest/atp")" = "$same_version_before" ] || fail "same-version online shortcut replaced the binary"
printf -v quoted_dest '%q' "$dest"
path_line="export PATH=${quoted_dest}:\$PATH"
grep -Fqx -- "$path_line" "$profile_home/.bashrc" || fail "exact shell-quoted PATH line missing"
grep -Fqx -- "$path_line" "$profile_home/.zshrc" || fail "exact zsh PATH line missing"
HOME="$profile_home" PATH=/usr/bin:/bin "$BASH_BIN" --noprofile --norc -c \
  '. "$1"; case ":$PATH:" in *:"$2":*) exit 0 ;; *) exit 1 ;; esac' \
  _ "$profile_home/.bashrc" "$dest" || fail "profile PATH line did not evaluate to exact destination"
if command -v zsh >/dev/null 2>&1; then
  HOME="$profile_home" PATH=/usr/bin:/bin zsh -f -c \
    'source "$1"; case ":$PATH:" in *:"$2":*) exit 0 ;; *) exit 1 ;; esac' \
    _ "$profile_home/.zshrc" "$dest" || fail "zsh PATH line did not evaluate to exact destination"
fi
RUN_HOME="$profile_home"
RUN_PATH="$ONLINE_BIN:$ORIGINAL_PATH"
run_installer same-version-path-repeat --version v1.2.3 --dest "$dest" --verify --easy-mode
expect_rc 0 "same-version integration repeat"
assert_contains "already installed" "$LAST_OUTPUT"
[ "$(grep -Fxc -- "$path_line" "$profile_home/.bashrc")" -eq 1 ] || fail "PATH line is not idempotent"
[ "$(grep -Fxc -- "$path_line" "$profile_home/.zshrc")" -eq 1 ] || fail "zsh PATH line is not idempotent"
pass "healthy pinned release reuse verifies and configures PATH without network access"

repair_dest="$TEST_TMP/dest-online-verify-repair"
repair_metadata="$TEST_TMP/online-verify-repair-metadata"
mkdir -p "$repair_dest" "$repair_metadata"
make_binary "$repair_dest/atp" "1.2.3" 42
printf '# distinct installed bytes\n' >> "$repair_dest/atp"
repair_before=$(sha256_file "$repair_dest/atp")
for candidate in fail-self-test valid; do
  RUN_FALLBACK_ARCHIVE="$FIXTURES/$candidate.tar.gz"
  printf '%s  %s\n' "$(sha256_file "$RUN_FALLBACK_ARCHIVE")" "$online_asset" > "$repair_metadata/SHA256SUMS"
  RUN_CHECKSUM_FIXTURE_DIR="$repair_metadata"
  RUN_PATH="$ONLINE_BIN:$ORIGINAL_PATH"
  run_installer "online-repair-$candidate" --version v1.2.3 --dest "$repair_dest" --verify --no-skill
  assert_contains "failed its self-test; reinstalling" "$LAST_OUTPUT"
  if [ "$candidate" = valid ]; then
    expect_rc 0 "repair unhealthy same-version installation"
    cmp "$FIXTURES/valid/atp" "$repair_dest/atp" || fail "repair did not publish the healthy candidate"
  else
    expect_rc 1 "reject unhealthy replacement"
    [ "$(sha256_file "$repair_dest/atp")" = "$repair_before" ] || fail "failed repair changed existing bytes"
  fi
done
pass "online verification repairs a broken matching release only after its replacement passes"

relative_origin="$TEST_TMP/relative-origin"
profile_home="$TEST_TMP/relative-profile-home"
mkdir -p "$relative_origin" "$profile_home"
cp "$FIXTURES/valid.tar.gz" "$relative_origin/archive.tar.gz"
: > "$profile_home/.bashrc"
RUN_HOME="$profile_home"
RUN_WORKDIR="$relative_origin"
run_installer relative-destination --offline archive.tar.gz --checksum "$VALID_SUM" \
  --version v1.2.3 --dest 'bin with spaces' --verify --easy-mode --no-skill --force
expect_rc 0 "relative destination and offline archive"
dest="$relative_origin/bin with spaces"
assert_contains "Binary:    $dest/atp" "$LAST_OUTPUT"
HOME="$profile_home" PATH=/usr/bin:/bin "$BASH_BIN" --noprofile --norc -c \
  'cd "$1"; . "$2"; test "$(command -v atp)" = "$3/atp" && test "$(atp --version)" = "atp 1.2.3"' \
  _ "$TEST_TMP" "$profile_home/.bashrc" "$dest" || \
  fail "relative destination cannot be used from a different working directory"
assert_no_network
pass "relative install destinations and offline paths survive a fresh shell in another directory"

RUN_PATH="$NO_NETWORK_BIN:/usr/local/bin:/usr/bin:/bin"
RUN_ARTIFACT_URL="https://invalid.test/atp.tar.gz"
dest="$TEST_TMP/dest-implicit-fallback"
run_installer implicit-source-fallback --dest "$dest" --force
expect_rc 1 "implicit source fallback"
assert_contains "Refusing to install a Rust toolchain implicitly" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
[ -s "$LAST_NETWORK_LOG" ] || fail "implicit fallback did not exercise the curl failure path"
if grep -F 'sh.rustup.rs' "$LAST_NETWORK_LOG" >/dev/null 2>&1; then
  fail "implicit fallback attempted to download rustup"
fi
pass "download failure does not silently install rustup"

WINDOWS_SHELL_BIN="$TEST_TMP/windows-shell-bin"
mkdir -p "$WINDOWS_SHELL_BIN"
cat > "$WINDOWS_SHELL_BIN/uname" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -s) printf '%s\n' MINGW64_NT-10.0 ;;
  -m) printf '%s\n' x86_64 ;;
  *) exec /usr/bin/uname "$@" ;;
esac
EOF
chmod 0755 "$WINDOWS_SHELL_BIN/uname"
RUN_PATH="$WINDOWS_SHELL_BIN:$NO_NETWORK_BIN:$ORIGINAL_PATH"
dest="$TEST_TMP/dest-native-windows-shell"
run_installer native-windows-shell --dest "$dest" --force
expect_rc 2 "native Windows Bash entry point"
assert_contains "Native Windows installs use install.ps1" "$LAST_OUTPUT"
assert_not_exists "$dest/atp"
assert_no_network
pass "native Windows shells fail early with the PowerShell installer path"

AARCH64_BIN="$TEST_TMP/aarch64-bin"
mkdir -p "$AARCH64_BIN"
cat > "$AARCH64_BIN/uname" <<'EOF'
#!/bin/sh
case "${1:-}" in
  -s) printf '%s\n' Linux ;;
  -m) printf '%s\n' aarch64 ;;
  *) exec /usr/bin/uname "$@" ;;
esac
EOF
chmod 0755 "$AARCH64_BIN/uname"
RUN_PATH="$AARCH64_BIN:$NO_NETWORK_BIN:$ORIGINAL_PATH"
dest="$TEST_TMP/dest-aarch64"
run_installer aarch64-musl --offline "$FIXTURES/valid.tar.gz" --checksum "$VALID_SUM" --dest "$dest" --force
expect_rc 0 "aarch64 musl selection"
assert_contains "aarch64-unknown-linux-musl" "$LAST_OUTPUT"
assert_no_network
pass "Linux aarch64 selects musl first"

AARCH64_FALLBACK_BIN="$TEST_TMP/aarch64-fallback-bin"
mkdir -p "$AARCH64_FALLBACK_BIN"
cp "$AARCH64_BIN/uname" "$AARCH64_FALLBACK_BIN/uname"
cat > "$AARCH64_FALLBACK_BIN/curl" <<'EOF'
#!/bin/sh
output=""
url=""
write_code=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) output="$2"; shift 2 ;;
    -w) write_code=1; shift 2 ;;
    http://*|https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "${NETWORK_LOG:?}"
if [ "$write_code" -eq 1 ]; then
  case "$url" in
    *aarch64-unknown-linux-musl.tar.gz)
      printf '%s' "${MUSL_PROBE_CODE:-404}"
      [ "${MUSL_PROBE_CODE:-404}" != "000" ] || exit 28
      ;;
    *aarch64-unknown-linux-gnu.tar.gz) printf '200' ;;
    *) printf '000' ;;
  esac
  exit 0
fi
if [ "$output" = "/dev/null" ]; then
  exit 0
fi
case "$url" in
  *aarch64-unknown-linux-gnu.tar.gz|*aarch64-unknown-linux-musl.tar.gz)
    cp "${FALLBACK_ARCHIVE:?}" "$output"
    exit 0
    ;;
esac
exit 22
EOF
chmod 0755 "$AARCH64_FALLBACK_BIN/curl"
RUN_PATH="$AARCH64_FALLBACK_BIN:$ORIGINAL_PATH"
RUN_FALLBACK_ARCHIVE="$FIXTURES/valid.tar.gz"
dest="$TEST_TMP/dest-aarch64-gnu-fallback"
run_installer aarch64-gnu-fallback --version v1.2.3 --checksum "$VALID_SUM" --dest "$dest" --force
expect_rc 0 "aarch64 GNU fallback"
assert_contains "using the glibc build" "$LAST_OUTPUT"
assert_contains "aarch64-unknown-linux-gnu" "$LAST_OUTPUT"
assert_contains "aarch64-unknown-linux-musl.tar.gz" "$LAST_NETWORK_LOG"
assert_contains "aarch64-unknown-linux-gnu.tar.gz" "$LAST_NETWORK_LOG"
pass "Linux aarch64 falls back from a missing musl asset to GNU"

for probe_code in 000 429 503; do
  RUN_PATH="$AARCH64_FALLBACK_BIN:$ORIGINAL_PATH"
  RUN_FALLBACK_ARCHIVE="$FIXTURES/valid.tar.gz"
  MUSL_PROBE_CODE="$probe_code" run_installer "aarch64-transient-$probe_code" \
    --version v1.2.3 --checksum "$VALID_SUM" --dest "$dest" --force
  expect_rc 0 "musl install after probe $probe_code"
  assert_contains "aarch64-unknown-linux-musl" "$LAST_OUTPUT"
  if grep -F 'aarch64-unknown-linux-gnu.tar.gz' "$LAST_NETWORK_LOG" >/dev/null; then
    fail "transient musl status $probe_code selected a different platform build"
  fi
done
pass "a transient musl probe failure still downloads and verifies the static build"

SOURCE_BIN="$TEST_TMP/source-bin"
mkdir -p "$SOURCE_BIN"
cat > "$SOURCE_BIN/curl" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${NETWORK_LOG:?}"
case "$*" in
  *https://raw.githubusercontent.com/Dicklesworthstone/atp/v1.2.3/UPSTREAM_REV*)
    [ -n "${SOURCE_PIN:-}" ] || exit 22
    printf '%s\n' "$SOURCE_PIN"
    ;;
  *) exit 22 ;;
esac
EOF
cat > "$SOURCE_BIN/git" <<'EOF'
#!/bin/sh
printf 'git %s\n' "$*" >> "${SOURCE_LOG:?}"
if [ "${1:-}" = init ]; then
  destination="${3:?}"
  case "$destination" in
    "${SOURCE_TEST_ROOT:?}"/*) : ;;
    *) exit 91 ;;
  esac
  mkdir -p "$destination/.git"
  if [ -n "${SOURCE_CONFIG:-}" ]; then
    mkdir -p "$destination/.cargo"
    cp "$SOURCE_CONFIG" "$destination/.cargo/config.toml"
  fi
  mkdir -p "$destination/target/release"
  printf '%s\n' '#!/bin/sh' 'echo "atp 0.0.1"' > "$destination/target/release/atp"
  chmod 0755 "$destination/target/release/atp"
elif [ "${1:-}" = -C ]; then
  source_dir="$2"
  case "${3:-}" in
    fetch)
      for argument in "$@"; do revision="$argument"; done
      printf '%s\n' "$revision" > "$source_dir/.git/fetched-rev"
      ;;
    rev-parse)
      if [ -n "${SOURCE_HEAD:-}" ]; then
        printf '%s\n' "$SOURCE_HEAD"
      else
        cat "$source_dir/.git/fetched-rev"
      fi
      ;;
    remote|checkout) : ;;
    *) exit 92 ;;
  esac
else
  exit 92
fi
EOF
cat > "$SOURCE_BIN/rustup" <<'EOF'
#!/bin/sh
exit 0
EOF
cat > "$SOURCE_BIN/rustc" <<'EOF'
#!/bin/sh
printf 'rustc %s\n' "$*" >> "${SOURCE_LOG:?}"
printf 'rustc-toolchain %s\n' "${RUSTUP_TOOLCHAIN-unset}" >> "${SOURCE_LOG:?}"
printf '%s\n' 'rustc 1.99.0 (fake)' "host: ${SOURCE_TEST_HOST:-x86_64-unknown-linux-gnu}"
EOF
cat > "$SOURCE_BIN/cargo" <<'EOF'
#!/bin/sh
case "$PWD" in
  "${SOURCE_TEST_ROOT:?}"/*) : ;;
  *) exit 93 ;;
esac
printf 'cargo %s\n' "$*" >> "${SOURCE_LOG:?}"
printf 'cargo-toolchain %s\n' "${RUSTUP_TOOLCHAIN-unset}" >> "${SOURCE_LOG:?}"
build_home="${CARGO_HOME:-$HOME/.cargo}"
printf 'cargo-home %s\n' "$build_home" >> "${SOURCE_LOG:?}"
if [ -f "$build_home/config.toml" ] && grep -F 'missing-source-test-dependency' "$build_home/config.toml" >/dev/null; then
  echo 'ambient Cargo patch selected a missing dependency' >&2
  exit 96
fi
[ "${SOURCE_CARGO_STATUS:-0}" -eq 0 ] || exit "$SOURCE_CARGO_STATUS"
config_target=""
config_target_dir=""
if [ -f .cargo/config.toml ]; then
  config_target=$(sed -n 's/^target = "\(.*\)"$/\1/p' .cargo/config.toml)
  config_target_dir=$(sed -n 's/^target-dir = "\(.*\)"$/\1/p' .cargo/config.toml)
fi
target="${CARGO_BUILD_TARGET:-$config_target}"
target_dir="${CARGO_TARGET_DIR:-${config_target_dir:-target}}"
previous=""
for argument in "$@"; do
  case "$previous" in
    --target) target="$argument"; previous=""; continue ;;
    --target-dir) target_dir="$argument"; previous=""; continue ;;
  esac
  previous="$argument"
done
binary="$target_dir/${target:+$target/}release/atp"
mkdir -p "$(dirname "$binary")"
cat > "$binary" <<'SCRIPT'
#!/bin/sh
if [ -n "${SOURCE_LOG:-}" ]; then
  printf 'binary-toolchain %s\n' "${RUSTUP_TOOLCHAIN-unset}" >> "$SOURCE_LOG"
fi
case "${1:-}" in
  --version) printf '%s\n' 'atp 1.2.3' ;;
  rq-keygen) printf '%064d\n' 1 ;;
esac
SCRIPT
chmod 0755 "$binary"
EOF
chmod 0755 "$SOURCE_BIN/curl" "$SOURCE_BIN/git" "$SOURCE_BIN/rustup" \
  "$SOURCE_BIN/rustc" "$SOURCE_BIN/cargo"

SOURCE_RELEASE_PIN="1111111111111111111111111111111111111111"

RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
RUN_RUSTUP_TOOLCHAIN=stable
run_installer source-toolchain --source-rev "$SOURCE_RELEASE_PIN" --dest "$TEST_TMP/dest-source-toolchain" --verify --no-skill --force
expect_rc 0 "source toolchain override"
for stage in rustc cargo binary; do
  assert_contains "$stage-toolchain unset" "$LAST_SOURCE_LOG"
  if grep -F "$stage-toolchain stable" "$LAST_SOURCE_LOG" >/dev/null; then
    fail "source $stage inherited RUSTUP_TOOLCHAIN instead of using the source pin"
  fi
done
pass "source installs clear inherited toolchain selection for host lookup, build and verification"

for cache_mode in default explicit; do
  for config_name in config config.toml; do
    for entry_kind in file symlink; do
      label="source-cache-$cache_mode-$config_name-$entry_kind"
      cache="$TEST_TMP/home-$label/.cache/atp-build-cargo-home"
      if [ "$cache_mode" = explicit ]; then
        cache="$TEST_TMP/explicit-$label"
        RUN_ATP_BUILD_CARGO_HOME="$cache"
      fi
      mkdir -p "$cache"
      if [ "$entry_kind" = symlink ]; then
        ln -s missing-config "$cache/$config_name"
      else
        printf '[net]\noffline = true\n' > "$cache/$config_name"
      fi
      dest="$TEST_TMP/dest-$label"
      mkdir -p "$dest"
      make_binary "$dest/atp" 0.1.0 0
      before=$(sha256_file "$dest/atp")
      RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
      run_installer "$label" --source-rev "$SOURCE_RELEASE_PIN" --dest "$dest" --no-skill --force
      expect_rc 1 "$label"
      assert_contains "$cache/$config_name" "$LAST_OUTPUT"
      assert_contains ATP_BUILD_CARGO_HOME "$LAST_OUTPUT"
      if grep -E '^(rustc|cargo) ' "$LAST_SOURCE_LOG" >/dev/null; then fail "$label invoked the Rust toolchain"; fi
      [ "$(sha256_file "$dest/atp")" = "$before" ] || fail "$label replaced the installed binary"
      if [ "$entry_kind" = symlink ]; then
        [ "$(readlink "$cache/$config_name")" = missing-config ] || fail "$label modified the symlink"
      else
        assert_contains "offline = true" "$cache/$config_name"
      fi
    done
  done
  pass "$cache_mode source caches reject config files and dangling symlinks and preserve existing installations"
done

for config_name in config config.toml; do
  label="source-ancestor-$config_name"
  ancestor="$TEST_TMP/tmp-$label"
  mkdir -p "$ancestor/.cargo"
  ln -s missing-config "$ancestor/.cargo/$config_name"
  dest="$TEST_TMP/dest-$label"
  mkdir -p "$dest"
  make_binary "$dest/atp" 0.1.0 0
  before=$(sha256_file "$dest/atp")
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  run_installer "$label" --source-rev "$SOURCE_RELEASE_PIN" --dest "$dest" --no-skill --force
  expect_rc 1 "$label"
  assert_contains "$ancestor/.cargo/$config_name" "$LAST_OUTPUT"
  assert_contains TMPDIR "$LAST_OUTPUT"
  if grep -E '^(rustc|cargo) ' "$LAST_SOURCE_LOG" >/dev/null; then fail "$label invoked the Rust toolchain"; fi
  [ -L "$ancestor/.cargo/$config_name" ] || fail "$label removed the ambient config"
  [ "$(sha256_file "$dest/atp")" = "$before" ] || fail "$label replaced the installed binary"
done
pass "source installs reject ancestor Cargo config before invoking the toolchain"
LOCAL_SOURCE_PIN=$(tr -d '[:space:]' < "$REPO_ROOT/UPSTREAM_REV")
[ "$SOURCE_RELEASE_PIN" != "$LOCAL_SOURCE_PIN" ] || fail "release pin fixture must differ from local pin"
RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
RUN_SOURCE_PIN="$SOURCE_RELEASE_PIN"
RUN_CARGO_TARGET_DIR="$TEST_TMP/redirected source artifacts"
RUN_CARGO_BUILD_TARGET="aarch64-unknown-linux-gnu"
RUN_CARGO_HOME="$TEST_TMP/ambient-cargo-home"
mkdir -p "$RUN_CARGO_HOME"
printf '[patch.crates-io]\nserde = { path = "missing-source-test-dependency" }\n' > "$RUN_CARGO_HOME/config.toml"
ambient_config_sha=$(sha256_file "$RUN_CARGO_HOME/config.toml")
dest="$TEST_TMP/dest-source-versioned"
run_installer source-versioned --from-source --version v1.2.3 --dest "$dest" --verify --no-skill --force
expect_rc 0 "versioned source install"
[ "$("$dest/atp" --version)" = "atp 1.2.3" ] || fail "source install selected a stale artifact"
assert_contains "/v1.2.3/UPSTREAM_REV" "$LAST_NETWORK_LOG"
assert_contains "fetch -q --depth 1 origin $SOURCE_RELEASE_PIN" "$LAST_SOURCE_LOG"
assert_contains "--target x86_64-unknown-linux-gnu" "$LAST_SOURCE_LOG"
assert_contains "--target-dir $TEST_TMP/tmp-source-versioned/" "$LAST_SOURCE_LOG"
[ ! -e "$TEST_TMP/redirected source artifacts" ] || fail "source build used inherited output directory"
if grep -F "$LOCAL_SOURCE_PIN" "$LAST_SOURCE_LOG" >/dev/null 2>&1; then
  fail "versioned source install fetched the unrelated local pin"
fi
assert_contains "--features atp-cli --target-dir" "$LAST_SOURCE_LOG"
assert_contains "cargo-home $TEST_TMP/home-source-versioned/.cache/atp-build-cargo-home" "$LAST_SOURCE_LOG"
[ "$(sha256_file "$TEST_TMP/ambient-cargo-home/config.toml")" = "$ambient_config_sha" ] || fail "source install changed the user's Cargo configuration"
pass "versioned source install uses the release pin and isolates ambient Cargo configuration"

# An explicit source rebuild cannot be satisfied by a same-version executable.
before=$(sha256_file "$dest/atp")
RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
RUN_SOURCE_PIN="$SOURCE_RELEASE_PIN"
RUN_SOURCE_CARGO_STATUS=17
run_installer source-same-version-failure --from-source --version v1.2.3 --dest "$dest" --no-skill
expect_rc 17 "same-version source rebuild failure"
assert_contains "cargo build" "$LAST_SOURCE_LOG"
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "failed same-version rebuild changed the installed binary"
RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
RUN_SOURCE_PIN="$SOURCE_RELEASE_PIN"
run_installer source-same-version --from-source --version v1.2.3 --dest "$dest" --verify --no-skill
expect_rc 0 "same-version source rebuild"
assert_contains "--features atp-cli --target-dir" "$LAST_SOURCE_LOG"
pass "explicit source requests rebuild the same version and preserve it on compilation failure"

dest="$TEST_TMP/dest-source-repair"
mkdir -p "$dest"
cp "$FIXTURES/unusable-existing" "$dest/atp"
RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
run_installer source-repair --source-rev "$SOURCE_RELEASE_PIN" --version v1.2.3 \
  --dest "$dest" --verify --no-skill
expect_rc 0 "source repair with an unusable existing executable"
assert_not_exists "$dest/atp.invoked"
assert_contains "--features atp-cli --target-dir" "$LAST_SOURCE_LOG"
assert_contains "Self-test passed" "$LAST_OUTPUT"
[ "$("$dest/atp" --version)" = "atp 1.2.3" ] || fail "source repair did not install the built binary"
assert_no_network
pass "source replacement skips the old executable and validates the built binary"

for cache_mode in xdg override; do
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  RUN_CARGO_HOME="$TEST_TMP/ambient-cargo-home"
  RUN_XDG_CACHE_HOME="$TEST_TMP/source cache"
  expected_cache="$RUN_XDG_CACHE_HOME/atp-build-cargo-home"
  if [ "$cache_mode" = override ]; then
    RUN_WORKDIR="$TEST_TMP"
    RUN_ATP_BUILD_CARGO_HOME="explicit source cache"
    expected_cache="$TEST_TMP/explicit source cache"
  fi
  run_installer "source-cache-$cache_mode" --source-rev "$SOURCE_RELEASE_PIN" \
    --version v1.2.3 --dest "$TEST_TMP/dest-cache-$cache_mode" --verify --no-skill
  expect_rc 0 "$cache_mode source cache"
  assert_contains "cargo-home $expected_cache" "$LAST_SOURCE_LOG"
  [ -d "$expected_cache" ] || fail "$cache_mode source cache was not created"
  assert_no_network
done
pass "source builds honor XDG cache roots and relative ATP_BUILD_CARGO_HOME overrides"

# The exact revision is authoritative over both an adjacent pin and a release
# tag. No HTTP pin lookup is needed, while the requested binary version remains
# a publication requirement.
RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
run_installer source-exact-revision --source-rev "$SOURCE_RELEASE_PIN" --with-zstd \
  --version v1.2.3 --dest "$dest" --verify --no-skill
expect_rc 0 "explicit source revision"
assert_no_network
assert_contains "fetch -q --depth 1 origin $SOURCE_RELEASE_PIN" "$LAST_SOURCE_LOG"
assert_contains "--features atp-cli,zstd --target-dir" "$LAST_SOURCE_LOG"
before=$(sha256_file "$dest/atp")
RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
run_installer source-exact-version-mismatch --source-rev "$SOURCE_RELEASE_PIN" \
  --version v9.9.9 --dest "$dest" --no-skill
expect_rc 1 "explicit source revision with a mismatched version"
assert_contains "Binary version mismatch" "$LAST_OUTPUT"
assert_no_network
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "source version mismatch changed the installed binary"
pass "explicit source revisions bypass pin lookup and validate the built version before replacement"

pin_case=0
for invalid_pin in main AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA "${SOURCE_RELEASE_PIN}0"; do
  pin_case=$((pin_case + 1))
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  run_installer "source-rev-invalid-$pin_case" --source-rev "$invalid_pin" --dest "$dest" --no-skill
  expect_rc 2 "invalid explicit source revision"
  assert_no_network
  [ ! -s "$LAST_SOURCE_LOG" ] || fail "invalid explicit source revision reached build tools"
done
for source_conflict in offline checksum artifact; do
  conflict_args=()
  case "$source_conflict" in
    offline) conflict_args=(--offline "$FIXTURES/valid.tar.gz") ;;
    checksum) conflict_args=(--checksum "$VALID_SUM") ;;
    artifact) RUN_ARTIFACT_URL="https://invalid.test/atp.tar.gz" ;;
  esac
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  run_installer "source-rev-$source_conflict" --source-rev "$SOURCE_RELEASE_PIN" \
    ${conflict_args[@]+"${conflict_args[@]}"} --dest "$dest" --no-skill
  expect_rc 2 "explicit source revision conflicts with $source_conflict"
  assert_no_network
  [ ! -s "$LAST_SOURCE_LOG" ] || fail "conflicting source revision reached build tools"
done
pass "explicit source revisions reject malformed pins and archive conflicts before networking"

RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
RUN_SOURCE_HEAD="2222222222222222222222222222222222222222"
run_installer source-checkout-mismatch --source-rev "$SOURCE_RELEASE_PIN" --dest "$dest" --no-skill
expect_rc 1 "checked-out source revision mismatch"
assert_contains "Upstream checkout mismatch" "$LAST_OUTPUT"
if grep -E '^(rustc|cargo) ' "$LAST_SOURCE_LOG" >/dev/null; then
  fail "mismatched source revision reached the Rust toolchain"
fi
[ "$(sha256_file "$dest/atp")" = "$before" ] || fail "checkout mismatch changed the installed binary"
pass "a mismatched checkout fails before Rust execution and preserves the installation"

# The executable already has the requested version. The version string does
# not report compiled features, so opting in must still invoke Cargo.
RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
RUN_SOURCE_PIN="$SOURCE_RELEASE_PIN"
custom_skill="$TEST_TMP/home-source-zstd/.codex/skills/atp"
mkdir -p "$custom_skill"
printf 'local skill\n' > "$custom_skill/SKILL.md"
run_installer source-zstd --with-zstd --version v1.2.3 --dest "$dest" --verify --skill
[ "$(cat "$custom_skill/SKILL.md")" = "local skill" ] || fail "codec rebuild replaced an unmanaged skill"
expect_rc 0 "zstd source install"
assert_contains "--features atp-cli,zstd --target-dir" "$LAST_SOURCE_LOG"
assert_contains "fetch -q --depth 1 origin $SOURCE_RELEASE_PIN" "$LAST_SOURCE_LOG"
assert_contains "Self-test passed" "$LAST_OUTPUT"
pass "zstd requests rebuild the pinned CLI even when the same version is installed"

run_installer offline-zstd --with-zstd --offline "$FIXTURES/valid.tar.gz" --dest "$dest"
expect_rc 2 "zstd with offline archive"
assert_contains "--with-zstd requires a source build" "$LAST_OUTPUT"
assert_no_network
RUN_ARTIFACT_URL="https://invalid.test/atp.tar.gz"
run_installer custom-zstd --with-zstd --dest "$dest"
expect_rc 2 "zstd with custom archive"
assert_contains "--with-zstd requires a source build" "$LAST_OUTPUT"
assert_no_network
pass "zstd requests reject conflicting offline and custom archives"

# A same-version prebuilt binary does not advertise its Cargo features.
for profile in local local-first zstd-first; do
  case "$profile" in
    local) options=(--with-local-sync); features=atp-cli,atp-local ;;
    local-first) options=(--with-local-sync --with-zstd); features=atp-cli,zstd,atp-local ;;
    zstd-first) options=(--with-zstd --with-local-sync); features=atp-cli,zstd,atp-local ;;
  esac
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  RUN_SOURCE_PIN="$SOURCE_RELEASE_PIN"
  run_installer "source-features-$profile" "${options[@]}" --version v1.2.3 --dest "$dest" --verify --no-skill
  expect_rc 0 "source profile $profile"
  assert_contains "fetch -q --depth 1 origin $SOURCE_RELEASE_PIN" "$LAST_SOURCE_LOG"
  assert_contains "--features $features --target-dir" "$LAST_SOURCE_LOG"
  assert_contains "Self-test passed" "$LAST_OUTPUT"
done
pass "local sync requests build the pinned CLI, with optional compression in either flag order"

for conflict in offline artifact checksum; do
  case "$conflict" in
    offline) options=(--offline "$FIXTURES/valid.tar.gz") ;;
    artifact) RUN_ARTIFACT_URL="https://invalid.test/atp.tar.gz"; options=() ;;
    checksum) options=(--checksum "$VALID_SUM") ;;
  esac
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  run_installer "local-conflict-$conflict" --with-local-sync \
    ${options[@]+"${options[@]}"} --dest "$dest" --no-skill
  expect_rc 2 "local sync conflicts with $conflict"
  assert_no_network
  [ ! -s "$LAST_SOURCE_LOG" ] || fail "conflicting $conflict reached source build tools"
done
pass "local sync rejects archive inputs before acquisition"

before=$(sha256_file "$dest/atp")
for host in x86_64-unknown-linux-musl aarch64-apple-darwin; do
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  SOURCE_TEST_HOST="$host" run_installer "local-$host" --with-local-sync \
    --source-rev "$SOURCE_RELEASE_PIN" --dest "$dest" --no-skill
  expect_rc 1 "local sync on $host"
  assert_contains "Linux/glibc" "$LAST_OUTPUT"
  if grep -q '^cargo ' "$LAST_SOURCE_LOG"; then fail "attempted unsupported $host build"; fi
  [ "$(sha256_file "$dest/atp")" = "$before" ] || fail "unsupported host replaced atp"
done
pass "local sync preserves an existing install on unsupported Rust hosts"

RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
RUN_SOURCE_CONFIG="$TEST_TMP/source-cargo-config.toml"
cat > "$RUN_SOURCE_CONFIG" <<EOF
[build]
target = "aarch64-unknown-linux-gnu"
target-dir = "$TEST_TMP/redirected-config-artifacts"
EOF
dest="$TEST_TMP/dest-source-local"
run_installer source-local --from-source --dest "$dest" --verify --no-skill --force
expect_rc 0 "unversioned local source install"
[ "$("$dest/atp" --version)" = "atp 1.2.3" ] || fail "source config selected a stale artifact"
assert_contains "fetch -q --depth 1 origin $LOCAL_SOURCE_PIN" "$LAST_SOURCE_LOG"
assert_contains "--target x86_64-unknown-linux-gnu" "$LAST_SOURCE_LOG"
[ ! -e "$TEST_TMP/redirected-config-artifacts" ] || fail "source config redirected build output"
assert_no_network
pass "unversioned checkout install uses its local pin and overrides Cargo configuration"

for source_mode in explicit fallback; do
  dest="$TEST_TMP/dest-source-$source_mode-failure"
  mkdir -p "$dest"
  make_binary "$dest/atp" "0.1.0" 0
  before=$(sha256_file "$dest/atp")
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  RUN_SOURCE_PIN="$SOURCE_RELEASE_PIN"
  RUN_SOURCE_CARGO_STATUS=17
  source_args=(--from-source)
  if [ "$source_mode" = fallback ]; then
    RUN_ARTIFACT_URL="https://invalid.test/atp.tar.gz"
    source_args=()
  fi
  run_installer "source-$source_mode-failure" ${source_args[@]+"${source_args[@]}"} \
    --version v1.2.3 --dest "$dest" --verify --no-skill --force
  expect_rc 17 "$source_mode compilation failure"
  [ "$(sha256_file "$dest/atp")" = "$before" ] || fail "$source_mode compilation failure replaced the existing binary"
  assert_contains "cargo build" "$LAST_SOURCE_LOG"
  if [ "$source_mode" = fallback ]; then
    assert_contains "falling back to build-from-source" "$LAST_OUTPUT"
  fi
  if compgen -G "$dest/.atp.install.*" >/dev/null; then
    fail "$source_mode compilation failure left an install staging file"
  fi
  pass "$source_mode source compilation failure preserves the existing executable"
done

RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
RUN_SOURCE_PIN="$SOURCE_RELEASE_PIN"
RUN_ARTIFACT_URL="https://invalid.test/atp.tar.gz"
dest="$TEST_TMP/dest-source-fallback-success"
mkdir -p "$dest"
make_binary "$dest/atp" "0.1.0" 0
run_installer source-fallback-success --version v1.2.3 --dest "$dest" --verify --no-skill --force
expect_rc 0 "successful source fallback"
[ "$("$dest/atp" --version)" = "atp 1.2.3" ] || fail "source fallback did not install the built executable"
assert_contains "falling back to build-from-source" "$LAST_OUTPUT"
assert_contains "Self-test passed" "$LAST_OUTPUT"
assert_contains "fetch -q --depth 1 origin $SOURCE_RELEASE_PIN" "$LAST_SOURCE_LOG"
pass "download failure can install and verify a successfully built pinned source fallback"

for pin_failure in missing malformed; do
  RUN_PATH="$SOURCE_BIN:$ORIGINAL_PATH"
  if [ "$pin_failure" = malformed ]; then RUN_SOURCE_PIN="not-a-commit"; fi
  dest="$TEST_TMP/dest-source-$pin_failure-pin"
  mkdir -p "$dest"
  make_binary "$dest/atp" "0.1.0" 0
  before=$(sha256_file "$dest/atp")
  run_installer "source-$pin_failure-pin" --from-source --version v1.2.3 --dest "$dest" --no-skill --force
  expect_rc 1 "$pin_failure release pin"
  [ "$(sha256_file "$dest/atp")" = "$before" ] || fail "$pin_failure pin replaced the existing binary"
  [ ! -s "$LAST_SOURCE_LOG" ] || fail "$pin_failure pin reached git or cargo"
  assert_contains "/v1.2.3/UPSTREAM_REV" "$LAST_NETWORK_LOG"
  pass "$pin_failure release pin fails before fetching or building and preserves the installation"
done

printf 'PASS: %d installer regression groups\n' "$PASS_COUNT"
