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
echo 'Fleet reports passed for Unix/Windows pinned/latest installs, failed downloads and executables, stale versions and mixed hosts.'
