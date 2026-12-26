#!/bin/sh
# Wrapper around Homebrew's vpnc-script for macOS split-DNS.
# OpenConnect v9.21 parses FortiGate split-DNS domains into warnings in its log
# without exporting CISCO_SPLIT_DNS / CISCO_DEF_DOMAIN to vpnc-script.
# Usage: vpnc-script-netlink.sh <real_vpnc_script> <vpn_log_file>

REAL_SCRIPT="$1"
VPN_LOG="$2"

if [ -z "$REAL_SCRIPT" ] || [ ! -x "$REAL_SCRIPT" ]; then
    echo "vpnc-script-netlink: real script missing or not executable: $REAL_SCRIPT" >&2
    exit 1
fi

# The stock Darwin script deletes the gateway route via the *current*
# default gateway. After a Wi-Fi change that may differ from the original.
# Track only a static host route that appeared during our own connect hook.
route_state=""
case "$reason" in
    connect|attempt-reconnect|disconnect)
        if [ "$(uname -s)" = Darwin ] &&
           printf '%s\n' "$TUNDEV" | /usr/bin/grep -Eq '^utun[0-9]+$' &&
           printf '%s\n' "$VPNGATEWAY" | /usr/bin/grep -Eq '^[0-9]+(\.[0-9]+){3}$'; then
            case "$TUNDEV$VPNGATEWAY" in
                *[!utn0-9.]*) ;;
                *) route_state="/var/run/netlink-$TUNDEV-$VPNGATEWAY.route" ;;
            esac
        fi
        ;;
esac

# Return "none" only for a successful snapshot with no existing host route.
host_route() {
    table=$(/usr/sbin/netstat -rn -f inet) || return 1
    printf '%s\n' "$table" | /usr/bin/awk -v ip="$VPNGATEWAY" '
        $1 == "Destination" { header=1 }
        $1 == ip || $1 == ip "/32" {
            count++
            if ($3 ~ /H/ && $3 ~ /S/ && $3 ~ /G/ && $4 ~ /^en[0-9]+$/)
                route=$2 " " $4
        }
        END {
            if (!header) exit 1
            if (!count) print "none"
            else if (count == 1 && route) print route
            else print "other"
        }'
}

physical_default() {
    /usr/sbin/netstat -rn -f inet | /usr/bin/awk '
        $1 == "default" && $2 ~ /^[0-9.]+$/ && $4 ~ /^en[0-9]+$/ { print $2, $4; exit }'
}

clear_owned_route() {
    [ -f "$route_state" ] || return
    IFS= read -r owned < "$route_state" || return
    [ "$(host_route)" = "$owned" ] || return
    current=$(physical_default)
    if [ "$reason" = attempt-reconnect ]; then
        [ -n "$current" ] && [ "$current" != "$owned" ] || return
    fi
    /sbin/route -n delete -host "$VPNGATEWAY" "${owned% *}" &&
        /bin/unlink "$route_state"
}

if [ -n "$route_state" ]; then
    if [ "$reason" = attempt-reconnect ]; then
        clear_owned_route
    fi
    before=$(host_route)
    expected=$(physical_default)
    if [ "$reason" = connect ]; then
        [ ! -f "$route_state" ] || /bin/unlink "$route_state"
    fi
fi

"$REAL_SCRIPT"
RC=$?

if [ -n "$route_state" ]; then
    if [ "$reason" = disconnect ]; then
        clear_owned_route
        [ ! -f "$route_state" ] || /bin/unlink "$route_state"
    elif [ "$before" = none ] && [ -n "$expected" ] && [ "$(host_route)" = "$expected" ]; then
        (umask 077; printf '%s\n' "$expected" > "$route_state")
    fi
fi


if [ "$RC" -ne 0 ]; then
    exit "$RC"
fi

if [ "$(uname -s)" != "Darwin" ]; then
    exit 0
fi

case "$reason" in
    connect|reconnect)
        ;;
    *)
        exit 0
        ;;
esac

if [ -z "$TUNDEV" ] || [ -z "$INTERNAL_IP4_DNS" ]; then
    exit 0
fi

# Collect split-DNS domains from environment variables and the latest connection
# section of the VPN log (both English and Chinese OpenConnect messages).
RAW_DOMAINS="$CISCO_DEF_DOMAIN $CISCO_SPLIT_DNS"
if [ -n "$VPN_LOG" ] && [ -r "$VPN_LOG" ]; then
    LOG_DOMAINS="$(awk '
        /^\[/ || /^GET https:\/\// { buf = "" }
        /split[- ]DNS domain|拆分式 DNS 域名/ { buf = buf $0 "\n" }
        END { printf "%s", buf }
    ' "$VPN_LOG" | grep -Eo '[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z])?' | awk '
        /\./ && !/^[0-9.]+$/ {
            d = tolower($0)
            if (d !~ /^(http|https|warning|got|split|dns|domain|domains|not|yet|implemented)$/) {
                print d
            }
        }
    ')"
    RAW_DOMAINS="$RAW_DOMAINS $LOG_DOMAINS"
fi

DOMAINS=""
FIRST_DOMAIN=""
for d in $RAW_DOMAINS; do
    d="$(printf '%s' "$d" | tr '[:upper:]' '[:lower:]')"
    case "$d" in
        *.* )
            case "$d" in
                *[!a-z0-9.-]* | .* | *. ) continue ;;
            esac
            if printf '%s' "$d" | grep -Eq '^[0-9.]+$'; then
                continue
            fi
            case " $DOMAINS " in
                *" $d "*) ;;
                *)
                    DOMAINS="${DOMAINS:+$DOMAINS }$d"
                    [ -z "$FIRST_DOMAIN" ] && FIRST_DOMAIN="$d"
                    ;;
            esac
            ;;
    esac
done

if [ -z "$DOMAINS" ]; then
    exit 0
fi

/usr/sbin/scutil >/dev/null 2>&1 <<-EOF
	open
	d.init
	d.add ServerAddresses * $INTERNAL_IP4_DNS
	d.add DomainName $FIRST_DOMAIN
	d.add SearchDomains * $DOMAINS
	d.add SupplementalMatchDomains * $DOMAINS
	set State:/Network/Service/$TUNDEV/DNS
	get State:/Network/Service/$TUNDEV/IPv4
	d.remove OverridePrimary
	set State:/Network/Service/$TUNDEV/IPv4
	close
EOF

exit 0
