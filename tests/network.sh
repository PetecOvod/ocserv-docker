#!/usr/bin/env bash
# What keeps a connected client from getting traffic: the container refuses
# to start without a tunnel device, warns about IPv4 forwarding and about a
# VPN_SUBNET that does not match ocserv.conf, NAT follows ocserv.conf when
# VPN_SUBNET is not set, and 'ocs doctor' reports the same.
#
# Usage: tests/network.sh [image]        (default image: ocserv:ci)
# Needs on the host: docker, /dev/net/tun, openconnect, ocproxy, curl,
# openssl, base64, python3, root or sudo -n (for a real tunnel with IPv6). The containers use a bridge network and no host ports.
set -euo pipefail

IMAGE="${1:-ocserv:ci}"
NAME="ocserv-net"
VOLUME="ocserv-net-test-conf"
SOCKS_PORT=11081
WORK="$(mktemp -d)"
OC_PID=""
NET6="ocserv-net-test-v6"
as_root() { if [ "$(id -u)" -eq 0 ]; then "$@"; else sudo -n "$@"; fi; }

log()  { echo "[net] $*"; }
fail() { echo "[net] FAIL: $*" >&2; exit 1; }

stop_client() {
  [ -n "$OC_PID" ] || return 0
  kill "$OC_PID" 2>/dev/null || true
  wait "$OC_PID" 2>/dev/null || true
  OC_PID=""
}
cleanup() {
  status=$?
  stop_client
  if [ "$status" -ne 0 ]; then
    echo "----- container log -----" >&2
    docker logs "$NAME" >&2 2>&1 || true
  fi
  [ ! -f "$WORK/oc6.pid" ] || as_root kill "$(cat "$WORK/oc6.pid")" 2>/dev/null || true
  docker rm -f "$NAME" "$NAME-web6" >/dev/null 2>&1 || true
  docker network rm "$NET6" >/dev/null 2>&1 || true
  docker volume rm -f "$VOLUME" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

ENVS=(-e SRV_CN=vpn.example.test -e "SRV_CA=Net Test CA" -e ENABLE_DTLS=false
      -e "USE_IPTABLES_NFT=${USE_IPTABLES_NFT:-true}")

start() {
  docker rm -f "$NAME" >/dev/null 2>&1 || true
  docker run -d --name "$NAME" --cap-add NET_ADMIN --device /dev/net/tun \
    -v "$VOLUME:/etc/ocserv/config" "${ENVS[@]}" "$@" "$IMAGE" >/dev/null
  for _ in $(seq 60); do
    docker logs "$NAME" 2>&1 | grep "initialized OpenConnect VPN Server" >/dev/null && return 0
    docker inspect -f '{{.State.Running}}' "$NAME" | grep -q true || fail "container exited: $*"
    sleep 1
  done
  fail "ocserv did not start in 60 s: $*"
}
refuses() {  # <expected text> <docker run options...>
  want="$1"; shift
  if timeout 60 docker run --rm "${ENVS[@]}" "$@" "$IMAGE" >"$WORK/refuse.log" 2>&1; then
    fail "the container started: $*"
  fi
  grep -qF -- "$want" "$WORK/refuse.log" || { cat "$WORK/refuse.log" >&2; fail "no '$want' in the output: $*"; }
}
logged()     { docker logs "$NAME" >"$WORK/log" 2>&1; grep -qF -- "$1" "$WORK/log" || fail "no '$1' in the log"; }
not_logged() { docker logs "$NAME" >"$WORK/log" 2>&1; ! grep -F -- "$1" "$WORK/log" >&2 || fail "unexpected '$1' in the log"; }
doctor() {  # <expected exit code> <expected text>
  rc=0; docker exec "$NAME" ocs doctor >"$WORK/doctor" 2>&1 || rc=$?
  [ "$rc" = "$1" ] || { cat "$WORK/doctor" >&2; fail "ocs doctor: exit code $rc, not $1"; }
  grep -qF -- "$2" "$WORK/doctor" || { cat "$WORK/doctor" >&2; fail "ocs doctor: no '$2'"; }
}

login_args() {  # sets ip, pin and the password file for a login as "net"
  docker exec "$NAME" sh -c 'echo "net:*:$(openssl passwd -6 net-pass)" > /etc/ocserv/auth/passwd'
  ip="$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$NAME")"
  pin="$(docker exec "$NAME" cat /etc/ocserv/cert/server-cert.pem | openssl x509 -pubkey -noout \
    | openssl pkey -pubin -outform der | openssl dgst -sha256 -binary | base64)"
  echo net-pass > "$WORK/pass"
}
# Log in and reach the internet through the tunnel; extra arguments go to
# openconnect.
traffic() {
  login_args
  openconnect -v --non-inter --servercert "pin-sha256:$pin" -u net --passwd-on-stdin "$@" \
    --script-tun --script "ocproxy -D $SOCKS_PORT" "https://$ip/" <"$WORK/pass" >"$WORK/oc.log" 2>&1 &
  OC_PID=$!
  code=""
  for _ in $(seq 6); do
    for target in https://example.com/ https://www.google.com/generate_204 https://cloudflare.com/cdn-cgi/trace; do
      code="$(curl -s -m 5 -o /dev/null -w '%{http_code}' --socks5-hostname "127.0.0.1:$SOCKS_PORT" "$target" || true)"
      case "$code" in 2??) break 2 ;; esac
    done
    kill -0 "$OC_PID" 2>/dev/null || { cat "$WORK/oc.log" >&2; fail "openconnect exited"; }
    sleep 1
  done
  case "$code" in 2??) ;; *) cat "$WORK/oc.log" >&2; fail "no internet through the tunnel (last HTTP code '$code')" ;; esac
  stop_client
}

log "no tunnel device, no NET_ADMIN: the container does not start and says why"
refuses "/dev/net/tun is missing" --cap-add NET_ADMIN
refuses "no NET_ADMIN capability" --device /dev/net/tun
# (docker creates a directory for a volume whose source the host does not have)
mkdir "$WORK/tun"
refuses "/dev/net/tun cannot be opened" --cap-add NET_ADMIN -v "$WORK/tun:/dev/net/tun"

log "a clean first start: no warnings, ocs doctor is happy"
start -e VPN_SUBNET=10.77.1.0/24
not_logged "WARNING"
logged "No users yet"
doctor 0 "NAT rules for 10.77.1.0/24"

log "without VPN_SUBNET, NAT follows ocserv.conf"
start
not_logged "WARNING"
logged "VPN_SUBNET='10.77.1.0/24'"
for os in linux-64 android; do
  traffic --os="$os"
  log "defaults sent to a client ($os): no idle timeout, no search domain"
  grep -qi "X-CSTP-Idle-Timeout: none" "$WORK/oc.log" || { cat "$WORK/oc.log" >&2; fail "$os: the client gets an idle timeout"; }
  if grep -i "X-CSTP-Default-Domain" "$WORK/oc.log" >&2; then fail "$os: the client gets a search domain"; fi
done

log "VPN_SUBNET that contains the client network: no warning"
start -e VPN_SUBNET=10.77.0.0/16
not_logged "WARNING"

log "VPN_SUBNET that does not match ocserv.conf: a warning"
start -e VPN_SUBNET=10.88.0.0/24
logged "WARNING: clients get addresses from 10.77.1.0/24"
doctor 0 "Set VPN_SUBNET=10.77.1.0/24"

log "several client networks and no VPN_SUBNET: the default NAT stays, with a warning"
docker exec "$NAME" sh -c 'cp /etc/ocserv/config/ocserv.conf /etc/ocserv/config/saved &&
  printf "[vhost:b.example.test]\nipv4-network = 10.10.10.0/24\n" >> /etc/ocserv/config/ocserv.conf'
start
logged "VPN_SUBNET='10.10.10.0/24'"
logged "WARNING: clients get addresses from 10.77.1.0/24"
not_logged "from 10.10.10.0/24"
docker exec "$NAME" mv /etc/ocserv/config/saved /etc/ocserv/config/ocserv.conf

log "IPv4 forwarding off, NAT rules gone: ocs doctor finds both"
start --sysctl net.ipv4.ip_forward=0
logged "WARNING: IPv4 forwarding is off"
docker exec "$NAME" sh -c '"$(sed -n s/^IPT=//p /run/ocserv-network)" -t nat -F OCSERV_NAT'
doctor 1 "IPv4 forwarding is off"
grep -qF "NAT rules for 10.77.1.0/24 are gone" "$WORK/doctor" || fail "ocs doctor missed the NAT rules"

header() { grep -i "X-CSTP-$1:" "$WORK/oc.log" | sed 's/^[^:]*: *//' | tr -d '\r' | sort | tr '\n' ' '; }
sent() {  # <header> <expected values>
  [ "$(header "$1")" = "$2" ] || { cat "$WORK/oc.log" >&2; fail "$1: got '$(header "$1")', expected '$2'"; }
}
fresh() { docker rm -f "$NAME" >/dev/null 2>&1 || true; docker volume rm -f "$VOLUME" >/dev/null; start "$@"; }

log "invalid VPN_ROUTES or VPN_DNS stops the start"
for bad in 192.168.1.0/33 lan "default, 10.0.0.0/8" fd00::/8 10.0.0.0/255.0.255.0; do
  refuses "VPN_ROUTES='$bad' is not valid" --cap-add NET_ADMIN --device /dev/net/tun -e "VPN_ROUTES=$bad"
done
for bad in dns.google bad/32 192.168.1.1/24; do
  refuses "VPN_DNS='$bad' is not valid" --cap-add NET_ADMIN --device /dev/net/tun -e "VPN_DNS=$bad"
done

log "all traffic: the default DNS, or VPN_DNS"
fresh
traffic
sent Split-Include ""; sent DNS "1.1.1.1 8.8.8.8 "; sent Tunnel-All-DNS "true "
fresh -e VPN_DNS=9.9.9.9
traffic
sent Split-Include ""; sent DNS "9.9.9.9 "; sent Tunnel-All-DNS "true "

log "split tunnel: only the given networks, the client keeps its DNS"
fresh -e "VPN_ROUTES=192.168.1.5/24,10.20.0.0/255.255.0.0"
traffic
sent Split-Include "10.20.0.0/255.255.0.0 192.168.1.0/255.255.255.0 "; sent DNS ""; sent Tunnel-All-DNS "false "

log "existing ocserv.conf: a warning only if VPN_ROUTES or VPN_DNS differ"
start
not_logged "WARNING"
start -e "VPN_ROUTES=10.20.0.0/16 192.168.1.0/24"
not_logged "WARNING"
start -e VPN_ROUTES=default -e VPN_DNS=192.168.1.1
logged "WARNING: VPN_ROUTES=default is not used"
logged "WARNING: VPN_DNS=192.168.1.1 is not used"

log "split tunnel with VPN_DNS: a server outside the networks gets a route"
fresh -e VPN_ROUTES=1.1.1.0/24 -e "VPN_DNS=1.1.1.1 9.9.9.9"
traffic
sent Split-Include "1.1.1.0/255.255.255.0 9.9.9.9/255.255.255.255 "; sent DNS "1.1.1.1 9.9.9.9 "; sent Tunnel-All-DNS "true "
start -e VPN_ROUTES=1.1.1.0/24
not_logged "WARNING"

log "IPv6: off by default, ip6tables is not touched"
fresh
ip6t=ip6tables; [ "${USE_IPTABLES_NFT:-true}" = true ] || ip6t=ip6tables-legacy
if docker exec "$NAME" "$ip6t" -t nat -L OCSERV_NAT >/dev/null 2>&1; then fail "$ip6t rules without VPN_IPV6=nat"; fi
doctor 0 "IPv6 through the VPN is off"
refuses "VPN_IPV6='yes' is not valid" --cap-add NET_ADMIN --device /dev/net/tun -e VPN_IPV6=yes

log "VPN_IPV6=nat without what it needs: a warning, IPv4 still works"
start -e VPN_IPV6=nat
logged "WARNING: VPN_IPV6=nat does not work, clients have IPv4 only: the container has no IPv6 default route"
doctor 1 "the container has no IPv6 default route"
traffic
docker network create --ipv6 --subnet fd5e:77:77:1::/64 "$NET6" >/dev/null
start --network "$NET6" --sysctl net.ipv6.conf.all.forwarding=0 -e VPN_IPV6=nat
logged "IPv6 forwarding is off"

log "VPN_IPV6=nat: IPv6 traffic through the tunnel, from the address of the server"
start --network "$NET6" --sysctl net.ipv6.conf.all.forwarding=1 -e VPN_IPV6=nat
not_logged "WARNING"
doctor 0 "IPv6: NAT rules for fda9:4efe:7e3b:03ea::/48"
docker exec "$NAME" "$ip6t" -D FORWARD -j OCSERV_FWD
doctor 1 "IPv6 does not work through the VPN: the NAT rules are missing"
docker exec "$NAME" "$ip6t" -I FORWARD -j OCSERV_FWD
# A server that answers with the address it was reached from.
cat > "$WORK/web6" <<'EOF'
#!/bin/sh
read -r _
printf 'HTTP/1.0 200 OK\r\n\r\n%s\n' "$SOCAT_PEERADDR"
EOF
chmod 755 "$WORK" "$WORK/web6"
docker run -d --name "$NAME-web6" --network "$NET6" -v "$WORK/web6:/web6:ro" --entrypoint socat "$IMAGE" \
  TCP6-LISTEN:80,fork,reuseaddr EXEC:/web6 >/dev/null
addr6() { docker inspect -f '{{range .NetworkSettings.Networks}}{{.GlobalIPv6Address}}{{end}}' "$1"; }
web6="$(addr6 "$NAME-web6")"
cat > "$WORK/vpnc6" <<EOF
#!/bin/sh
[ "\$reason" = connect ] || exit 0
ip link set "\$TUNDEV" up
ip -6 addr add "\$INTERNAL_IP6_ADDRESS/128" dev "\$TUNDEV" nodad
ip -6 route add "$web6/128" dev "\$TUNDEV" src "\$INTERNAL_IP6_ADDRESS"
EOF
chmod 755 "$WORK/vpnc6"
login_args
as_root openconnect --non-inter --servercert "pin-sha256:$pin" -u net --passwd-on-stdin --background \
  --pid-file "$WORK/oc6.pid" --interface ocsnet6 --script "$WORK/vpnc6" "https://$ip/" <"$WORK/pass" >"$WORK/oc.log" 2>&1 \
  || { cat "$WORK/oc.log" >&2; fail "openconnect failed"; }
norm6() { python3 -c 'import ipaddress,sys; print(ipaddress.ip_address(sys.argv[1]))' "$1"; }
want="$(norm6 "$(addr6 "$NAME")")"
got=""
# (this host reaches the web server directly until the tunnel route is up)
for _ in $(seq 10); do
  got="$(curl -s -m 3 "http://[$web6]/" | tr -d '[]' || true)"
  [ -z "$got" ] || got="$(norm6 "$got")"
  [ "$got" = "$want" ] && break
  sleep 1
done
[ "$got" = "$want" ] || { cat "$WORK/oc.log" >&2; ip -6 route >&2; fail "IPv6 through the tunnel came from '$got', not from the server"; }
as_root kill "$(cat "$WORK/oc6.pid")"; rm -f "$WORK/oc6.pid"

log "VPN_IPV6=nat with a public ipv6-network: no NAT, a warning"
docker exec "$NAME" sed -i 's/^ipv6-network.*/ipv6-network = 2001:db8:5::\/64/' /etc/ocserv/config/ocserv.conf
start --network "$NET6" --sysctl net.ipv6.conf.all.forwarding=1 -e VPN_IPV6=nat
logged "is not a private network"
for net in "fd00::/8 yes" "fdab:1::/48 yes" "fc00::/6 no" "fe80::/10 no"; do
  got="$(docker exec "$NAME" sh -c ". /scripts/checks.sh; echo 'ipv6-network = ${net% *}' > /tmp/c; nat6_problem /tmp/c")"
  [ "${net#* }" = "$([ -z "$got" ] && echo yes || echo no)" ] || fail "${net% *}: got '$got'"
done

log "client networks of ocserv.conf: virtual hosts, CIDR and netmask forms"
cat > "$WORK/pools.conf" <<'EOF'
#ipv4-network = 1.1.1.0
ipv4-network = "10.1.2.3"
ipv4-netmask = 255.255.254.0
[vhost:a.example.test]
ipv4-network = 10.2.0.0/16
[vhost:b.example.test]
auth = "certificate"
[vhost:c.example.test]
ipv4-network = 192.168.200.0
[vhost:d.example.test]
ipv4-network = nonsense
EOF
got="$(docker run --rm -i --entrypoint sh "$IMAGE" -c '. /scripts/checks.sh; cat > /tmp/c; conf_pools /tmp/c' <"$WORK/pools.conf")"
want="- 10.1.2.0/23
vhost:a.example.test 10.2.0.0/16
vhost:c.example.test 192.168.200.0/23"
[ "$got" = "$want" ] || fail "client networks: got '$got'"

log "OK"
