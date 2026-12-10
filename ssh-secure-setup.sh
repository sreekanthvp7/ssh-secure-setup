#!/usr/bin/env bash
# ssh-secure-setup.sh - give a user key login and lock SSH down.
#
# Result:
#   * From the internet / Cloudflare tunnel: key login only
#   * From the office LAN: password login also allowed
#   * root cannot log in over SSH at all
#
# Usage (run on the server):
#   sudo ssh-secure-setup.sh                       # current user, new key generated
#   sudo ssh-secure-setup.sh -u john --create-user # new user john + new key
#   sudo ssh-secure-setup.sh -k "ssh-ed25519 AAAA... me@pc"   # use a key made on your PC
#   sudo ssh-secure-setup.sh --key-only            # step 1: make + install a key, SSH rules unchanged
#   sudo ssh-secure-setup.sh --no-key              # step 2 (after downloading + testing the key): lock down
#   sudo ssh-secure-setup.sh --dry-run             # show what would change, change nothing
#   ssh-secure-setup.sh --help
set -euo pipefail

VERSION=1.2
POLICY=/etc/ssh/sshd_config.d/00-access-policy.conf

USER_NAME=""; PUBKEY=""; MAKE_KEY=1; KEYTYPE=ed25519; LAN=""; LAN_PW=1
CREATE=0; ADD_SUDO=0; SHOW=0; DRY=0; LOCK_ROOT=0; KEY_ONLY=0; FIX=0

c() { [[ -t 1 ]] && printf '\033[%sm' "$1" || true; }
info() { echo "$(c 36)==>$(c 0) $*"; }
ok()   { echo "$(c 32) ok$(c 0) $*"; }
warn() { echo "$(c 33)  !$(c 0) $*" >&2; }
die()  { echo "$(c 31)ERROR:$(c 0) $*" >&2; exit 1; }

usage() { cat <<EOF
ssh-secure-setup.sh v$VERSION - key login for a user, root blocked, passwords LAN-only

Options:
  -u, --user NAME        user to set up (default: the user who ran sudo)
      --create-user      create the user if missing (asks for a password, used on the LAN)
      --sudo             with --create-user: add the new user to the sudo group
  -k, --pubkey KEY|FILE  install this public key instead of generating one
                         (best: make the key on your PC, the private key never leaves it)
      --no-key           do not add a key; just apply the policy (user must already have one)
      --rsa              generate RSA 4096 (PEM) instead of ed25519 (for very old tools)
      --key-only         only create/install the key; leave SSH rules unchanged, so you can
                         download and test the key while passwords still work
      --show             print the generated private key so you can copy-paste it
      --lan CIDR[,CIDR]  networks allowed to use passwords (default: auto-detected LAN)
      --no-lan-password  keys only everywhere, also on the LAN
      --lock-root        also lock root's password (sudo still works)
      --fix-conflicts    remove 127.0.0.1 / ::1 / localhost from other files' 'Match Address'
                         rules (they open passwords to all tunnel traffic); backups kept
      --dry-run          show what would change, change nothing
  -h, --help
EOF
}

ARGS=("$@")
while [[ $# -gt 0 ]]; do
  case "$1" in
    -u|--user) USER_NAME="${2:?}"; shift 2 ;;
    --create-user) CREATE=1; shift ;;
    --sudo) ADD_SUDO=1; shift ;;
    -k|--pubkey) PUBKEY="${2:?}"; shift 2 ;;
    --no-key) MAKE_KEY=0; shift ;;
    --rsa) KEYTYPE=rsa; shift ;;
    --key-only) KEY_ONLY=1; shift ;;
    --show) SHOW=1; shift ;;
    --lan) LAN="${2:?}"; shift 2 ;;
    --no-lan-password) LAN_PW=0; shift ;;
    --lock-root) LOCK_ROOT=1; shift ;;
    --fix-conflicts) FIX=1; shift ;;
    --dry-run) DRY=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; die "unknown option: $1" ;;
  esac
done

[[ $EUID -eq 0 ]] || exec sudo -- "$0" "${ARGS[@]}"
command -v sshd >/dev/null || die "OpenSSH server (sshd) is not installed"

# ---------- who ----------
USER_NAME="${USER_NAME:-${SUDO_USER:-}}"
[[ -n "$USER_NAME" && "$USER_NAME" != root ]] || die "say which user to set up: -u NAME (root is never allowed over SSH)"
[[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || die "invalid user name: $USER_NAME"

# ---------- LAN ----------
is_private() { python3 - "$1" <<'PY'
import ipaddress, sys
n = ipaddress.ip_network(sys.argv[1], strict=False)
sys.exit(0 if n.is_private and not n.is_loopback else 1)
PY
}
first_host() { python3 -c 'import ipaddress,sys;n=ipaddress.ip_network(sys.argv[1],strict=False);print(next(n.hosts(),n.network_address))' "$1"; }

if [[ $LAN_PW -eq 1 ]]; then
  if [[ -z "$LAN" ]]; then
    DEV=$(ip -4 route show default | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1); exit}}')
    [[ -n "$DEV" ]] || die "no default route; give the office network with --lan 192.168.1.0/24"
    LAN=$(ip -4 -o route show dev "$DEV" scope link | awk '$1 ~ /\// {print $1}' | sort -u | paste -sd, -)
    [[ -n "$LAN" ]] || die "could not detect the LAN; give it with --lan 192.168.1.0/24"
  fi
  IFS=, read -ra NETS <<<"$LAN"
  for n in "${NETS[@]}"; do
    is_private "$n" || die "$n is not a private (LAN) network; passwords would be open to the internet"
  done
fi

# ---------- user ----------
if ! id "$USER_NAME" &>/dev/null; then
  [[ $CREATE -eq 1 ]] || die "user $USER_NAME does not exist (add --create-user)"
  if [[ $DRY -eq 1 ]]; then info "would create user $USER_NAME"; else
    info "creating user $USER_NAME"
    adduser --disabled-password --gecos "" "$USER_NAME" >/dev/null
    if [[ $LAN_PW -eq 1 ]]; then echo "Set a password for $USER_NAME (used for LAN logins and sudo):"; passwd "$USER_NAME"; fi
    [[ $ADD_SUDO -eq 1 ]] && usermod -aG sudo "$USER_NAME" && ok "added $USER_NAME to sudo"
  fi
fi
HOME_DIR=$(getent passwd "$USER_NAME" | cut -d: -f6 || true)
HOME_DIR=${HOME_DIR:-/home/$USER_NAME}
AK="$HOME_DIR/.ssh/authorized_keys"
HOST=$(hostname -s)

add_key() {  # $1 = public key line
  install -d -m 700 -o "$USER_NAME" -g "$(id -gn "$USER_NAME")" "$HOME_DIR/.ssh"
  touch "$AK"; chown "$USER_NAME:" "$AK"; chmod 600 "$AK"
  local body; body=$(awk '{print $2}' <<<"$1")
  if grep -qF "$body" "$AK"; then ok "key already in $AK"; else echo "$1" >>"$AK"; ok "key added to $AK"; fi
}

key_help() {
  [[ -n "$KEYFILE" ]] || return 0
  local lan_ip; lan_ip=$(ip -4 -o addr show scope global 2>/dev/null | awk '{split($4,a,"/"); print a[1]; exit}')
  echo
  info "Private key: $KEYFILE"
  echo "   Download it to your PC, then delete it from the server. In PowerShell / Terminal on the PC:"
  echo "     through the Cloudflare tunnel (only while password login still works there):"
  echo "       scp -o ProxyCommand=\"cloudflared access ssh --hostname %h\" $USER_NAME@<tunnel-hostname>:$KEYFILE ."
  echo "     from the office LAN:"
  echo "       scp $USER_NAME@${lan_ip:-<server-LAN-IP>}:$KEYFILE ."
  echo "   Then on the server:  rm $KEYFILE"
  if [[ $SHOW -eq 1 ]]; then echo; echo "----- copy everything between the lines into a file named $(basename "$KEYFILE") -----"; cat "$KEYFILE"; echo "-----"; fi
}

# ---------- key ----------
KEYFILE=""
if [[ -n "$PUBKEY" ]]; then
  [[ -f "$PUBKEY" ]] && PUBKEY=$(head -n1 "$PUBKEY")
  ssh-keygen -l -f /dev/stdin <<<"$PUBKEY" >/dev/null 2>&1 || die "that is not a valid public key"
  [[ "$PUBKEY" == *PRIVATE* ]] && die "that is a PRIVATE key; give the public one (.pub)"
  if [[ $DRY -eq 1 ]]; then info "would add the given key to $AK"; else add_key "$PUBKEY"; fi
elif [[ $MAKE_KEY -eq 1 ]]; then
  KEYFILE="$HOME_DIR/$HOST-$USER_NAME.pem"
  [[ -e "$KEYFILE" ]] && KEYFILE="$HOME_DIR/$HOST-$USER_NAME-$(date +%Y%m%d-%H%M%S).pem"
  if [[ $DRY -eq 1 ]]; then info "would generate a $KEYTYPE key -> $KEYFILE"; else
    TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
    if [[ $KEYTYPE == rsa ]]; then ssh-keygen -q -t rsa -b 4096 -m PEM -N "" -C "$USER_NAME@$HOST" -f "$TMP/k"
    else ssh-keygen -q -t ed25519 -N "" -C "$USER_NAME@$HOST" -f "$TMP/k"; fi
    install -m 600 -o "$USER_NAME" -g "$(id -gn "$USER_NAME")" "$TMP/k" "$KEYFILE"
    add_key "$(cat "$TMP/k.pub")"
    ok "private key saved: $KEYFILE"
  fi
fi

if [[ $DRY -eq 0 ]]; then
  NKEYS=$(grep -cE '^(ssh-|ecdsa-|sk-)' "$AK" 2>/dev/null || true)
  [[ "${NKEYS:-0}" -gt 0 ]] || die "$USER_NAME has no SSH key; applying the policy now would lock them out"
fi

if [[ $KEY_ONLY -eq 1 ]]; then
  ok "key ready; SSH rules NOT changed (--key-only)"
  key_help
  echo
  info "Next: download the key, test a login with it, then lock SSH down with:"
  echo "     sudo $0 -u $USER_NAME --no-key"
  exit 0
fi

# ---------- policy ----------
POLICY_TEXT="# Written by ssh-secure-setup.sh v$VERSION on $(date '+%F %T')
# Internet / Cloudflare tunnel: keys only. root: never.
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitRootLogin no"
if [[ $LAN_PW -eq 1 ]]; then POLICY_TEXT+="

# Office LAN: password also allowed (tunnel traffic arrives from 127.0.0.1, so it stays key-only)
Match Address $LAN
    PasswordAuthentication yes"
fi

grep -qE '^\s*Include\s+/etc/ssh/sshd_config\.d/\*\.conf' /etc/ssh/sshd_config \
  || die "/etc/ssh/sshd_config does not include sshd_config.d/*.conf; cannot apply safely"

# Test the new policy on a copy of the full config before touching anything.
fix_localhost() {  # drop loopback addresses from 'Match Address' lists in $1; exit 0 if changed
  python3 - "$1" <<'PY2'
import re, sys
p = sys.argv[1]; L = open(p).read().split('\n'); ch = False
DROP = {'127.0.0.1', '127.0.0.1/32', '127.0.0.0/8', '::1', '::1/128', 'localhost'}
for i, l in enumerate(L):
    m = re.match(r'^(\s*Match\s+)(.*)$', l, re.I)
    if not m: continue
    t = m.group(2).split()
    for j in range(len(t) - 1):
        if t[j].lower() == 'address':
            a = t[j + 1].split(','); k = [x for x in a if x.lower() not in DROP]
            if k != a:
                t[j + 1] = ','.join(k) if k else '192.0.2.1/32'; ch = True
    L[i] = m.group(1) + ' '.join(t)
if ch: open(p, 'w').write('\n'.join(L))
sys.exit(0 if ch else 1)
PY2
}
SIM=$(mktemp -d); trap 'rm -rf "$SIM" "${TMP:-}"' EXIT
mkdir "$SIM/d" "$SIM/main"
for f in /etc/ssh/sshd_config.d/*.conf; do [[ -e "$f" && "$f" != "$POLICY" ]] && cp "$f" "$SIM/d/"; done
cp /etc/ssh/sshd_config "$SIM/main/sshd_config"
FIXED=()   # pairs "sim-copy|real-path"
if [[ $FIX -eq 1 ]]; then
  for f in "$SIM"/d/*.conf "$SIM/main/sshd_config"; do
    [[ -e "$f" ]] || continue
    if [[ "$f" == "$SIM/main/sshd_config" ]]; then real=/etc/ssh/sshd_config; else real=/etc/ssh/sshd_config.d/$(basename "$f"); fi
    if fix_localhost "$f"; then FIXED+=("$f|$real"); ok "will remove loopback addresses from Match rules in $real"; fi
  done
fi
printf '%s\n' "$POLICY_TEXT" >"$SIM/d/$(basename "$POLICY")"
sed "s#/etc/ssh/sshd_config\.d/\*\.conf#$SIM/d/*.conf#" "$SIM/main/sshd_config" >"$SIM/sshd_config"
sshd -t -f "$SIM/sshd_config" || die "new config does not pass sshd -t; nothing changed"

eff() { sshd -T -f "$1" -C "user=$2,host=check,addr=$3" 2>/dev/null | awk -v k="$4" '$1==k{print $2}'; }
check() {  # $1 = config file; prints problems, returns 1 if any
  local cfg=$1 bad=0 v
  for a in 127.0.0.1 203.0.113.10; do
    v=$(eff "$cfg" "$USER_NAME" $a passwordauthentication); [[ $v == no ]] || { echo "password still allowed from $a (internet/tunnel)"; bad=1; }
    v=$(eff "$cfg" "$USER_NAME" $a kbdinteractiveauthentication); [[ $v == no ]] || { echo "keyboard-interactive still allowed from $a"; bad=1; }
  done
  v=$(eff "$cfg" root 203.0.113.10 permitrootlogin); [[ $v == no ]] || { echo "root login is '$v' from the internet"; bad=1; }
  v=$(eff "$cfg" "$USER_NAME" 203.0.113.10 pubkeyauthentication); [[ $v == yes ]] || { echo "key login is off"; bad=1; }
  if [[ $LAN_PW -eq 1 ]]; then
    local h; h=$(first_host "${NETS[0]}")
    v=$(eff "$cfg" "$USER_NAME" "$h" passwordauthentication); [[ $v == yes ]] || { echo "password NOT allowed from LAN $h (another file overrides it)"; bad=1; }
  fi
  return $bad
}
if ! PROBLEMS=$(check "$SIM/sshd_config"); then
  echo "$PROBLEMS" | sed 's/^/   - /' >&2
  warn "files that also set these options:"
  grep -lE '^\s*(PasswordAuthentication|KbdInteractiveAuthentication|PermitRootLogin|Match)\b' /etc/ssh/sshd_config /etc/ssh/sshd_config.d/*.conf 2>/dev/null | grep -v "$POLICY" | sed 's/^/     /' >&2
  if [[ $FIX -eq 0 ]] && grep -q "127.0.0.1" <<<"$PROBLEMS"; then
    warn "another file allows passwords for 127.0.0.1 (all Cloudflare tunnel traffic). Re-run with --fix-conflicts to remove it."
  fi
  die "the policy would not take full effect; fix those files first. Nothing changed."
fi
ok "new policy checked on a copy of the config"

if [[ $DRY -eq 1 ]]; then
  for pr in "${FIXED[@]}"; do info "would change ${pr#*|}:"; diff "${pr#*|}" "${pr%%|*}" | sed 's/^/    /' || true; done
  info "dry run: would write $POLICY:"; printf '%s\n' "$POLICY_TEXT" | sed 's/^/    /'
  [[ $LOCK_ROOT -eq 1 ]] && info "would lock root's password"
  exit 0
fi

STAMP=$(date +%Y%m%d-%H%M%S)
for pr in "${FIXED[@]}"; do
  real=${pr#*|}; bak="/root/$(basename "$real").bak-$STAMP"   # outside sshd_config.d so sshd never reads it
  cp -p "$real" "$bak"; cat "${pr%%|*}" >"$real"; ok "updated $real (backup $bak)"
done
[[ -e "$POLICY" ]] && cp -p "$POLICY" "$POLICY.bak-$STAMP"
printf '%s\n' "$POLICY_TEXT" >"$POLICY"; chmod 644 "$POLICY"
if ! sshd -t; then
  for pr in "${FIXED[@]}"; do real=${pr#*|}; cp -p "/root/$(basename "$real").bak-$STAMP" "$real"; done
  rm -f "$POLICY"; ls "$POLICY".bak-* &>/dev/null && cp -p "$(ls -t "$POLICY".bak-* | head -1)" "$POLICY"
  die "sshd -t failed after writing; restored the previous file"
fi
if systemctl is-active --quiet ssh 2>/dev/null; then systemctl reload ssh
elif systemctl is-active --quiet sshd 2>/dev/null; then systemctl reload sshd
else warn "sshd service not found running; the policy applies when sshd next starts"; fi
ok "SSH policy applied ($POLICY)"

if [[ $LOCK_ROOT -eq 1 ]]; then passwd -l root >/dev/null && ok "root password locked"; fi

# ---------- summary ----------
echo
info "Done on $HOST"
printf '   %-12s: ' "$USER_NAME"; echo "key login from anywhere$([[ $LAN_PW -eq 1 ]] && echo ", password only from $LAN")"
printf '   %-12s: ' root; echo "SSH login blocked"
key_help
echo
warn "Keep this session open. Test a NEW login before you close it."
