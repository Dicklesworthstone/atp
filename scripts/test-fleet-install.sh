#!/usr/bin/env bash
# Exercise remote routing and installer payloads using fake SSH and downloads.
set -euo pipefail
fleet=$(cd "$(dirname "$0")/../skills/atp/scripts" && pwd)/fleet-install.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" PATH="$work/bin:$PATH"
export ATP_FLEET_TEST_WORK="$work"
export ATP_TEST_POWERSHELL="${ATP_TEST_POWERSHELL:-$(command -v pwsh || true)}"
mkdir -p "$work/bin" "$HOME/.ssh" "$HOME/.local/bin"
cat >"$HOME/.ssh/config" <<'CONFIG'
Host=alpha beta # a comment
Host alpha
Host staging-* !excluded box[12]
CONFIG
cat >"$work/bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -eu
while [ "$1" != -- ]; do shift; done
shift
host=$1; shift
printf '%s\n' "$host" >> "$ATP_FLEET_TEST_WORK/ssh.calls"
case "$host" in
  offline) exit 255 ;;
  bsd) echo FreeBSD; exit 0 ;;
  win*)
    if [ "$1" = 'uname -s' ]; then
      [ "$host" = win-msys ] || exit 1
      printf 'MINGW64_NT-10.0-26100\r\n'; exit 0
    fi
    if [ "$1" = 'cmd.exe /c ver' ]; then
      printf 'Microsoft Windows [Version 10.0]\r\n'; exit 0
    fi
    prefix='powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand '
    [[ "$1" == "$prefix"* ]] && [ "$#" -eq 1 ]
    payload="$ATP_FLEET_TEST_WORK/$host.ps1"
    if [ "$host" = win-bundle-exec ]; then
      ATP_FIXTURE_HOST="$host" "$ATP_TEST_POWERSHELL" -NoLogo -NoProfile -NonInteractive -EncodedCommand "${1#"$prefix"}"
      exit $?
    fi
    if [ "$host" = win-bundle ]; then
      carrier="$ATP_FLEET_TEST_WORK/windows-carrier.zip"
      cat > "$carrier"
      python3 - "${1#"$prefix"}" "$carrier" "$ATP_FLEET_TEST_WORK/offline bundle" <<'PY'
import base64
import hashlib
from pathlib import Path
import sys
from zipfile import ZipFile

encoded, carrier, directory = sys.argv[1:]
assert len(encoded) + 66 < 8191
source = base64.b64decode(encoded, validate=True).decode("utf-16-le")
assert source.startswith("$tag = 'v0.3.8'\n")
assert "Invoke-WebRequest" not in source
assert "[Console]::OpenStandardInput().CopyTo($file)" in source
assert "-Offline $archive -Version $tag" in source and "-Force -Quiet -Verify" in source
archive = "atp-x86_64-pc-windows-msvc.zip"
with ZipFile(carrier) as outer:
    assert set(outer.namelist()) == {"install.ps1", "SHA256SUMS", archive}
    assert outer.read("install.ps1").startswith(b"#Requires -Version 5.1")
    assert outer.read(archive) == (Path(directory) / archive).read_bytes()
    digest = hashlib.sha256(outer.read(archive)).hexdigest()
    assert f"{digest}  {archive}\n" in outer.read("SHA256SUMS").decode()
PY
      printf 'atp 0.3.8\r\n'; exit 0
    fi
    python3 - "${1#"$prefix"}" "$payload" "$host" <<'PY'
import base64
import pathlib
import sys

encoded, destination, host = sys.argv[1:]
# Windows OpenSSH commonly launches through cmd.exe's 8191-character limit.
assert len(encoded) + len('powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand ') < 8191
source = base64.b64decode(encoded, validate=True).decode('utf-16-le')
ref = 'main' if host == 'win-latest' else '1df65ca1f483418ccdf9c6c977184a83df4df531'
assert source.startswith("$tag = 'v0.3.8'\n$ref = '" + ref + "'\n")
assert 'Quiet = $true; Verify = $true' in source
assert "Join-Path $atpProfile '.local\\bin'" in source
assert 'https://raw.githubusercontent.com/Dicklesworthstone/atp/$ref/install.ps1' in source
assert source.index('Invoke-WebRequest') < source.index('[scriptblock]::Create')
pathlib.Path(destination).write_text(source, encoding='utf-8')
PY
    if [ -n "$ATP_TEST_POWERSHELL" ]; then
      ATP_FIXTURE_HOST="$host" "$ATP_TEST_POWERSHELL" -NoLogo -NoProfile -NonInteractive \
        -File "$ATP_FLEET_TEST_WORK/windows-fixture.ps1" "$payload"
      exit $?
    fi
    # Without PowerShell, still check routing, encoding and failure aggregation.
    case "$host" in
      win-interrupted|win-empty|win-install-exit|win-arm64|win-stale|win-badversion|win-version-exit)
        echo 'simulated Windows failure' >&2; exit 1 ;;
    esac
    printf 'atp 0.3.8\r\n'; exit 0 ;;
esac
if [ "$1" = 'uname -s' ]; then
  if [ "$host" = 'bundle-mac' ]; then echo Darwin; else echo Linux; fi
  exit 0
fi
if [ "$1" = 'uname -m' ]; then
  case "$host" in
    bundle-mac) echo arm64 ;;
    bundle-arm) echo aarch64 ;;
    *) echo x86_64 ;;
  esac
  exit 0
fi
if [ "$host" = 'no-confirmation' ]; then exit 0; fi
ATP_FIXTURE_HOST="$host" bash -c "$1"
SSH
cat >"$work/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
if [ -n "${ATP_TEST_NO_NETWORK:-}" ]; then
  echo called >> "$ATP_FLEET_TEST_WORK/unexpected-network"
  exit 99
fi
if [ -z "${ATP_FIXTURE_HOST:-}" ]; then
  [ "${!#}" = 'https://github.com/Dicklesworthstone/atp/releases/latest' ]
  echo lookup >> "$ATP_FLEET_TEST_WORK/release.calls"
  case "${ATP_TEST_RESOLUTION:-tag}" in
    failure) exit 22 ;;
    tag) echo 'https://github.com/Dicklesworthstone/atp/releases/tag/v0.3.8' ;;
    *) echo "$ATP_TEST_RESOLUTION" ;;
  esac
  exit 0
fi
[ "$1" = '-fsSL' ]
[ "$3" = '-o' ]
case "$ATP_FIXTURE_HOST" in
  interrupted) echo 'exit 0' > "$4"; exit 18 ;;
  empty) : > "$4"; exit 0 ;;
  beta) [ "$2" = 'https://raw.githubusercontent.com/Dicklesworthstone/atp/v0.3.8/install.sh' ] ;;
  alpha) [ "$2" = 'https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh' ] ;;
esac
cat > "$4" <<'INSTALL'
set -eu
[ "$1" = '--dest' ] && [ "$2" = "$HOME/.local/bin" ]
[ "$3 $4 $5" = '--quiet --no-skill --verify' ]
[ "$6 $7" = '--version v0.3.8' ]
v=0.3.8
[ "$ATP_FIXTURE_HOST" != 'stale' ] || v=0.3.7
printf '#!/bin/sh\necho "atp %s"\n' "$v" > "$2/atp"
chmod +x "$2/atp"
INSTALL
CURL
chmod +x "$work/bin/"*
cat > "$work/windows-fixture.ps1" <<'PS'
param([string]$Payload)
$ErrorActionPreference = 'Stop'
function Invoke-WebRequest {
    param([switch]$UseBasicParsing, [int]$TimeoutSec, [string]$ErrorAction, [string]$Uri, [string]$OutFile)
    $expectedRef = if ($env:ATP_FIXTURE_HOST -eq 'win-latest') { 'main' } else { '1df65ca1f483418ccdf9c6c977184a83df4df531' }
    if ($Uri -cne "https://raw.githubusercontent.com/Dicklesworthstone/atp/$expectedRef/install.ps1") {
        throw "Unexpected installer URI: $Uri"
    }
    if (-not $UseBasicParsing -or $TimeoutSec -le 0 -or $ErrorAction -ne 'Stop') {
        throw 'Download must be compatible with PowerShell 5.1, bounded and fail closed'
    }
    if ($env:ATP_FIXTURE_HOST -eq 'win-empty') {
        [IO.File]::WriteAllText($OutFile, '')
        return
    }
    [IO.File]::Copy((Join-Path $env:ATP_FLEET_TEST_WORK 'windows-installer.ps1'), $OutFile, $true)
    if ($env:ATP_FIXTURE_HOST -eq 'win-interrupted') { throw 'Interrupted installer download' }
}
& ([scriptblock]::Create([IO.File]::ReadAllText($Payload)))
PS
cat > "$work/windows-installer.ps1" <<'PS'
param([string]$Dest, [string]$Version = '', [switch]$Quiet, [switch]$Verify)
$expectedDest = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)) '.local\bin'
if ($Dest -cne $expectedDest -or -not $Quiet -or -not $Verify) { throw 'Incorrect Windows installer options' }
if ($Version -cne 'v0.3.8') { throw 'Incorrect Windows installer version' }
[IO.File]::WriteAllText((Join-Path $env:ATP_FLEET_TEST_WORK ("invoked-" + $env:ATP_FIXTURE_HOST)), 'yes')
if ($env:ATP_FIXTURE_HOST -eq 'win-install-exit') { exit 42 }
if ($env:ATP_FIXTURE_HOST -eq 'win-arm64') { throw "Unsupported Windows architecture 'ARM64'" }
PS
# A native process stand-in lets PowerShell exercise LASTEXITCODE and stdout.
cat > "$HOME/.local/bin/atp.exe" <<'EXE'
#!/usr/bin/env bash
[ "$#" -eq 1 ] && [ "$1" = '--version' ] || exit 2
case "$ATP_FIXTURE_HOST" in
  win-stale) echo 'atp 0.3.7' ;;
  win-badversion) echo 'not atp' ;;
  win-version-exit) echo 'atp 0.3.8'; exit 42 ;;
  *) printf 'atp 0.3.8\r\n' ;;
esac
EXE
chmod +x "$HOME/.local/bin/atp.exe"
test "$(bash "$fleet" --list)" = $'alpha\nbeta'
test "$(bash "$fleet" --version 0.3.8 beta)" = $'beta\tOK\tatp 0.3.8'
test "$(bash "$fleet" --version 0.3.8 win-pin win-msys)" = $'win-pin\tOK\tatp 0.3.8\nwin-msys\tOK\tatp 0.3.8'
test ! -e "$work/release.calls"
test "$(bash "$fleet" alpha win-latest)" = $'alpha\tOK\tatp 0.3.8\nwin-latest\tOK\tatp 0.3.8'
test "$(cat "$work/release.calls")" = 'lookup'
for resolution in failure 'https://github.com/Dicklesworthstone/atp/releases/tag/main' \
    'https://example.com/releases/tag/v0.3.8' 'v0.3.8'; do
  : > "$work/ssh.calls"
  if ATP_TEST_RESOLUTION="$resolution" bash "$fleet" --all >/dev/null 2>&1; then
    echo 'invalid latest release lookup incorrectly succeeded' >&2
    exit 1
  fi
  test ! -s "$work/ssh.calls"
done
if rows=$(bash "$fleet" stale no-confirmation alpha); then
  echo 'fleet accepted a stale or unconfirmed latest version' >&2
  exit 1
fi
test "$(printf '%s\n' "$rows" | cut -f1,2)" = $'stale\tFAILED\nno-confirmation\tFAILED\nalpha\tOK'
if rows=$(bash "$fleet" --version v0.3.8 interrupted empty offline stale win-pin beta bsd); then
  echo "mixed fleet incorrectly succeeded" >&2
  exit 1
fi
test "$(printf '%s\n' "$rows" | cut -f1,2)" = $'interrupted\tFAILED\nempty\tFAILED\noffline\tUNREACHABLE\nstale\tFAILED\nwin-pin\tOK\nbeta\tOK\nbsd\tSKIPPED'
if rows=$(bash "$fleet" --version v0.3.8 win-interrupted win-empty win-install-exit win-arm64 win-stale win-badversion win-version-exit win-pin); then
  echo 'Windows failures incorrectly succeeded' >&2
  exit 1
fi
test "$(printf '%s\n' "$rows" | cut -f1,2)" = $'win-interrupted\tFAILED\nwin-empty\tFAILED\nwin-install-exit\tFAILED\nwin-arm64\tFAILED\nwin-stale\tFAILED\nwin-badversion\tFAILED\nwin-version-exit\tFAILED\nwin-pin\tOK'
if [ -n "$ATP_TEST_POWERSHELL" ]; then
  test -f "$work/invoked-win-latest" && test -f "$work/invoked-win-pin" && test -f "$work/invoked-win-msys"
  test ! -e "$work/invoked-win-interrupted" && test ! -e "$work/invoked-win-empty"
  echo 'Generated Windows payload executed under PowerShell with mocked downloads and executables.'
else
  echo 'SKIP: executable Windows payload tests need pwsh (or ATP_TEST_POWERSHELL); routing and encoding checked.'
fi
if bash "$fleet" --all beta >/dev/null 2>&1; then exit 1; fi
if bash "$fleet" --version main beta >/dev/null 2>&1; then exit 1; fi
if bash "$fleet" --version "v0.3.8'; exit 0; '" win-pin >/dev/null 2>&1; then exit 1; fi

# Use the real Unix installer and differently marked executables for each asset.
# An unavailable preferred musl build may fall back to the GNU archive.
bundle="$work/offline bundle"
mkdir -p "$bundle" "$work/fixture"
windows_zip=atp-x86_64-pc-windows-msvc.zip
python3 - "$bundle/$windows_zip" <<'PY'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1], "w") as f:
    f.writestr("atp.exe", bytes(range(256)))
PY
for target in x86_64-unknown-linux-gnu x86_64-unknown-linux-musl aarch64-unknown-linux-gnu aarch64-apple-darwin; do
  cat > "$work/fixture/atp" <<'EXE'
#!/bin/sh
case "$1" in
  --version) echo 'atp 0.3.8' ;;
  rq-keygen) printf '%064d\n' 0 ;;
  *) exit 1 ;;
esac
EXE
  printf '# %s\n' "$target" >> "$work/fixture/atp"
  chmod +x "$work/fixture/atp"
  tar -czf "$bundle/atp-$target.tar.gz" -C "$work/fixture" atp
done
python3 - "$bundle" <<'PY'
import hashlib, pathlib, sys
root = pathlib.Path(sys.argv[1])
with (root / "SHA256SUMS").open("w") as manifest:
    for asset in sorted(root.glob("atp-*")):
        manifest.write(f"{hashlib.sha256(asset.read_bytes()).hexdigest()}  {asset.name}\n")
PY
export ATP_TEST_NO_NETWORK=1
test "$(bash "$fleet" --offline "$bundle" --version 0.3.8 bundle-linux win-bundle)" = $'bundle-linux\tOK\tatp 0.3.8\nwin-bundle\tOK\tatp 0.3.8'
grep -qx '# x86_64-unknown-linux-musl' "$HOME/.local/bin/atp"
test "$(bash "$fleet" --version 0.3.8 --offline "$bundle" bundle-arm)" = $'bundle-arm\tOK\tatp 0.3.8'
grep -qx '# aarch64-unknown-linux-gnu' "$HOME/.local/bin/atp"
test "$(bash "$fleet" --offline "$bundle" --version 0.3.8 bundle-mac)" = $'bundle-mac\tOK\tatp 0.3.8'
grep -qx '# aarch64-apple-darwin' "$HOME/.local/bin/atp"
if [ -n "$ATP_TEST_POWERSHELL" ]; then
  # Exercise the emitted native payload and binary stdin under PowerShell
  # using a standalone skill copy and a platform-independent installer double.
  standalone="$work/standalone/skills/atp/scripts/fleet-install.sh"
  mkdir -p "$(dirname "$standalone")"
  cp "$fleet" "$standalone"
  cat > "$bundle/install.ps1" <<'PS'
param($Offline, $Version, $Dest, [switch]$Force, [switch]$Quiet, [switch]$Verify)
if ($Version -cne 'v0.3.8' -or -not $Force -or -not $Quiet -or -not $Verify) { throw 'Incorrect options' }
$dir = Split-Path -Parent $Offline
[IO.File]::WriteAllText((Join-Path $env:ATP_FLEET_TEST_WORK 'offline-stage'), $dir)
$hash = (Get-FileHash -LiteralPath $Offline).Hash.ToLowerInvariant()
$name = Split-Path -Leaf $Offline
if ("$hash  $name" -cnotin (Get-Content -LiteralPath (Join-Path $dir 'SHA256SUMS'))) { throw 'Incorrect archive hash' }
PS
  test "$(bash "$standalone" --offline "$bundle" --version 0.3.8 win-bundle-exec)" = $'win-bundle-exec\tOK\tatp 0.3.8'
  test -f "$work/offline-stage" && test ! -e "$(cat "$work/offline-stage")"
  printf 'bad' >> "$bundle/$windows_zip"
  if bash "$standalone" --offline "$bundle" --version 0.3.8 win-bundle-exec >/dev/null; then exit 1; fi
  test ! -e "$(cat "$work/offline-stage")"
fi
# Same-version installs must verify the selected archive. A corrupt musl
# archive must fail without replacing the executable or falling back to GNU.
printf 'bad' >> "$bundle/atp-x86_64-unknown-linux-musl.tar.gz"
if rows=$(bash "$fleet" --offline "$bundle" --version 0.3.8 bundle-linux); then exit 1; fi
test "$(printf '%s\n' "$rows" | cut -f1,2)" = $'bundle-linux\tFAILED'
grep -qx '# aarch64-apple-darwin' "$HOME/.local/bin/atp"
mv "$bundle/atp-aarch64-apple-darwin.tar.gz" "$work/missing.tar.gz"
if rows=$(bash "$fleet" --offline "$bundle" --version 0.3.8 bundle-mac bundle-arm); then exit 1; fi
test "$(printf '%s\n' "$rows" | cut -f1,2)" = $'bundle-mac\tFAILED\nbundle-arm\tOK'
if bash "$fleet" --offline "$bundle" bundle-mac >/dev/null 2>&1; then exit 1; fi
mv "$bundle/SHA256SUMS" "$work/missing-manifest"
if bash "$fleet" --offline "$bundle" --version 0.3.8 bundle-arm >/dev/null 2>&1; then exit 1; fi
test ! -e "$work/unexpected-network"
echo 'Offline fleet tests passed for platform selection, byte-preserving Windows packaging and fail-closed archive validation.'

# Exercise source rollouts with the real Unix installer. Only the build tools,
# network and SSH are replaced; the remote wrapper must pass an immutable pin
# and feature set all the way through executable validation and installation.
(
  source_root="$work/source checkout"
  source_inputs="$work/source inputs"
  source_bin="$work/source-bin"
  source_fleet="$source_root/skills/atp/scripts/fleet-install.sh"
  mkdir -p "$(dirname "$source_fleet")" "$source_inputs" "$source_bin" "$work/source-tmp"
  cp "$fleet" "$source_fleet"
  repository=$(cd "$(dirname "$fleet")/../../.." && pwd)
  cp "$repository/install.sh" "$repository/install.ps1" "$source_inputs/"
  default_revision=$(cat "$repository/UPSTREAM_REV")
  explicit_revision=1234567890abcdef1234567890abcdef12345678
  tagged_revision=abcdefabcdefabcdefabcdefabcdefabcdefabcd
  export ATP_SOURCE_ROOT="$source_root" ATP_SOURCE_INPUTS="$source_inputs"
  export ATP_SOURCE_TAG_PIN="$tagged_revision" ATP_SOURCE_DEFAULT_PIN="$default_revision"
  export TMPDIR="$work/source-tmp" ATP_BUILD_CARGO_HOME="$work/source-cargo-home"
  export PATH="$source_bin:$PATH"
  unset ATP_TEST_NO_NETWORK

  cat > "$source_bin/ssh" <<'SSH'
#!/usr/bin/env bash
set -euo pipefail
while [[ $1 != -- ]]; do shift; done
shift
host=$1; shift
printf '%s\n' "$host" >> "$ATP_FLEET_TEST_WORK/source.ssh"
[[ $# == 1 ]]
if [[ $1 == 'uname -s' ]]; then
  case $host in
    source-offline) exit 255 ;;
    win-*) exit 1 ;;
    source-mac) echo Darwin ;;
    *) echo Linux ;;
  esac
  exit 0
fi
if [[ $1 == 'cmd.exe /c ver' ]]; then echo 'Microsoft Windows [Version 10.0]'; exit 0; fi
case $host in
  *no-confirmation) exit 0 ;;
  *wrong-pin)
    printf 'atp 0.7.0 source=%040d features=%s\n' 0 "$ATP_SOURCE_EXPECT_FEATURES"; exit 0 ;;
  *wrong-features)
    printf 'atp 0.7.0 source=%s features=atp-cli,unknown\n' "$ATP_SOURCE_EXPECT_PIN"; exit 0 ;;
esac
if [[ $host == win-* ]]; then
  prefix='powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand '
  [[ $1 == "$prefix"* ]]
  encoded=${1#"$prefix"}
  # Check that the controller streamed the actual staged installer before
  # substituting a platform-independent installer for execution on Linux.
  cmp - "$ATP_SOURCE_INPUTS/install.ps1"
  python3 - "$encoded" <<'PY'
import base64
import sys
encoded = sys.argv[1]
assert len(encoded) + 66 < 8191
source = base64.b64decode(encoded, validate=True).decode("utf-16-le")
assert "[Console]::OpenStandardInput().CopyTo($file)" in source
assert "SourceRevision = $revision" in source
assert "Invoke-WebRequest" not in source
PY
  if [[ -n $ATP_TEST_POWERSHELL ]]; then
    ATP_FIXTURE_HOST="$host" "$ATP_TEST_POWERSHELL" -NoLogo -NoProfile -NonInteractive \
      -EncodedCommand "$encoded" < "$ATP_FLEET_TEST_WORK/source-installer.ps1"
  else
    case $host in *compile-fail|*stale|*version-exit) exit 1 ;; esac
    printf '%s\t%s\t%s\n' "$host" "$ATP_SOURCE_EXPECT_PIN" "$ATP_SOURCE_EXPECT_FEATURES" >> "$ATP_FLEET_TEST_WORK/source.builds"
    printf 'atp 0.7.0 source=%s features=%s\n' "$ATP_SOURCE_EXPECT_PIN" "$ATP_SOURCE_EXPECT_FEATURES"
  fi
else
  ATP_FIXTURE_HOST="$host" bash -c "$1"
fi
if [[ ${ATP_SOURCE_MUTATE:-0} == 1 && $host == source-linux ]]; then
  # Later hosts must use the snapshot taken before this first installation.
  printf '%s\n' "$ATP_SOURCE_TAG_PIN" > "$ATP_SOURCE_ROOT/UPSTREAM_REV"
  printf 'exit 91\n' > "$ATP_SOURCE_ROOT/install.sh"
  printf 'throw "installer changed during rollout"\n' > "$ATP_SOURCE_ROOT/install.ps1"
fi
SSH

  cat > "$source_bin/curl" <<'CURL'
#!/usr/bin/env bash
set -euo pipefail
output=''
url=''
while [[ $# -gt 0 ]]; do
  case $1 in
    -o) output=$2; shift 2 ;;
    https://*) url=$1; shift ;;
    *) shift ;;
  esac
done
printf '%s\n' "$url" >> "$ATP_FLEET_TEST_WORK/source.curl"
[[ -z ${ATP_FIXTURE_HOST:-} ]] || { echo 'remote tried to resolve the source again' >&2; exit 93; }
if [[ -n ${ATP_SOURCE_FAIL_DOWNLOAD:-} && $url == *"$ATP_SOURCE_FAIL_DOWNLOAD" ]]; then
  [[ -z $output ]] || printf 'partial download' > "$output"
  exit 22
fi
case $url in
  */v0.7.0/UPSTREAM_REV) printf '%s\n' "${ATP_SOURCE_BAD_PIN:-$ATP_SOURCE_TAG_PIN}" ;;
  */main/UPSTREAM_REV) printf '%s\n' "${ATP_SOURCE_BAD_PIN:-$ATP_SOURCE_DEFAULT_PIN}" ;;
  */main/install.sh|*/main/install.ps1)
    [[ -n $output ]]
    if [[ ${ATP_SOURCE_EMPTY_INSTALLER:-0} == 1 ]]; then : > "$output"
    else cp "$ATP_SOURCE_INPUTS/${url##*/}" "$output"; fi ;;
  *) echo "unexpected source download: $url" >&2; exit 94 ;;
esac
CURL

  cat > "$source_bin/git" <<'GIT'
#!/usr/bin/env bash
set -euo pipefail
if [[ $1 == init ]]; then mkdir -p "$3"; exit 0; fi
[[ $1 == -C ]]
directory=$2; shift 2
case $1 in
  remote) [[ $* == 'remote add origin https://github.com/Dicklesworthstone/asupersync' ]] ;;
  fetch)
    [[ $* == "fetch -q --depth 1 origin $ATP_SOURCE_EXPECT_PIN" ]]
    printf '%s\n' "${!#}" > "$directory/fixture-revision" ;;
  checkout) [[ $* == 'checkout -q FETCH_HEAD' ]] ;;
  rev-parse)
    if [[ $ATP_FIXTURE_HOST == source-checkout-mismatch ]]; then printf '%040d\n' 0
    else cat "$directory/fixture-revision"; fi ;;
  *) exit 95 ;;
esac
GIT

  cat > "$source_bin/cargo" <<'CARGO'
#!/usr/bin/env bash
set -euo pipefail
[[ $* == 'build --release --locked --bin atp '* ]]
target=''; directory=''; features=''
while [[ $# -gt 0 ]]; do
  case $1 in
    --target) target=$2; shift 2 ;;
    --target-dir) directory=$2; shift 2 ;;
    --features) features=$2; shift 2 ;;
    *) shift ;;
  esac
done
[[ -n $target && -n $directory && $features == "$ATP_SOURCE_EXPECT_FEATURES" ]]
revision=$(cat fixture-revision)
printf '%s\t%s\t%s\n' "$ATP_FIXTURE_HOST" "$revision" "$features" >> "$ATP_FLEET_TEST_WORK/source.builds"
[[ $ATP_FIXTURE_HOST != source-compile-fail ]] || exit 42
binary="$directory/$target/release/atp"
mkdir -p "$(dirname "$binary")"
version='atp 0.7.0'; version_status=0; key_status=0
case $ATP_FIXTURE_HOST in
  source-stale) version='atp 0.6.9' ;;
  source-badversion) version='not an ATP executable' ;;
  source-version-exit) version_status=42 ;;
  source-key-fail) key_status=42 ;;
esac
cat > "$binary" <<EXE
#!/bin/sh
case "\${1:-}" in
  --version) printf '%s\n' '$version'; exit $version_status ;;
  rq-keygen) printf '%064d\n' 1; exit $key_status ;;
  *) exit 1 ;;
esac
# source=$revision features=$features
EXE
chmod +x "$binary"
CARGO

  cat > "$source_bin/rustc" <<'RUSTC'
#!/bin/sh
if [ "$ATP_FIXTURE_HOST" = source-mac ]; then echo 'host: aarch64-apple-darwin'
else echo 'host: x86_64-unknown-linux-gnu'; fi
RUSTC
  printf '#!/bin/sh\nexit 0\n' > "$source_bin/rustup"
  chmod +x "$source_bin/"*

  cat > "$work/source-installer.ps1" <<'PS'
param([string]$SourceRevision, [string]$Dest, [string]$Version = '', [switch]$WithZstd, [switch]$Quiet, [switch]$Verify)
$expectedDest = Join-Path ([Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)) '.local\bin'
if ($Dest -cne $expectedDest -or -not $Quiet -or -not $Verify) { throw 'Incorrect source installer options' }
if ($SourceRevision -cne $env:ATP_SOURCE_EXPECT_PIN -or $Version -cne $env:ATP_SOURCE_EXPECT_TAG) { throw 'Incorrect source revision or version' }
$features = if ($WithZstd) { 'atp-cli,zstd' } else { 'atp-cli' }
if ($features -cne $env:ATP_SOURCE_EXPECT_FEATURES) { throw 'Incorrect source features' }
[IO.File]::AppendAllText((Join-Path $env:ATP_FLEET_TEST_WORK 'source.builds'), "$($env:ATP_FIXTURE_HOST)`t$SourceRevision`t$features`n")
if ($env:ATP_FIXTURE_HOST -eq 'win-source-compile-fail') { exit 42 }
PS
  cat > "$HOME/.local/bin/atp.exe" <<'EXE'
#!/bin/sh
[ "$#" -eq 1 ] && [ "$1" = --version ] || exit 2
case "$ATP_FIXTURE_HOST" in
  win-source-stale) echo 'atp 0.6.9' ;;
  win-source-version-exit) echo 'atp 0.7.0'; exit 42 ;;
  *) printf 'atp 0.7.0\r\n' ;;
esac
EXE
  chmod +x "$HOME/.local/bin/atp.exe"

  source_case() {
    export ATP_SOURCE_EXPECT_PIN=$1 ATP_SOURCE_EXPECT_FEATURES=$2 ATP_SOURCE_EXPECT_TAG=$3
    printf '%s\n' "$default_revision" > "$source_root/UPSTREAM_REV"
    cp "$source_inputs/install.sh" "$source_inputs/install.ps1" "$source_root/"
    : > "$work/source.builds"
    : > "$work/source.curl"
    : > "$work/source.ssh"
  }
  source_rows() {
    local host
    for host in "$@"; do
      printf '%s\tOK\tatp 0.7.0 source=%s features=%s\n' "$host" "$ATP_SOURCE_EXPECT_PIN" "$ATP_SOURCE_EXPECT_FEATURES"
    done
  }
  source_builds() {
    local host
    for host in "$@"; do
      printf '%s\t%s\t%s\n' "$host" "$ATP_SOURCE_EXPECT_PIN" "$ATP_SOURCE_EXPECT_FEATURES"
    done
  }

  source_case "$default_revision" atp-cli ''
  rows=$(ATP_SOURCE_MUTATE=1 bash "$source_fleet" --from-source source-linux source-mac win-source)
  test "$rows" = "$(source_rows source-linux source-mac win-source)"
  test "$(cat "$work/source.builds")" = "$(source_builds source-linux source-mac win-source)"
  test ! -s "$work/source.curl"

  source_case "$explicit_revision" atp-cli,zstd ''
  rows=$(bash "$source_fleet" --source-rev "$explicit_revision" --with-zstd source-linux win-source)
  test "$rows" = "$(source_rows source-linux win-source)"
  test "$(cat "$work/source.builds")" = "$(source_builds source-linux win-source)"
  test ! -s "$work/source.curl"
  grep -qx "# source=$explicit_revision features=atp-cli,zstd" "$HOME/.local/bin/atp"

  source_case "$tagged_revision" atp-cli v0.7.0
  rows=$(bash "$source_fleet" --version 0.7.0 --from-source source-linux win-source)
  test "$rows" = "$(source_rows source-linux win-source)"
  test "$(cat "$work/source.builds")" = "$(source_builds source-linux win-source)"
  test "$(cat "$work/source.curl")" = 'https://raw.githubusercontent.com/Dicklesworthstone/atp/v0.7.0/UPSTREAM_REV'

  source_case "$explicit_revision" atp-cli v0.7.0
  rows=$(bash "$source_fleet" --source-rev "$explicit_revision" --version v0.7.0 source-linux win-source)
  test "$rows" = "$(source_rows source-linux win-source)"
  test ! -s "$work/source.curl"

  # An installed skill lacks adjacent installers and a pin. Fetch each input
  # once at the controller, never from the remote installation processes.
  standalone_source="$work/source-standalone/skills/atp/scripts/fleet-install.sh"
  mkdir -p "$(dirname "$standalone_source")"
  cp "$fleet" "$standalone_source"
  source_case "$default_revision" atp-cli ''
  rows=$(bash "$standalone_source" --from-source source-linux win-source)
  test "$rows" = "$(source_rows source-linux win-source)"
  test "$(cat "$work/source.curl")" = 'https://raw.githubusercontent.com/Dicklesworthstone/atp/main/UPSTREAM_REV
https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.sh
https://raw.githubusercontent.com/Dicklesworthstone/atp/main/install.ps1'

  source_case "$explicit_revision" atp-cli v0.7.0
  failed_hosts=(source-compile-fail source-checkout-mismatch source-stale source-badversion
    source-version-exit source-key-fail source-no-confirmation source-wrong-pin source-wrong-features
    win-source-compile-fail win-source-stale win-source-version-exit win-source-no-confirmation win-source-wrong-pin)
  if rows=$(bash "$source_fleet" --source-rev "$explicit_revision" --version v0.7.0 "${failed_hosts[@]}" source-offline source-linux); then
    echo 'source fleet accepted a failed or unconfirmed build' >&2; exit 1
  fi
  expected=$(for host in "${failed_hosts[@]}"; do printf '%s\tFAILED\n' "$host"; done
    printf 'source-offline\tUNREACHABLE\nsource-linux\tOK\n')
  test "$(printf '%s\n' "$rows" | cut -f1,2)" = "$expected"
  test ! -s "$work/source.curl"

  source_case "$explicit_revision" atp-cli ''
  python3 - "$source_fleet" "$bundle" "$explicit_revision" <<'PY'
import subprocess
import sys
fleet, bundle, revision = sys.argv[1:]
cases = [
    ["--source-rev"], ["--source-rev", ""], ["--source-rev", "main"],
    ["--source-rev", revision.upper()], ["--source-rev", revision + ";exit 0"],
    ["--source-rev", revision, "--all", "source-linux"],
    ["--from-source", "--version", "main", "source-linux"],
    ["--from-source", "--offline", bundle, "source-linux"],
    ["--with-zstd", "--offline", bundle, "source-linux"],
    ["--from-source", "-oProxyCommand=bad"],
]
for args in cases:
    result = subprocess.run(["bash", fleet, *args], stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    assert result.returncode == 2, (args, result.returncode, result.stdout, result.stderr)
PY
  test ! -s "$work/source.ssh" && test ! -s "$work/source.curl"
  if ATP_SOURCE_BAD_PIN=main bash "$standalone_source" --from-source source-linux >/dev/null 2>&1; then exit 1; fi
  test ! -s "$work/source.ssh"
  if ATP_SOURCE_FAIL_DOWNLOAD=install.ps1 bash "$standalone_source" --source-rev "$explicit_revision" source-linux >/dev/null 2>&1; then exit 1; fi
  test ! -s "$work/source.ssh"
  if ATP_SOURCE_EMPTY_INSTALLER=1 bash "$standalone_source" --source-rev "$explicit_revision" source-linux >/dev/null 2>&1; then exit 1; fi
  test ! -s "$work/source.ssh"
  test -z "$(ls -A "$work/source-tmp")"
  echo 'Source fleet tests passed for immutable pins/installers, codec features, version checks, mixed failures and preflight rejection.'
)
echo 'Fleet reports passed for Unix/Windows pinned/latest installs, failed downloads and executables, stale versions and mixed hosts.'
