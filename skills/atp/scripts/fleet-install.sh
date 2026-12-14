#!/usr/bin/env bash
# Install or update ATP on selected SSH hosts. Output is HOST<TAB>STATUS<TAB>DETAIL.
set -uo pipefail
SSH_OPTS=(-o BatchMode=yes -o ConnectTimeout=8)

usage() {
  echo 'usage: fleet-install.sh --list | [--jobs N] [--timeout SECONDS] [--version vX.Y.Z] [--offline DIR | --from-source] [--with-zstd] [--with-local-sync] [--source-rev SHA] [verification options] (--all | HOST...)' >&2
  echo '  --jobs 1..64 (default 1); --timeout 1..86400 (default 300, or 3600 for source builds)' >&2
  echo '  --verify-transfer quic|tcp|rq|all --peer-address HOST=IP (once per selected host)' >&2
  echo '  [--local-atp PATH] [--remote-python python|python3] [--rq-authenticated-control]' >&2
  echo '  --rq-resync and --quic-resync check edits and unchanged retries on the named tier or all.' >&2
  echo '  Verification sends real traffic to each IP. TCP and RQ payloads are unencrypted.' >&2
  echo '  Rollouts require Python 3.6+ on a Unix/macOS controller; remote Windows hosts are supported.' >&2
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
installer_ref=main
bundle=""
jobs=1
host_timeout=""
source_mode=0
with_zstd=0
with_local_sync=0
source_revision=""
source_stage=""
verify_transfer=""
peer_addresses=()
peer_ips=""
local_atp=""
remote_python=""
strict_rq=0
rq_resync=0
quic_resync=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --verify-transfer)
      case ${2:-} in tcp|rq|quic|all) verify_transfer=$2 ;; *) usage ;; esac
      shift 2 ;;
    --peer-address)
      [[ ${2:-} == ?*=?* ]] || usage
      peer_addresses+=("$2")
      shift 2 ;;
    --local-atp)
      [[ -n ${2:-} ]] || usage
      local_atp=$2
      shift 2 ;;
    --remote-python)
      case ${2:-} in python|python3) remote_python=$2 ;; *) usage ;; esac
      shift 2 ;;
    --rq-authenticated-control) strict_rq=1; shift ;;
    --rq-resync) rq_resync=1; shift ;;
    --quic-resync) quic_resync=1; shift ;;
    --jobs)
      [[ "${2:-}" =~ ^[1-9][0-9]?$ ]] && [ "$2" -le 64 ] || usage
      jobs=$2
      shift 2 ;;
    --timeout)
      [[ "${2:-}" =~ ^[1-9][0-9]{0,4}$ ]] && [ "$2" -le 86400 ] || usage
      host_timeout=$2
      shift 2 ;;
    --version)
      [[ "${2:-}" =~ ^v?[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
      version="v${2#v}"
      installer_ref=$version
      shift 2 ;;
    --offline)
      [ -n "${2:-}" ] || usage
      bundle=$(cd -- "$2" && pwd -P) || exit 2
      shift 2 ;;
    --from-source) source_mode=1; shift ;;
    --with-zstd) source_mode=1; with_zstd=1; shift ;;
    --with-local-sync) source_mode=1; with_local_sync=1; shift ;;
    --source-rev)
      [[ "${2:-}" =~ ^[0-9a-f]{40}$ ]] || usage
      source_mode=1
      source_revision=$2
      shift 2 ;;
    *) break ;;
  esac
done
source_features=atp-cli
if [ "$with_zstd" -eq 1 ]; then source_features+=,zstd; fi
if [ "$with_local_sync" -eq 1 ]; then source_features+=,atp-local; fi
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
  [[ -n "$h" && "$h" != -* && "$h" != *[[:space:]]* && "$h" != *[[:cntrl:]]* ]] || usage
done
duplicates=$(printf '%s\n' "${HOSTS[@]}" | LC_ALL=C sort | uniq -d)
if [ -n "$duplicates" ]; then
  printf 'Duplicate SSH hosts are not allowed: %s\n' "$duplicates" >&2
  exit 2
fi

if [ "$source_mode" -eq 1 ] && [ -n "$bundle" ]; then
  echo '--offline cannot be combined with a source build' >&2
  exit 2
fi
if [ -z "$host_timeout" ]; then
  if [ "$source_mode" -eq 1 ]; then host_timeout=3600; else host_timeout=300; fi
fi
if ! command -v python3 >/dev/null 2>&1; then
  echo 'Fleet rollouts require Python 3.6+ on the controller' >&2
  exit 2
fi
python3 -c 'import os, sys; sys.exit(0 if os.name == "posix" and sys.version_info >= (3, 6) else "Fleet rollouts require Python 3.6+ on a Unix/macOS controller")' || exit 2
script_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P) || exit 1
repo_root=$(cd "$script_dir/../../.." && pwd -P) || exit 1

# Resolve every route before downloading installers or changing a host. SSH
# aliases (especially bastion routes) do not identify a reachable ATP bind IP.
if [[ -n $verify_transfer ]]; then
  [[ $verify_transfer == all || $verify_transfer == rq || ( $strict_rq == 0 && $rq_resync == 0 ) ]] || usage
  [[ $verify_transfer == all || $verify_transfer == quic || $quic_resync == 0 ]] || usage
  [[ ${#peer_addresses[@]} -eq ${#HOSTS[@]} ]] || usage
  peer_ips=$(python3 - "${HOSTS[@]}" -- "${peer_addresses[@]}" <<'ROUTES'
import ipaddress
import sys

split = sys.argv.index("--")
hosts = sys.argv[1:split]
selected = set(hosts)
routes = {}
for pair in sys.argv[split + 1:]:
    host, _, address = pair.partition("=")
    if host not in selected or host in routes:
        sys.exit("Expected one --peer-address per selected host, got duplicate or unknown " + host)
    try:
        ip = ipaddress.ip_address(address)
    except ValueError:
        sys.exit("Invalid --peer-address for " + host)
    target = getattr(ip, "ipv4_mapped", None) or ip
    if ("%" in address or target.is_multicast or target.is_unspecified or
            target.is_loopback or str(target) == "255.255.255.255"):
        sys.exit("Expected a reachable unicast peer IP for " + host)
    routes[host] = str(ip)
print(" ".join(routes[h] for h in hosts))
ROUTES
  ) || exit 2
  local_atp=${local_atp:-atp}
  if ! sender_path=$(type -P -- "$local_atp") || [[ ! -f $sender_path || ! -x $sender_path ]]; then
    echo "Transfer verification requires a local ATP executable: $local_atp" >&2
    exit 2
  fi
  local_atp=$sender_path
  [[ ${ATP_SMOKE_TIMEOUT:-60} =~ ^[1-9][0-9]{0,5}$ ]] || {
    echo 'Invalid ATP_SMOKE_TIMEOUT' >&2; exit 2
  }
  if [[ $verify_transfer == quic || $verify_transfer == all ]]; then
    command -v openssl >/dev/null || { echo 'QUIC verification requires OpenSSL' >&2; exit 2; }
  fi
  for helper in smoke.sh peer-recv.py check-report.sh; do
    [[ -s $script_dir/$helper && -f $script_dir/$helper && -r $script_dir/$helper &&
       ( $helper != check-report.sh || -x $script_dir/$helper ) ]] || {
      echo "Missing transfer verification helper: $helper" >&2; exit 2
    }
  done
  SSH_OPTS+=(-o StrictHostKeyChecking=yes -o ForwardAgent=no)
elif (( ${#peer_addresses[@]} || strict_rq || rq_resync || quic_resync )) || [[ -n $local_atp || -n $remote_python ]]; then
  usage
fi

if [ -n "$bundle" ]; then
  [ -n "$version" ] || { echo '--offline requires --version vX.Y.Z' >&2; exit 2; }
  [ -f "$bundle/SHA256SUMS" ] && [ -s "$bundle/SHA256SUMS" ] || {
    echo "Missing release SHA256SUMS in $bundle" >&2; exit 1
  }
fi

umask 077
rollout_stage=$(mktemp -d "${TMPDIR:-/tmp}/atp-fleet.XXXXXX") || exit 1
trap 'rm -rf -- "$rollout_stage"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Resolve the source once and send the same installers to every host. Downloaded
# skill copies do not carry UPSTREAM_REV or the installers, so use main there.
# The explicit revision input prevents remote installers from resolving a newer
# pin halfway through a rollout. A release tag remains an executable-version
# check as well as the default source-pin selector.
if [ "$source_mode" -eq 1 ]; then
  source_stage="$rollout_stage/source"
  mkdir "$source_stage" || exit 1
  if [ -z "$source_revision" ]; then
    if [ -z "$version" ] && [ -f "$repo_root/UPSTREAM_REV" ]; then
      source_revision=$(cat "$repo_root/UPSTREAM_REV") || exit 1
    else
      source_revision=$(curl -fsSL --proto '=https' --proto-redir '=https' --max-time 60 \
        -A 'atp-fleet-install' \
        "https://raw.githubusercontent.com/Dicklesworthstone/atp/${version:-main}/UPSTREAM_REV") || exit 1
    fi
  fi
  if [[ ! "$source_revision" =~ ^[0-9a-f]{40}$ ]]; then
    echo 'UPSTREAM_REV must contain one lowercase 40-hex commit SHA' >&2
    exit 1
  fi
  for installer in install.sh install.ps1; do
    if [ -f "$repo_root/UPSTREAM_REV" ] && [ -f "$repo_root/$installer" ]; then
      cp "$repo_root/$installer" "$source_stage/$installer" || exit 1
    else
      curl -fsSL --proto '=https' --proto-redir '=https' --max-time 60 \
        -A 'atp-fleet-install' \
        "https://raw.githubusercontent.com/Dicklesworthstone/atp/main/$installer" \
        -o "$source_stage/$installer" || exit 1
    fi
    [ -s "$source_stage/$installer" ] || { echo "Empty source installer: $installer" >&2; exit 1; }
  done
fi

# Resolve the release once on the controller so every host receives the same
# binary even if a new release is published during the rollout.
if [ "$source_mode" -eq 0 ] && [ -z "$version" ]; then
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

install_source_unix() {
  local host=$1 remote
  remote='set -euo pipefail
revision=$1
features=$2
tag=$3
installer=$(mktemp)
cleanup() { rm -f -- "$installer"; }
trap cleanup EXIT
cat > "$installer"
[ -s "$installer" ] || { echo "empty source installer" >&2; exit 1; }
unset VERSION CHECKSUM ARTIFACT_URL OWNER REPO UPSTREAM_OWNER UPSTREAM_REPO
args=(--source-rev "$revision" --dest "$HOME/.local/bin" --quiet --no-gum --no-skill --verify)
case ",$features," in *,zstd,*) args+=(--with-zstd) ;; esac
case ",$features," in *,atp-local,*) args+=(--with-local-sync) ;; esac
if [ "$tag" != none ]; then args+=(--version "$tag"); fi
bash "$installer" "${args[@]}"
actual=$("$HOME/.local/bin/atp" --version)
[[ "$actual" =~ ^atp\ [0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo "invalid installed ATP version" >&2; exit 1; }
printf "%s source=%s features=%s\n" "$actual" "$revision" "$features"'
  # All arguments are validated tags, hashes or controlled feature names.
  ssh -T "${SSH_OPTS[@]}" -- "$host" \
    "bash -c '$remote' bash $source_revision $source_features ${version:-none}" < "$source_stage/install.sh"
}

install_source_windows() {
  local host=$1 encoded
  command -v iconv >/dev/null && command -v base64 >/dev/null || {
    echo 'Windows fleet installs require iconv and base64 on the local machine' >&2
    return 1
  }
  encoded=$({
    printf "\$revision = '%s'\n\$features = '%s'\n\$tag = '%s'\n" "$source_revision" "$source_features" "$version"
    cat <<'REMOTE_SOURCE_PS'
$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
Set-StrictMode -Version Latest
$installer = ''
try {
    $installer = [IO.Path]::GetTempFileName()
    $file = [IO.File]::Create($installer)
    try { [Console]::OpenStandardInput().CopyTo($file) } finally { $file.Dispose() }
    $content = [IO.File]::ReadAllText($installer)
    if ([string]::IsNullOrWhiteSpace($content)) { throw 'Empty source installer' }
    $profileDir = [Environment]::GetFolderPath([Environment+SpecialFolder]::UserProfile)
    if ([string]::IsNullOrWhiteSpace($profileDir)) { $profileDir = $env:USERPROFILE }
    if ([string]::IsNullOrWhiteSpace($profileDir)) { throw 'Cannot resolve the remote user profile' }
    $dest = Join-Path $profileDir '.local\bin'
    $arguments = @{ SourceRevision = $revision; Dest = $dest; Quiet = $true; Verify = $true }
    if ($features -eq 'atp-cli,zstd') { $arguments.WithZstd = $true }
    if ($tag) { $arguments.Version = $tag }
    $global:LASTEXITCODE = 0
    & ([scriptblock]::Create($content)) @arguments
    if ($LASTEXITCODE -ne 0) { throw "Installer failed with exit $LASTEXITCODE" }
    $line = @(& (Join-Path $dest 'atp.exe') --version 2>&1) -join "`n"
    $line = $line.Trim()
    if ($LASTEXITCODE -ne 0 -or $line -cnotmatch '^atp [0-9]+\.[0-9]+\.[0-9]+$') {
        throw 'Invalid installed ATP version'
    }
    if ($tag -and $line -cne "atp $($tag.Substring(1))") { throw 'Installed version mismatch' }
    [Console]::Out.WriteLine("$line source=$revision features=$features")
} catch {
    [Console]::Error.WriteLine($_.Exception.Message)
    exit 1
} finally {
    if ($installer -ne '' -and [IO.File]::Exists($installer)) { [IO.File]::Delete($installer) }
}
REMOTE_SOURCE_PS
  } | iconv -f UTF-8 -t UTF-16LE | base64 | tr -d '\r\n') || return 1
  ssh -T "${SSH_OPTS[@]}" -- "$host" \
    "powershell.exe -NoLogo -NoProfile -NonInteractive -EncodedCommand $encoded" < "$source_stage/install.ps1"
}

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

# Run in the install worker's process group and deadline. Only the local smoke
# driver writes stdout, so peer diagnostics cannot masquerade as proof rows.
verify_host() {
  local host=$1 ip=$2 platform=$3 log=$4 interpreter=$remote_python
  local line tier label prefix summary="" endpoint=$ip
  local transfer_re='^([1-9][0-9]{0,4})\), SHA-256 ([0-9a-f]{64}), ([0-9]+) ms from send start through verification$'
  local resync_re='^\(baseline=3145728, changed=([1-9][0-9]{0,6}), unchanged=0 payload bytes\)$'
  local tiers=("$verify_transfer") args=(--transport "$verify_transfer" --peer "$host" --address "$ip")
  if [[ -z $interpreter ]]; then
    if [[ $platform == windows ]]; then interpreter=python; else interpreter=python3; fi
  fi
  args+=(--remote-python "$interpreter" --remote-atp @installed)
  if (( strict_rq )); then args+=(--rq-authenticated-control); fi
  if (( rq_resync )); then args+=(--rq-resync); fi
  if (( quic_resync )); then args+=(--quic-resync); fi
  if ! "$BASH" "$script_dir/smoke.sh" "${args[@]}" -- "$local_atp" >"$log" 2>"$log.err"; then
    # Do not forward arbitrary endpoint logs (or credentials) into fleet TSV.
    grep -m 1 '^FAIL:' "$log.err" | cut -c 1-256
    return 1
  fi
  if [[ $ip == *:* ]]; then endpoint="[$ip]"; fi
  if [[ $verify_transfer == all ]]; then tiers=(tcp rq quic); fi
  for tier in "${tiers[@]}"; do
    prefix="OK: 3 MiB $tier transfer to $host ($endpoint:"
    line=$(grep -F -- "$prefix" "$log") || return 1
    [[ $line == "$prefix"* ]] || return 1
    [[ ${line#"$prefix"} =~ $transfer_re ]] || return 1
    (( BASH_REMATCH[1] <= 65535 )) || return 1
    summary+=" $tier.sha256=${BASH_REMATCH[2]} $tier.ms=${BASH_REMATCH[3]}"

    # A full copy can pass the hash check even if the receiver silently
    # ignored delta negotiation. Require a distinct receipt for each edit.
    case $tier in
      rq) (( rq_resync )) || continue; label=RQ ;;
      quic) (( quic_resync )) || continue; label=QUIC ;;
      *) continue ;;
    esac
    prefix="OK: authenticated $label resync verified "
    line=$(grep "^$prefix" "$log") || return 1
    [[ ${line#"$prefix"} =~ $resync_re ]] || return 1
    (( BASH_REMATCH[1] < 3145728 )) || return 1
    summary+=" $tier.changed_bytes=${BASH_REMATCH[1]} $tier.unchanged_bytes=0"
  done
  printf 'verified=%s address=%s%s' "$verify_transfer" "$ip" "$summary"
}

run_host() {
  local h=$1 remote_log=$2 ip=$3 platform os status detail suffix actual proof
  platform=unix
  if ssh -n "${SSH_OPTS[@]}" -- "$h" 'uname -s' > "$remote_log" 2>/dev/null; then
    os=$(head -c 256 "$remote_log")
    os=${os//$'\r'/}
    case "$os" in
      Linux|Darwin) ;;
      MINGW*|MSYS*|CYGWIN*) platform=windows ;;
      *)
        if [[ -n $verify_transfer ]]; then
          printf '%s\tFAILED\tunsupported remote OS for transfer verification\n' "$h"; return 1
        fi
        printf '%s\tSKIPPED\tunsupported remote OS (%s)\n' "$h" "$os"; return 0 ;;
    esac
  else
    status=$?
    if [ "$status" -eq 255 ]; then
      printf '%s\tUNREACHABLE\tssh BatchMode connect failed\n' "$h"
    elif ssh -n "${SSH_OPTS[@]}" -- "$h" 'cmd.exe /c ver' > "$remote_log" 2>/dev/null &&
        os=$(head -c 256 "$remote_log") && [[ $os == *Windows* ]]; then
      platform=windows
    else
      printf '%s\tFAILED\tcannot identify remote OS\n' "$h"
    fi
    if [[ $platform != windows ]]; then return 1; fi
  fi

  status=0
  if [ "$source_mode" -eq 1 ]; then
    if [[ $source_features == *,atp-local && ( $platform == windows || $os != Linux ) ]]; then
      printf '%s\tFAILED\t--with-local-sync requires Linux/glibc\n' "$h"
      return 1
    fi
    if [[ $platform == windows ]]; then
      install_source_windows "$h" > "$remote_log" 2>&1 || status=$?
    else
      install_source_unix "$h" > "$remote_log" 2>&1 || status=$?
    fi
  elif [ -n "$bundle" ]; then
    if [[ $platform == windows ]]; then
      offline_windows "$h" > "$remote_log" 2>&1 || status=$?
    else
      offline_unix "$h" "$os" > "$remote_log" 2>&1 || status=$?
    fi
  elif [[ $platform == windows ]]; then
    install_windows "$h" "$version" "$installer_ref" > "$remote_log" 2>&1 || status=$?
  else
    # Only the validated tag and controlled installer ref cross the SSH shell boundary.
    ssh "${SSH_OPTS[@]}" -- "$h" "bash -s -- $version $installer_ref" > "$remote_log" 2>&1 <<'REMOTE'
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
    status=$?
  fi
  detail=$(tail -c 4096 "$remote_log" | tail -n 1)
  detail=${detail%$'\r'}
  detail=${detail//$'\t'/ }
  detail=${detail//$'\r'/ }
  if [ "$status" -ne 0 ]; then
    printf '%s\tFAILED\t%s\n' "$h" "${detail:-remote installation failed}"
    return 1
  elif [ "$source_mode" -eq 1 ]; then
    suffix=" source=$source_revision features=$source_features"
    actual=${detail%"$suffix"}
    if [[ "$detail" != *"$suffix" || ! "$actual" =~ ^atp\ [0-9]+\.[0-9]+\.[0-9]+$ ]] ||
        { [ -n "$version" ] && [ "$actual" != "atp ${version#v}" ]; }; then
      printf '%s\tFAILED\tremote did not confirm the requested source build\n' "$h"
      return 1
    fi
  elif [ "$detail" != "atp ${version#v}" ]; then
    printf '%s\tFAILED\tremote did not confirm atp %s\n' "$h" "${version#v}"
    return 1
  fi
  if [[ -n $verify_transfer ]]; then
    if ! proof=$(verify_host "$h" "$ip" "$platform" "$remote_log.proof"); then
      printf '%s\tFAILED\tinstalled %s, %s transfer verification failed (%s)\n' \
        "$h" "$detail" "$verify_transfer" "${proof:-missing transfer evidence}"
      return 1
    fi
    detail+=" $proof"
  fi
  printf '%s\tOK\t%s\n' "$h" "$detail"
}

# Snapshot the resolved inputs, functions and Bash arrays once. Each worker
# receives the host and optional address as arguments, never as shell code.
# declare -p/-f also preserve quoting on the Bash 3.2 shipped by macOS.
worker="$rollout_stage/worker.sh"
{
  printf '#!/usr/bin/env bash\nset -uo pipefail\n'
  declare -p SSH_OPTS version installer_ref bundle source_mode source_features \
    source_revision source_stage repo_root script_dir verify_transfer local_atp remote_python strict_rq rq_resync quic_resync
  declare -f install_source_unix install_source_windows install_windows \
    offline_installer_dir offline_unix offline_windows verify_host run_host
  printf '\nrun_host "$1" "$2" "$3"\n'
} > "$worker" || exit 1

# Exec preserves the controller PID for cancellation. The Python supervisor
# owns cleanup from here and gives each worker its own local process group,
# including SSH and any carrier pipeline. Closing SSH does not guarantee that
# a remote compiler or installer has stopped; timed-out hosts need inspection.
exec python3 - "$rollout_stage" "$BASH" "$jobs" "$host_timeout" "$peer_ips" "${HOSTS[@]}" <<'SUPERVISOR'
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import time


stage, shell = Path(sys.argv[1]), sys.argv[2]
jobs, timeout = int(sys.argv[3]), int(sys.argv[4])
hosts = sys.argv[6:]
addresses = sys.argv[5].split() if sys.argv[5] else [""] * len(hosts)
interrupted = 0
active = {}
results = {}


def interrupt(signum, _frame):
    global interrupted
    if not interrupted:
        interrupted = signum


for signum in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
    signal.signal(signum, interrupt)


def signal_group(process, signum):
    try:
        os.killpg(process.pid, signum)
    except ProcessLookupError:
        pass


def clean_detail(detail):
    return "".join(char if char.isprintable() else " " for char in detail)[:4096]


def failed(host, detail):
    return "{}\tFAILED\t{}".format(host, clean_detail(detail))


def worker_result(index, process):
    # Workers emit one result row, after capturing the remote installation's
    # output. Bound diagnostics even if a peer produces an oversized last line.
    with (stage / (str(index) + ".log")).open("rb") as log:
        log.seek(0, os.SEEK_END)
        log.seek(max(0, log.tell() - 8192))
        lines = log.read().decode("utf-8", errors="replace").splitlines()
    fields = lines[-1].split("\t", 2) if lines else []
    host = hosts[index]
    if (len(fields) != 3 or fields[0] != host or
            fields[1] not in ("OK", "FAILED", "UNREACHABLE", "SKIPPED")):
        return failed(host, "installation worker exited without a valid result"), True
    status, detail = fields[1:]
    if process.returncode != 0 and status in ("OK", "SKIPPED"):
        return failed(host, "installation worker exited with status {}".format(process.returncode)), True
    return "{}\t{}\t{}".format(host, status, clean_detail(detail)), status not in ("OK", "SKIPPED")


def stop_worker(state, detail):
    signal_group(state["process"], signal.SIGTERM)
    state["stopping"] = time.monotonic() + 1
    state["failure"] = detail


def finish_stopped(state):
    # Do not poll/reap the leader during the grace period. Its PID reserves the
    # process-group identity until we kill any descendants that ignored TERM.
    process = state["process"]
    signal_group(process, signal.SIGKILL)
    process.wait(timeout=2)


def supervise():
    next_host = 0
    next_result = 0
    any_failed = False
    while next_host < len(hosts) or active:
        if interrupted:
            for state in active.values():
                if not state.get("stopping"):
                    stop_worker(state, "rollout interrupted; local SSH session stopped")
            while next_host < len(hosts):
                results[next_host] = (failed(hosts[next_host], "rollout interrupted before host started"), True)
                next_host += 1

        while not interrupted and next_host < len(hosts) and len(active) < jobs:
            index = next_host
            next_host += 1
            try:
                with (stage / (str(index) + ".log")).open("wb") as log:
                    process = subprocess.Popen(
                        [shell, str(stage / "worker.sh"), hosts[index],
                         str(stage / (str(index) + ".remote.log")), addresses[index]],
                        stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT,
                        start_new_session=True,
                    )
                active[index] = {"process": process, "deadline": time.monotonic() + timeout}
            except OSError as error:
                results[index] = (failed(hosts[index], "cannot start installation worker: {}".format(error)), True)

        now = time.monotonic()
        for index, state in list(active.items()):
            if state.get("stopping"):
                if now >= state["stopping"]:
                    finish_stopped(state)
                    del active[index]
                    results[index] = (failed(hosts[index], state["failure"]), True)
            elif state["process"].poll() is not None:
                # poll() reaped the leader: its PID must never be used for
                # group signaling again, even if reading its log now fails.
                del active[index]
                try:
                    results[index] = worker_result(index, state["process"])
                except OSError as error:
                    results[index] = (failed(hosts[index], "cannot read installation result: {}".format(error)), True)
            elif now >= state["deadline"]:
                stop_worker(state, "timed out after {} seconds; local SSH session stopped".format(timeout))

        # Concurrency changes completion order, but the public TSV always
        # follows the caller's host order and contains exactly one row per host.
        while next_result in results:
            row, failure = results.pop(next_result)
            print(row, flush=True)
            any_failed = any_failed or failure
            next_result += 1
        if active:
            time.sleep(0.05)
    return 128 + interrupted if interrupted else int(any_failed)


try:
    sys.exit(supervise())
finally:
    # Covers cancellation, closed output pipes and unexpected controller
    # failures as well as ordinary completion. Only our own groups are signaled.
    if active:
        for state in active.values():
            if not state.get("stopping"):
                stop_worker(state, "controller stopped")
        remaining = max(state["stopping"] for state in active.values()) - time.monotonic()
        if remaining > 0:
            time.sleep(remaining)
        for state in active.values():
            finish_stopped(state)
    shutil.rmtree(stage)
SUPERVISOR
