#!/usr/bin/env bash
# Exercise the actual remote Bash command locally using fake SSH and downloads.
set -euo pipefail
fleet=$(cd "$(dirname "$0")/../skills/atp/scripts" && pwd)/fleet-install.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export HOME="$work/home" PATH="$work/bin:$PATH"
mkdir -p "$work/bin" "$HOME/.ssh" "$HOME/.local/bin"
cat >"$HOME/.ssh/config" <<'CONFIG'
Host=alpha beta # a comment
Host alpha
Host staging-* !excluded box[12]
CONFIG
cat >"$work/bin/ssh" <<'SSH'
#!/usr/bin/env bash
while [ "$1" != -- ]; do shift; done
shift
host=$1; shift
case "$host" in
  offline) exit 255 ;;
  win)
    [ "$1" = 'cmd.exe /c ver' ] || exit 1
    echo 'Microsoft Windows [Version 10.0]'
    exit 0 ;;
esac
if [ "$1" = 'uname -s' ]; then echo Linux; exit 0; fi
ATP_FIXTURE_HOST="$host" bash -c "$1"
SSH
cat >"$work/bin/curl" <<'CURL'
#!/usr/bin/env bash
set -eu
[ "$1" = '-fsSL' ] && [ "$3" = '-o' ]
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
if [ "$ATP_FIXTURE_HOST" = 'beta' ]; then [ "$6 $7" = '--version v0.3.8' ]; fi
v=0.3.8
[ "$ATP_FIXTURE_HOST" != 'stale' ] || v=0.3.7
printf '#!/bin/sh\necho "atp %s"\n' "$v" > "$2/atp"
chmod +x "$2/atp"
INSTALL
CURL
chmod +x "$work/bin/"*
test "$(bash "$fleet" --list)" = $'alpha\nbeta'
test "$(bash "$fleet" alpha)" = $'alpha\tOK\tatp 0.3.8'
test "$(bash "$fleet" --version 0.3.8 beta)" = $'beta\tOK\tatp 0.3.8'
if rows=$(bash "$fleet" --version v0.3.8 interrupted empty offline stale win beta); then
  echo "mixed fleet incorrectly succeeded" >&2
  exit 1
fi
test "$(printf '%s\n' "$rows" | cut -f1,2)" = $'interrupted\tFAILED\nempty\tFAILED\noffline\tUNREACHABLE\nstale\tFAILED\nwin\tSKIPPED\nbeta\tOK'
if bash "$fleet" --all beta >/dev/null 2>&1; then exit 1; fi
if bash "$fleet" --version main beta >/dev/null 2>&1; then exit 1; fi
echo 'Fleet reports passed for pinned/latest installs, interrupted and empty downloads, stale versions and mixed hosts.'
