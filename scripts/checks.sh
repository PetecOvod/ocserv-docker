#!/bin/sh
# Checks shared by start.sh and 'ocs doctor' (sourced, not run): what the
# container needs so that a connected client really gets traffic through.

# Written by start.sh, read by 'ocs doctor': the network settings in use.
# shellcheck disable=SC2034
NET_STATE="/run/ocserv-network"

# Why ocserv cannot create tunnels here; prints nothing when it can.
# Without this, ocserv starts, accepts the login and then drops the client
# with "401 Cookie is not acceptable".
tun_problem() {
  caps="$(sed -n 's/^CapEff:[[:space:]]*//p' /proc/self/status)"
  # CAP_NET_ADMIN is bit 12: the lowest bit of the 4th hex digit from the end.
  digit="${caps%???}"; digit="${digit#"${digit%?}"}"
  if [ -n "$digit" ] && [ $((0x$digit & 1)) -eq 0 ]; then
    echo "the container has no NET_ADMIN capability; add 'cap_add: [NET_ADMIN]' (docker run: --cap-add NET_ADMIN)"
  elif [ ! -e /dev/net/tun ]; then
    echo "/dev/net/tun is missing; add 'devices: [/dev/net/tun]' (docker run: --device /dev/net/tun). If the host has no /dev/net/tun either, load its module there: modprobe tun"
  elif ! ( : <>/dev/net/tun ) 2>/dev/null; then
    echo "/dev/net/tun cannot be opened; load the tun module on the host (modprobe tun) and pass the device with 'devices: [/dev/net/tun]' (docker run: --device /dev/net/tun)"
  fi
}

# Whether the kernel forwards IPv4 between the tunnel and the network.
ip_forward_on() { [ "$(cat /proc/sys/net/ipv4/ip_forward 2>/dev/null)" != 0 ]; }
IP_FORWARD_HINT="add 'sysctls: [net.ipv4.ip_forward=1]' (docker run: --sysctl net.ipv4.ip_forward=1), or, with host networking, set net.ipv4.ip_forward=1 on the host"

# Client address pools of an ocserv.conf, one per line: "<section> <CIDR>".
# The section is "-" for the default virtual host. Values that are not a
# plain IPv4 network are left out.
conf_pools() {
  awk '
    function val(line) { sub(/^[^=]*=[ \t]*/, "", line); sub(/[ \t\r]+$/, "", line)
                         if (line ~ /^".*"$/) line = substr(line, 2, length(line) - 2); return line }
    function num(ip,   a, i, n) {
      if (split(ip, a, ".") != 4) return -1
      for (i = 1; i <= 4; i++) { if (a[i] !~ /^[0-9]+$/ || a[i] > 255) return -1; n = n * 256 + a[i] }
      return n
    }
    function emit(   x, ip, p, size, m) {
      if (net == "") return
      if (split(net, x, "/") == 2) {
        if (x[2] !~ /^[0-9]+$/ || x[2] > 32) return
        p = x[2]
      } else {
        m = num(mask); if (m < 0) return
        size = 4294967296 - m; p = 32
        while (size > 1) { size /= 2; p-- }
        if (size != 1) return
      }
      ip = num(x[1]); if (ip < 0) return
      size = 2 ^ (32 - p); ip = int(ip / size) * size
      printf "%s %d.%d.%d.%d/%d\n", sec, int(ip / 16777216), int(ip / 65536) % 256, int(ip / 256) % 256, ip % 256, p
    }
    BEGIN { sec = "-" }
    /^[ \t]*\[/ {
      emit(); if (sec == "-") topmask = mask
      sec = $0; gsub(/[][ \t\r]/, "", sec); net = ""; mask = topmask
    }
    /^[ \t]*ipv4-network[ \t]*=/ { net = val($0) }
    /^[ \t]*ipv4-netmask[ \t]*=/ { mask = val($0) }
    END { emit() }
  ' "$1"
}

# Whether the network $1 lies inside the network $2 (both CIDR).
cidr_inside() {
  awk -v a="$1" -v b="$2" '
    function num(ip,   x) { split(ip, x, "."); return ((x[1] * 256 + x[2]) * 256 + x[3]) * 256 + x[4] }
    BEGIN {
      split(a, p, "/"); split(b, q, "/"); size = 2 ^ (32 - q[2])
      exit !(p[2] + 0 >= q[2] + 0 && int(num(p[1]) / size) == int(num(q[1]) / size))
    }'
}

# Pools of the ocserv.conf $1 that the NAT rules for the subnet $2 do not
# cover, one message per line.
uncovered_pools() {
  conf_pools "$1" | while read -r sec pool; do
    cidr_inside "$pool" "$2" && continue
    if [ "$sec" = - ]; then
      where="$1"; fix="Set VPN_SUBNET=$pool, or change ipv4-network/ipv4-netmask in ocserv.conf"
    else
      where="[$sec] in $1"; fix="Set VPN_SUBNET to a network that covers all client addresses"
    fi
    echo "clients get addresses from $pool ($where), but NAT is set up only for $2: they connect and have no internet access. $fix (ignore this if you route or NAT that network yourself)"
  done
}

# All server-cert/server-key lines of the ocserv.conf $1, in order, as
# "cert|key" (surrounding quotes removed).
cert_key_pairs() {
  awk '
    function val(line) { sub(/^[^=]*=[ \t]*/, "", line); sub(/[ \t]+$/, "", line)
                         if (line ~ /^".*"$/) line = substr(line, 2, length(line) - 2); return line }
    /^[ \t]*server-cert[ \t]*=/ { c[++nc] = val($0) }
    /^[ \t]*server-key[ \t]*=/  { k[++nk] = val($0) }
    END { for (i = 1; i <= nc; i++) print c[i] "|" k[i] }
  ' "$1"
}

# IPv4 networks of a list (separated by commas or spaces) as CIDR, one per
# line: "192.168.1.5/24", "192.168.1.0/255.255.255.0" -> 192.168.1.0/24, a
# single address -> /32. Anything else comes out as "invalid <entry>".
cidr_list() {
  printf '%s\n' "$1" | tr ', \t' '\n\n\n' | awk '
    function num(ip,   a, i, n) {
      if (split(ip, a, ".") != 4) return -1
      for (i = 1; i <= 4; i++) { if (a[i] !~ /^[0-9]+$/ || a[i] > 255) return -1; n = n * 256 + a[i] }
      return n
    }
    function norm(s,   x, n, ip, p, size) {
      n = split(s, x, "/"); ip = num(x[1])
      if (n > 2 || ip < 0) return ""
      if (n == 1) p = 32
      else if (x[2] ~ /^[0-9]+$/) { p = x[2] + 0; if (p > 32) return "" }
      else {
        size = num(x[2]); if (size < 0) return ""
        size = 4294967296 - size; p = 32
        while (size > 1) { size /= 2; p-- }
        if (size != 1) return ""
      }
      size = 2 ^ (32 - p); ip = int(ip / size) * size
      return sprintf("%d.%d.%d.%d/%d", int(ip / 16777216), int(ip / 65536) % 256, int(ip / 256) % 256, ip % 256, p)
    }
    { sub(/\r$/, "") }
    $0 == "" { next }
    { c = norm($0); if (c == "") c = "invalid " $0; if (!(c in seen)) print c; seen[c] = 1 }
  '
}

# IPv6 through the VPN (VPN_IPV6=nat). The client networks (ipv6-network) of
# all sections of the ocserv.conf $1, one per line.
conf_pools6() {
  sed -n 's/^[ \t]*ipv6-network[ \t]*=[ \t]*"\{0,1\}\([0-9A-Fa-f:]*\/[0-9]*\).*/\1/p' "$1"
}
# The interface of the IPv6 default route; prints nothing without one.
wan6_if() {
  ip -6 route list default 2>/dev/null | awk '
    { for (i = 1; i < NF; i++) if ($i == "dev" && $(i+1) != "lo") { print $(i+1); exit } }'
}
# Why NAT for IPv6 cannot work with the ocserv.conf $1; nothing when it can.
nat6_problem() {
  pools="$(conf_pools6 "$1")"
  if [ -z "$(wan6_if)" ]; then
    echo "the container has no IPv6 default route; turn on IPv6 for its Docker network ('enable_ipv6: true' in compose), or, with host networking, on the host"
  elif [ "$(cat /proc/sys/net/ipv6/conf/all/forwarding 2>/dev/null)" != 1 ]; then
    echo "IPv6 forwarding is off; add 'sysctls: [net.ipv6.conf.all.forwarding=1]' (docker run: --sysctl net.ipv6.conf.all.forwarding=1), or, with host networking, set it on the host"
  elif [ -z "$pools" ]; then
    echo "$1 has no ipv6-network, so IPv6 of the clients bypasses the VPN; add 'ipv6-network = fda9:4efe:7e3b:03ea::/48' and 'ipv6-subnet-prefix = 128'"
  elif [ "$(echo "$pools" | wc -l)" -gt 1 ]; then
    echo "$1 has several ipv6-network lines; only one is supported"
  else
    case "$pools" in
      [Ff][CcDd]??:*/[89]|[Ff][CcDd]??:*/[1-9][0-9]*) ;;
      *) echo "ipv6-network $pools in $1 is not a private network (fc00::/7); route it to this server instead of using NAT" ;;
    esac
  fi
}
