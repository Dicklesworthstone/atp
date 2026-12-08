#!/usr/bin/env bash
set -euo pipefail
umask 077

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
REPO_ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
BUILD_HELPER="$SCRIPT_DIR/build-atp.sh"
BASH_BIN="${BASH_BIN:-$(command -v bash)}"
ORIGINAL_PATH="$PATH"
REAL_MV=$(command -v mv)
TEST_TMP=$(mktemp -d "${TMPDIR:-/tmp}/atp-build-tests.XXXXXX")
FAKE_BIN="$TEST_TMP/fake-bin"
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
    printf '%s\n' '--- build helper output ---' >&2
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

assert_not_contains() {
  local needle="$1"
  local file="$2"
  if grep -F -- "$needle" "$file" >/dev/null 2>&1; then
    fail "unexpected '$needle' in $file"
  fi
}

assert_empty_or_missing() {
  local file="$1"
  [ ! -s "$file" ] || fail "expected empty or missing file: $file"
}

assert_no_stage_files() {
  local out_dir="$1"
  if compgen -G "$out_dir/.atp-build.*" >/dev/null; then
    fail "staged build file leaked in $out_dir"
  fi
}

make_existing_binary() {
  local path="$1"
  local version="$2"
  cat > "$path" <<EOF
#!/bin/sh
if [ "\${1:-}" = "--version" ]; then
  printf '%s\n' 'atp $version'
fi
EOF
  chmod 0755 "$path"
}

mkdir -p "$FAKE_BIN"

cat > "$FAKE_BIN/git" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR:?}/git.log"
if [ "${1:-}" = "init" ]; then
  destination="${3:?}"
  case "$destination" in
    "${FAKE_TEST_ROOT:?}"/*) : ;;
    *) printf 'fake git init escaped test root: %s\n' "$destination" >&2; exit 91 ;;
  esac
  mkdir -p "$destination/.git"
  if [ -n "${FAKE_CARGO_CONFIG:-}" ]; then
    mkdir -p "$destination/.cargo"
    cp "$FAKE_CARGO_CONFIG" "$destination/.cargo/config.toml"
  fi
  # A stale binary must never win over the artifact from this build.
  mkdir -p "$destination/target/release"
  printf '%s\n' '#!/bin/sh' 'echo "atp 0.0.1"' > "$destination/target/release/atp"
  chmod 0755 "$destination/target/release/atp"
  exit 0
fi
if [ "${1:-}" = "-C" ]; then
  source_dir="${2:?}"
  command_name="${3:?}"
  case "$command_name" in
    rev-parse) printf '%s\n' "${FAKE_REV:?}" ;;
    remote|fetch|checkout|merge-base) : ;;
    *) printf 'unexpected fake git command: %s\n' "$*" >&2; exit 90 ;;
  esac
  case "$source_dir" in
    "${FAKE_TEST_ROOT:?}"/*) : ;;
    *) printf 'fake git escaped test root: %s\n' "$source_dir" >&2; exit 91 ;;
  esac
  exit 0
fi
printf 'unexpected fake git invocation: %s\n' "$*" >&2
exit 92
EOF

cat > "$FAKE_BIN/cargo" <<'EOF'
#!/bin/sh
case "$PWD" in
  "${FAKE_TEST_ROOT:?}"/*) : ;;
  *) printf 'fake cargo escaped test root: %s\n' "$PWD" >&2; exit 93 ;;
esac
driver=${0##*/}
printf '%s\n' "$*" >> "${FAKE_LOG_DIR:?}/$driver.log"
printf '%s\n' "${RUSTUP_TOOLCHAIN-unset}" > "${FAKE_LOG_DIR:?}/$driver-toolchain"
printf '%s\n' "${CARGO_HOME-unset}" > "${FAKE_LOG_DIR:?}/cargo-home"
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
printf '%s\n' "$target" > "${FAKE_LOG_DIR:?}/built-target"
printf '%s\n' "$target_dir" > "${FAKE_LOG_DIR:?}/built-target-dir"
if [ -n "$target" ]; then
  case "$target" in
    *-windows-*) binary="$target_dir/$target/release/atp.exe" ;;
    *) binary="$target_dir/$target/release/atp" ;;
  esac
else
  case "${FAKE_HOST_TARGET:-x86_64-unknown-linux-gnu}" in
    *-windows-*) binary="$target_dir/release/atp.exe" ;;
    *) binary="$target_dir/release/atp" ;;
  esac
fi
mkdir -p "$(dirname "$binary")"
cat > "$binary" <<SCRIPT
#!/bin/sh
printf '%s\n' "\${RUSTUP_TOOLCHAIN-unset}" > "${FAKE_LOG_DIR:?}/binary-toolchain"
if [ -n "${FAKE_EXEC_MARKER:-}" ]; then
  printf '%s\n' executed > "${FAKE_EXEC_MARKER:-/dev/null}"
fi
if [ "\${1:-}" = "--version" ]; then
  printf '%s\n' '${FAKE_VERSION_TEXT:-atp 9.9.9}'
  exit ${FAKE_VERSION_STATUS:-0}
fi
exit 0
SCRIPT
chmod 0755 "$binary"
EOF

cp "$FAKE_BIN/cargo" "$FAKE_BIN/cross"

cat > "$FAKE_BIN/rustc" <<'EOF'
#!/bin/sh
case "$PWD" in
  "${FAKE_TEST_ROOT:?}"/*) : ;;
  *) printf 'fake rustc escaped test root: %s\n' "$PWD" >&2; exit 94 ;;
esac
printf '%s\n' "$*" >> "${FAKE_LOG_DIR:?}/rustc.log"
printf '%s\n' "${RUSTUP_TOOLCHAIN-unset}" > "${FAKE_LOG_DIR:?}/rustc-toolchain"
printf '%s\n' 'rustc 1.99.0 (fake)' 'binary: rustc' 'commit-hash: fake' \
  'commit-date: 2099-01-01' "host: ${FAKE_HOST_TARGET:-x86_64-unknown-linux-gnu}"
EOF

cat > "$FAKE_BIN/rustup" <<'EOF'
#!/bin/sh
case "$PWD" in
  "${FAKE_TEST_ROOT:?}"/*) : ;;
  *) printf 'fake rustup escaped test root: %s\n' "$PWD" >&2; exit 95 ;;
esac
printf '%s\n' "$*" >> "${FAKE_LOG_DIR:?}/rustup.log"
printf '%s\n' "${RUSTUP_TOOLCHAIN-unset}" > "${FAKE_LOG_DIR:?}/rustup-toolchain"
exit 0
EOF

cat > "$FAKE_BIN/mv" <<'EOF'
#!/bin/sh
printf '%s\n' "$*" >> "${FAKE_LOG_DIR:?}/mv.log"
if [ -n "${FAKE_MV_RACE_DIR:-}" ]; then
  case "$FAKE_MV_RACE_DIR" in
    "${FAKE_TEST_ROOT:?}"/*) : ;;
    *) printf 'fake mv race escaped test root: %s\n' "$FAKE_MV_RACE_DIR" >&2; exit 96 ;;
  esac
  rm -f "$FAKE_MV_RACE_DIR"
  mkdir -p "$FAKE_MV_RACE_DIR"
fi
exec "${REAL_MV:?}" "$@"
EOF

chmod 0755 "$FAKE_BIN/git" "$FAKE_BIN/cargo" "$FAKE_BIN/cross" "$FAKE_BIN/rustc" \
  "$FAKE_BIN/rustup" "$FAKE_BIN/mv"

REV=$(tr -d '[:space:]' < "$REPO_ROOT/UPSTREAM_REV")
RUN_VERSION_STATUS=0
RUN_VERSION_TEXT="atp 9.9.9"
RUN_EXEC_MARKER=""
RUN_HOST_TARGET="x86_64-unknown-linux-gnu"
RUN_MV_RACE_DIR=""
RUN_CROSS_DRIVER="$FAKE_BIN/cross"
RUN_CARGO_TARGET_DIR=""
RUN_CARGO_BUILD_TARGET=""
RUN_CARGO_CONFIG=""
RUN_CARGO_HOME=""
RUN_ATP_BUILD_CARGO_HOME=""
RUN_RUSTUP_TOOLCHAIN=""
RUN_WORKDIR=""
RUN_PINNED=1
LAST_RC=0
LAST_OUTPUT=""
LAST_LOG_DIR=""

run_build() {
  local name="$1"
  shift
  local run_root="$TEST_TMP/run-$name"
  local run_tmp="$run_root/tmp"
  local run_workdir="${RUN_WORKDIR:-$run_root}"
  local pinned_args=()
  if [ "$RUN_PINNED" -eq 1 ]; then pinned_args=(--pinned); fi
  LAST_LOG_DIR="$run_root/logs"
  LAST_OUTPUT="$run_root/output"
  mkdir -p "$run_tmp" "$LAST_LOG_DIR"

  set +e
  (cd "$run_workdir" && env \
    HOME="$run_root/home" \
    TMPDIR="$run_tmp" \
    PATH="$FAKE_BIN:$ORIGINAL_PATH" \
    UPSTREAM_REPO="https://invalid.test/asupersync" \
    FAKE_LOG_DIR="$LAST_LOG_DIR" \
    FAKE_REV="$REV" \
    FAKE_TEST_ROOT="$TEST_TMP" \
    FAKE_VERSION_STATUS="$RUN_VERSION_STATUS" \
    FAKE_VERSION_TEXT="$RUN_VERSION_TEXT" \
    FAKE_EXEC_MARKER="$RUN_EXEC_MARKER" \
    FAKE_HOST_TARGET="$RUN_HOST_TARGET" \
    FAKE_MV_RACE_DIR="$RUN_MV_RACE_DIR" \
    FAKE_CARGO_CONFIG="$RUN_CARGO_CONFIG" \
    CARGO_HOME="$RUN_CARGO_HOME" \
    ATP_BUILD_CARGO_HOME="$RUN_ATP_BUILD_CARGO_HOME" \
    XDG_CACHE_HOME="" \
    RUSTUP_TOOLCHAIN="$RUN_RUSTUP_TOOLCHAIN" \
    CARGO_TARGET_DIR="$RUN_CARGO_TARGET_DIR" \
    CARGO_BUILD_TARGET="$RUN_CARGO_BUILD_TARGET" \
    ATP_CROSS_DRIVER="$RUN_CROSS_DRIVER" \
    REAL_MV="$REAL_MV" \
    "$BASH_BIN" "$BUILD_HELPER" ${pinned_args[@]+"${pinned_args[@]}"} "$@") > "$LAST_OUTPUT" 2>&1
  LAST_RC=$?
  set -e

  RUN_VERSION_STATUS=0
  RUN_VERSION_TEXT="atp 9.9.9"
  RUN_EXEC_MARKER=""
  RUN_HOST_TARGET="x86_64-unknown-linux-gnu"
  RUN_MV_RACE_DIR=""
  RUN_CROSS_DRIVER="$FAKE_BIN/cross"
  RUN_CARGO_TARGET_DIR=""
  RUN_CARGO_BUILD_TARGET=""
  RUN_CARGO_CONFIG=""
  RUN_CARGO_HOME=""
  RUN_ATP_BUILD_CARGO_HOME=""
  RUN_RUSTUP_TOOLCHAIN=""
  RUN_WORKDIR=""
  RUN_PINNED=1
}

RUN_RUSTUP_TOOLCHAIN=stable
run_build pinned-toolchain --out "$TEST_TMP/out-pinned-toolchain" --target x86_64-unknown-linux-gnu
expect_rc 0 "pinned source toolchain"
for stage in rustc cargo rustup binary; do
  [ "$(cat "$LAST_LOG_DIR/$stage-toolchain")" = unset ] || \
    fail "pinned $stage inherited RUSTUP_TOOLCHAIN instead of using the source pin"
done
pass "pinned builds clear inherited toolchain selection for discovery, build, target setup and smoke"

RUN_ATP_BUILD_CARGO_HOME="relative build cache"
run_build relative-cache --out "$TEST_TMP/out-relative-cache"
expect_rc 0 "relative build cache"
expected_cache="$TEST_TMP/run-relative-cache/relative build cache"
[ "$(cat "$LAST_LOG_DIR/cargo-home")" = "$expected_cache" ] || fail "relative cache was not normalized before entering the source tree"
[ -d "$expected_cache" ] || fail "relative cache was not created in the caller directory"
pass "relative build cache resolves in the caller directory and reaches Cargo as an absolute path"

for cache_mode in default explicit; do
  for config_name in config config.toml; do
    for entry_kind in file symlink; do
      label="cache-$cache_mode-$config_name-$entry_kind"
      cache="$TEST_TMP/run-$label/home/.cache/atp-build-cargo-home"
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
      out_dir="$TEST_TMP/out-$label"
      mkdir -p "$out_dir"
      make_existing_binary "$out_dir/atp" 0.1.0
      cp "$out_dir/atp" "$TEST_TMP/old-$label"
      run_build "$label" --out "$out_dir"
      expect_rc 1 "$label"
      assert_contains "ATP_BUILD_CARGO_HOME" "$LAST_OUTPUT"
      assert_contains "$cache/$config_name" "$LAST_OUTPUT"
      assert_empty_or_missing "$LAST_LOG_DIR/cargo.log"
      assert_empty_or_missing "$LAST_LOG_DIR/rustc.log"
      cmp "$out_dir/atp" "$TEST_TMP/old-$label" >/dev/null || fail "$label replaced the installed binary"
      if [ "$entry_kind" = symlink ]; then
        [ "$(readlink "$cache/$config_name")" = missing-config ] || fail "$label modified the symlink"
      else
        assert_contains "offline = true" "$cache/$config_name"
      fi
      assert_no_stage_files "$out_dir"
    done
  done
  pass "$cache_mode build caches refuse config files and dangling symlinks without changing them or the installed binary"
done

for config_name in config config.toml; do
  label="ancestor-$config_name"
  ancestor="$TEST_TMP/run-$label/tmp"
  mkdir -p "$ancestor/.cargo"
  ln -s missing-config "$ancestor/.cargo/$config_name"
  out_dir="$TEST_TMP/out-$label"
  mkdir -p "$out_dir"
  make_existing_binary "$out_dir/atp" 0.1.0
  cp "$out_dir/atp" "$TEST_TMP/old-$label"
  run_build "$label" --out "$out_dir"
  expect_rc 1 "$label"
  assert_contains "$ancestor/.cargo/$config_name" "$LAST_OUTPUT"
  assert_contains TMPDIR "$LAST_OUTPUT"
  assert_empty_or_missing "$LAST_LOG_DIR/cargo.log"
  assert_empty_or_missing "$LAST_LOG_DIR/rustc.log"
  [ -L "$ancestor/.cargo/$config_name" ] || fail "$label removed the ambient config"
  cmp "$out_dir/atp" "$TEST_TMP/old-$label" >/dev/null || fail "$label replaced the installed binary"
done
pass "pinned builds reject ambient ancestor Cargo config before invoking the toolchain"

development_repo="$TEST_TMP/development-repo"
mkdir -p "$development_repo/scripts" "$development_repo/upstream/.git" "$development_repo/.cargo" "$development_repo/cargo-home"
cp "$BUILD_HELPER" "$development_repo/scripts/build-atp.sh"
cp "$REPO_ROOT/UPSTREAM_REV" "$development_repo/UPSTREAM_REV"
printf '[net]\noffline = true\n' > "$development_repo/.cargo/config.toml"
RUN_PINNED=0
RUN_CARGO_HOME="$development_repo/cargo-home"
RUN_RUSTUP_TOOLCHAIN=stable
BUILD_HELPER="$development_repo/scripts/build-atp.sh" run_build local-development --out "$TEST_TMP/out-development"
expect_rc 0 "local development override"
assert_contains "building from local upstream checkout" "$LAST_OUTPUT"
[ "$(cat "$LAST_LOG_DIR/cargo-home")" = "$development_repo/cargo-home" ] || fail "local build replaced Cargo home"
for stage in rustc cargo binary; do
  [ "$(cat "$LAST_LOG_DIR/$stage-toolchain")" = stable ] || fail "local $stage lost the developer's toolchain override"
done
assert_empty_or_missing "$LAST_LOG_DIR/git.log"
pass "local-upstream development builds retain intentional configuration and toolchain overrides"

out_dir="$TEST_TMP/out-native-failure"
mkdir -p "$out_dir"
make_existing_binary "$out_dir/atp" "0.1.0"
cp "$out_dir/atp" "$TEST_TMP/native-failure-old"
RUN_VERSION_STATUS=42
RUN_VERSION_TEXT="atp 9.9.9"
run_build native-version-failure --out "$out_dir"
expect_rc 42 "native staged --version failure"
cmp "$out_dir/atp" "$TEST_TMP/native-failure-old" >/dev/null || \
  fail "native smoke failure replaced the existing binary"
[ ! -s "$LAST_LOG_DIR/mv.log" ] || fail "native smoke failure reached final mv"
assert_no_stage_files "$out_dir"
pass "native staged --version failure preserves the existing output"

out_dir="$TEST_TMP/out-native-success"
mkdir -p "$out_dir"
make_existing_binary "$out_dir/atp" "0.1.0"
cp "$out_dir/atp" "$TEST_TMP/native-success-old"
RUN_VERSION_STATUS=0
RUN_VERSION_TEXT="atp 9.9.9"
run_build native-success --out "$out_dir"
expect_rc 0 "native successful build"
[ "$("$out_dir/atp" --version)" = "atp 9.9.9" ] || fail "native binary was not replaced"
if cmp "$out_dir/atp" "$TEST_TMP/native-success-old" >/dev/null; then
  fail "native success left the old binary in place"
fi
assert_contains "/.atp-build." "$LAST_LOG_DIR/mv.log"
assert_contains "$out_dir/atp" "$LAST_LOG_DIR/mv.log"
assert_no_stage_files "$out_dir"
assert_contains "--features atp-cli --target-dir" "$LAST_LOG_DIR/cargo.log"
pass "successful native smoke atomically replaces the output"

run_build native-zstd --with-zstd --out "$TEST_TMP/out-zstd"
expect_rc 0 "native zstd build"
assert_contains "--features atp-cli,zstd --target-dir" "$LAST_LOG_DIR/cargo.log"
pass "zstd build enables both the CLI and transfer codec"

for profile in local local-first zstd-first; do
  case "$profile" in
    local) options=(--with-local-sync); features=atp-cli,atp-local ;;
    local-first) options=(--with-local-sync --with-zstd); features=atp-cli,zstd,atp-local ;;
    zstd-first) options=(--with-zstd --with-local-sync); features=atp-cli,zstd,atp-local ;;
  esac
  out_dir="$TEST_TMP/out-$profile"
  run_build "$profile" "${options[@]}" --out "$out_dir"
  expect_rc 0 "build profile $profile"
  assert_contains "--features $features --target-dir" "$LAST_LOG_DIR/cargo.log"
  [ "$("$out_dir/atp" --version)" = "atp 9.9.9" ] || fail "$profile build did not install its binary"
done
pass "local sync builds enable the CLI and optional compression in either flag order"

run_build local-gnu-cross --with-local-sync --target aarch64-unknown-linux-gnu --out "$TEST_TMP/out-local-gnu-cross"
expect_rc 0 "local sync on a supported GNU cross target"
assert_contains "--features atp-cli,atp-local --target-dir" "$LAST_LOG_DIR/cross.log"
assert_contains "--target aarch64-unknown-linux-gnu" "$LAST_LOG_DIR/cross.log"
pass "local sync can be cross-built for a supported Linux/glibc target"

for target in x86_64-unknown-linux-musl aarch64-apple-darwin; do
  for mode in native explicit; do
    options=()
    if [ "$mode" = native ]; then RUN_HOST_TARGET="$target"; else options=(--target "$target"); fi
    out_dir="$TEST_TMP/out-local-$mode-$target"
    run_build "local-$mode-$target" --with-local-sync ${options[@]+"${options[@]}"} --out "$out_dir"
    expect_rc 1 "local sync on $mode $target"
    assert_contains "Linux/glibc" "$LAST_OUTPUT"
    assert_empty_or_missing "$LAST_LOG_DIR/cargo.log"
    assert_empty_or_missing "$LAST_LOG_DIR/cross.log"
    [ ! -e "$out_dir/atp" ] || fail "unsupported $target binary was installed"
  done
done
pass "local sync refuses non-glibc and non-Linux build targets before compiling"

for defaults in environment config; do
  out_dir="$TEST_TMP/out-$defaults-defaults"
  redirected_dir="$TEST_TMP/redirected $defaults artifacts"
  if [ "$defaults" = environment ]; then
    RUN_CARGO_TARGET_DIR="$redirected_dir"
    RUN_CARGO_BUILD_TARGET="aarch64-unknown-linux-gnu"
  else
    RUN_CARGO_CONFIG="$TEST_TMP/cargo-defaults.toml"
    cat > "$RUN_CARGO_CONFIG" <<EOF
[build]
target = "aarch64-unknown-linux-gnu"
target-dir = "$redirected_dir"
EOF
  fi
  run_build "$defaults-defaults" --out "$out_dir"
  expect_rc 0 "$defaults Cargo defaults"
  [ "$("$out_dir/atp" --version)" = "atp 9.9.9" ] || fail "$defaults defaults installed a stale binary"
  [ "$(cat "$LAST_LOG_DIR/built-target")" = x86_64-unknown-linux-gnu ] || \
    fail "$defaults defaults redirected the native target"
  case "$(cat "$LAST_LOG_DIR/built-target-dir")" in
    "$TEST_TMP"/run-*/tmp/atp-upstream.*/asupersync/target) : ;;
    *) fail "$defaults defaults redirected the output directory" ;;
  esac
  [ ! -e "$redirected_dir" ] || fail "$defaults defaults wrote outside the source build directory"
  assert_no_stage_files "$out_dir"
  pass "$defaults Cargo defaults cannot redirect native builds or select stale artifacts"
done

out_dir="$TEST_TMP/out-native-explicit-target"
mkdir -p "$out_dir"
make_existing_binary "$out_dir/atp" "0.1.0"
native_target_marker="$TEST_TMP/native-target-executed"
RUN_VERSION_TEXT="atp 9.9.8"
RUN_EXEC_MARKER="$native_target_marker"
run_build native-explicit-target --out "$out_dir" --target x86_64-unknown-linux-gnu
expect_rc 0 "explicit native target build"
[ -f "$native_target_marker" ] || fail "explicit native target skipped its runtime smoke test"
[ "$("$out_dir/atp" --version)" = "atp 9.9.8" ] || fail "explicit native target was not installed"
assert_contains "target add x86_64-unknown-linux-gnu" "$LAST_LOG_DIR/rustup.log"
assert_contains "--target x86_64-unknown-linux-gnu" "$LAST_LOG_DIR/cargo.log"
assert_empty_or_missing "$LAST_LOG_DIR/cross.log"
assert_not_contains "runtime smoke test skipped" "$LAST_OUTPUT"
assert_no_stage_files "$out_dir"
pass "explicit host target stays on cargo and runs native smoke"

for native_target in \
  aarch64-unknown-linux-gnu \
  aarch64-unknown-linux-musl \
  x86_64-unknown-linux-musl
do
  for target_mode in default explicit; do
    out_dir="$TEST_TMP/out-native-$native_target-$target_mode"
    mkdir -p "$out_dir"
    make_existing_binary "$out_dir/atp" "0.1.0"
    native_marker="$TEST_TMP/native-$native_target-$target_mode-executed"
    RUN_HOST_TARGET="$native_target"
    RUN_CROSS_DRIVER="missing-atp-cross-driver"
    RUN_EXEC_MARKER="$native_marker"
    RUN_VERSION_TEXT="atp 9.9.8"
    if [ "$target_mode" = explicit ]; then
      run_build "native-$native_target-$target_mode" --out "$out_dir" --target "$native_target"
    else
      run_build "native-$native_target-$target_mode" --out "$out_dir"
    fi
    expect_rc 0 "$native_target $target_mode host build without cross"
    [ -f "$native_marker" ] || fail "$native_target $target_mode build skipped native smoke"
    [ "$("$out_dir/atp" --version)" = "atp 9.9.8" ] || fail "$native_target native binary was not installed"
    [ "$(cat "$LAST_LOG_DIR/built-target")" = "$native_target" ] || fail "native target was overridden"
    assert_contains "--target $native_target" "$LAST_LOG_DIR/cargo.log"
    assert_empty_or_missing "$LAST_LOG_DIR/cross.log"
    assert_not_contains "runtime smoke test skipped" "$LAST_OUTPUT"
    if [ "$target_mode" = explicit ]; then
      assert_contains "target add $native_target" "$LAST_LOG_DIR/rustup.log"
    else
      assert_empty_or_missing "$LAST_LOG_DIR/rustup.log"
    fi
    assert_no_stage_files "$out_dir"
    pass "$native_target $target_mode host build uses cargo without requiring cross"
  done
done

out_dir="$TEST_TMP/out-directory-target"
mkdir -p "$out_dir/atp"
printf '%s\n' keep > "$out_dir/atp/sentinel"
run_build directory-target --out "$out_dir"
expect_rc 1 "directory output target"
assert_contains "output path is a directory" "$LAST_OUTPUT"
[ -f "$out_dir/atp/sentinel" ] || fail "directory output target was mutated"
[ ! -s "$LAST_LOG_DIR/mv.log" ] || fail "directory output target reached mv"
assert_no_stage_files "$out_dir"
pass "existing directory output is rejected and preserved"

out_dir="$TEST_TMP/out-symlink-directory-target"
mkdir -p "$out_dir/actual-directory"
printf '%s\n' keep > "$out_dir/actual-directory/sentinel"
ln -s actual-directory "$out_dir/atp"
run_build symlink-directory-target --out "$out_dir"
expect_rc 1 "symlink-to-directory output target"
assert_contains "output path is a directory" "$LAST_OUTPUT"
[ -L "$out_dir/atp" ] || fail "symlink-to-directory output was replaced"
[ -f "$out_dir/actual-directory/sentinel" ] || fail "symlink target was mutated"
[ ! -s "$LAST_LOG_DIR/mv.log" ] || fail "symlink-to-directory output reached mv"
assert_no_stage_files "$out_dir"
pass "symlink-to-directory output is rejected and preserved"

out_dir="$TEST_TMP/out-directory-race"
mkdir -p "$out_dir"
make_existing_binary "$out_dir/atp" "0.1.0"
RUN_MV_RACE_DIR="$out_dir/atp"
run_build directory-race --out "$out_dir"
expect_rc 1 "directory output race"
assert_contains "output path became a directory during install" "$LAST_OUTPUT"
[ -d "$out_dir/atp" ] || fail "injected directory race did not create the destination directory"
if compgen -G "$out_dir/atp/.atp-build.*" >/dev/null; then
  fail "directory race leaked the staged binary inside the destination directory"
fi
assert_no_stage_files "$out_dir"
pass "concurrent directory replacement fails without reporting a false install"

for cross_target in \
  x86_64-unknown-linux-musl \
  aarch64-unknown-linux-gnu \
  aarch64-unknown-linux-musl
do
  case "$cross_target" in
    x86_64-unknown-linux-musl) cross_label="x86-musl" ;;
    aarch64-unknown-linux-gnu) cross_label="arm-gnu" ;;
    aarch64-unknown-linux-musl) cross_label="arm-musl" ;;
  esac
  out_dir="$TEST_TMP/out-cross-$cross_label"
  mkdir -p "$out_dir"
  make_existing_binary "$out_dir/atp" "0.1.0"
  cross_marker="$TEST_TMP/cross-$cross_label-executed"
  RUN_VERSION_STATUS=97
  RUN_VERSION_TEXT="atp 8.8.8-$cross_label"
  RUN_EXEC_MARKER="$cross_marker"
  RUN_CARGO_TARGET_DIR="$TEST_TMP/redirected-cross-$cross_label"
  RUN_CARGO_BUILD_TARGET="x86_64-pc-windows-msvc"
  run_build "cross-$cross_label" --out "$out_dir" --target "$cross_target"
  expect_rc 0 "$cross_target build"
  assert_contains "runtime smoke test skipped" "$LAST_OUTPUT"
  [ ! -e "$cross_marker" ] || fail "$cross_target binary was executed"
  [ -x "$out_dir/atp" ] || fail "$cross_target binary was not installed"
  assert_contains "atp 8.8.8-$cross_label" "$out_dir/atp"
  assert_contains "--target $cross_target" "$LAST_LOG_DIR/cross.log"
  [ "$(cat "$LAST_LOG_DIR/built-target")" = "$cross_target" ] || fail "explicit target was overridden"
  [ ! -e "$TEST_TMP/redirected-cross-$cross_label" ] || fail "cross build used inherited output directory"
  assert_empty_or_missing "$LAST_LOG_DIR/cargo.log"
  assert_empty_or_missing "$LAST_LOG_DIR/rustup.log"
  assert_contains "/.atp-build." "$LAST_LOG_DIR/mv.log"
  assert_no_stage_files "$out_dir"
  pass "$cross_target uses cross, skips execution, and installs atomically"
done

out_dir="$TEST_TMP/out-missing-cross-driver"
mkdir -p "$out_dir"
make_existing_binary "$out_dir/atp" "0.1.0"
cp "$out_dir/atp" "$TEST_TMP/missing-cross-driver-old"
RUN_CROSS_DRIVER="missing-atp-cross-driver"
run_build missing-cross-driver --out "$out_dir" --target aarch64-unknown-linux-gnu
expect_rc 1 "missing cross driver"
assert_contains "required build driver not found" "$LAST_OUTPUT"
cmp "$out_dir/atp" "$TEST_TMP/missing-cross-driver-old" >/dev/null || \
  fail "missing cross driver replaced the existing output"
assert_empty_or_missing "$LAST_LOG_DIR/cargo.log"
assert_empty_or_missing "$LAST_LOG_DIR/cross.log"
assert_empty_or_missing "$LAST_LOG_DIR/rustup.log"
assert_empty_or_missing "$LAST_LOG_DIR/mv.log"
assert_no_stage_files "$out_dir"
pass "missing cross driver fails before build and preserves existing output"

out_dir="$TEST_TMP/out-windows-target"
mkdir -p "$out_dir"
make_existing_binary "$out_dir/atp.exe" "0.1.0"
cp "$out_dir/atp.exe" "$TEST_TMP/windows-target-old"
windows_marker="$TEST_TMP/windows-executed"
RUN_HOST_TARGET="x86_64-pc-windows-msvc"
RUN_VERSION_STATUS=0
RUN_VERSION_TEXT="atp 7.7.7"
RUN_EXEC_MARKER="$windows_marker"
run_build windows-target --out "$out_dir" --target x86_64-pc-windows-msvc
expect_rc 0 "Windows target build"
[ -f "$windows_marker" ] || fail "native Windows binary skipped its runtime smoke test"
assert_not_contains "runtime smoke test skipped" "$LAST_OUTPUT"
[ -x "$out_dir/atp.exe" ] || fail "Windows binary was not installed with its .exe suffix"
[ ! -e "$out_dir/atp" ] || fail "Windows build created an extensionless output"
if cmp "$out_dir/atp.exe" "$TEST_TMP/windows-target-old" >/dev/null; then
  fail "Windows success left the old binary in place"
fi
assert_contains "atp 7.7.7" "$out_dir/atp.exe"
assert_contains "target add x86_64-pc-windows-msvc" "$LAST_LOG_DIR/rustup.log"
assert_contains "--target x86_64-pc-windows-msvc" "$LAST_LOG_DIR/cargo.log"
assert_contains "/.atp-build." "$LAST_LOG_DIR/mv.log"
assert_contains "$out_dir/atp.exe" "$LAST_LOG_DIR/mv.log"
assert_empty_or_missing "$LAST_LOG_DIR/cross.log"
assert_no_stage_files "$out_dir"
pass "native Windows target smokes, preserves .exe naming, and installs atomically"

for git_log in "$TEST_TMP"/run-*/logs/git.log; do
  if grep -F -- "$REPO_ROOT/upstream" "$git_log" >/dev/null 2>&1; then
    fail "fake build touched the real upstream checkout"
  fi
done
pass "all builds used fake pinned clones under the sandbox"

printf 'PASS: %d build helper regression groups\n' "$PASS_COUNT"
