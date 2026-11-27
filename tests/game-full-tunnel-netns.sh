#!/usr/bin/env bash
# Verify migration from legacy split routing to a full tunnel, in disposable network namespaces.
set -Eeuo pipefail
cd "$(dirname "$0")/.."
source game-setup.sh
[[ $EUID == 0 ]] || { echo 'Run this integration check as root.' >&2; exit 77; }
for tool in ip iptables ipset dnsmasq python3; do command -v "$tool" > /dev/null || exit 77; done
test_dir=$(mktemp -d)
ir=gs$$-ir kh=gs$$-kh client=gs$$-client internet=gs$$-internet
server_pid="" dns_pid=""
cleanup() {
  [[ -z $dns_pid ]] || kill "$dns_pid" 2> /dev/null || true
  [[ -z $server_pid ]] || kill "$server_pid" 2> /dev/null || true
  for ns in "$client" "$ir" "$kh" "$internet"; do ip netns del "$ns" 2> /dev/null || true; done
  rm -rf "$test_dir"
}
trap cleanup EXIT
for ns in "$ir" "$kh" "$client" "$internet"; do
  ip netns add "$ns"
  ip -n "$ns" link set lo up
done
pair=0
connect() {
  ((pair += 1))
  local left=g$$${pair}a right=g$$${pair}b
  ip link add "$left" type veth peer name "$right"
  ip link set "$left" netns "$1"
  ip link set "$right" netns "$4"
  ip -n "$1" link set "$left" name "$2"
  ip -n "$4" link set "$right" name "$5"
  ip -n "$1" addr add "$3" dev "$2"
  ip -n "$4" addr add "$6" dev "$5"
  ip -n "$1" link set "$2" up
  ip -n "$4" link set "$5" up
}
connect "$ir" awg-game 10.68.68.1/24 "$client" vpn0 10.68.68.2/24
connect "$ir" awg-link 10.67.67.2/30 "$kh" link0 10.67.67.1/30
connect "$ir" eth0 192.0.2.2/24 "$internet" iran0 192.0.2.1/24
connect "$kh" eth0 198.51.100.2/24 "$internet" kharej0 198.51.100.1/24
ip -n "$client" route add default via 10.68.68.1
ip -n "$ir" route add default via 192.0.2.1
ip -n "$kh" route add default via 198.51.100.1
ip -n "$kh" route add 10.68.68.0/24 via 10.67.67.2
# A veth needs a next hop; WireGuard itself is a layer-3 device and uses 'default dev awg-link'.
ip -n "$ir" route add default via 10.67.67.1 table 6767
ip -n "$ir" rule add from 10.68.68.0/24 to 10.68.68.0/24 lookup main priority 6766
ip -n "$ir" rule add from 10.68.68.0/24 lookup 6767 priority 6767
for ns in "$ir" "$kh"; do ip netns exec "$ns" sysctl -qw net.ipv4.ip_forward=1; done
ip netns exec "$ir" sysctl -qw net.ipv4.conf.all.rp_filter=1 net.ipv4.conf.eth0.rp_filter=1 net.ipv4.conf.awg-link.rp_filter=2
ip netns exec "$kh" iptables -t nat -A POSTROUTING -s 10.68.68.0/24 -o eth0 -j MASQUERADE
for address in 1.1.1.1 198.18.0.9 198.18.0.10 198.18.0.11 198.18.0.12 203.0.113.9; do ip -n "$internet" addr add "$address/32" dev lo; done

GS_DIR=$test_dir GS_UNIT_DIR=$test_dir CLIENTS_DIR=$test_dir/clients STATE_FILE=$test_dir/state.env
SERVER_CONF=$test_dir/awg-game.conf LINK_CONF=$test_dir/awg-link.conf DOWNLOAD_ENV=$test_dir/download.env
NET=10.68.68 PORT=41234 ENDPOINT=game.example.com BRIDGE=1 DNS=10.68.68.1
mkdir "$CLIENTS_DIR"
save_state
printf 'SPLIT=1\nUPSTREAM_DNS=%q\n' '1.1.1.1, 8.8.8.8' >> "$STATE_FILE"
printf '[Interface]\nTable = off\n' > "$LINK_CONF"
for file in game-dns.service routing.py dnsmasq.conf routes.ipset dns-cache.ipset; do touch "$test_dir/$file"; done
cat > "$CLIENTS_DIR/ali.conf" <<'CONF'
[Interface]
PrivateKey = player-private-key
DNS = 10.68.68.1
[Peer]
Endpoint = game.example.com:41234
AllowedIPs = 0.0.0.0/0, ::/0
CONF
ip netns exec "$ir" ipset create game-ips hash:net
ip netns exec "$ir" ipset create game-dns hash:ip
ip netns exec "$ir" ipset add game-dns 198.18.0.9
classifier='PREROUTING -i %i -m set ! --match-set game-ips dst -m set ! --match-set game-dns dst -m comment --comment game-setup -j MARK --set-xmark 6768/0xffffffff'
nat='POSTROUTING -s 10.68.68.0/24 -o eth0 -m comment --comment game-setup -j MASQUERADE'
dns='PREROUTING -i %i -p udp --dport 53 -m comment --comment game-setup -j REDIRECT --to-ports 53001'
up="sysctl -qw net.ipv4.conf.eth0.rp_filter=2; iptables -t mangle -I $classifier; iptables -t nat -A $nat; iptables -t nat -I $dns; ip rule add from 10.68.68.0/24 fwmark 6768 lookup main priority 6765"
down="iptables -t mangle -D $classifier; iptables -t nat -D $nat; iptables -t nat -D $dns; ip rule del from 10.68.68.0/24 fwmark 6768 lookup main priority 6765; sysctl -qw net.ipv4.conf.eth0.rp_filter=1"
printf '[Interface]\nPrivateKey = server-private-key\nPostUp = %s\nPostDown = %s\n\n[Peer]\nAllowedIPs = 10.68.68.2/32\n' "$up" "$down" > "$SERVER_CONF"
ip netns exec "$ir" bash -e -c "${up//%i/awg-game}"

ip netns exec "$internet" python3 -u - <<'PY' > "$test_dir/server.log" 2>&1 &
import http.server
import socketserver
import threading

class UDP(socketserver.BaseRequestHandler):
    def handle(self):
        self.request[1].sendto(self.client_address[0].encode(), self.client_address)

class HTTP(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(self.client_address[0].encode())
    def log_message(self, *_):
        pass

for address in ("198.18.0.9", "198.18.0.10"):
    server = socketserver.UDPServer((address, 8081), UDP)
    threading.Thread(target=server.serve_forever, daemon=True).start()
http.server.HTTPServer(("0.0.0.0", 8080), HTTP).serve_forever()
PY
server_pid=$!
for _ in {1..50}; do
  if ip netns exec "$internet" ss -Htln | grep -q ':8080 '; then break; fi
  sleep .1
done
check_exits() {
  ip netns exec "$client" python3 - "$@" <<'PY'
import http.client
import socket
import sys
for address, expected in zip(("198.18.0.9", "198.18.0.10"), sys.argv[1:]):
    connection = http.client.HTTPConnection(address, 8080, timeout=2)
    try:
        connection.request("GET", "/")
        actual = connection.getresponse().read().decode()
    except (OSError, http.client.HTTPException):
        assert expected == "blocked", address
    else:
        assert actual == expected, (address, actual, expected)
    finally:
        connection.close()
    if expected != "blocked":
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
            sock.settimeout(2)
            sock.sendto(b"game", (address, 8081))
            assert sock.recv(100).decode() == expected, address
PY
}
check_exits 198.51.100.2 192.0.2.2

# Use the real repair code and old/new hooks, substituting only the systemd/host operations.
wan_iface() { echo eth0; }
enable_forwarding() { :; }
install_self() { :; }
ipset() { ip netns exec "$ir" /usr/sbin/ipset "$@"; }
systemctl() {
  local hook
  if [[ ${2:-} == "$UNIT" ]]; then
    case $1 in
      stop) hook=$(sed -n 's/^PostDown = //p' "$SERVER_CONF") ;;
      start) hook=$(sed -n 's/^PostUp = //p' "$SERVER_CONF") ;;
      *) return 0 ;;
    esac
    ip netns exec "$ir" bash -e -c "${hook//%i/awg-game}"
  fi
  return 0
}
cmd_repair
check_exits 198.51.100.2 198.51.100.2
grep -qxF 'DNS = 1.1.1.1, 8.8.8.8' "$CLIENTS_DIR/ali.conf"
grep -qxF 'PrivateKey = player-private-key' "$CLIENTS_DIR/ali.conf"
grep -qxF 'PrivateKey = server-private-key' "$SERVER_CONF"
if ip -n "$ir" rule show | grep -q '^6765:'; then echo 'legacy direct rule survived' >&2; exit 1; fi
if ip netns exec "$ir" iptables -t nat -S | grep -q game-setup; then echo 'legacy Iran NAT/DNS redirect survived' >&2; exit 1; fi
if ip netns exec "$ir" /usr/sbin/ipset list -name | grep -q '^game-'; then echo 'legacy IP sets survived' >&2; exit 1; fi
[[ $(ip netns exec "$ir" sysctl -n net.ipv4.conf.eth0.rp_filter) == 1 ]]
ip -n "$ir" link set awg-link down
check_exits blocked blocked
echo 'full tunnel migration, TCP/UDP egress and fail-closed checks passed'

