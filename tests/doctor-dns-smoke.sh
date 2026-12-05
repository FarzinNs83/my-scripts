#!/usr/bin/env bash
set -Eeuo pipefail
cd "$(dirname "$0")/.."
source doctor-dns-setup.sh

parse_args --kharej-domain panel.example.com --domain dns.example.com --transport wss \
  --tunnel-port 8444 --admin-port 9443 192.0.2.1
[[ $KH_IP == 192.0.2.1 && $KH_DOMAIN == panel.example.com && $IR_DOMAIN == dns.example.com && $TRANSPORT == wss ]]
for bad in "--admin-port 0" "--tunnel-port 65536" "--ssh-port 22;id" "--transport a;b" "--domain bad_domain"; do
  # shellcheck disable=SC2086
  if (parse_args $bad 192.0.2.1) 2> /dev/null; then echo "accepted: $bad" >&2; exit 1; fi
done

# saved settings round-trip; the command line wins over what was saved
INFO_FILE=$(mktemp)
trap 'rm -f "$INFO_FILE"' EXIT
IRAN_IP=198.51.100.7 SSH_PORT=22 TUNNEL_PORT=8444 ADMIN_PORT=9443 ADMIN_PASS=secret12 ADMIN_URL=https://panel.example.com:9443/abc/
write_info
KH_IP="" KH_DOMAIN="" IRAN_IP="" ADMIN_PASS="" TRANSPORT=stealth
load_saved
[[ $KH_IP == 192.0.2.1 && $IRAN_IP == 198.51.100.7 && $ADMIN_PASS == secret12 && $TRANSPORT == stealth ]]

# the pairing token the exit prints, as do_install picks it out
log=$(printf '    Pairing token - run the installer\n\n        %s.%s.bp-stealth-8444-r\n\n' \
  "$(printf 'a%.0s' {1..48})" "$(printf 'b%.0s' {1..64})")
token=$(grep -oE '[0-9a-f]{48}\.[0-9a-f]{64}(\.bp-[A-Za-z0-9-]+)?' <<< "$log" | tail -1)
[[ $token == *.bp-stealth-8444-r && ${#token} -eq $((48 + 1 + 64 + 18)) ]]

# the relay's customer panel moves off 8443 to loopback; a changed upstream stops the install
dd=$(mktemp)
trap 'rm -f "$INFO_FILE" "$dd"' EXIT
printf '%s
' '#PANEL_TLS_PORT = 8443' 'x' '#    return PanelServer(("0.0.0.0", PANEL_TLS_PORT if port is None else port),' > "$dd"
patch_installer "$dd"
grep -qx "#PANEL_TLS_PORT = $RELAY_PANEL_PORT" "$dd"
grep -qF '#    return PanelServer(("127.0.0.1", PANEL_TLS_PORT if port' "$dd"
if (patch_installer "$dd") 2> /dev/null; then echo "patched twice" >&2; exit 1; fi
if [[ -f ${DD_REAL:-} ]]; then cp "$DD_REAL" "$dd" && patch_installer "$dd" && bash -n "$dd"; fi

# set_keys replaces a key and keeps the rest
printf 'A=1
API_PORT=8443
B=2
' > "$dd"
set_keys "$dd" API_PORT=8449 BOT_API_PORT=0
[[ $(cat "$dd") == $'A=1
B=2
API_PORT=8449
BOT_API_PORT=0' ]]

echo "doctor-dns-smoke: ok"
