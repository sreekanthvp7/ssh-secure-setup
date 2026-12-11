#!/usr/bin/env bash
# connect.sh - one-time setup on your Mac or Linux computer.
#
#   curl -fsSL https://sshsetup.infowebs.in/connect.sh | bash
#   curl -fsSL .../connect.sh | bash -s -- ssh.example.com john          # skip the questions
#
# Installs cloudflared, makes a key on THIS computer, saves an "ssh <server>" shortcut,
# puts the key on the server (asks the password once), checks that key login works, and then
# locks the server down with ssh-secure-setup.sh (asks the sudo password once).
# If the key login does not work, it stops and the server is not changed.
#
# Options: --no-lockdown  only set up this computer and the key
#          --no-tunnel    connect directly (LAN or open port), no Cloudflare
#          --port N       SSH port (with --no-tunnel)
set -euo pipefail

BASE=${SSS_BASE:-https://sshsetup.infowebs.in}
HOST=""; RUSER=""; LOCK=1; TUNNEL=1; PORT=""

say()  { printf '\033[36m==>\033[0m %s\n' "$*"; }
ok()   { printf '\033[32m ok\033[0m %s\n' "$*"; }
die()  { printf '\033[31mERROR:\033[0m %s\n' "$*" >&2; exit 1; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --no-lockdown) LOCK=0; shift ;;
    --no-tunnel) TUNNEL=0; shift ;;
    --port) PORT="${2:?}"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0" 2>/dev/null || true; exit 0 ;;
    -*) die "unknown option $1" ;;
    *) if [[ -z "$HOST" ]]; then HOST=$1; else RUSER=$1; fi; shift ;;
  esac
done

[[ -r /dev/tty ]] || die "run this from a terminal"
[[ -n "$HOST" ]] || read -rp "Server address (e.g. ssh.example.com): " HOST </dev/tty
[[ -n "$RUSER" ]] || read -rp "Username on the server: " RUSER </dev/tty
[[ "$HOST" =~ ^[A-Za-z0-9.-]+$ ]] || die "invalid server address: $HOST"
[[ "$RUSER" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "invalid username: $RUSER"
# an IP address (e.g. 10.10.10.23) is reached directly on the LAN, not through Cloudflare
if [[ $TUNNEL -eq 1 && "$HOST" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; then
  TUNNEL=0; ok "$HOST is an IP address: connecting directly (no Cloudflare tunnel)"
fi

# 1. cloudflared
if [[ $TUNNEL -eq 1 ]] && ! command -v cloudflared >/dev/null; then
  say "installing cloudflared"
  if [[ "$(uname)" == Darwin ]]; then
    command -v brew >/dev/null || die "install Homebrew first (https://brew.sh), then run this again"
    brew install cloudflared
  elif command -v dpkg >/dev/null; then
    arch=$(dpkg --print-architecture); tmp=$(mktemp -d)
    curl -fsSL -o "$tmp/cf.deb" "https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-$arch.deb"
    sudo dpkg -i "$tmp/cf.deb" </dev/tty; rm -rf "$tmp"
  else
    die "install cloudflared for your system (https://developers.cloudflare.com/cloudflare-one/connections/connect-networks/downloads/), then run this again"
  fi
fi
[[ $TUNNEL -eq 0 ]] || { command -v cloudflared >/dev/null && ok "cloudflared $(cloudflared --version 2>/dev/null | awk '{print $3}')"; }

# 2. key on this computer
mkdir -p ~/.ssh && chmod 700 ~/.ssh
KEY=~/.ssh/${HOST//./_}_${RUSER}_ed25519
if [[ -f "$KEY" ]]; then ok "using existing key $KEY"
else ssh-keygen -q -t ed25519 -N "" -C "$RUSER@$HOST from $(hostname -s 2>/dev/null || hostname)" -f "$KEY"; ok "created key $KEY"; fi

# 3. shortcut: replace any old block for this host
CFG=~/.ssh/config; touch "$CFG"; chmod 600 "$CFG"
if grep -qiE "^[[:space:]]*Host[[:space:]]+$HOST[[:space:]]*$" "$CFG"; then
  cp -p "$CFG" "$CFG.bak-$(date +%Y%m%d-%H%M%S)"
  awk -v h="$HOST" 'BEGIN{IGNORECASE=1} /^[[:space:]]*(Host|Match)[[:space:]]/{skip=(tolower($1)=="host" && tolower($2)==tolower(h) && NF==2)} !skip' "$CFG" >"$CFG.new" && mv "$CFG.new" "$CFG"
fi
{
  echo ""; echo "Host $HOST"; echo "    User $RUSER"; echo "    IdentityFile $KEY"; echo "    IdentitiesOnly yes"
  [[ -n "$PORT" ]] && echo "    Port $PORT"
  [[ $TUNNEL -eq 1 ]] && echo "    ProxyCommand cloudflared access ssh --hostname %h"
} >>"$CFG"
ok "shortcut saved: ssh $HOST"

# 4. key on the server
if ssh -o BatchMode=yes -o ConnectTimeout=20 "$HOST" true 2>/dev/null; then
  ok "key login already works"
else
  say "putting the key on $HOST (type $RUSER's password; first time also confirm the server fingerprint)"
  ssh -o PreferredAuthentications=password,keyboard-interactive -o ConnectTimeout=20 "$HOST" \
    'umask 077; mkdir -p ~/.ssh; cat >> ~/.ssh/authorized_keys' <"$KEY.pub" \
    || die "could not log in to $HOST with a password (see the message above); the server was NOT changed"
  ssh -o BatchMode=yes -o ConnectTimeout=20 "$HOST" true 2>/dev/null \
    || die "the key was sent but key login still fails; the server was NOT changed"
  ok "key login works"
fi

# 5. lock the server down
if [[ $LOCK -eq 1 ]]; then
  say "locking $HOST down (type $RUSER's password for sudo)"
  ssh -t "$HOST" "f=\$(mktemp) && (curl -fsSL $BASE/ssh-secure-setup.sh -o \$f || wget -qO \$f $BASE/ssh-secure-setup.sh) && sudo bash \$f -u $RUSER --no-key --fix-conflicts; rc=\$?; rm -f \$f; exit \$rc" </dev/tty \
    || die "the server script stopped (see above). Your key login still works: ssh $HOST"
  # 6. check
  ssh -o BatchMode=yes -o ConnectTimeout=20 "$HOST" true 2>/dev/null || die "key login failed after lockdown; use the open session or the office LAN to check"
  methods=$(ssh -v -o BatchMode=yes -o PubkeyAuthentication=no -o ConnectTimeout=20 "$HOST" true 2>&1 | grep -m1 'Authentications that can continue' | sed 's/.*continue: //' | tr -d '\r ' || true)
  if [[ $TUNNEL -eq 0 && "$methods" == *publickey* && "$methods" == *password* ]]; then
    ok "locked down: keys only from the internet; passwords still allowed on the office LAN (by design)"
  else
  [[ "$methods" == publickey ]] && ok "server now accepts keys only from here (password refused)" || echo "  ! server offers: ${methods:-unknown} (expected publickey only)"
  fi
fi

echo
say "Done. Connect with:  ssh $HOST"
echo "   Back up $KEY somewhere safe (password manager or encrypted USB)."
