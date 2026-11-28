#!/usr/bin/env bash
# Install or update ATP on selected SSH hosts. Output is HOST<TAB>STATUS<TAB>DETAIL.
set -u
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

FAILED=0
for h in "${HOSTS[@]}"; do
  if os=$(ssh -n "${SSH_OPTS[@]}" -- "$h" 'uname -s' 2>/dev/null); then
    case "$os" in
      Linux|Darwin) ;;
      *) printf '%s\tSKIPPED\tunsupported remote OS (%s)\n' "$h" "$os"; continue ;;
    esac
  else
    status=$?
    if [ "$status" -eq 255 ]; then
      printf '%s\tUNREACHABLE\tssh BatchMode connect failed\n' "$h"
    elif os=$(ssh -n "${SSH_OPTS[@]}" -- "$h" 'cmd.exe /c ver' 2>/dev/null) && [[ $os == *Windows* ]]; then
      printf '%s\tSKIPPED\tWindows remote (use install.ps1)\n' "$h"
      continue
    else
      printf '%s\tFAILED\tcannot identify remote OS\n' "$h"
    fi
    FAILED=1
    continue
  fi

  # Only the validated tag, or the literal "latest", crosses the SSH shell boundary.
  if out=$(ssh "${SSH_OPTS[@]}" -- "$h" "bash -s -- ${version:-latest}" 2>&1 <<'REMOTE'
set -eu
tag=$1
ref=main
args=(--dest "$HOME/.local/bin" --quiet --no-skill --verify)
if [ "$tag" != latest ]; then
  ref=$tag
  args+=(--version "$tag")
fi
installer=$(mktemp)
trap 'rm -f "$installer"' EXIT
curl -fsSL "https://raw.githubusercontent.com/Dicklesworthstone/atp/$ref/install.sh" -o "$installer"
[ -s "$installer" ] || { echo 'downloaded installer is empty' >&2; exit 1; }
bash "$installer" "${args[@]}"
actual=$("$HOME/.local/bin/atp" --version)
[[ "$actual" =~ ^atp\ [0-9]+\.[0-9]+\.[0-9]+$ ]] || { echo 'invalid installed ATP version' >&2; exit 1; }
if [ "$tag" != latest ] && [ "$actual" != "atp ${tag#v}" ]; then
  echo "requested $tag but installed $actual" >&2
  exit 1
fi
printf '%s\n' "$actual"
REMOTE
  ); then
    printf '%s\tOK\t%s\n' "$h" "$(printf '%s\n' "$out" | tail -1)"
  else
    detail=$(printf '%s\n' "$out" | tail -1)
    printf '%s\tFAILED\t%s\n' "$h" "${detail:-remote installation failed}"
    FAILED=1
  fi
done
exit "$FAILED"
