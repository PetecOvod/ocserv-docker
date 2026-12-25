#!/bin/sh
set -e

CERT_DIR="/etc/ocserv"
TEMPL_DIR="$CERT_DIR/templates"
AUTH_DIR="$CERT_DIR/auth"
CONF_DIR="$CERT_DIR/config"
CONF_FILE="$CONF_DIR/ocserv.conf"

log() { echo "[START.SH] $*"; }

# shellcheck source=scripts/checks.sh
. /scripts/checks.sh

# Nothing works without a tunnel device: stop here, before anything is
# written, instead of accepting logins that cannot get a tunnel.
problem="$(tun_problem)"
if [ -n "$problem" ]; then
  log "ERROR: cannot create VPN tunnels: $problem"
  exit 1
fi

# The health check (healthcheck.sh) asks the ocserv started from this file.
echo "$CONF_FILE" > /run/ocserv-healthcheck

# -----------------------------
# iptables selector via env
# -----------------------------
# USE_IPTABLES_NFT: true|false (default: true)
USE_IPTABLES_NFT="${USE_IPTABLES_NFT:-true}"
_lower="$(echo "$USE_IPTABLES_NFT" | tr '[:upper:]' '[:lower:]')"
if [ "$_lower" = "false" ] || [ "$_lower" = "0" ] || [ "$_lower" = "no" ]; then
  IPT="$(command -v iptables-legacy 2>/dev/null || echo /usr/sbin/iptables-legacy)"
  IP6T="$(command -v ip6tables-legacy 2>/dev/null || echo /usr/sbin/ip6tables-legacy)"
else
  IPT="$(command -v iptables 2>/dev/null || echo /usr/sbin/iptables)"
  IP6T="$(command -v ip6tables 2>/dev/null || echo /usr/sbin/ip6tables)"
fi
IPT_VER="$($IPT -V 2>/dev/null | head -n1 || true)"
log "Using iptables binary: $IPT ${IPT_VER:+($IPT_VER)}"

# -----------------------------
# VPN_SUBNET handling (CIDR)
# -----------------------------
# Written into ocserv.conf on the first start, and used for the NAT rules on
# every start. Without VPN_SUBNET, NAT follows an existing ocserv.conf that
# has one client network; with several (virtual hosts), the default stays.
if [ -z "${VPN_SUBNET:-}" ] && [ -f "$CONF_FILE" ]; then
  VPN_SUBNET="$(conf_pools "$CONF_FILE" | awk '{ n++; p = $2 } END { if (n == 1) print p }')"
fi
VPN_SUBNET="${VPN_SUBNET:-10.10.10.0/24}"

# -----------------------------
# DTLS/UDP toggle via env
# -----------------------------
# ENABLE_DTLS: true|false (default: true)
# When disabled, we set UDP_PORT=0 which prevents DTLS/UDP sessions.
ENABLE_DTLS="${ENABLE_DTLS:-true}"
_dtls_lower="$(echo "$ENABLE_DTLS" | tr '[:upper:]' '[:lower:]')"
if [ "$_dtls_lower" = "false" ] || [ "$_dtls_lower" = "0" ] || [ "$_dtls_lower" = "no" ]; then
  UDP_PORT=0
else
  UDP_PORT="${UDP_PORT:-443}"
fi
export UDP_PORT
log "DTLS/UDP: ENABLE_DTLS='${ENABLE_DTLS}' -> UDP_PORT='${UDP_PORT}'"

# Auto-detect egress interface from default route
detect_wan_if() {
  ip -4 route list default 2>/dev/null | awk '
    /default/ {
      for (i=1; i<=NF; i++) if ($i=="dev") { print $(i+1); exit }
    }'
}
WAN_IF="$(detect_wan_if)"; [ -z "$WAN_IF" ] && WAN_IF="eth0"
log "Using WAN_IF='${WAN_IF}', VPN_SUBNET='${VPN_SUBNET}'"

# -------------------------------------
# CIDR → network + netmask (pure /bin/sh)
# -------------------------------------
ip2int() { IFS=.; set -- $1; echo $(( ($1<<24)+($2<<16)+($3<<8)+$4 )); }
int2ip() { a=$(( ($1>>24)&255 )); b=$(( ($1>>16)&255 )); c=$(( ($1>>8)&255 )); d=$(( $1&255 )); echo "$a.$b.$c.$d"; }
prefix2mask() {
  p=$1
  for i in 1 2 3 4; do
    if [ $p -ge 8 ]; then o=255; p=$((p-8))
    elif [ $p -gt 0 ]; then o=$((256 - (1 << (8-p)))); p=0
    else o=0; fi
    printf "%s" "$o"; [ $i -lt 4 ] && printf "."
  done
}
cidr_network_mask() {
  cidr="$1"; ip="${cidr%/*}"; pref="${cidr#*/}"
  mask="$(prefix2mask "$pref")"
  ipi="$(ip2int "$ip")"; mi="$(ip2int "$mask")"
  neti=$(( ipi & mi ))
  echo "$(int2ip "$neti") $mask"
}
# Word splitting is intended: the function prints "<network> <netmask>".
# shellcheck disable=SC2046
set -- $(cidr_network_mask "$VPN_SUBNET")
IPV4_NETWORK="$1"; IPV4_NETMASK="$2"
export IPV4_NETWORK IPV4_NETMASK
log "Computed IPV4_NETWORK='${IPV4_NETWORK}', IPV4_NETMASK='${IPV4_NETMASK}'"

# -------------------------------------
# iptables helpers + dedicated chains
# -------------------------------------
NAT_CHAIN="OCSERV_NAT"
FWD_CHAIN="OCSERV_FWD"

ipt_exists_chain() { $IPT -t "$1" -L "$2" >/dev/null 2>&1; }  # table, chain
ipt_ensure_chain() { ipt_exists_chain "$1" "$2" || { $IPT -t "$1" -N "$2"; log "➕ [CHAIN] ($1) $2"; }; }
ipt_flush_del_chain() {
  if ipt_exists_chain "$1" "$2"; then
    $IPT -t "$1" -F "$2" || true
    $IPT -t "$1" -X "$2" || true
    log "🗑️ [CHAIN] ($1) $2 flushed & deleted"
  fi
}

ipt_has_rule() { $IPT -t "$1" -C $2 >/dev/null 2>&1; }       # table, "CHAIN ...rule..."
ipt_add_rule() { ipt_has_rule "$1" "$2" || { $IPT -t "$1" -A $2; log "➕ [ADD]   ($1) $2"; }; }
ipt_ins_rule() { ipt_has_rule "$1" "$2" || { $IPT -t "$1" -I $2; log "➕ [INS]   ($1) $2"; }; }
ipt_del_rule() { $IPT -t "$1" -D $2 >/dev/null 2>&1 && log "🗑️ [DEL]   ($1) $2" || true; }

apply_iptables() {
  # clean possible leftovers first
  cleanup_iptables quiet

  # create dedicated chains
  ipt_ensure_chain nat   "$NAT_CHAIN"
  ipt_ensure_chain filter "$FWD_CHAIN"

  # jump rules (insert near top for FORWARD, append for POSTROUTING)
  ipt_ins_rule filter "FORWARD -j $FWD_CHAIN"
  ipt_add_rule nat    "POSTROUTING -j $NAT_CHAIN"

  # actual rules inside chains
  # NAT: MASQUERADE traffic from VPN_SUBNET going out via WAN_IF
  ipt_add_rule nat    "$NAT_CHAIN -s $VPN_SUBNET -o $WAN_IF -j MASQUERADE"
  # FORWARD: tunnel -> WAN
  ipt_add_rule filter "$FWD_CHAIN -i vpns+ -o $WAN_IF -s $VPN_SUBNET -j ACCEPT"
  # FORWARD: WAN -> tunnel (responses)
  ipt_add_rule filter "$FWD_CHAIN -i $WAN_IF -o vpns+ -d $VPN_SUBNET -m state --state RELATED,ESTABLISHED -j ACCEPT"
  log "iptables rules applied"
}

cleanup_iptables() {
  [ "$1" = "quiet" ] || log "Cleaning iptables rules..."
  # remove jumps if present
  ipt_del_rule filter "FORWARD -j $FWD_CHAIN"
  ipt_del_rule nat    "POSTROUTING -j $NAT_CHAIN"
  # delete our chains
  ipt_flush_del_chain filter "$FWD_CHAIN"
  ipt_flush_del_chain nat    "$NAT_CHAIN"
}

# -------------------------------------
# IPv6 (VPN_IPV6)
# -------------------------------------
# VPN_IPV6: off (default) | nat. Off: ip6tables is not touched; clients still
# get an IPv6 address and route, so their IPv6 does not bypass the VPN, but
# it goes nowhere.
VPN_IPV6="${VPN_IPV6:-off}"
case "$VPN_IPV6" in
  off|nat) ;;
  *) log "ERROR: VPN_IPV6='$VPN_IPV6' is not valid; use off or nat"; exit 1 ;;
esac

cleanup_ip6tables() {
  "$IP6T" -t filter -D FORWARD -j "$FWD_CHAIN" || true
  "$IP6T" -t nat -D POSTROUTING -j "$NAT_CHAIN" || true
  for t in "filter $FWD_CHAIN" "nat $NAT_CHAIN"; do
    "$IP6T" -t "${t% *}" -F "${t#* }" || true
    "$IP6T" -t "${t% *}" -X "${t#* }" || true
  done
} >/dev/null 2>&1
apply_ip6tables() {  # <client network> <interface>
  cleanup_ip6tables
  "$IP6T" -t nat -N "$NAT_CHAIN" &&
  "$IP6T" -t nat -A "$NAT_CHAIN" -s "$1" -o "$2" -j MASQUERADE &&
  "$IP6T" -t nat -A POSTROUTING -j "$NAT_CHAIN" &&
  "$IP6T" -t filter -N "$FWD_CHAIN" &&
  "$IP6T" -t filter -A "$FWD_CHAIN" -i vpns+ -o "$2" -s "$1" -j ACCEPT &&
  "$IP6T" -t filter -A "$FWD_CHAIN" -i "$2" -o vpns+ -d "$1" -m state --state RELATED,ESTABLISHED -j ACCEPT &&
  "$IP6T" -t filter -I FORWARD -j "$FWD_CHAIN"
}
# A failure here must not take down the VPN: IPv4 works without it.
start_ipv6() {
  [ "$VPN_IPV6" = nat ] || return 0
  problem="$(nat6_problem "$CONF_FILE")"
  if [ -z "$problem" ]; then
    pool6="$(conf_pools6 "$CONF_FILE")"; wan6="$(wan6_if)"
    if apply_ip6tables "$pool6" "$wan6"; then
      log "IPv6: NAT for $pool6 through $wan6"
      return 0
    fi
    cleanup_ip6tables
    problem="ip6tables cannot set up NAT (see above); the kernel may lack IPv6 NAT"
  fi
  log "WARNING: VPN_IPV6=nat does not work, clients have IPv4 only: $problem"
}

# -------------------------------------
# Authentication mode
# -------------------------------------
# AUTH_MODE: password | cert | password-or-cert | password-and-cert
# (default: password-or-cert). It is written into ocserv.conf on the first
# start only; an existing ocserv.conf is never changed. If AUTH_MODE is set
# and the existing file says otherwise, the container does not start.
PASSWD_AUTH="plain[passwd=$AUTH_DIR/passwd]"
auth_lines() {
  case "$1" in
    password)          printf 'auth = "%s"\n' "$PASSWD_AUTH" ;;
    cert)              printf 'auth = "certificate"\n' ;;
    password-or-cert)  printf 'auth = "%s"\nenable-auth = "certificate"\n' "$PASSWD_AUTH" ;;
    password-and-cert) printf 'auth = "certificate"\nauth = "%s"\n' "$PASSWD_AUTH" ;;
    *) return 1 ;;
  esac
}
auth_about() {
  case "$1" in
    password)          echo "a password is required" ;;
    cert)              echo "a client certificate is required" ;;
    password-or-cert)  echo "a password OR a client certificate is enough (not two factors)" ;;
    password-and-cert) echo "a client certificate AND a password are required" ;;
    *)                 echo "set up by hand in ocserv.conf" ;;
  esac
}
AUTH_MODE_SET="${AUTH_MODE:+yes}"
AUTH_MODE="${AUTH_MODE:-password-or-cert}"
if ! auth_lines "$AUTH_MODE" >/dev/null; then
  log "ERROR: AUTH_MODE='$AUTH_MODE' is not valid; use password, cert, password-or-cert or password-and-cert"
  exit 1
fi
AUTH_CONFIG="# AUTH_MODE=$AUTH_MODE: $(auth_about "$AUTH_MODE")
$(auth_lines "$AUTH_MODE")"
export AUTH_CONFIG

# Top-level lines of ocserv.conf (the default virtual host, before the first
# [vhost:...] section) with the given keys, as "<key> <value>", quotes removed.
conf_top_lines() {
  awk -v keys="$1" '
    /^[ \t]*\[/ { exit }
    /^[ \t]*[a-z-]+[ \t]*=/ {
      key = $0; sub(/[ \t]*=.*/, "", key); gsub(/[ \t]/, "", key)
      if (index(" " keys " ", " " key " ") == 0) next
      val = $0; sub(/^[^=]*=[ \t]*/, "", val); sub(/[ \t\r]+$/, "", val)
      if (val ~ /^".*"$/) val = substr(val, 2, length(val) - 2)
      # ocserv reads method names in any case: CERTIFICATE = certificate.
      if (key == "auth" || key == "enable-auth") {
        i = index(val, "["); if (i == 0) i = length(val) + 1
        val = tolower(substr(val, 1, i - 1)) substr(val, i)
      }
      print key " " val
    }
  ' "$CONF_FILE"
}
# The mode of the auth/enable-auth lines, or "custom" for anything else
# (pam, radius, otp, other combinations).
conf_auth_mode() {
  n_plain=0; n_cert=0; n_alt=0; n_other=0
  while read -r key val; do
    [ -n "$key" ] || continue
    case "$key:$val" in
      auth:certificate)        n_cert=$((n_cert + 1)) ;;
      enable-auth:certificate) n_alt=$((n_alt + 1)) ;;
      'auth:plain[passwd='*']')
        file="${val#plain\[passwd=}"; file="${file%]}"
        case "$file" in
          ''|*[],[]*) n_other=$((n_other + 1)) ;;
          *)          n_plain=$((n_plain + 1)) ;;
        esac ;;
      *) n_other=$((n_other + 1)) ;;
    esac
  done <<EOF
$(conf_top_lines "auth enable-auth")
EOF
  if [ "$n_other" -eq 0 ]; then
    case "$n_plain$n_cert$n_alt" in
      100) echo password; return ;;
      010) echo cert; return ;;
      101) echo password-or-cert; return ;;
      110) echo password-and-cert; return ;;
    esac
  fi
  echo custom
}
log_auth_lines() {
  conf_top_lines "auth enable-auth" | while read -r key val; do log "    $key = \"$val\""; done
}
check_auth_config() {
  mode="$(conf_auth_mode)"
  log "Authentication: $mode - $(auth_about "$mode")"
  if [ "$mode" = custom ]; then
    log_auth_lines
  fi
  if grep -Eq '^[[:space:]]*\[vhost:' "$CONF_FILE"; then
    log "    (the default virtual host; [vhost:...] sections may set their own)"
  fi
  if [ -n "$AUTH_MODE_SET" ] && [ "$mode" != "$AUTH_MODE" ]; then
    log "ERROR: AUTH_MODE=$AUTH_MODE, but $CONF_FILE is set up for $mode:"
    log_auth_lines
    log "  ocserv.conf is not changed automatically. Back it up, replace these lines with"
    auth_lines "$AUTH_MODE" | while IFS= read -r line; do log "    $line"; done
    log "  and restart; or remove AUTH_MODE to keep the current authentication."
    exit 1
  fi
}
# -------------------------------------
# What goes through the VPN: VPN_ROUTES, VPN_DNS
# -------------------------------------
# VPN_ROUTES: "default" (all traffic, the default) or the networks behind
# the VPN, e.g. "192.168.1.0/24, 10.0.0.0/8" (split tunnel).
# VPN_DNS: DNS servers for the clients. Default: public ones for all
# traffic; none for a split tunnel (clients keep their own DNS).
# Like AUTH_MODE, written into ocserv.conf on the first start only.
VPN_ROUTES_SET="${VPN_ROUTES:+yes}"
VPN_DNS_SET="${VPN_DNS:+yes}"
VPN_ROUTES="${VPN_ROUTES:-default}"
routes=default
if [ "$VPN_ROUTES" != default ]; then
  routes="$(cidr_list "$VPN_ROUTES")"
  case "$routes" in
    ''|*invalid*)
      log "ERROR: VPN_ROUTES='$VPN_ROUTES' is not valid; use 'default' (all traffic) or IPv4 networks like '192.168.1.0/24, 10.0.0.0/8'"
      exit 1 ;;
  esac
else
  VPN_DNS="${VPN_DNS:-8.8.8.8, 1.1.1.1}"
fi
dns="$(cidr_list "${VPN_DNS:-}")"
if [ -n "${VPN_DNS:-}" ] && printf '%s\n' "$dns" | grep -Eqv '^[0-9.]+/32$'; then
  log "ERROR: VPN_DNS='$VPN_DNS' is not valid; use IPv4 addresses like '192.168.1.1, 1.1.1.1'"
  exit 1
fi
DNS_CONFIG="tunnel-all-dns = false"
[ -z "$dns" ] || DNS_CONFIG="tunnel-all-dns = true
$(echo "$dns" | sed 's/^/dns = /; s,/32$,,')"
# In a split tunnel the DNS servers must be reached through the VPN too.
if [ "$routes" != default ]; then
  for server in $dns; do
    covered=""
    for net in $routes; do if cidr_inside "$server" "$net"; then covered=yes; fi; done
    [ -n "$covered" ] || routes="$routes
$server"
  done
fi
ROUTE_CONFIG="$(echo "$routes" | sed 's/^/route = /')"
export DNS_CONFIG ROUTE_CONFIG

# VPN_ROUTES or VPN_DNS set, but an existing ocserv.conf says otherwise.
check_routes_config() {
  conf_dns="$(cidr_list "$(conf_top_lines dns | sed 's/^dns //')")"
  if [ -n "$VPN_DNS_SET" ] && [ "$(echo "$conf_dns" | sort)" != "$(echo "$dns" | sort)" ]; then
    log "WARNING: VPN_DNS=$VPN_DNS is not used: $CONF_FILE has other 'dns' lines. To apply it, replace them with"
    echo "$DNS_CONFIG" | while IFS= read -r line; do log "    $line"; done
  fi
  [ -n "$VPN_ROUTES_SET" ] || return 0
  conf_routes="$(conf_top_lines route | sed 's/^route //')"
  case "
$conf_routes
" in
    *"
default
"*|"

") conf_routes=default ;;
    *) conf_routes="$(cidr_list "$conf_routes" | grep -v '^invalid')" || true ;;   # leaves out IPv6
  esac
  differs=""
  for net in $routes; do echo "$conf_routes" | grep -qxF "$net" || differs=yes; done
  for net in $conf_routes; do
    printf '%s\n' "$routes" "$conf_dns" | grep -qxF "$net" || differs=yes
  done
  [ -n "$differs" ] || return 0
  log "WARNING: VPN_ROUTES=$VPN_ROUTES is not used: $CONF_FILE has other 'route' lines. To apply it, replace them with"
  echo "$ROUTE_CONFIG" | while IFS= read -r line; do log "    $line"; done
}

# Check an existing ocserv.conf before anything is written.
if [ -f "$CONF_FILE" ]; then
  check_auth_config
fi

# -------------------------------------
# Files & templates
# -------------------------------------
mkdir -p "$CONF_DIR"
# Ensure passwd exists (when auth volume is empty)
if [ ! -f "$AUTH_DIR/passwd" ]; then
  : > "$AUTH_DIR/passwd"
  chmod 600 "$AUTH_DIR/passwd"
  log "Created empty $AUTH_DIR/passwd"
fi

# Self-signed certs if none. SRV_CN (server name) and SRV_CA (CA name) are
# needed only when something has to be generated; without them nothing is
# generated (e.g. when ocserv.conf points to certificates from elsewhere).
have_names() {
  [ -n "${SRV_CN:-}" ] && [ -n "${SRV_CA:-}" ] && return 0
  log "WARNING: SRV_CN or SRV_CA is empty; not generating $1"
  return 1
}
if [ ! -f "$CERT_DIR/cert/ca.pem" ] && [ -f "$TEMPL_DIR/ca.tmpl" ] && have_names "the CA certificate"; then
  log "Generating CA certificate..."
  envsubst < "$TEMPL_DIR/ca.tmpl" > /tmp/ca.tmpl
  certtool --generate-privkey --outfile "$CERT_DIR/cert/ca-key.pem"
  certtool --generate-self-signed \
    --load-privkey "$CERT_DIR/cert/ca-key.pem" \
    --outfile "$CERT_DIR/cert/ca.pem" \
    --template /tmp/ca.tmpl
fi
if [ ! -f "$CERT_DIR/cert/server-cert.pem" ] && [ -f "$TEMPL_DIR/server.tmpl" ] &&
   [ -f "$CERT_DIR/cert/ca-key.pem" ] && have_names "the server certificate"; then
  log "Generating server certificate..."
  envsubst < "$TEMPL_DIR/server.tmpl" > /tmp/server.tmpl
  # Clients check the name in subjectAltName, not in the CN.
  case "$SRV_CN" in
    *:*)       san=ip_address ;;   # IPv6
    *[!0-9.]*) san=dns_name ;;
    *)         san=ip_address ;;   # IPv4
  esac
  echo "$san = \"$SRV_CN\"" >> /tmp/server.tmpl
  certtool --generate-privkey --outfile "$CERT_DIR/cert/server-key.pem"
  certtool --generate-certificate \
    --load-privkey "$CERT_DIR/cert/server-key.pem" \
    --load-ca-certificate "$CERT_DIR/cert/ca.pem" \
    --load-ca-privkey "$CERT_DIR/cert/ca-key.pem" \
    --outfile "$CERT_DIR/cert/server-cert.pem" \
    --template /tmp/server.tmpl
fi

# Render ocserv.conf into /etc/ocserv/config (if present)
#
# Behavior:
# - If $CONF_FILE exists, keep it as-is.
# - Otherwise generate it from the template.
if [ -f "$TEMPL_DIR/ocserv.conf.tmpl" ]; then
  if [ -f "$CONF_FILE" ]; then
    log "Using existing ocserv.conf: $CONF_FILE"
    check_routes_config
  else
    log "Generating ocserv.conf from template -> $CONF_FILE"
    envsubst < "$TEMPL_DIR/ocserv.conf.tmpl" > "$CONF_FILE.new"
    mv "$CONF_FILE.new" "$CONF_FILE"
    check_auth_config
    if [ ! -s "$AUTH_DIR/passwd" ]; then
      case "$AUTH_MODE" in
        cert) log "To let a user in: docker exec -it <container> ocs client issue <name> --p12" ;;
        password-and-cert) log "To let a user in, run both: docker exec -it <container> ocs user add <name>; ... ocs client issue <name> --p12" ;;
        *)    log "No users yet. Add one: docker exec -it <container> ocs user add <name>" ;;
      esac
    fi
  fi
fi

# -------------------------------------
# Client certificate revocation (crl in ocserv.conf)
# -------------------------------------
# ocserv does not start without the crl file. The image's own list
# (cert/crl.pem, kept by 'ocs client revoke') is rebuilt from its records
# when it is missing or not signed by the current CA.
OWN_CRL="$CERT_DIR/cert/crl.pem"
crl_file="$(conf_top_lines crl | sed -n 's/^crl //p' | head -n1)"
if [ -z "$crl_file" ]; then
  log "Client certificate revocation: off (to use 'ocs client revoke', add 'crl = $OWN_CRL' to ocserv.conf and restart)"
elif [ "$crl_file" = "$OWN_CRL" ]; then
  if [ ! -f "$OWN_CRL" ] || ! certtool --verify-crl --load-ca-certificate "$CERT_DIR/cert/ca.pem" \
       --infile "$OWN_CRL" >/dev/null 2>&1; then
    log "Building $OWN_CRL from the revocation records..."
    sh /scripts/crl.sh update || { log "ERROR: cannot build $OWN_CRL (see above); ocserv does not start without it"; exit 1; }
  fi
  log "Client certificate revocation: on ($OWN_CRL)"
else
  log "Client certificate revocation: on ($crl_file; 'ocs client revoke' updates $OWN_CRL, not this file)"
fi

# -------------------------------------
# Server certificates and keys: present, readable, and pairs
# -------------------------------------
# (without any server-cert line, the default paths)
pairs="$(cert_key_pairs "$CONF_FILE")"
[ -n "$pairs" ] || pairs="$CERT_DIR/cert/server-cert.pem|$CERT_DIR/cert/server-key.pem"
empty_pub="$(printf '' | openssl sha256)"
echo "$pairs" | while IFS='|' read -r cert key; do
  case "$cert$key" in
    *:*) log "Not checking $cert / $key: not plain files"; continue ;;
  esac
  [ -r "$cert" ] || { log "ERROR: server certificate not found: $cert"; exit 1; }
  [ -r "$key" ]  || { log "ERROR: server key not found: $key"; exit 1; }
  if grep -q ENCRYPTED "$key"; then
    log "Not checking $key: encrypted key"
  else
    cert_pub="$(openssl x509 -in "$cert" -noout -pubkey 2>/dev/null | openssl sha256)"
    key_pub="$(openssl pkey -in "$key" -pubout 2>/dev/null | openssl sha256)"
    if [ "$cert_pub" = "$empty_pub" ] || [ "$key_pub" = "$empty_pub" ] || [ "$cert_pub" != "$key_pub" ]; then
      log "ERROR: $key does not match $cert (or one of them is not valid PEM)"
      exit 1
    fi
  fi
  if ! openssl x509 -in "$cert" -noout -ext subjectAltName 2>/dev/null | grep -q .; then
    log "WARNING: $cert has no subjectAltName; current clients reject such certificates."
    log "         For a self-signed one: delete server-cert.pem and server-key.pem and restart to regenerate."
  fi
done || exit 1

# -------------------------------------
# Trap & lifecycle: apply/cleanup iptables, forward signals
# -------------------------------------
ocserv_pid=""
shutdown() {
  code=$?
  log "Shutting down (code=$code)"
  # stop ocserv if still running
  if [ -n "$ocserv_pid" ] && kill -0 "$ocserv_pid" 2>/dev/null; then
    kill -TERM "$ocserv_pid" 2>/dev/null || true
    wait "$ocserv_pid" 2>/dev/null || true
  fi
  # cleanup iptables
  cleanup_iptables
  [ "$VPN_IPV6" != nat ] || cleanup_ip6tables
  exit $code
}
on_term() {
  log "Received termination signal, stopping ocserv..."
  [ -n "$ocserv_pid" ] && kill -TERM "$ocserv_pid" 2>/dev/null || true
}
# SIGHUP (docker kill -s HUP) makes ocserv reload ocserv.conf and its
# certificates, like 'occtl reload'.
on_hup() {
  log "Received SIGHUP, reloading ocserv..."
  [ -n "$ocserv_pid" ] && kill -HUP "$ocserv_pid" 2>/dev/null || true
}
trap on_term TERM INT
trap on_hup HUP
trap shutdown EXIT

# Apply rules before starting ocserv
apply_iptables
start_ipv6
printf 'IPT=%s\nWAN_IF=%s\nVPN_SUBNET=%s\nIP6T=%s\nVPN_IPV6=%s\n' \
  "$IPT" "$WAN_IF" "$VPN_SUBNET" "$IP6T" "$VPN_IPV6" > "$NET_STATE"

# Clients would connect, but get no traffic through: say so.
ip_forward_on || log "WARNING: IPv4 forwarding is off (net.ipv4.ip_forward=0): clients connect and have no internet access. To fix: $IP_FORWARD_HINT"
uncovered_pools "$CONF_FILE" "$VPN_SUBNET" | while IFS= read -r line; do log "WARNING: $line"; done

# Start ocserv in background (not exec, so traps will run). Logs go to
# stderr (docker logs); the level comes from log-level in ocserv.conf.
log "Starting OpenConnect VPN server..."
ocserv -f -c "$CONF_FILE" --log-stderr &
ocserv_pid=$!

# Wait for ocserv to exit (container exits with same code; cleanup runs in
# trap). A handled signal interrupts wait while ocserv may still be running.
while :; do
  code=0
  wait "$ocserv_pid" || code=$?
  kill -0 "$ocserv_pid" 2>/dev/null || break
done
# If ocserv ended while wait was interrupted, its status is still to collect.
if [ "$code" -gt 128 ]; then
  status=0
  wait "$ocserv_pid" 2>/dev/null || status=$?
  [ "$status" -eq 127 ] || code=$status
fi
exit "$code"
