#!/bin/sh
# Exercise the Darwin hooks without touching the host's routing table.
set -eu
wrapper="$(dirname "$0")/../Resources/vpnc-script-netlink.sh"
export scratch="$(mktemp -d)"
trap 'rm -r "$scratch"' EXIT
sed -e "s|/var/run/netlink-|$scratch/netlink-|g" \
    -e "s|/usr/sbin/netstat|$scratch/netstat|g" \
    -e "s|/sbin/route|$scratch/route|g" "$wrapper" > "$scratch/wrapper"
if grep -Eq '/sbin/route|/var/run/netlink-' "$scratch/wrapper"; then exit 1; fi
cat > "$scratch/netstat" <<'EOF'
#!/bin/sh
echo "Destination Gateway Flags Netif"
echo "default $gw UGScIg en1"
if [ -s "$scratch/host" ]; then
    echo "$VPNGATEWAY $(cat "$scratch/host") UGHS en1"
fi
EOF
cat > "$scratch/route" <<'EOF'
#!/bin/sh
echo "$*" >> "$scratch/actions"
: > "$scratch/host"
EOF
cat > "$scratch/vpnc" <<'EOF'
#!/bin/sh
if [ "$reason" != disconnect ] && [ ! -s "$scratch/host" ]; then
    echo "$gw" > "$scratch/host"
fi
EOF
chmod +x "$scratch/netstat" "$scratch/route" "$scratch/vpnc"
export TUNDEV=utun8 VPNGATEWAY=203.0.113.5 gw=192.0.2.1
unset INTERNAL_IP4_DNS
hook() { reason="$1" sh "$scratch/wrapper" "$scratch/vpnc" "$scratch/log"; }
hook connect
hook attempt-reconnect
test ! -e "$scratch/actions"
gw=192.0.2.2
hook attempt-reconnect
test "$(cat "$scratch/actions")" = "-n delete -host $VPNGATEWAY 192.0.2.1"
test "$(cat "$scratch/host")" = "$gw"
hook disconnect
test "$(tail -1 "$scratch/actions")" = "-n delete -host $VPNGATEWAY 192.0.2.2"
test ! -s "$scratch/host"
# A pre-existing route or a later replacement belongs to someone else.
echo "$gw" > "$scratch/host"
hook connect
hook disconnect
test "$(cat "$scratch/host")" = "$gw"
: > "$scratch/host"
hook connect
echo 192.0.2.3 > "$scratch/host"
hook disconnect
test "$(cat "$scratch/host")" = 192.0.2.3
test "$(wc -l < "$scratch/actions")" -eq 2
echo "VPN route tests passed"
