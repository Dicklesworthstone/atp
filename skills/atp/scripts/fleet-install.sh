#!/usr/bin/env bash
# Install or update ATP on selected SSH hosts. Output is HOST<TAB>STATUS<TAB>DETAIL.
set -uo pipefail
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

usage() {
  echo 'usage: fleet-install.sh --list | [--version vX.Y.Z] (--all | HOST...)' >&2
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
if [ "${1:-}" = "--version" ]; then
  [[ "${2:-}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
  version="v${2#v}"
  installer_ref=$version
  shift 2
fi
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
  if [[ $platform == windows ]]; then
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
