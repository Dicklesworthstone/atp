#!/usr/bin/env bash
# Install or update ATP on selected SSH hosts. Output is HOST<TAB>STATUS<TAB>DETAIL.
set -uo pipefail
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

usage() {
  echo 'usage: fleet-install.sh --list | [--version vX.Y.Z] [--offline DIR] (--all | HOST...)' >&2
  exit 2
}

# Reads concrete aliases in ~/.ssh/config. Include directives are not followed.
list_hosts() {
  [ -r "$HOME/.ssh/config" ] || return 0
  awk '{
    sub(/#.*/, "")
    sub(/^[ \t]+/, "")
    sub(/^[Hh][Oo][Ss][Tt][ \t]*=[ \t]*/, "Host ")
    if (tolower($1) == "host")
      for (i=2;i<=NF;i++) if ($i !~ /[*?!\[]/ && $i !~ /^-/) print $i
  }' "$HOME/.ssh/config" | LC_ALL=C sort -u
}

if [ "${1:-}" = "--list" ]; then
  [ "$#" -eq 1 ] || usage
  list_hosts
  exit $?
fi
version=""
bundle=""
while [ "$#" -gt 0 ]; do
  case "$1" in
    --version)
      [[ "${2:-}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
      version="v${2#v}"
      installer_ref=$version
      shift 2 ;;
    --offline)
      [ -n "${2:-}" ] || usage
      bundle=$(cd -- "$2" && pwd -P) || exit 2
      shift 2 ;;
    *) break ;;
  esac
done
case "${1:-}" in
  --all)
    [ "$#" -eq 1 ] || usage
    HOSTS=()
    while IFS= read -r h; do HOSTS+=("$h"); done < <(list_hosts)
    ;;
  "") usage ;;
  *) HOSTS=("$@") ;;
esac
[ "${#HOSTS[@]}" -gt 0 ] || { echo "no eligible hosts found" >&2; exit 2; }
for h in "${HOSTS[@]}"; do
  [[ -n "$h" && "$h" != -* && "$h" != *[[:space:]]* ]] || usage
done

if [ -n "$bundle" ]; then
  [ -n "$version" ] || { echo '--offline requires --version vX.Y.Z' >&2; exit 2; }
  [ -f "$bundle/SHA256SUMS" ] && [ -s "$bundle/SHA256SUMS" ] || {
    echo "Missing release SHA256SUMS in $bundle" >&2; exit 1
  }
  repo_root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd -P) || exit 1
fi

# Resolve the release once on the controller so every host receives the same
# binary even if a new release is published during the rollout.
if [ -z "$version" ]; then
  installer_ref=main
  release_url=https://github.com/Dicklesworthstone/atp/releases
  if ! resolved=$(curl -fsSL --head --proto '=https' --proto-redir '=https' \
      --max-time 30 -o /dev/null -w '%{url_effective}' "$release_url/latest"); then
    echo 'Could not resolve the latest ATP release; retry or use --version vX.Y.Z' >&2
    exit 1
  fi
  version=${resolved#"$release_url/tag/"}
  if [[ $resolved != "$release_url/tag/$version" || ! $version =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    echo 'Unexpected latest ATP release URL; use --version vX.Y.Z' >&2
    exit 1
  fi
fi

install_windows() {
  local host=$1 tag=$2 ref=$3 encoded
  # The v0.3.8 tag casts a binary SHA256SUMS response to decimal byte values.
  # Use the first corrected installer revision; the archive and expected version
  # still come from the requested v0.3.8 release.
  if [ "$ref" = v0.3.8 ]; then ref=1df65ca1f483418ccdf9c6c977184a83df4df531; fi
  command -v iconv >/dev/null && command -v base64 >/dev/null || {
    echo 'Windows fleet installs require iconv and base64 on the local machine' >&2
    return 1
  }
  # The tag is validated above. Everything else is literal PowerShell source;
  # UTF-16LE/Base64 survives either cmd.exe or PowerShell as the SSH shell.
  encoded=$({
    printf "\$tag = '%s'\n\$ref = '%s'\n" "$tag" "$ref"
    cat <<'REMOTE_PS'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version Latest
$installer = ''
try {
    [Net.ServicePointManager]::SecurityProtocol =
        [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
    $atpProfile = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    if ([string]::IsNullOrWhiteSpace($atpProfile)) { $atpProfile = $env:USERPROFILE }
    if ([string]::IsNullOrWhiteSpace($atpProfile)) { throw 'Cannot resolve the remote user profile' }
    $destination = Join-Path $atpProfile '.local\bin'
    $arguments = @{ Dest = $destination; Quiet = $true; Verify = $true; Version = $tag }
    $installer = [IO.Path]::GetTempFileName()
    Invoke-WebRequest -UseBasicParsing -TimeoutSec 60 -ErrorAction Stop `
        -Uri "https://raw.githubusercontent.com/Dicklesworthstone/atp/$ref/install.ps1" `
        -OutFile $installer | Out-Null
    $content = [IO.File]::ReadAllText($installer)
    if ([string]::IsNullOrWhiteSpace($content)) { throw 'Downloaded installer is empty' }
    $global:LASTEXITCODE = 0
    & ([scriptblock]::Create($content)) @arguments
    if ($LASTEXITCODE -ne 0) { throw "Installer failed with exit $LASTEXITCODE" }
    $binary = Join-Path $destination 'atp.exe'
    $versionOutput = @(& $binary --version 2>&1)
    $versionExit = $LASTEXITCODE
    $actual = (($versionOutput | ForEach-Object { [string]$_ }) -join "`n").Trim()
    if ($versionExit -ne 0 -or $actual -cnotmatch '^atp [0-9]+\.[0-9]+\.[0-9]+$') {
        throw 'Invalid installed ATP version'
    }
    if ($actual -cne "atp $($tag.Substring(1))") {
        throw "Requested $tag but installed $actual"
    }
    [Console]::Out.WriteLine($actual)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} finally {
    if ($installer -ne '' -and [IO.File]::Exists($installer)) { [IO.File]::Delete($installer) }
}
REMOTE_PS
  } | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n') || return 1
  ssh -n "${SSH_OPTS[@]}" -- "$host" \
    "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand $encoded"
}

# Installed skill copies can use installers supplied alongside the archives.
# Prefer the audited installer from this checkout when it is available.
offline_installer_dir() {
  local name=$1
  if [ -f "$repo_root/$name" ] && [ -f "$repo_root/UPSTREAM_REV" ]; then
    printf '%s\n' "$repo_root"
  elif [ -f "$bundle/$name" ]; then
    printf '%s\n' "$bundle"
  else
    echo "Missing offline installer $name" >&2
    return 1
  fi
}

offline_unix() {
  local host=$1 os=$2 arch triple asset dir remote
  local members=(SHA256SUMS)
  arch=$(ssh -n "${SSH_OPTS[@]}" -- "$host" 'uname -m') || return 1
  case "$arch" in
    amd64|x86_64) arch=x86_64 ;;
    arm64|aarch64) arch=aarch64 ;;
    *) echo "No offline release for $os $arch" >&2; return 1 ;;
  esac
  if [ "$os" = Darwin ]; then
    triple=$arch-apple-darwin
  else
    triple=$arch-unknown-linux-musl
    if [ ! -e "$bundle/atp-$triple.tar.gz" ]; then triple=$arch-unknown-linux-gnu; fi
  fi
  asset=atp-$triple.tar.gz
  [ -f "$bundle/$asset" ] || { echo "Missing offline archive $asset" >&2; return 1; }
  members+=("$asset")
  if [ -e "$bundle/$asset.minisig" ] || [ -L "$bundle/$asset.minisig" ]; then
    [ -f "$bundle/$asset.minisig" ] || { echo "Invalid signature for $asset" >&2; return 1; }
    members+=("$asset.minisig")
  fi
  dir=$(offline_installer_dir install.sh) || return 1
  remote='set -eu
stage=$(mktemp -d)
cleanup() { rm -rf -- "$stage"; }
trap cleanup EXIT
tar -xf - -C "$stage"
unset CHECKSUM
bash "$stage/install.sh" --offline "$stage/$2" --version "$1" --dest "$HOME/.local/bin" --no-skill --force --verify --quiet
"$HOME/.local/bin/atp" --version'
  tar -chf - -C "$dir" install.sh -C "$bundle" "${members[@]}" |
    ssh -T "${SSH_OPTS[@]}" -- "$host" "sh -c '$remote' sh $version $asset"
}

offline_windows() {
  local host=$1 asset=atp-x86_64-pc-windows-msvc.zip dir encoded
  [ -f "$bundle/$asset" ] || { echo "Missing offline archive $asset" >&2; return 1; }
  dir=$(offline_installer_dir install.ps1) || return 1
  # Binary stdin survives cmd.exe and PowerShell shell quoting. The outer ZIP
  # is just a carrier; install.ps1 checks the inner release ZIP against SHA256SUMS.
  encoded=$({
    printf "\$tag = '%s'\n" "$version"
    cat <<'REMOTE_OFFLINE_PS'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$stage = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString("N"))
try {
    $null = [IO.Directory]::CreateDirectory($stage)
    $carrier = Join-Path $stage 'bundle.zip'
    $file = [IO.File]::Create($carrier)
    try { [Console]::OpenStandardInput().CopyTo($file) } finally { $file.Dispose() }
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    [IO.Compression.ZipFile]::ExtractToDirectory($carrier, $stage)
    $archive = Join-Path $stage 'atp-x86_64-pc-windows-msvc.zip'
    $atpProfile = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    if ([string]::IsNullOrWhiteSpace($atpProfile)) { $atpProfile = $env:USERPROFILE }
    $dest = Join-Path $atpProfile '.local\bin'
    $installer = [IO.File]::ReadAllText((Join-Path $stage 'install.ps1'))
    $global:LASTEXITCODE = 0
    & ([scriptblock]::Create($installer)) -Offline $archive -Version $tag -Dest $dest -Force -Quiet -Verify
    if ($LASTEXITCODE -ne 0) { throw "Installer failed with exit $LASTEXITCODE" }
    $line = @(& (Join-Path $dest 'atp.exe') --version 2>&1) -join "`n"
    if ($LASTEXITCODE -ne 0 -or $line -cne "atp $($tag.Substring(1))") { throw 'Installed version mismatch' }
    [Console]::Out.WriteLine($line)
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} finally {
    if ([IO.Directory]::Exists($stage)) { [IO.Directory]::Delete($stage, $true) }
}
REMOTE_OFFLINE_PS
  } | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n') || return 1
  python3 - "$dir" "$bundle" "$asset" <<'PY' | ssh -T "${SSH_OPTS[@]}" -- "$host" "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand $encoded"
import os
import sys
import zipfile

directory, bundle, asset = sys.argv[1:]
with zipfile.ZipFile(sys.stdout.buffer, "w") as carrier:
    carrier.write(os.path.join(directory, "install.ps1"), "install.ps1")
    for name in ("SHA256SUMS", asset):
        carrier.write(os.path.join(bundle, name), name)
PY
}

FAILED=0
for h in "${HOSTS[@]}"; do
  platform=unix
  if os=$(ssh -n "${SSH_OPTS[@]}" -- "$h" 'uname -s' 2>/dev/null); then
    os=${os//$'\r'/}
    case "$os" in
      Linux|Darwin) ;;
      MINGW*|MSYS*|CYGWIN*) platform=windows ;;
      *) printf '%s\tSKIPPED\tunsupported remote OS (%s)\n' "$h" "$os"; continue ;;
    esac
  else
    status=$?
    if [ "$status" -eq 255 ]; then
      printf '%s\tUNREACHABLE\tssh BatchMode connect failed\n' "$h"
    elif os=$(ssh -n "${SSH_OPTS[@]}" -- "$h" 'cmd.exe /c ver' 2>/dev/null) && [[ $os == *Windows* ]]; then
      platform=windows
    else
      printf '%s\tFAILED\tcannot identify remote OS\n' "$h"
    fi
    if [[ $platform != windows ]]; then FAILED=1; continue; fi
  fi

  status=0
  if [ -n "$bundle" ]; then
    if [[ $platform == windows ]]; then
      out=$(offline_windows "$h" 2>&1) || status=$?
    else
      out=$(offline_unix "$h" "$os" 2>&1) || status=$?
    fi
  elif [[ $platform == windows ]]; then
    out=$(install_windows "$h" "$version" "$installer_ref" 2>&1) || status=$?
  else
    # Only the validated tag and controlled installer ref cross the SSH shell boundary.
    out=$(ssh "${SSH_OPTS[@]}" -- "$h" "bash -s -- $version $installer_ref" 2>&1 <<'REMOTE'
set -eu
tag=$1
ref=$2
installer=$(mktemp)
trap 'rm -f "$installer"' EXIT
curl -fsSL "https://raw.githubusercontent.com/Dicklesworthstone/atp/$ref/install.sh" -o "$installer"
[ -s "$installer" ] || { echo 'downloaded installer is empty' >&2; exit 1; }
bash "$installer" --dest "$HOME/.local/bin" --quiet --no-skill --verify --version "$tag"
actual=$("$HOME/.local/bin/atp" --version)
[[ "$actual" =~ ^atp\ [0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'invalid installed ATP version' >&2; exit 1; }
if [ "$actual" != "atp ${tag#v}" ]; then
  echo "requested $tag but installed $actual" >&2
  exit 1
fi
printf '%s\n' "$actual"
REMOTE
    ) || status=$?
  fi
  detail=${out##*$'\n'}
  detail=${detail%$'\r'}
  if [ "$status" -ne 0 ]; then
    printf '%s\tFAILED\t%s\n' "$h" "${detail:-remote installation failed}"
    FAILED=1
  elif [ "$detail" != "atp ${version#v}" ]; then
    printf '%s\tFAILED\tremote did not confirm atp %s\n' "$h" "${version#v}"
    FAILED=1
  else
    printf '%s\tOK\t%s\n' "$h" "$detail"
  fi
done
exit "$FAILED"
