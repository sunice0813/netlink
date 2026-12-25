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

"$REAL_SCRIPT"
RC=$?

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
