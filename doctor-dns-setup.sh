#!/usr/bin/env bash
# =============================================================================
#  doctor-dns for personal use: smart DNS, Iran relay -> kharej exit, over a
#  BackPack tunnel. No customers: no sign-up, no IP to register.
#
#  One command, run on the IRAN server. It reaches the kharej over SSH (root
#  password asked once, or your SSH key) and sets up both servers with
#  doctor-dns (github.com/mehdi047/doctor-dns):
#    1. kharej: the exit and the admin panel (needs --kharej-domain, an A
#       record -> kharej, for the panel's certificate), with a BackPack tunnel
#    2. Iran: the relay, paired with the exit through the tunnel; the files
#       (doctor-dns.sh and BackPack) come through the kharej, so GitHub
#       being blocked in Iran does not matter
#    3. personal mode: the relay answers every address (the panel's
#       "Public DNS" stays on, so an upgrade does not close it again)
#    4. 8443 (and every other *443 port) stays yours: on the kharej the sync
#       API moves to a free port and the tunnel's 127.0.0.1:8443 is port
#       forwarded to it; on Iran the customer panel moves to a loopback port.
#       The tunnel, API and admin ports are picked free; only 80 and 443
#       must be free on both servers (checked before anything is installed)
#    5. prints the DNS to set on your devices and the admin panel login
#
#  Usage:
#    bash doctor-dns-setup.sh --kharej-domain panel.example.com --domain dns.example.com <kharej-ip>
#    bash doctor-dns-setup.sh                 (menu)
#    bash doctor-dns-setup.sh update | uninstall
#
#  Based on doctor-dns by Mehdi Mottaghi (mehdi047) and BackPack by Amin
#  Mohammadi (AminMGMT)
# =============================================================================
set -Eeuo pipefail

export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

DD_URL="${DD_URL:-https://raw.githubusercontent.com/mehdi047/doctor-dns/main/doctor-dns.sh}"
INFO_FILE="/root/doctor-dns-info.env"
LOG_FILE="/var/log/doctor-dns-setup.log"
UNIT="dd-personal.service" # the kharej's port forward, loaded at boot
RELAY_PANEL_PORT=18449     # the relay's customer panel, on loopback only
CTL="/root/.ssh/dd-%r@%h:%p"

ACTION=""
KH_IP=""
KH_DOMAIN=""
IR_DOMAIN=""
IRAN_IP=""
SSH_PORT=""
TRANSPORT=""
TUNNEL_PORT=""
API_PORT=""
ADMIN_PORT=""
ADMIN_PASS=""
ADMIN_URL=""

say() { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die() { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
  cat <<'EOF'
doctor-dns for personal use (run on the Iran server). Sets up the kharej too.

Usage:
  bash doctor-dns-setup.sh                        menu (update / uninstall)
  bash doctor-dns-setup.sh [options] <kharej-ip>  install
  bash doctor-dns-setup.sh update                 newest doctor-dns on both servers
  bash doctor-dns-setup.sh uninstall              remove it from both servers

Options:
  --kharej-domain NAME  A record -> kharej; the admin panel's address (required)
  --domain NAME         A record -> this Iran server; for DoH and DoT (optional)
  --transport NAME      BackPack transport (default stealth; wss, wssmux, tcp, ...)
  --tunnel-port N       tunnel port on the Iran server (default: first free from 8444)
  --api-port N          sync API port on the kharej (default: first free from 8449)
  --admin-port N        admin panel port on the kharej (default: first free from 9450)
  --ssh-port N          kharej SSH port (default 22)
  --iran-ip IP          this server's public IP, if the kharej sees another one
EOF
}

pkg_install() { # best effort: apt / dnf / yum
  if command -v apt-get > /dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=120 update -qq > /dev/null 2>&1 || true
    apt-get -o DPkg::Lock::Timeout=120 install -y -qq "$@" > /dev/null 2>&1 || true
  elif command -v dnf > /dev/null 2>&1; then
    dnf install -y -q "$@" > /dev/null 2>&1 || true
  elif command -v yum > /dev/null 2>&1; then
    yum install -y -q "$@" > /dev/null 2>&1 || true
  fi
}

arch() {
  case $(uname -m) in
    x86_64 | amd64) echo amd64 ;;
    aarch64 | arm64) echo arm64 ;;
    *) die "BackPack has no build for $(uname -m)" ;;
  esac
}

_on_err() {
  local rc=$? line=$1
  trap - ERR
  printf '\n[x] Setup failed at line %s (exit %s). Log: %s\n' "$line" "$rc" "$LOG_FILE" >&2
  exit "$rc"
}

cleanup() {
  [[ -n $KH_IP ]] && ssh -o ControlPath="$CTL" -O exit -p "$SSH_PORT" "root@$KH_IP" > /dev/null 2>&1
  return 0
}

kh() { ssh -o ControlPath="$CTL" -o BatchMode=yes -p "$SSH_PORT" "root@$KH_IP" "$@"; }

ssh_connect() {
  mkdir -p /root/.ssh && chmod 700 /root/.ssh
  say "SSH to root@$KH_IP:$SSH_PORT (enter the kharej root password if asked)"
  ssh -o ControlMaster=auto -o ControlPath="$CTL" -o ControlPersist=60m \
    -o StrictHostKeyChecking=accept-new -o ConnectTimeout=15 -o ServerAliveInterval=15 \
    -o ServerAliveCountMax=3 -p "$SSH_PORT" -fN "root@$KH_IP" ||
    die "SSH login to the kharej failed (password, port, or a changed host key: ssh-keygen -R $KH_IP)"
}

is_ip() { [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]]; }
is_domain() { [[ -z $1 || $1 =~ ^([A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?\.)+[A-Za-z]{2,}$ ]]; } # empty is fine
is_port() { [[ $1 =~ ^[0-9]{1,5}$ && $((10#$1)) -ge 1 && $((10#$1)) -le 65535 ]]; }

ask() { # <var> <prompt> [-s]: read from the terminal; empty when there is none
  [[ -r /dev/tty ]] || return 0
  read -r ${3:-} -p "$2" "$1" < /dev/tty || true
  [[ -z ${3:-} ]] || printf '\n'
}

parse_args() {
  while [[ $# -gt 0 ]]; do
    case $1 in
      --kharej-domain) KH_DOMAIN=${2:?}; shift 2 ;;
      --domain) IR_DOMAIN=${2:?}; shift 2 ;;
      --transport) TRANSPORT=${2:?}; shift 2 ;;
      --tunnel-port) TUNNEL_PORT=${2:?}; shift 2 ;;
      --admin-port) ADMIN_PORT=${2:?}; shift 2 ;;
      --api-port) API_PORT=${2:?}; shift 2 ;;
      --ssh-port) SSH_PORT=${2:?}; shift 2 ;;
      --iran-ip) IRAN_IP=${2:?}; shift 2 ;;
      -h | --help) usage; exit 0 ;;
      install | update | uninstall) ACTION=$1; shift ;;
      -*) die "Unknown option: $1 (see --help)" ;;
      *) KH_IP=$1; ACTION=${ACTION:-install}; shift ;;
    esac
  done
  [[ -z $KH_IP ]] || is_ip "$KH_IP" || die "Not an IPv4 address: $KH_IP"
  [[ -z $IRAN_IP ]] || is_ip "$IRAN_IP" || die "Not an IPv4 address: $IRAN_IP"
  is_domain "$KH_DOMAIN" || die "Not a domain: $KH_DOMAIN"
  is_domain "$IR_DOMAIN" || die "Not a domain: $IR_DOMAIN"
  [[ $TRANSPORT =~ ^[a-z0-9]*$ ]] || die "Not a transport: $TRANSPORT"
  local p
  for p in "$SSH_PORT" "$TUNNEL_PORT" "$API_PORT" "$ADMIN_PORT"; do [[ -z $p ]] || is_port "$p" || die "Invalid port: $p"; done
}

load_saved() { # what the command line did not give comes from the last install
  [[ -f $INFO_FILE ]] || return 0
  local k v
  while IFS='=' read -r k v; do
    case $k in
      KH_IP | KH_DOMAIN | IR_DOMAIN | IRAN_IP | SSH_PORT | TRANSPORT | TUNNEL_PORT | API_PORT | ADMIN_PORT | ADMIN_PASS | ADMIN_URL)
        [[ -n ${!k} ]] || printf -v "$k" '%s' "$v" ;;
    esac
  done < "$INFO_FILE"
}

write_info() {
  local k
  umask 077
  for k in KH_IP KH_DOMAIN IR_DOMAIN IRAN_IP SSH_PORT TRANSPORT TUNNEL_PORT API_PORT ADMIN_PORT ADMIN_PASS ADMIN_URL; do
    printf '%s=%s\n' "$k" "${!k}"
  done > "$INFO_FILE"
  umask 022
  chmod 600 "$INFO_FILE" # an older file keeps its mode under umask
}

check_domain() { # <domain> <ip>: certbot proves the domain over port 80, so it must point there
  [[ -n $1 ]] || return 0
  local ip
  ip=$(getent ahostsv4 "$1" 2> /dev/null | awk 'NR == 1 {print $1}' || true)
  [[ $ip == "$2" ]] ||
    die "$1 points to ${ip:-nothing}, not $2. Set an A record (grey cloud on Cloudflare) and re-run."
}

open_ports() { # <tcp|udp> <port>...: only when ufw / firewalld is on; runs here or on the kharej
  local proto=$1 p
  shift
  for p in "$@"; do
    if command -v ufw > /dev/null 2>&1 && ufw status 2> /dev/null | grep -q '^Status: active'; then
      ufw allow "$p/$proto" > /dev/null
    elif command -v firewall-cmd > /dev/null 2>&1 && firewall-cmd --state > /dev/null 2>&1; then
      firewall-cmd -q --permanent --add-port="$p/$proto"
    fi
  done
  if command -v firewall-cmd > /dev/null 2>&1 && firewall-cmd --state > /dev/null 2>&1; then firewall-cmd -q --reload; fi
}

kh_open_ports() { kh "bash -s" <<< "$(declare -f open_ports); open_ports $(printf '%q ' "$@")"; }

kh_run() { # <script>: run on the kharej, with the helpers below defined
  kh "bash -s" <<< "$(declare -f busy_ports free_from set_keys nft_unit)
$1"
}

busy_ports() { # <tcp|udp> <port>...: "port/proto(process)" for each one in use (the systemd-resolved stub aside)
  local proto=$1 p line
  shift
  for p in "$@"; do
    line=$(ss -Hlnp "-${proto:0:1}" "sport = :$p" 2> /dev/null | grep -v '127\.0\.0\.5[34]' | head -1 || true)
    [[ -z $line ]] || printf '%s/%s(%s) ' "$p" "$proto" "$(grep -o '"[^"]*"' <<< "$line" | head -1 | tr -d '"')"
  done
  return 0
}

free_from() { # <start> [taken...]: first port from start that nothing listens on, TCP or UDP
  local p=$1
  shift
  while ss -Htuln "sport = :$p" 2> /dev/null | grep -q . || [[ " $* " == *" $p "* ]]; do p=$((p + 1)); done
  echo "$p"
}

set_keys() { # <file> KEY=VALUE...: replace or add, keeping the rest of the file
  local f=$1 kv
  shift
  for kv in "$@"; do
    sed -i "/^${kv%%=*}=/d" "$f"
    printf '%s\n' "$kv" >> "$f"
  done
}

nft_unit() { # <rules>: loaded now and at every boot by dd-personal.service
  printf '%s\n' "$1" > /etc/dd-personal.nft
  cat > /etc/systemd/system/dd-personal.service <<EOF
[Unit]
Description=doctor-dns personal mode: port forward for the sync API
After=network-online.target nftables.service

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=$(command -v nft) -f /etc/dd-personal.nft
ExecStop=-$(command -v nft) delete table ip dd_personal

[Install]
WantedBy=multi-user.target
EOF
  systemctl daemon-reload
  systemctl enable dd-personal.service > /dev/null 2>&1
  systemctl restart dd-personal.service
}

preflight() { # a fresh server needs doctor-dns's fixed ports; one with doctor-dns already has them
  local ir="" kx=""
  if [[ ! -d /etc/smart-dns ]]; then
    ir=$(busy_ports tcp 53 80 443 853 1119 4070 18443 18080 18843 14070 11119 "$RELAY_PANEL_PORT")
    ir+=$(busy_ports udp 53 3478)
  fi
  kx=$(kh_run '[ -d /etc/smart-dns ] || busy_ports tcp 80 443 1119 4070 8446 18119')
  [[ -z $ir$kx ]] && return 0
  [[ -z $ir ]] || warn "In use on this Iran server: $ir"
  [[ -z $kx ]] || warn "In use on the kharej: $kx"
  die "doctor-dns needs these ports (80 and 443 above all). Free them, or move that service, and re-run."
}

pick_ports() { # what was not given or saved: the first free port, on the server that listens on it
  [[ -n $TUNNEL_PORT ]] || TUNNEL_PORT=$(free_from 8444 "$RELAY_PANEL_PORT")
  [[ -n $API_PORT ]] || API_PORT=$(kh_run 'free_from 8449')
  [[ -n $ADMIN_PORT ]] || ADMIN_PORT=$(kh_run "free_from 9450 $API_PORT")
  [[ $API_PORT != "$ADMIN_PORT" ]] || die "The API and admin ports are both $API_PORT"
  say "Ports: tunnel $TUNNEL_PORT (Iran), sync API $API_PORT and admin $ADMIN_PORT (kharej)"
}

patch_installer() { # [file]: the relay's customer panel off 8443, on loopback only (nobody uses it)
  local f=${1:-/root/doctor-dns.sh}
  grep -qx '#PANEL_TLS_PORT = 8443' "$f" &&
    grep -qxF '#    return PanelServer(("0.0.0.0", PANEL_TLS_PORT if port is None else port),' "$f" ||
    die "This doctor-dns version moved its customer panel code; cannot take it off 8443. Tell me the version."
  sed -i -e "s/^#PANEL_TLS_PORT = 8443\$/#PANEL_TLS_PORT = $RELAY_PANEL_PORT/" \
    -e 's/^#    return PanelServer(("0\.0\.0\.0", PANEL_TLS_PORT/#    return PanelServer(("127.0.0.1", PANEL_TLS_PORT/' "$f"
}

fetch_files() { # newest doctor-dns.sh on the kharej, and from there to here with BackPack for this arch
  local a bv
  a=$(arch)
  say "Downloading doctor-dns on the kharej"
  kh "curl -fsSL --retry 3 -m 300 -o /root/doctor-dns.sh $(printf '%q' "$DD_URL")" ||
    die "The kharej could not download $DD_URL"
  kh cat /root/doctor-dns.sh > /root/doctor-dns.sh
  patch_installer
  kh "cat > /root/doctor-dns.sh" < /root/doctor-dns.sh # the exit keeps this copy to upgrade the relay with
  bv=$(sed -n 's/^BACKPACK_VERSION="\(.*\)"$/\1/p' /root/doctor-dns.sh | head -1)
  [[ -n $bv ]] || die "No BackPack version in doctor-dns.sh"
  say "BackPack $bv for this server ($a), through the kharej"
  kh "curl -fsSL --retry 3 -m 300 -o /root/backpack_linux_$a.tar.gz https://github.com/AminMGMT/BackPack/releases/download/$bv/backpack_linux_$a.tar.gz" ||
    die "The kharej could not download BackPack $bv"
  kh cat "/root/backpack_linux_$a.tar.gz" > "/root/backpack_linux_$a.tar.gz" # doctor-dns checks its hash
  say "doctor-dns $(sed -n 's/^VERSION="\(.*\)"$/\1/p' /root/doctor-dns.sh | head -1)"
}

run_exit() { # <first install: 1|0>; the admin password goes over stdin, not the command line
  local env=(ASSUME_YES=1 ENABLE_BBR=yes)
  [[ $1 == 1 ]] && env+=(ROLE=exit SELF_IP="$KH_IP" PEER_IP="$IRAN_IP" PANEL_DOMAIN="$KH_DOMAIN"
    TUNNEL=backpack TUNNEL_TRANSPORT="$TRANSPORT" TUNNEL_DIRECTION=reverse TUNNEL_PORT="$TUNNEL_PORT"
    ADMIN_PORT="$ADMIN_PORT" ADMIN_USER=admin)
  say "Installing the exit on the kharej (this takes a few minutes)"
  kh "set -o pipefail; read -r ADMIN_PASS; export ADMIN_PASS; cd /root &&
    env $(printf '%q ' "${env[@]}") bash doctor-dns.sh < /dev/null 2>&1 | tee /root/doctor-dns-exit.log" <<< "$ADMIN_PASS" ||
    die "The exit install failed: /root/doctor-dns-exit.log on the kharej"
}

run_relay() { # <pairing token, or empty on update>
  local a env
  a=$(arch)
  env=(ASSUME_YES=1 ENABLE_BBR=yes ENFORCE=no BACKPACK_TARBALL="/root/backpack_linux_$a.tar.gz")
  [[ -n $1 ]] && env+=(ROLE=relay SELF_IP="$IRAN_IP" PEER_IP="$KH_IP" SYNC_TOKEN="$1" PANEL_DOMAIN="$IR_DOMAIN")
  say "Installing the relay on this server"
  (cd /root && env "${env[@]}" bash doctor-dns.sh < /dev/null) || die "The relay install failed (see above)"
}

exit_ports() { # before the exit starts: its sync API on API_PORT, its bot API off
  kh_run "mkdir -p /etc/smart-dns && chmod 700 /etc/smart-dns
    f=/etc/smart-dns/panel.env
    [ -f \$f ] || printf 'SYNC_SECRET=%s\nRELAY_IP=%s\n' \$(openssl rand -hex 24) $IRAN_IP > \$f
    chmod 600 \$f
    set_keys \$f API_PORT=$API_PORT BOT_API_PORT=0"
}

forward_api() { # after: the tunnel still delivers to the kharej's 127.0.0.1:8443, so forward that to API_PORT
  # shortcut: any program on the kharej calling 127.0.0.1:8443 lands on doctor-dns; outside traffic to 8443 is untouched
  local rules="table ip dd_personal
delete table ip dd_personal
table ip dd_personal {
  chain output {
    type nat hook output priority -100; policy accept;
    ip daddr 127.0.0.1 tcp dport 8443 redirect to :$API_PORT
  }
}"
  kh_run "nft_unit $(printf '%q' "$rules")"
}

personal_mode() {
  # Public DNS on in the panel: the relay's sync re-opens it within a minute
  # whenever something (an upgrade from the admin panel) closes it.
  say "Personal mode: no IP registration, no customer panel"
  kh python3 - <<'PY'
import sqlite3
c = sqlite3.connect("/var/lib/smart-dns/panel.db", timeout=30)
c.execute("INSERT INTO settings (key, value) VALUES ('public_dns', '1')"
          " ON CONFLICT(key) DO UPDATE SET value = excluded.value")
c.commit()
PY
  smartdns-acl enforce off > /dev/null 2>&1 || true
  # the relay's direct path to the API (when the tunnel is down) is API_PORT, not 8443
  set_keys /etc/smart-dns/sync.env PANEL_PORT="$API_PORT"
  systemctl restart smartdns-sync.service
}

print_summary() {
  printf '\n==============================================================\n'
  printf ' doctor-dns (personal)   Iran %s  ->  kharej %s\n' "$IRAN_IP" "$KH_IP"
  printf '==============================================================\n'
  printf ' Set on your devices:\n'
  printf '   DNS                      %s\n' "$IRAN_IP"
  if [[ -n $IR_DOMAIN ]]; then
    printf '   Private DNS / DoT        %s\n' "$IR_DOMAIN"
    printf '   DoH                      https://%s/dns-query\n' "$IR_DOMAIN"
  fi
  printf '\n Admin panel:   %s\n' "${ADMIN_URL:-https://$KH_DOMAIN:$ADMIN_PORT/ (path in /etc/smart-dns/admin.env on the kharej)}"
  printf '   user admin   password %s\n' "${ADMIN_PASS:-(unchanged; reset on the kharej: smartdns-access)}"
  printf '\n Tunnel: BackPack %s, reverse, port %s   Status: smartdns-logs, smartdns-restart\n' "$TRANSPORT" "$TUNNEL_PORT"
  printf ' Open on the Iran server: tcp 53 80 443 853 1119 4070 %s, udp 53 3478 %s\n' "$TUNNEL_PORT" "$TUNNEL_PORT"
  printf ' Open on the kharej:      tcp 80 443 1119 4070 %s (API) %s (admin)\n' "$API_PORT" "$ADMIN_PORT"
  printf ' 8443 is not used by doctor-dns on either server.\n' 
  printf '\n [!] The DNS answers anyone who knows this IP. Do not share it.\n'
  printf '     Update with this script (not the panel button alone): bash doctor-dns-setup.sh update\n'
  printf ' Settings: %s\n' "$INFO_FILE"
  printf '==============================================================\n'
}

do_install() {
  [[ -n $KH_IP ]] || ask KH_IP "Kharej server IP: "
  is_ip "$KH_IP" || die "Give the kharej IP: bash doctor-dns-setup.sh <kharej-ip>"
  [[ -n $KH_DOMAIN ]] || ask KH_DOMAIN "Kharej domain for the admin panel (A record -> $KH_IP): "
  [[ -n $KH_DOMAIN ]] || die "The admin panel needs a kharej domain (--kharej-domain)"
  is_domain "$KH_DOMAIN" || die "Not a domain: $KH_DOMAIN"
  [[ -n $IR_DOMAIN ]] || ask IR_DOMAIN "Iran domain for DoH/DoT (A record -> this server; Enter = plain DNS only): "
  is_domain "$IR_DOMAIN" || die "Not a domain: $IR_DOMAIN"
  if [[ -z $ADMIN_PASS ]]; then
    ask ADMIN_PASS "Admin panel password (Enter = generate one): " -s
    [[ -n $ADMIN_PASS ]] || ADMIN_PASS=$(openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-16)
  fi
  [[ ${#ADMIN_PASS} -ge 8 ]] || die "Use an admin password of 8 characters or more"
  : "${TRANSPORT:=stealth}"

  ssh_connect
  [[ -n $IRAN_IP ]] || IRAN_IP=$(kh 'echo "${SSH_CLIENT%% *}"')
  is_ip "$IRAN_IP" || die "Could not tell this server's IP; give it with --iran-ip"
  check_domain "$KH_DOMAIN" "$KH_IP"
  check_domain "$IR_DOMAIN" "$IRAN_IP"
  say "$(date -Is) install: Iran $IRAN_IP -> kharej $KH_IP"
  preflight
  pick_ports
  write_info

  fetch_files
  kh_open_ports tcp 80 443 1119 4070 "$API_PORT" "$ADMIN_PORT"
  local fresh=1
  kh test -f /etc/smart-dns/admin.env && fresh=0 # an earlier install keeps its password
  exit_ports
  run_exit 1
  forward_api
  local token
  token=$(kh "grep -oE '[0-9a-f]{48}\.[0-9a-f]{64}(\.bp-[A-Za-z0-9-]+)?' /root/doctor-dns-exit.log | tail -1" || true)
  [[ $token == *.bp-* ]] || die "No pairing token with a tunnel in the exit's output (/root/doctor-dns-exit.log on the kharej)"
  local path
  path=$(kh "sed -n 's/^ADMIN_PATH=//p' /etc/smart-dns/admin.env" || true)
  [[ -n $path ]] && ADMIN_URL="https://$KH_DOMAIN:$ADMIN_PORT/$path/"
  [[ $fresh == 1 ]] || ADMIN_PASS=""
  write_info

  open_ports tcp 53 80 443 853 1119 4070 "$TUNNEL_PORT"
  open_ports udp 53 3478 "$TUNNEL_PORT"
  run_relay "$token"
  personal_mode
  print_summary
}

do_update() {
  [[ -n $KH_IP ]] || die "Nothing to update ($INFO_FILE is missing)."
  ssh_connect
  say "$(date -Is) update: Iran $IRAN_IP -> kharej $KH_IP"
  pick_ports # saved; only an install from an older copy of this script lacks one
  write_info
  fetch_files
  exit_ports
  run_exit 0 # an upgrade keeps everything the exit was set up with
  forward_api
  run_relay ""
  personal_mode
  print_summary
}

do_uninstall() {
  [[ -n $KH_IP ]] || die "Nothing to uninstall ($INFO_FILE is missing)."
  local a=""
  ask a "Remove doctor-dns from this server and the kharej $KH_IP? (the panel database is kept) [y/N] "
  [[ $a == [yY]* ]] || die "Cancelled."
  [[ -f /root/doctor-dns.sh ]] && (cd /root && ASSUME_YES=1 bash doctor-dns.sh --uninstall < /dev/null) || warn "Relay uninstall failed"
  ssh_connect
  kh "cd /root && ASSUME_YES=1 bash doctor-dns.sh --uninstall < /dev/null" || warn "Exit uninstall failed"
  kh "systemctl disable --now $UNIT; rm -f /etc/systemd/system/$UNIT /etc/dd-personal.nft; systemctl daemon-reload" > /dev/null 2>&1 || true
  rm -f "$INFO_FILE" # last, so a failed run can be repeated
  say "Done. nginx, dnsmasq, coturn and certbot stay installed."
}

choose_action() {
  if [[ ! -f $INFO_FILE ]]; then
    ACTION=install
    return 0
  fi
  printf '\n doctor-dns personal (kharej %s)\n' "$KH_IP"
  printf '  1) Update: newest doctor-dns on both servers\n  2) Show the DNS and panel login\n  3) Uninstall\n'
  local c=""
  ask c "Choose [1-3]: "
  case $c in
    1) ACTION=update ;;
    2) ACTION=show ;;
    3) ACTION=uninstall ;;
    *) die "Nothing chosen." ;;
  esac
}

main() {
  parse_args "$@"
  [[ $EUID -eq 0 ]] || die "Run as root (sudo -i first)."
  touch "$LOG_FILE" && chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
  trap '_on_err $LINENO' ERR
  trap cleanup EXIT

  local need=() c
  for c in curl ssh openssl nft; do command -v "$c" > /dev/null 2>&1 || need+=("$c"); done
  if [[ ${#need[@]} -gt 0 ]]; then
    say "Installing: ${need[*]}"
    pkg_install curl openssh-client openssl nftables
  fi
  for c in curl ssh openssl nft; do command -v "$c" > /dev/null 2>&1 || die "$c is missing and could not be installed"; done

  load_saved
  : "${SSH_PORT:=22}"
  [[ -n $ACTION ]] || choose_action
  case $ACTION in
    install) do_install ;;
    update) do_update ;;
    show) print_summary ;;
    uninstall) do_uninstall ;;
  esac
}

if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then main "$@"; fi # also when piped to bash
