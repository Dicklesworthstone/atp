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

  source_case "$default_revision" atp-cli,atp-local ''
  if rows=$(bash "$source_fleet" --with-local-sync source-mac win-source source-linux); then
    echo 'fleet accepted a local-sync build on an unsupported platform' >&2; exit 1
  fi
  expected=$(printf '%s\tFAILED\t--with-local-sync requires Linux/glibc\n' source-mac win-source
    source_rows source-linux)
  test "$rows" = "$expected"
  test "$(cat "$work/source.builds")" = "$(source_builds source-linux)"
  test ! -s "$work/source.curl"

  source_case "$explicit_revision" atp-cli,zstd,atp-local ''
  for first in --with-zstd --with-local-sync; do
    if [[ $first == --with-zstd ]]; then second=--with-local-sync; else second=--with-zstd; fi
    : > "$work/source.builds"
    rows=$(bash "$source_fleet" "$first" --source-rev "$explicit_revision" "$second" source-linux)
    test "$rows" = "$(source_rows source-linux)"
    test "$(cat "$work/source.builds")" = "$(source_builds source-linux)"
  done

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
    ["--with-local-sync", "--offline", bundle, "source-linux"],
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

# Execute concurrent local SSH sessions, including real child processes that
# stall or ignore TERM. This exercises the supervisor rather than mocking its
# scheduling or merely checking the generated remote script text.
python3 - "$fleet" "$work" <<'PY'
import json
import os
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import time

fleet, work = Path(sys.argv[1]), Path(sys.argv[2])
root = work / "scheduler"
bin_dir = root / "bin"
bin_dir.mkdir(parents=True)
shell = shutil.which("bash")


def executable(name, content):
    path = bin_dir / name
    path.write_text(content)
    path.chmod(0o755)


executable("ssh", r'''#!/usr/bin/env python3
import os
from pathlib import Path
import sys

args = sys.argv[sys.argv.index("--") + 1:]
host, command = args
root = Path(os.environ["ATP_SCHED_CASE"])
if os.environ.get("ATP_SCHED_BINARY"):
    assert "StrictHostKeyChecking=yes" in sys.argv and "ForwardAgent=no" in sys.argv
with (root / "ssh.calls").open("a") as log:
    log.write(host + "\n")
if command == "uname -s":
    print("Linux")
    sys.exit(0)
home = root / host
home.mkdir(exist_ok=True)
(home / "tmp").mkdir(exist_ok=True)
env = dict(os.environ, HOME=str(home), TMPDIR=str(home / "tmp"), ATP_SCHED_HOST=host)
os.execvpe("bash", ["bash", "-c", command], env)
''')
executable("curl", r'''#!/usr/bin/env python3
import os
from pathlib import Path
import shutil
import sys

root = Path(os.environ["ATP_SCHED_CASE"])
with (root / "curl.calls").open("a") as log:
    log.write(os.environ.get("ATP_SCHED_HOST", "controller") + "\n")
if not os.environ.get("ATP_SCHED_HOST"):
    print("https://github.com/Dicklesworthstone/atp/releases/tag/v0.3.8")
else:
    shutil.copyfile(os.environ["ATP_SCHED_INSTALLER"], sys.argv[sys.argv.index("-o") + 1])
''')
installer = root / "install.sh"
installer.write_text('''#!/bin/bash
set -eu
python3 "$ATP_SCHED_ACTIVITY"
mkdir -p "$HOME/.local/bin"
if [[ -n ${ATP_SCHED_BINARY:-} ]]; then
    cp "$ATP_SCHED_BINARY" "$HOME/.local/bin/atp"
else
    printf '#!/bin/sh\\necho "atp 0.3.8"\\n' > "$HOME/.local/bin/atp"
fi
chmod +x "$HOME/.local/bin/atp"
''')
activity = root / "activity.py"
activity.write_text(r'''
import fcntl
import json
import os
from pathlib import Path
import signal
import subprocess
import sys
import time

root = Path(os.environ["ATP_SCHED_CASE"])
host = os.environ["ATP_SCHED_HOST"]

def record(event):
    with (root / "state").open("r+") as state:
        fcntl.flock(state, fcntl.LOCK_EX)
        data = json.load(state)
        data["active"] += 1 if event == "start" else -1
        data["peak"] = max(data["peak"], data["active"])
        data["events"].append([host, event, time.monotonic()])
        state.seek(0)
        json.dump(data, state)
        state.truncate()

record("start")
if root.name == "concurrent" and host in ("slow", "fast"):
    # Enforce actual overlap and out-of-order completion even when interpreter
    # startup on a loaded controller takes longer than the artificial delay.
    (root / (host + ".started")).touch()
    gate = root / ("fast.finished" if host == "slow" else "slow.started")
    deadline = time.monotonic() + 8
    while not gate.exists():
        assert time.monotonic() < deadline, "concurrent worker never reached its gate"
        time.sleep(0.02)
if host.startswith("hung"):
    # This process and its descendant both ignore graceful shutdown, so
    # killing only the top-level worker or only sending TERM is insufficient.
    signal.signal(signal.SIGTERM, signal.SIG_IGN)
    child = subprocess.Popen([sys.executable, "-c",
        "import signal,time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(90)"])
    (root / (host + ".pids")).write_text(str(os.getpid()) + "\n" + str(child.pid))
    time.sleep(90)
else:
    time.sleep(0.7 if host == "slow" else 0.2)
record("end")
if root.name == "concurrent" and host == "fast":
    (root / "fast.finished").touch()
if host == "missing-log":
    # Simulate a local spool-read failure after the worker completes. The
    # supervisor must forget the reaped process group and continue the fleet.
    for log in (root / "tmp").glob("atp-fleet.*/0.log"):
        log.unlink()
if host == "failure":
    print("large diagnostic\n" * 50000, end="")
    print("build\tfailed\x1b[31m")
    sys.exit(42)
''')


def environment(name):
    case = root / name
    case.mkdir()
    (case / "tmp").mkdir()
    (case / "state").write_text(json.dumps(dict(active=0, peak=0, events=[])))
    return case, dict(os.environ, PATH=str(bin_dir) + os.pathsep + os.environ["PATH"],
                     TMPDIR=str(case / "tmp"), ATP_SCHED_CASE=str(case),
                     ATP_SCHED_INSTALLER=str(installer), ATP_SCHED_ACTIVITY=str(activity))


def rows(output):
    result = [line.split("\t") for line in output.decode().splitlines()]
    assert all(len(row) == 3 for row in result), result
    return result


def assert_stopped(case):
    for pid_file in case.glob("*.pids"):
        for value in pid_file.read_text().splitlines():
            pid = int(value)
            end = time.monotonic() + 5
            while True:
                try:
                    os.kill(pid, 0)
                except ProcessLookupError:
                    break
                # Some container PID 1 implementations reap orphaned children
                # slowly. A zombie has exited and cannot keep working.
                state = subprocess.run(["ps", "-o", "stat=", "-p", str(pid)],
                                       stdout=subprocess.PIPE, check=False).stdout.strip()
                if not state or state.startswith(b"Z"):
                    break
                assert time.monotonic() < end, "worker descendant {} survived cleanup".format(pid)
                time.sleep(0.05)
    assert not list((case / "tmp").iterdir()), "controller workspace leaked"


case, env = environment("concurrent")
run = subprocess.run([shell, str(fleet), "--jobs", "2", "slow", "fast", "third", "fourth"],
                     env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=15)
assert run.returncode == 0, (run.stdout, run.stderr)
assert rows(run.stdout) == [[host, "OK", "atp 0.3.8"] for host in ("slow", "fast", "third", "fourth")]
state = json.loads((case / "state").read_text())
assert state["peak"] == 2 and state["active"] == 0, state
assert [host for host, event, _ in state["events"] if event == "end"][0] == "fast", state
assert (case / "curl.calls").read_text().splitlines().count("controller") == 1
assert_stopped(case)

# Install an executable fixture, then run the actual smoke and peer helpers,
# receipt checker and SHA comparisons. The stand-in peers test which address
# was selected, carrying the bytes on loopback regardless of the advertised IP.
executable("controller atp", r'''#!/usr/bin/env python3
import hashlib
import json
import os
from pathlib import Path
import socket
import sys

cmd = sys.argv[1]
if cmd == "--version":
    print("atp 0.3.8")
    sys.exit(0)
if cmd == "rq-keygen":
    print("a" * 64)
    sys.exit(0)
if "--help" in sys.argv:
    print("--allow-plaintext")
    sys.exit(0)
tier = sys.argv[sys.argv.index("--transport") + 1]
resync = tier in os.environ.get("ATP_EXPECT_RESYNC", "").split(",")
assert ("--rq-delta-chunks" in sys.argv) == (tier == "rq" and resync)
assert ("--quic-delta-chunks" in sys.argv) == (tier == "quic" and resync)
if tier == "rq":
    assert "--rq-authenticated-control" in sys.argv and "--rq-auth-key-stdin" in sys.argv
    assert sys.stdin.readline().strip() == "a" * 64
elif tier == "tcp":
    assert "--allow-plaintext" in sys.argv
elif tier == "quic":
    assert "--rq-authenticated-control" not in sys.argv
    assert ("--rq-auth-key-stdin" in sys.argv) == resync
    if resync:
        assert "--no-delta" not in sys.argv and sys.stdin.readline().strip() == "a" * 64
        if cmd == "send":
            assert sys.argv[sys.argv.index("--compress") + 1] == "off"
            assert "--ca" in sys.argv and "--server-name" in sys.argv
        else:
            assert "--server-cert" in sys.argv and "--server-key" in sys.argv
receipt = dict(transport=tier, transfer_id="fixture", files=1, committed=True)
size = 3145728
if cmd == "recv":
    host = os.environ["ATP_SCHED_HOST"]
    assert Path(sys.argv[0]) == Path.home() / ".local/bin/atp"
    address = sys.argv[sys.argv.index("--listen") + 1].rsplit(":", 1)[0]
    assert address == ("[2001:db8::2]" if host == "fast" else "192.0.2.1")
    with socket.socket() as server:
        server.bind(("127.0.0.1", 0))
        server.listen(1)
        label = "rq control" if tier == "rq" else tier
        print(f"atp: {label} listening on {address}:{server.getsockname()[1]}, ready", file=sys.stderr)
        conn, _ = server.accept()
        with conn:
            data = conn.makefile("rb").read()
            assert len(data) == size
            path = Path(sys.argv[2]) / "payload.bin"
            if path.exists():
                assert resync
                if data == path.read_bytes():
                    size = 0
                elif not os.environ.get("ATP_FULL_FALLBACK"):
                    # Distinct sizes expose a receipt attributed to the wrong tier.
                    size = 1048576 if tier == "rq" else 524288
            path.write_bytes(data if host != "corrupt" else data[:-1] + bytes([data[-1] ^ 1]))
            (Path.home() / (tier + ".digest")).write_text(hashlib.sha256(data).hexdigest())
            conn.sendall(str(size).encode())
    receipt.update(event="atp_receive", bytes_received=size, symbols_accepted=int(size == 3145728))
else:
    address, port = sys.argv[3].rsplit(":", 1)
    assert address in ("192.0.2.1", "[2001:db8::2]")
    with socket.create_connection(("127.0.0.1", int(port))) as conn:
        conn.sendall(Path(sys.argv[2]).read_bytes())
        conn.shutdown(socket.SHUT_WR)
        size = int(conn.makefile("rb").read())
    receipt.update(event="atp_send", bytes_sent=size, symbols_sent=int(size == 3145728),
                   sha_ok=True, merkle_ok=True)
print(json.dumps(receipt))
''')

local_atp = str(bin_dir / "controller atp")
case, env = environment("verify")
run = subprocess.run([shell, str(fleet), "--jobs", "2", "--verify-transfer", "tcp",
                      "--local-atp", local_atp, "--peer-address", "fast=2001:db8::2",
                      "--peer-address", "corrupt=192.0.2.1", "corrupt", "fast"],
                     env=dict(env, ATP_SCHED_BINARY=local_atp),
                     stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=30)
assert run.returncode == 1, (run.stdout, run.stderr)
bad, good = rows(run.stdout)
assert bad[:2] == ["corrupt", "FAILED"] and "installed atp 0.3.8, tcp transfer verification failed" in bad[2], bad
assert good[:2] == ["fast", "OK"] and "verified=tcp address=2001:db8::2" in good[2], good
assert "tcp.sha256=" + (case / "fast/tcp.digest").read_text() in good[2]
assert re.search(r"tcp.ms=[0-9]+$", good[2])
assert_stopped(case)

for mode in (["rq", "--rq-resync"], ["quic", "--quic-resync"],
             ["all", "--rq-authenticated-control"], ["all", "--rq-resync", "--quic-resync"]):
    if mode[0] in ("all", "quic") and not shutil.which("openssl"):
        continue
    case, env = environment("verify-" + "-".join(mode))
    expected = [t for t in ("rq", "quic") if "--" + t + "-resync" in mode]
    run = subprocess.run([shell, str(fleet), "--verify-transfer", *mode,
                          "--local-atp", local_atp, "--peer-address", "fast=2001:db8::2", "fast"],
                         env=dict(env, ATP_SCHED_BINARY=local_atp, ATP_EXPECT_RESYNC=",".join(expected)),
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=45)
    assert run.returncode == 0, (run.stdout, run.stderr)
    result, = rows(run.stdout)
    assert result[:2] == ["fast", "OK"]
    for tier in (["tcp", "rq", "quic"] if mode[0] == "all" else [mode[0]]):
        assert tier + ".sha256=" + (case / "fast" / (tier + ".digest")).read_text() in result[2]
        assert re.search(r" " + tier + r"\.ms=[0-9]+(?: |$)", result[2])
        if tier in expected:
            changed = 1048576 if tier == "rq" else 524288
            assert f"{tier}.changed_bytes={changed} {tier}.unchanged_bytes=0" in result[2]
        else:
            assert tier + ".changed_bytes=" not in result[2]
    assert len((case / "ssh.calls").read_text().splitlines()) == (5 if mode[0] == "all" else 3)
    assert_stopped(case)

if shutil.which("openssl"):
    case, env = environment("verify-quic-fallback")
    run = subprocess.run([shell, str(fleet), "--verify-transfer", "quic", "--quic-resync",
                          "--local-atp", local_atp, "--peer-address", "fast=2001:db8::2", "fast"],
                         env=dict(env, ATP_SCHED_BINARY=local_atp, ATP_EXPECT_RESYNC="quic", ATP_FULL_FALLBACK="1"),
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=45)
    assert run.returncode == 1, (run.stdout, run.stderr)
    result, = rows(run.stdout)
    assert result[:2] == ["fast", "FAILED"] and "installed atp 0.3.8, quic transfer verification failed" in result[2]
    assert (case / "fast/quic.digest").exists() and "verified=" not in result[2]
    assert_stopped(case)
print("Post-install checks passed for route selection, integrity failure, resync and mixed transports.")

# Failure to read a completed worker's spool is a per-host failure; it must
# neither abort active workers nor prevent the next queued host from starting.
case, env = environment("missing-log")
run = subprocess.run([shell, str(fleet), "--jobs", "2", "--version", "0.3.8",
                      "missing-log", "slow", "third"],
                     env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10)
assert run.returncode == 1, (run.stdout, run.stderr)
result = rows(run.stdout)
assert [(row[0], row[1]) for row in result] == [("missing-log", "FAILED"), ("slow", "OK"), ("third", "OK")], result
assert "cannot read installation result" in result[0][2], result
assert_stopped(case)

case, env = environment("timeout")
run = subprocess.run([shell, str(fleet), "--jobs", "2", "--timeout", "2", "--version", "0.3.8",
                      "hung-first", "fast", "third", "failure"],
                     env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=12)
assert run.returncode == 1, (run.stdout, run.stderr)
result = rows(run.stdout)
assert [(row[0], row[1]) for row in result] == [
    ("hung-first", "FAILED"), ("fast", "OK"), ("third", "OK"), ("failure", "FAILED")], result
assert "timed out after 2 seconds" in result[0][2]
assert result[3][2] == "build failed [31m", result
assert (case / "hung-first.pids").exists()
assert_stopped(case)

# A queued host gets its full timeout when scheduled, rather than inheriting
# a deadline from the beginning of the whole rollout.
case, env = environment("queued")
run = subprocess.run([shell, str(fleet), "--jobs", "1", "--timeout", "2", "--version", "0.3.8",
                      "hung-first", "fast"],
                     env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=10)
assert run.returncode == 1, (run.stdout, run.stderr)
assert [(row[0], row[1]) for row in rows(run.stdout)] == [("hung-first", "FAILED"), ("fast", "OK")]
assert_stopped(case)

case, env = environment("cancelled")
process = subprocess.Popen([shell, str(fleet), "--jobs", "2", "--timeout", "60", "--version", "0.3.8",
                            "hung-first", "hung-second", "queued"],
                           env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
try:
    deadline = time.monotonic() + 8
    while len(list(case.glob("*.pids"))) < 2:
        assert process.poll() is None and time.monotonic() < deadline, "workers did not start"
        time.sleep(0.05)
    process.send_signal(signal.SIGTERM)
    output, error = process.communicate(timeout=8)
    assert process.returncode == 143, (process.returncode, output, error)
    assert [(row[0], row[1]) for row in rows(output)] == [
        ("hung-first", "FAILED"), ("hung-second", "FAILED"), ("queued", "FAILED")]
    assert "queued" not in (case / "ssh.calls").read_text().splitlines()
    assert_stopped(case)
finally:
    if process.poll() is None:
        process.terminate()
        process.wait(timeout=8)

case, env = environment("invalid")
for flags in (["--peer-address", "fast=192.0.2.1"],
              ["--verify-transfer", "tcp"], ["--verify-transfer", "invalid"],
              ["--verify-transfer", "tcp", "--peer-address", "fast=224.0.0.1"],
              ["--verify-transfer", "tcp", "--peer-address", "fast=::"],
              ["--verify-transfer", "tcp", "--peer-address", "fast=not-an-ip"],
              ["--verify-transfer", "tcp", "--peer-address", "slow=192.0.2.1"],
              ["--verify-transfer", "tcp", "--peer-address", "fast=192.0.2.1", "--rq-resync"],
              ["--verify-transfer", "tcp", "--peer-address", "fast=192.0.2.1", "--quic-resync"],
              ["--verify-transfer", "rq", "--peer-address", "fast=192.0.2.1", "--quic-resync"],
              ["--verify-transfer", "quic", "--peer-address", "fast=192.0.2.1", "--rq-resync"],
              ["--verify-transfer", "all", "--peer-address", "fast=192.0.2.1",
               "--peer-address", "fast=192.0.2.2", "slow"]):
    run = subprocess.run([shell, str(fleet), "--local-atp", local_atp, *flags, "fast"], env=env,
                         stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
    assert run.returncode == 2, (flags, run.stdout, run.stderr)
for flags in (["--quic-resync"], ["--rq-resync"], ["--jobs"], ["--jobs", "0"], ["--jobs", "65"], ["--jobs", "01"],
              ["--jobs", "1;echo bad"], ["--timeout"], ["--timeout", "0"],
              ["--timeout", "86401"], ["--timeout", "01"], ["--timeout", "-1"],
              ["--jobs", "2", "duplicate", "duplicate"]):
    args = [shell, str(fleet), *flags]
    if "duplicate" not in flags:
        args.append("fast")
    run = subprocess.run(args, env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=5)
    assert run.returncode == 2, (flags, run.returncode, run.stdout, run.stderr)
assert not (case / "ssh.calls").exists() and not (case / "curl.calls").exists()
without_python = case / "without-python"
without_python.mkdir()
for name in ("sort", "uniq"):
    (without_python / name).symlink_to(shutil.which(name))
run = subprocess.run([shell, str(fleet), "--version", "0.3.8", "fast"],
                     env=dict(env, PATH=str(without_python)), stdout=subprocess.PIPE,
                     stderr=subprocess.PIPE, timeout=5)
assert run.returncode == 2 and b"require Python" in run.stderr, (run.returncode, run.stderr)
assert not (case / "ssh.calls").exists() and not (case / "curl.calls").exists()
assert_stopped(case)
print("Concurrent fleet scheduling, ordered receipts, timeouts, cancellation, and preflight checks passed.")
PY
echo 'Fleet reports passed for Unix/Windows pinned/latest installs, failed downloads and executables, stale versions and mixed hosts.'
