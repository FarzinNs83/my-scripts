#!/usr/bin/env bash
# =============================================================================
#  mailu-setup.sh -- a Mailu mail server (Postfix, Dovecot, Rspamd) with
#                    Roundcube webmail and a Let's Encrypt certificate
#
#  What it does
#    1. takes the mail domain (argument or prompt), checks that
#       mail.<domain> points here and that the mail ports are free
#    2. installs Docker + the compose plugin (download.docker.com, its
#       mirrors, then the distro packages; Docker Hub mirrors on a failed pull)
#    3. writes /mailu/mailu.env and /mailu/docker-compose.yml (Mailu 2024.06:
#       front, admin, imap, smtp, antispam, resolver, redis, Roundcube, and
#       ClamAV with --antivirus) and starts it. Mailu's front gets the
#       Let's Encrypt certificate itself (HTTP-01 on port 80)
#    4. creates the admin mailbox (admin@<domain>) and the domain's DKIM key
#    5. prints the DNS records to add in ArvanCloud or Cloudflare (A, MX,
#       SPF, DKIM, DMARC, autoconfig) and checks which ones are live already
#    6. installs `mailuctl`: DNS check, mailboxes, logs, update, uninstall
#
#  Mailu needs ports 25, 80, 443, 465, 587, 110, 143, 993, 995 and 4190 for
#  itself, so give it its own VPS (not one running front-deploy.sh,
#  n8n-setup.sh or dns-setup.sh, which hold 80/443). Re-running the script
#  keeps the keys, mailboxes and mail; it only updates the configuration.
#
#  Usage:
#    bash mailu-setup.sh example.com
#    bash mailu-setup.sh --hostname mx.example.com --antivirus example.com
#    bash <(curl -Ls https://raw.githubusercontent.com/FarzinNs83/my-scripts/main/mailu-setup.sh) example.com
#    mailuctl dns
#    mailuctl user ali@example.com
#
#  Options: --help
# =============================================================================
set -Eeuo pipefail

export LC_ALL=C
export DEBIAN_FRONTEND=noninteractive
export NEEDRESTART_MODE=a

SCRIPT_VERSION="1.0.0"
SELF_URL="${MS_SELF_URL:-https://raw.githubusercontent.com/FarzinNs83/my-scripts/main/mailu-setup.sh}"

# ---------------------------------------------------------------------------
# Paths and images (overridable from the environment)
# ---------------------------------------------------------------------------
MAILU_DIR="${MS_DIR:-/mailu}"
ENV_FILE="${MAILU_DIR}/mailu.env"
COMPOSE_FILE="${MAILU_DIR}/docker-compose.yml"
LOG_FILE="${MS_LOG_FILE:-/var/log/mailu-setup.log}"
MAILU_VERSION="${MS_VERSION:-2024.06}"
MAILU_ORG="${MS_MAILU_ORG:-ghcr.io/mailu}" # where Mailu's own images come from
COMPOSE_PROJECT="mailu"
SUBNET="192.168.203.0/24"
RESOLVER_IP="192.168.203.254"
MAIL_PORTS=(25 80 443 465 587 110 995 143 993 4190)

# ---------------------------------------------------------------------------
# Tunables
# ---------------------------------------------------------------------------
DOMAIN=""
HOSTNAME_FQDN=""
ADMIN_LOCAL="admin"
ADMIN_PASS=""
REGISTRY_MIRROR=""
ANTIVIRUS=0
OPEN_FIREWALL=0
SKIP_DNS=0
SWAP=1
PURGE=0

PUBLIC_IPV4=""
COMPOSE_BIN=()
SECRET_KEY=""
API_TOKEN=""
NEW_ADMIN_PASS=""

say() { printf '[+] %s\n' "$*"; }
warn() { printf '[!] %s\n' "$*" >&2; }
die() { printf '[x] %s\n' "$*" >&2; exit 1; }

usage() {
  cat << 'EOF'
mailu-setup.sh -- Mailu mail server with Roundcube webmail and Let's Encrypt.

Usage:
  sudo bash mailu-setup.sh [options] <domain>
  mailuctl <command> [args]

Install options:
  -d, --domain <name>        mail domain, e.g. example.com (addresses are you@example.com)
      --hostname <fqdn>      the server's mail name (default: mail.<domain>); its A record
                             must point here before you run the script
      --admin <name>         admin mailbox local part (default: admin -> admin@<domain>)
      --admin-pass <pass>    admin password (default: generated and printed once;
                             given on a re-run, it resets the password)
      --antivirus            add ClamAV (needs about 2 GB more RAM)
      --registry-mirror <url>
                             Docker Hub mirror, e.g. https://docker.arvancloud.ir
                             (tried automatically when a pull fails)
      --open-firewall        open the mail and web ports in ufw / firewalld
      --skip-dns-check       do not require the hostname to point here
      --no-swap              do not add a 2 GB swap file on small servers
  -h, --help                 this help

Commands (mailuctl):
  status                     containers, certificate and DNS check
  dns                        the DNS records to add (ArvanCloud / Cloudflare) and their state
  user <email> [password]    add a mailbox (password generated when omitted)
  password <email> [password]
                             set a mailbox password
  logs [service]             follow the logs (front, admin, smtp, imap, antispam, webmail ...)
  update                     pull newer images of this Mailu version and restart
  uninstall [--purge]        stop and remove the containers; --purge also deletes
                             /mailu (all mail, mailboxes and keys)

Environment: MS_DIR (default /mailu), MS_VERSION (default 2024.06),
MS_MAILU_ORG (default ghcr.io/mailu, for a mirror of Mailu's images).
EOF
}

# ---------------------------------------------------------------------------
# Basics
# ---------------------------------------------------------------------------
_on_err() {
  local rc=$? line=$1
  trap - ERR
  printf '\n[x] Setup failed at line %s (exit %s). Log: %s\n' "$line" "$rc" "$LOG_FILE" >&2
  exit "$rc"
}

require_root() {
  if [[ ${EUID} -eq 0 ]]; then
    return 0
  fi
  if command -v sudo > /dev/null 2>&1; then
    if [[ ! -f $0 ]]; then
      die "This one-liner must run as root. Run 'sudo -i' first, then re-run it."
    fi
    exec sudo -E bash "$(readlink -f "$0")" "$@"
  fi
  die "This script must be run as root."
}

setup_logging() {
  mkdir -p "$(dirname "$LOG_FILE")"
  touch "$LOG_FILE"
  chmod 600 "$LOG_FILE"
  exec > >(tee -a "$LOG_FILE") 2>&1
}

OS_ID=""
OS_CODENAME=""

load_os() {
  [[ -r /etc/os-release ]] || die "Cannot read /etc/os-release; unsupported OS."
  local pretty id like codename ubuntu_codename
  pretty=$(. /etc/os-release && printf '%s' "${PRETTY_NAME:-${ID:-unknown}}")
  id=$(. /etc/os-release && printf '%s' "${ID:-}")
  like=$(. /etc/os-release && printf '%s' "${ID_LIKE:-}")
  codename=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}")
  ubuntu_codename=$(. /etc/os-release && printf '%s' "${UBUNTU_CODENAME:-}")
  if [[ $id == ubuntu || $id == debian ]]; then
    OS_ID=$id
    OS_CODENAME=$codename
  elif [[ $like == *ubuntu* && -n $ubuntu_codename ]]; then
    OS_ID=ubuntu
    OS_CODENAME=$ubuntu_codename
  elif [[ $like == *debian* ]]; then
    OS_ID=debian
    OS_CODENAME=$codename
  else
    warn "This script targets Ubuntu/Debian; '${pretty}' is untested."
  fi
  say "OS: ${pretty}"
}

rand_pass() {
  openssl rand -base64 24 | tr -dc 'A-Za-z0-9' | cut -c1-"${1:-16}"
}

normalize_domain() {
  local d=$1
  d=${d#*://}
  d=${d%%/*}
  d=${d%%:*}
  d=${d%.}
  printf '%s\n' "$d" | tr '[:upper:]' '[:lower:]' | tr -d '[:space:]'
}

is_domain() {
  [[ $1 =~ ^([a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?\.)+[a-z]{2,63}$ ]]
}

port_holder() {
  ss -ltnp 2> /dev/null | awk -v p=":${1}$" '$4 ~ p && !found {print; found=1}'
}

public_ipv4() {
  local url ip
  for url in https://api4.ipify.org https://ipv4.icanhazip.com https://4.ident.me; do
    ip=$(curl -4 -fsS --max-time 5 "$url" 2> /dev/null | tr -d '[:space:]"') || true
    if [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
      printf '%s\n' "$ip"
      return 0
    fi
  done
  return 1
}

resolve_ipv4() {
  getent ahostsv4 "$1" 2> /dev/null | awk 'NR == 1 {print $1}' || true
}

detect_timezone() {
  local tz=""
  if command -v timedatectl > /dev/null 2>&1; then
    tz=$(timedatectl show -p Timezone --value 2> /dev/null) || tz=""
  fi
  [[ -n $tz || ! -r /etc/timezone ]] || tz=$(tr -d '[:space:]' < /etc/timezone)
  printf '%s\n' "${tz:-Etc/UTC}"
}

has_systemd() {
  [[ -d /run/systemd/system ]]
}

APT_OPTS=(-o DPkg::Lock::Timeout=180)
APT_MIRROR="http://mirror-linux.runflare.com" # Iranian; apt checks signatures, so http is fine

# When the configured apt sources are unreachable (international traffic
# cut), point the rest of this run at an Iranian mirror. Sources and lists
# live in a temp dir, so /etc/apt and /var/lib/apt/lists stay untouched.
apt_use_mirror() {
  local id="" code="" dir kr opt="" s
  [[ ${APT_OPTS[*]} != *SourceList* ]] || return 1
  id=$(. /etc/os-release && printf '%s' "${ID:-}") || id=""
  code=$(. /etc/os-release && printf '%s' "${VERSION_CODENAME:-}") || code=""
  [[ -n $code ]] || return 1
  kr="/usr/share/keyrings/${id}-archive-keyring.gpg"
  [[ ! -f $kr ]] || opt="[signed-by=${kr}] "
  dir=$(mktemp -d)
  chmod 755 "$dir"
  mkdir -p "${dir}/parts" "${dir}/lists/partial"
  chown _apt "${dir}/lists/partial" 2> /dev/null || true
  case $id in
    ubuntu)
      # shortcut: amd64 only (other arches live in ubuntu-ports); add ports if arm VPSes need it
      if [[ $(dpkg --print-architecture) != amd64 ]]; then
        rm -rf "$dir"
        return 1
      fi
      for s in "$code" "${code}-updates" "${code}-security"; do
        printf 'deb %s%s/ubuntu %s main restricted universe multiverse\n' "$opt" "$APT_MIRROR" "$s"
      done > "${dir}/sources.list"
      ;;
    debian)
      {
        printf 'deb %s%s/debian %s main\n' "$opt" "$APT_MIRROR" "$code" "$opt" "$APT_MIRROR" "${code}-updates"
        printf 'deb %s%s/debian-security %s-security main\n' "$opt" "$APT_MIRROR" "$code"
      } > "${dir}/sources.list"
      ;;
    *)
      rm -rf "$dir"
      return 1
      ;;
  esac
  APT_OPTS+=(-o "Dir::Etc::SourceList=${dir}/sources.list" -o "Dir::Etc::SourceParts=${dir}/parts"
    -o "Dir::State::Lists=${dir}/lists")
  warn "apt sources are unreachable; using ${APT_MIRROR} for this run."
}

apt_update() {
  apt-get "${APT_OPTS[@]}" update -qq && return 0
  apt_use_mirror && apt-get "${APT_OPTS[@]}" update -qq
}

apt_install() {
  command -v apt-get > /dev/null 2>&1 || die "apt-get is required to install: $*"
  apt-get "${APT_OPTS[@]}" install -y -qq "$@" && return 0
  apt_use_mirror && apt-get "${APT_OPTS[@]}" update -qq && apt-get "${APT_OPTS[@]}" install -y -qq "$@"
}

apt_has() {
  apt-cache show "$1" > /dev/null 2>&1
}

ensure_base_packages() {
  local missing=() p
  for p in curl openssl python3; do
    command -v "$p" > /dev/null 2>&1 || missing+=("$p")
  done
  [[ -d /etc/ssl/certs ]] || missing+=(ca-certificates)
  command -v ss > /dev/null 2>&1 || missing+=(iproute2)
  command -v dig > /dev/null 2>&1 || missing+=(dnsutils)
  ((${#missing[@]} > 0)) || return 0
  say "Installing packages: ${missing[*]}"
  apt_update || die "apt-get update failed."
  apt_install "${missing[@]}" || die "Could not install: ${missing[*]}"
}

# ---------------------------------------------------------------------------
# Pre-checks
# ---------------------------------------------------------------------------
precheck_dns() {
  PUBLIC_IPV4=$(public_ipv4) || PUBLIC_IPV4=""
  if [[ $SKIP_DNS -eq 1 ]]; then
    warn "DNS verification skipped (--skip-dns-check)."
    return 0
  fi
  if [[ -z $PUBLIC_IPV4 ]]; then
    warn "Could not detect this server's public IPv4; skipping the DNS check."
    return 0
  fi
  local resolved
  resolved=$(resolve_ipv4 "$HOSTNAME_FQDN")
  if [[ $resolved != "$PUBLIC_IPV4" ]]; then
    cat >&2 << EOF
[x] ${HOSTNAME_FQDN} does not point to this server yet
      it resolves to   : ${resolved:-nothing}
      this server's IP : ${PUBLIC_IPV4}
    Add this record first (the other records come at the end of the setup):
      A   ${HOSTNAME_FQDN%%."${DOMAIN}"}   ${PUBLIC_IPV4}
      Cloudflare: Proxy status "DNS only" (grey cloud)
      ArvanCloud: cloud (proxy) icon off
    Then re-run, or add --skip-dns-check (the certificate waits until it points here).
EOF
    exit 1
  fi
  say "DNS OK: ${HOSTNAME_FQDN} -> ${PUBLIC_IPV4}"
}

# Mailu's own front container (a re-run) may hold the ports; anything else may not.
precheck_ports() {
  local p holder busy=()
  for p in "${MAIL_PORTS[@]}"; do
    holder=$(port_holder "$p")
    [[ -z $holder || $holder == *docker-proxy* ]] || busy+=("${p}: ${holder##* }")
  done
  ((${#busy[@]} == 0)) && return 0
  warn "These ports are taken by other programs:"
  printf '      %s\n' "${busy[@]}" >&2
  die "Mailu needs them all. Stop those services (e.g. a host postfix/exim on 25, nginx on 80/443) or use a separate VPS."
}

precheck_resources() {
  local avail mem_kb need=1500000
  avail=$(df -Pk / 2> /dev/null | awk 'NR == 2 {print $4}') || true
  if [[ $avail =~ ^[0-9]+$ ]] && ((avail < 5242880)); then
    die "At least 5 GB of free disk space is required (found $((avail / 1024)) MB)."
  fi
  ((ANTIVIRUS == 0)) || need=3500000
  mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2> /dev/null) || mem_kb=0
  if ((mem_kb > 0 && mem_kb < need)); then
    warn "$((mem_kb / 1024)) MB RAM is tight for Mailu$( ((ANTIVIRUS == 0)) || printf ' with ClamAV'); expect swapping."
  fi
}

# A small VPS needs swap for rspamd's and admin's first start.
ensure_swap() {
  [[ $SWAP -eq 1 ]] || return 0
  local mem_kb swap_kb
  mem_kb=$(awk '/^MemTotal:/ {print $2}' /proc/meminfo 2> /dev/null) || return 0
  swap_kb=$(awk '/^SwapTotal:/ {print $2}' /proc/meminfo 2> /dev/null) || return 0
  ((mem_kb < 3000000 && swap_kb == 0)) || return 0
  [[ ! -e /swapfile ]] || { warn "/swapfile exists but is not active; leaving it alone."; return 0; }
  say "Only $((mem_kb / 1024)) MB RAM and no swap: adding a 2 GB swap file ..."
  if ! { fallocate -l 2G /swapfile 2> /dev/null || dd if=/dev/zero of=/swapfile bs=1M count=2048 status=none; }; then
    rm -f /swapfile
    warn "Could not create /swapfile; continuing without swap."
    return 0
  fi
  chmod 600 /swapfile
  if ! { mkswap /swapfile > /dev/null && swapon /swapfile; }; then
    rm -f /swapfile
    warn "This server does not allow swap (container VPS?); continuing without it."
    return 0
  fi
  grep -qs '^/swapfile ' /etc/fstab || printf '/swapfile none swap sw 0 0\n' >> /etc/fstab
  say "Swap enabled (/swapfile, 2 GB)."
}

# Many providers block outgoing port 25: mail then queues instead of leaving.
outbound_25_ok() {
  local mx
  for mx in gmail-smtp-in.l.google.com mx1.mail.yahoo.com; do
    timeout 8 bash -c "exec 3<>/dev/tcp/${mx}/25" 2> /dev/null && return 0
  done
  return 1
}

# ---------------------------------------------------------------------------
# Docker
# ---------------------------------------------------------------------------
detect_compose() {
  if docker compose version > /dev/null 2>&1; then
    COMPOSE_BIN=(docker compose)
  elif command -v docker-compose > /dev/null 2>&1; then
    COMPOSE_BIN=(docker-compose)
  else
    return 1
  fi
}

compose() {
  [[ ${#COMPOSE_BIN[@]} -gt 0 ]] || detect_compose || die "docker compose is not installed."
  (cd "$MAILU_DIR" && "${COMPOSE_BIN[@]}" -p "$COMPOSE_PROJECT" -f "$COMPOSE_FILE" "$@")
}

# download.docker.com first, then mirrors of it (same packages, same signing key)
DOCKER_REPOS=(https://download.docker.com https://mirrors.aliyun.com/docker-ce https://mirrors.tuna.tsinghua.edu.cn/docker-ce)
REGISTRY_FALLBACKS=(https://docker.arvancloud.ir https://docker.iranserver.com https://registry.docker.ir)

install_docker_repo() {
  local base=$1
  [[ $OS_ID == ubuntu || $OS_ID == debian ]] || return 1
  [[ -n $OS_CODENAME ]] || return 1
  local arch key=/etc/apt/keyrings/docker.asc list=/etc/apt/sources.list.d/docker.list
  arch=$(dpkg --print-architecture)
  say "Adding the Docker apt repository (${base}, ${OS_ID} ${OS_CODENAME}) ..."
  install -m 0755 -d /etc/apt/keyrings
  if ! curl -fsSL --max-time 30 "${base}/linux/${OS_ID}/gpg" -o "$key"; then
    rm -f "$key"
    return 1
  fi
  chmod a+r "$key"
  printf 'deb [arch=%s signed-by=%s] %s/linux/%s %s stable\n' "$arch" "$key" "$base" "$OS_ID" "$OS_CODENAME" > "$list"
  if apt_update && apt_install docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin; then
    return 0
  fi
  rm -f "$list" "$key"
  apt_update || true
  return 1
}

install_docker_distro() {
  say "Installing Docker from the distribution repository (docker.io) ..."
  apt_update || die "apt-get update failed."
  apt_install docker.io || die "Could not install docker.io."
  local pkg
  for pkg in docker-compose-v2 docker-compose-plugin docker-compose; do
    if apt_has "$pkg" && apt_install "$pkg"; then
      return 0
    fi
  done
  die "Docker is installed but no compose package is available (docker-compose-v2 / docker-compose)."
}

install_docker() {
  if command -v docker > /dev/null 2>&1 && detect_compose; then
    say "Docker is already installed: $(docker --version 2> /dev/null || printf '?')"
  else
    if command -v docker > /dev/null 2>&1; then
      say "Docker is installed but compose is missing; adding it ..."
      apt_update || true
      local pkg
      for pkg in docker-compose-plugin docker-compose-v2 docker-compose; do
        if apt_has "$pkg" && apt_install "$pkg"; then
          break
        fi
      done
    else
      local repo ok=0
      for repo in "${DOCKER_REPOS[@]}"; do
        if install_docker_repo "$repo"; then
          ok=1
          break
        fi
        warn "Installing Docker from ${repo} failed."
      done
      ((ok == 1)) || install_docker_distro
    fi
    detect_compose || die "docker compose is still missing after the installation."
    say "Installed: $(docker --version 2> /dev/null || printf 'docker')"
  fi
  start_docker
  configure_registry_mirror
}

start_docker() {
  has_systemd && { systemctl enable docker > /dev/null 2>&1 || true; }
  docker info > /dev/null 2>&1 && return 0
  if has_systemd; then
    systemctl start docker || die "The Docker service does not start (journalctl -u docker)."
  else
    service docker start > /dev/null 2>&1 || die "Docker does not start."
  fi
  local i
  for ((i = 0; i < 30; i++)); do
    docker info > /dev/null 2>&1 && return 0
    sleep 1
  done
  die "Docker started but does not answer (docker info)."
}

configure_registry_mirror() {
  [[ -n $REGISTRY_MIRROR ]] || return 0
  local f=/etc/docker/daemon.json
  install -d -m 755 /etc/docker
  say "Adding Docker Hub mirror ${REGISTRY_MIRROR} to ${f} ..."
  python3 - "$f" "$REGISTRY_MIRROR" << 'PY' || die "Could not update ${f} (is it valid JSON?)."
import json, os, sys
path, mirror = sys.argv[1], sys.argv[2]
data = {}
if os.path.exists(path) and os.path.getsize(path) > 0:
    with open(path) as fh:
        data = json.load(fh)
mirrors = [m for m in data.get("registry-mirrors", []) if m != mirror]
data["registry-mirrors"] = [mirror] + mirrors
with open(path, "w") as fh:
    json.dump(data, fh, indent=2)
    fh.write("\n")
PY
  if has_systemd; then
    systemctl restart docker
  else
    service docker restart > /dev/null 2>&1
  fi || die "Docker did not restart with the new daemon.json."
  start_docker
}

# ---------------------------------------------------------------------------
# Mailu
# ---------------------------------------------------------------------------
env_get() {
  [[ -r $ENV_FILE ]] || return 0
  sed -n "s/^$1=//p" "$ENV_FILE" | tail -n 1
}

# A re-run keeps the secrets and must not switch the primary domain under the mailboxes.
prepare_settings() {
  local old
  old=$(env_get DOMAIN)
  if [[ -n $old && $old != "$DOMAIN" ]]; then
    die "${MAILU_DIR} already serves ${old}. Add ${DOMAIN} as an extra domain in the admin panel, or 'mailuctl uninstall --purge' first."
  fi
  SECRET_KEY=$(env_get SECRET_KEY)
  API_TOKEN=$(env_get API_TOKEN)
  [[ -n $SECRET_KEY ]] || SECRET_KEY=$(openssl rand -hex 16)
  [[ -n $API_TOKEN ]] || API_TOKEN=$(openssl rand -hex 24)
  if [[ -n $old ]]; then
    say "Existing install found in ${MAILU_DIR}; keeping its keys, mailboxes and mail."
    ((ANTIVIRUS == 1)) || [[ $(env_get ANTIVIRUS) != clamav ]] || ANTIVIRUS=1
  fi
}

write_env() {
  local tmp
  install -d -m 755 "$MAILU_DIR"
  tmp=$(mktemp)
  cat > "$tmp" << EOF
# Written by mailu-setup.sh ${SCRIPT_VERSION}; re-running the script rewrites it.
# Reference: https://mailu.io/${MAILU_VERSION}/configuration.html
SECRET_KEY=${SECRET_KEY}
SUBNET=${SUBNET}
DOMAIN=${DOMAIN}
HOSTNAMES=${HOSTNAME_FQDN}
POSTMASTER=${ADMIN_LOCAL}
TLS_FLAVOR=letsencrypt
AUTH_RATELIMIT_IP=60/hour
AUTH_RATELIMIT_USER=100/day
DISABLE_STATISTICS=True
ADMIN=true
WEBMAIL=roundcube
API=false
WEBDAV=none
ANTIVIRUS=$( ((ANTIVIRUS == 1)) && printf clamav || printf none)
SCAN_MACROS=false
MESSAGE_SIZE_LIMIT=50000000
MESSAGE_RATELIMIT=200/day
RELAYNETS=
RELAYHOST=
FETCHMAIL_ENABLED=False
RECIPIENT_DELIMITER=+
DMARC_RUA=${ADMIN_LOCAL}
DMARC_RUF=${ADMIN_LOCAL}
WELCOME=false
FULL_TEXT_SEARCH=en
WEBROOT_REDIRECT=/webmail
WEB_ADMIN=/admin
WEB_WEBMAIL=/webmail
WEB_API=/api
SITENAME=${DOMAIN} mail
WEBSITE=https://${DOMAIN}
COMPOSE_PROJECT_NAME=${COMPOSE_PROJECT}
CREDENTIAL_ROUNDS=12
REAL_IP_HEADER=
REAL_IP_FROM=
REJECT_UNLISTED_RECIPIENT=
LOG_LEVEL=WARNING
TZ=$(detect_timezone)
DEFAULT_SPAM_THRESHOLD=80
API_TOKEN=${API_TOKEN}
FULL_TEXT_SEARCH_ATTACHMENTS=False
EOF
  install -m 600 "$tmp" "$ENV_FILE"
  rm -f "$tmp"
}

# Same services as Mailu's setup wizard (setup.mailu.io) gives for this choice of options.
# Ports bind to IPv4 only: Docker's IPv6 proxy would hide the sender's address behind
# an internal one that Mailu trusts.
render_compose() {
  local p ports="" av_net="" av_dep="" av_svc="" av_netdef=""
  for p in "${MAIL_PORTS[@]}"; do
    ports+="      - \"0.0.0.0:${p}:${p}\""$'\n'
  done
  if ((ANTIVIRUS == 1)); then
    av_net="      - clamav"$'\n'
    av_dep="      - antivirus"$'\n'
    av_svc="  antivirus:
    image: clamav/clamav-debian:stable
    restart: always
    networks:
      - clamav
    volumes:
      - \"${MAILU_DIR}/clamav:/var/lib/clamav\"
"
    av_netdef="  clamav:
    driver: bridge
"
  fi
  local img="${MAILU_ORG}"
  cat > "$COMPOSE_FILE" << EOF
# Written by mailu-setup.sh ${SCRIPT_VERSION} (Mailu ${MAILU_VERSION}); re-running the script rewrites it.
services:
  redis:
    image: redis:alpine
    restart: always
    volumes:
      - "${MAILU_DIR}/redis:/data"
    depends_on:
      - resolver
    dns:
      - ${RESOLVER_IP}

  front:
    image: ${img}/nginx:${MAILU_VERSION}
    restart: always
    env_file: mailu.env
    ports:
${ports}    networks:
      - default
      - webmail
    volumes:
      - "${MAILU_DIR}/certs:/certs"
      - "${MAILU_DIR}/overrides/nginx:/overrides:ro"
    depends_on:
      - resolver
    dns:
      - ${RESOLVER_IP}

  resolver:
    image: ${img}/unbound:${MAILU_VERSION}
    env_file: mailu.env
    restart: always
    networks:
      default:
        ipv4_address: ${RESOLVER_IP}

  admin:
    image: ${img}/admin:${MAILU_VERSION}
    restart: always
    env_file: mailu.env
    volumes:
      - "${MAILU_DIR}/data:/data"
      - "${MAILU_DIR}/dkim:/dkim"
    depends_on:
      - redis
      - resolver
    dns:
      - ${RESOLVER_IP}

  imap:
    image: ${img}/dovecot:${MAILU_VERSION}
    restart: always
    env_file: mailu.env
    volumes:
      - "${MAILU_DIR}/mail:/mail"
      - "${MAILU_DIR}/overrides/dovecot:/overrides:ro"
    depends_on:
      - front
      - resolver
    dns:
      - ${RESOLVER_IP}

  smtp:
    image: ${img}/postfix:${MAILU_VERSION}
    restart: always
    env_file: mailu.env
    volumes:
      - "${MAILU_DIR}/mailqueue:/queue"
      - "${MAILU_DIR}/overrides/postfix:/overrides:ro"
    depends_on:
      - front
      - resolver
    dns:
      - ${RESOLVER_IP}

  antispam:
    image: ${img}/rspamd:${MAILU_VERSION}
    hostname: antispam
    restart: always
    env_file: mailu.env
    networks:
      - default
${av_net}    volumes:
      - "${MAILU_DIR}/filter:/var/lib/rspamd"
      - "${MAILU_DIR}/overrides/rspamd:/overrides:ro"
    depends_on:
      - front
      - redis
      - resolver
${av_dep}    dns:
      - ${RESOLVER_IP}

${av_svc}
  webmail:
    image: ${img}/webmail:${MAILU_VERSION}
    restart: always
    env_file: mailu.env
    volumes:
      - "${MAILU_DIR}/webmail:/data"
      - "${MAILU_DIR}/overrides/roundcube:/overrides:ro"
    networks:
      - webmail
    depends_on:
      - front

networks:
  default:
    driver: bridge
    ipam:
      driver: default
      config:
        - subnet: ${SUBNET}
  webmail:
    driver: bridge
${av_netdef}
EOF
  chmod 600 "$COMPOSE_FILE"
  local d
  for d in overrides/nginx overrides/dovecot overrides/postfix overrides/rspamd overrides/roundcube; do
    install -d -m 755 "${MAILU_DIR}/${d}"
  done
}

# Docker Hub (redis, clamav) blocks some regions, Iran included: on a failed
# pull, retry through each Hub mirror. Mailu's own images come from ghcr.io.
pull_images() {
  say "Pulling the Mailu ${MAILU_VERSION} images (first time: about 1.5 GB) ..."
  compose pull && return 0
  local m
  for m in "${REGISTRY_FALLBACKS[@]}"; do
    [[ $m != "$REGISTRY_MIRROR" ]] || continue
    warn "Pull failed; retrying through the Docker Hub mirror ${m} ..."
    REGISTRY_MIRROR=$m
    configure_registry_mirror
    compose pull && return 0
  done
  return 1
}

container_health() {
  local id
  id=$(compose ps -q "$1" 2> /dev/null) || return 0
  [[ -n $id ]] || return 0
  docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}{{.State.Status}}{{end}}' "$id" 2> /dev/null || true
}

wait_admin() {
  local i
  for ((i = 0; i < 100; i++)); do
    [[ $(container_health admin) == healthy ]] && return 0
    sleep 3
  done
  return 1
}

flask() {
  compose exec -T admin flask mailu "$@"
}

start_mailu() {
  pull_images || die "Could not pull the images. Re-run with --registry-mirror <url>, or set MS_MAILU_ORG to a mirror of ghcr.io/mailu."
  say "Starting Mailu ..."
  compose up -d --remove-orphans || die "docker compose up failed."
  say "Waiting for the admin service (first start creates the database) ..."
  if ! wait_admin; then
    compose logs --tail 60 admin >&2 || true
    die "Mailu's admin service did not become healthy within 5 minutes (log above)."
  fi
}

# Creates the admin mailbox once (a later run keeps its password unless --admin-pass is given).
setup_admin() {
  local pass=$ADMIN_PASS mode=update out
  if [[ -z $pass ]]; then
    pass=$(rand_pass 16)
    mode=ifmissing
  fi
  out=$(flask admin "$ADMIN_LOCAL" "$DOMAIN" "$pass" --mode "$mode" 2>&1) || die "Could not create the admin mailbox: ${out}"
  case $out in
    *created* | *updated*) NEW_ADMIN_PASS=$pass ;;
  esac
}

dkim_file() {
  printf '%s/dkim/%s.dkim.key\n' "$MAILU_DIR" "$DOMAIN"
}

setup_dkim() {
  [[ ! -s $(dkim_file) ]] || return 0
  say "Generating the DKIM key for ${DOMAIN} ..."
  printf 'domain:\n  - name: %s\n    dkim_key: -generate-\n' "$DOMAIN" | flask config-import -u -q - \
    || die "Could not generate the DKIM key."
}

# The records as Mailu itself writes them (config-export --dns), one value per line:
# MX, SPF, DKIM, DMARC.
DNS_SPF=""
DNS_DKIM=""
DNS_DMARC=""

load_dns_values() {
  local json vals
  json=$(flask config-export --dns --json domain 2> /dev/null) || return 1
  vals=$(python3 -c '
import json, re, sys
dom = sys.argv[1]
for d in json.load(sys.stdin).get("domain", []):
    if d.get("name") == dom:
        for k in ("dns_spf", "dns_dkim", "dns_dmarc"):
            m = re.search(r"TXT\s+(\".*\")\s*$", d.get(k) or "")
            print("".join(re.findall(r"\"([^\"]*)\"", m.group(1))) if m else "")
' "$DOMAIN" <<< "$json") || return 1
  {
    read -r DNS_SPF
    read -r DNS_DKIM
    read -r DNS_DMARC
  } <<< "$vals"
}

# ---------------------------------------------------------------------------
# DNS guide and check
# ---------------------------------------------------------------------------
# What dig sees for a record, as one line.
dig_txt() {
  dig +short +time=3 +tries=2 TXT "$1" 2> /dev/null | tr -d '"\n' || true
}

mark() { # ok | missing
  [[ $1 == ok ]] && printf '[ok]' || printf '[--]'
}

print_dns_guide() {
  local ip=${PUBLIC_IPV4:-$(public_ipv4 || printf '<server IP>')}
  local host=$HOSTNAME_FQDN name=${HOSTNAME_FQDN%".${DOMAIN}"}
  [[ $name != "$HOSTNAME_FQDN" ]] || name="${HOSTNAME_FQDN}."
  load_dns_values || warn "Could not read the DNS values from Mailu (is it running?)."
  local s_a=missing s_mx=missing s_spf=missing s_dkim=missing s_dmarc=missing s_ptr=missing got
  [[ $(resolve_ipv4 "$host") == "$ip" ]] && s_a=ok
  got=$(dig +short +time=3 +tries=2 MX "$DOMAIN" 2> /dev/null || true)
  [[ $got == *"${host}."* ]] && s_mx=ok
  got=$(dig_txt "$DOMAIN")
  [[ $got == *v=spf1* ]] && s_spf=ok
  got=$(dig_txt "dkim._domainkey.${DOMAIN}")
  [[ -n $DNS_DKIM && $(tr -d ' ' <<< "$got") == *"$(tr -d ' ' <<< "${DNS_DKIM##*p=}" | cut -c1-40)"* ]] && s_dkim=ok
  got=$(dig_txt "_dmarc.${DOMAIN}")
  [[ $got == v=DMARC1* ]] && s_dmarc=ok
  got=$(dig +short +time=3 +tries=2 -x "$ip" 2> /dev/null || true)
  [[ $got == "${host}." ]] && s_ptr=ok

  cat << EOF

=============================================================================
 DNS records for ${DOMAIN}   ([ok] = already live, [--] = still to add)
=============================================================================
 $(mark $s_a) A      ${name}
          ${ip}
          Proxy OFF: Cloudflare "DNS only" (grey cloud) / ArvanCloud cloud icon off.
          No AAAA record: this setup serves mail over IPv4 only.
 $(mark $s_mx) MX     @   (${DOMAIN})
          ${host}      priority 10
 $(mark $s_spf) TXT    @   (${DOMAIN})
          ${DNS_SPF:-v=spf1 mx a:${host} ~all}
          (one SPF record only: if @ already has "v=spf1 ...", merge into it)
 $(mark $s_dkim) TXT    dkim._domainkey
          ${DNS_DKIM:-<run 'mailuctl dns' once Mailu is up>}
 $(mark $s_dmarc) TXT    _dmarc
          ${DNS_DMARC:-v=DMARC1; p=reject; rua=mailto:${ADMIN_LOCAL}@${DOMAIN}}
      CNAME  autoconfig     -> ${host}   (optional, proxy off: mail apps find the settings)
      CNAME  autodiscover   -> ${host}   (optional, proxy off)
      SRV    _submissions._tcp   priority 0, weight 1, port 465, target ${host}   (optional)
      SRV    _imaps._tcp         priority 0, weight 1, port 993, target ${host}   (optional)
 $(mark $s_ptr) PTR    ${ip} -> ${host}
          Not in Cloudflare/ArvanCloud: set "reverse DNS" for the IP in your VPS
          provider's panel (or ask their support). Without it Gmail and Outlook
          reject or spam your mail.

 Cloudflare: dash.cloudflare.com > the domain > DNS > Records > Add record.
   - Every record above with proxy OFF ("DNS only"). Cloudflare's proxy only carries
     web traffic, so SMTP/IMAP and the certificate would break behind it.
   - MX: Name "@", Mail server "${host}", Priority 10.
   - TXT: paste the value as is; Cloudflare splits long DKIM values itself.
   - SRV: Name "_submissions._tcp" (and "_imaps._tcp"), Priority 0, Weight 1, Port, Target.
 ArvanCloud: panel.arvancloud.ir > CDN > the domain > DNS management > Add record.
   - A record "${name}": turn the cloud (proxy) icon OFF.
   - MX: Name "@", Value "${host}", Priority 10.
   - TXT: Name "@" / "dkim._domainkey" / "_dmarc", paste the value. If the panel
     rejects the long DKIM value, split it into quoted 255-character parts:
     "first part" "second part".
   - SRV: Service "_submissions", Protocol "_tcp", Priority 0, Weight 1, Port, Target.
 Records take a few minutes to an hour to show up. Check them with: mailuctl dns
=============================================================================
EOF
}

print_summary() {
  local cert
  cert=$(cert_status)
  cat << EOF

=============================================================================
 Mailu is running for ${DOMAIN}
=============================================================================
 Webmail (Roundcube) : https://${HOSTNAME_FQDN}/webmail
 Admin panel         : https://${HOSTNAME_FQDN}/admin
 Admin login         : ${ADMIN_LOCAL}@${DOMAIN}
EOF
  if [[ -n $NEW_ADMIN_PASS ]]; then
    printf ' Admin password      : %s   (shown once; change it in the admin panel)\n' "$NEW_ADMIN_PASS"
  else
    printf ' Admin password      : unchanged (reset: mailuctl password %s@%s)\n' "$ADMIN_LOCAL" "$DOMAIN"
  fi
  cat << EOF
 Certificate         : ${cert}

 Mail apps (Outlook, Thunderbird, phones):
   IMAP  ${HOSTNAME_FQDN}  port 993  SSL/TLS
   SMTP  ${HOSTNAME_FQDN}  port 465  SSL/TLS  (or 587 STARTTLS)
   user name = the full address, e.g. ${ADMIN_LOCAL}@${DOMAIN}

 Add mailboxes in the admin panel or with: mailuctl user name@${DOMAIN}
 Files: ${MAILU_DIR} (mail, keys, settings)   Log: ${LOG_FILE}
EOF
  if ! outbound_25_ok; then
    cat << EOF

 [!] Outgoing port 25 is blocked on this server: mail to Gmail, Outlook and other
     servers will wait in the queue. Ask your VPS provider to open port 25, or set
     an SMTP relay (RELAYHOST, RELAYUSER, RELAYPASSWORD in ${ENV_FILE}, then
     mailuctl update). Receiving mail is not affected.
EOF
  fi
}

# Mailu's front serves a self-signed certificate until Let's Encrypt succeeds.
cert_status() {
  local issuer
  issuer=$(timeout 10 openssl s_client -connect 127.0.0.1:465 -servername "$HOSTNAME_FQDN" < /dev/null 2> /dev/null \
    | openssl x509 -noout -issuer 2> /dev/null) || issuer=""
  case $issuer in
    *"Let's Encrypt"*) printf "Let's Encrypt (valid)" ;;
    "") printf 'not answering yet' ;;
    *) printf 'temporary self-signed: Let'"'"'s Encrypt is still trying (needs the A record and port 80 open; Mailu retries on its own)' ;;
  esac
}

wait_cert() {
  local i
  say "Waiting for the Let's Encrypt certificate ..."
  for ((i = 0; i < 24; i++)); do
    [[ $(cert_status) == "Let's Encrypt"* ]] && return 0
    sleep 5
  done
  return 1
}

# ---------------------------------------------------------------------------
# Firewall and mailuctl
# ---------------------------------------------------------------------------
open_firewall() {
  local p
  if command -v ufw > /dev/null 2>&1 && ufw status 2> /dev/null | grep -q 'Status: active'; then
    if ((OPEN_FIREWALL == 1)); then
      for p in "${MAIL_PORTS[@]}"; do
        ufw allow "${p}/tcp" > /dev/null 2>&1 || true
      done
      say "Opened the mail ports in ufw."
    else
      warn "ufw is active and may block the mail ports; re-run with --open-firewall or: ufw allow 25,80,443,465,587,110,995,143,993,4190/tcp"
    fi
  fi
  if command -v firewall-cmd > /dev/null 2>&1 && [[ $(firewall-cmd --state 2> /dev/null) == running ]]; then
    if ((OPEN_FIREWALL == 1)); then
      for p in "${MAIL_PORTS[@]}"; do
        firewall-cmd --permanent --add-port="${p}/tcp" > /dev/null 2>&1 || true
      done
      firewall-cmd --reload > /dev/null 2>&1 || true
      say "Opened the mail ports in firewalld."
    else
      warn "firewalld is running and may block the mail ports; re-run with --open-firewall."
    fi
  fi
}

install_self() {
  local src target=/usr/local/sbin/mailu-setup tmp
  src=$(readlink -f "$0" 2> /dev/null || printf '%s' "$0")
  if [[ -f $src && $src != /proc/* && $src != /dev/* ]]; then
    [[ $src == "$target" ]] || install -m 755 "$src" "$target"
  else
    # bash <(curl ...): the pipe is gone, so fetch the file again
    tmp=$(mktemp)
    if ! curl -fsSL --max-time 60 -o "$tmp" "$SELF_URL" || ! bash -n "$tmp" 2> /dev/null; then
      rm -f "$tmp"
      warn "Could not download ${SELF_URL}; skipping the mailuctl installation."
      return 0
    fi
    install -m 755 "$tmp" "$target"
    rm -f "$tmp"
  fi
  ln -sf "$target" /usr/local/bin/mailuctl
  say "Installed /usr/local/bin/mailuctl."
}

# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
load_installed() {
  [[ -r $ENV_FILE && -r $COMPOSE_FILE ]] || die "Mailu is not installed in ${MAILU_DIR} (run mailu-setup.sh <domain> first)."
  DOMAIN=$(env_get DOMAIN)
  HOSTNAME_FQDN=$(env_get HOSTNAMES)
  HOSTNAME_FQDN=${HOSTNAME_FQDN%%,*}
  ADMIN_LOCAL=$(env_get POSTMASTER)
  detect_compose || die "docker compose is not installed."
}

split_email() { # sets LOCALPART and MAILDOMAIN
  [[ ${1-} =~ ^([A-Za-z0-9._%+-]+)@([A-Za-z0-9.-]+\.[A-Za-z]{2,63})$ ]] || die "Give a full address, e.g. ali@${DOMAIN}."
  LOCALPART=${BASH_REMATCH[1]}
  MAILDOMAIN=${BASH_REMATCH[2],,}
}

cmd_user() {
  local mode=$1 pass=${3-} out
  split_email "${2-}"
  [[ -n $pass ]] || pass=$(rand_pass 14)
  if [[ $mode == user ]]; then
    out=$(flask user "$LOCALPART" "$MAILDOMAIN" "$pass" 2>&1) || die "Could not add ${2}: ${out}"
    say "Mailbox ${LOCALPART}@${MAILDOMAIN} added."
  else
    out=$(flask password "$LOCALPART" "$MAILDOMAIN" "$pass" 2>&1) || die "Could not set the password of ${2}: ${out}"
    [[ $out != *"not found"* ]] || die "No mailbox ${LOCALPART}@${MAILDOMAIN} (add it with: mailuctl user ${LOCALPART}@${MAILDOMAIN})."
    say "Password of ${LOCALPART}@${MAILDOMAIN} set."
  fi
  # Mailu asks for a new password at the first webmail login.
  printf '    password: %s   (changed at the first login)\n    webmail : https://%s/webmail\n' "$pass" "$HOSTNAME_FQDN"
}

cmd_status() {
  compose ps
  printf '\nCertificate: %s\n' "$(cert_status)"
  print_dns_guide
}

cmd_uninstall() {
  compose down --remove-orphans || true
  rm -f /usr/local/bin/mailuctl /usr/local/sbin/mailu-setup
  if ((PURGE == 1)); then
    local answer=""
    printf 'Delete %s with ALL mail, mailboxes and keys of %s? Type the domain to confirm: ' "$MAILU_DIR" "$DOMAIN"
    read -r answer < /dev/tty || true
    if [[ $answer == "$DOMAIN" ]]; then
      rm -rf "$MAILU_DIR"
      say "Mailu removed, data deleted."
    else
      say "Containers removed; ${MAILU_DIR} kept."
    fi
  else
    say "Containers removed; mail and settings kept in ${MAILU_DIR} (re-run the setup to start it again)."
  fi
}

run_command() {
  local cmd=$1
  shift
  load_installed
  case $cmd in
    status) cmd_status ;;
    dns) print_dns_guide ;;
    user | password) cmd_user "$cmd" "$@" ;;
    logs) compose logs -f --tail 100 "$@" ;;
    update)
      pull_images || die "Could not pull the images."
      compose up -d --remove-orphans
      say "Updated. $(cert_status)"
      ;;
    uninstall)
      [[ ${1-} != --purge ]] || PURGE=1
      cmd_uninstall
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Install
# ---------------------------------------------------------------------------
parse_args() {
  while (($# > 0)); do
    case $1 in
      -d | --domain | --hostname | --admin | --admin-pass | --registry-mirror)
        (($# >= 2)) || die "Option $1 needs a value."
        case $1 in
          -d | --domain) DOMAIN=$2 ;;
          --hostname) HOSTNAME_FQDN=$2 ;;
          --admin) ADMIN_LOCAL=$2 ;;
          --admin-pass) ADMIN_PASS=$2 ;;
          --registry-mirror) REGISTRY_MIRROR=${2%/} ;;
        esac
        shift 2
        ;;
      --antivirus) ANTIVIRUS=1 && shift ;;
      --open-firewall) OPEN_FIREWALL=1 && shift ;;
      --skip-dns-check) SKIP_DNS=1 && shift ;;
      --no-swap) SWAP=0 && shift ;;
      -h | --help)
        usage
        exit 0
        ;;
      -*) die "Unknown option: $1 (see --help)" ;;
      *)
        [[ -z $DOMAIN ]] || die "Only one domain, please (extra domains go in the admin panel)."
        DOMAIN=$1
        shift
        ;;
    esac
  done
}

resolve_names() {
  if [[ -z $DOMAIN ]]; then
    [[ -t 0 ]] || die "Give the mail domain: bash mailu-setup.sh example.com"
    read -r -p "Mail domain (addresses will be you@<domain>), e.g. example.com: " DOMAIN
  fi
  DOMAIN=$(normalize_domain "$DOMAIN")
  is_domain "$DOMAIN" || die "Not a valid domain: ${DOMAIN}"
  HOSTNAME_FQDN=$(normalize_domain "${HOSTNAME_FQDN:-mail.${DOMAIN}}")
  is_domain "$HOSTNAME_FQDN" || die "Not a valid host name: ${HOSTNAME_FQDN}"
  [[ $ADMIN_LOCAL =~ ^[a-z0-9._-]+$ ]] || die "--admin takes a mailbox name like admin or postmaster."
  [[ -z $ADMIN_PASS || ${#ADMIN_PASS} -ge 8 ]] || die "--admin-pass needs at least 8 characters."
}

install_all() {
  resolve_names
  load_os
  ensure_base_packages
  say "Mail domain ${DOMAIN}, server name ${HOSTNAME_FQDN}"
  prepare_settings
  precheck_dns
  precheck_ports
  precheck_resources
  ensure_swap
  install_docker
  write_env
  render_compose
  start_mailu
  setup_admin
  setup_dkim
  open_firewall
  install_self
  wait_cert || true
  print_summary
  print_dns_guide
  print_dns_guide > "${MAILU_DIR}/DNS-records.txt" 2> /dev/null || true
}

main() {
  trap '_on_err $LINENO' ERR
  case ${1-} in
    status | dns | user | password | logs | update | uninstall)
      require_root "$@"
      run_command "$@"
      ;;
    "")
      if [[ $(basename "$0") == mailuctl ]]; then
        require_root
        run_command status
        return
      fi
      ;&
    *)
      parse_args "$@"
      require_root "$@"
      setup_logging
      say "mailu-setup.sh ${SCRIPT_VERSION}"
      install_all
      ;;
  esac
}

main "$@"
