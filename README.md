# OpenConnect VPN Server (ocserv) — Docker (Alpine)

A production-ready Docker build for OpenConnect VPN Server (`ocserv`) with certificate and password authentication, built on Alpine with secure multi-stage build.

---

## ✅ Features
- Builds **ocserv 1.6.1** from source (meson), on a pinned Alpine base
- Self-signed certificates on first start (via `certtool`)
- Public certificates via **acme.sh** (HTTP-01 or DNS-01)
- No `--privileged` (uses only `NET_ADMIN`, and `/dev/net/tun`)
- NAT/forwarding rules in dedicated chains (`OCSERV_NAT`, `OCSERV_FWD`) with **automatic cleanup** on stop
- Supports both nft and legacy iptables backends
- `ocs` management CLI: users, client certificates with revocation (CRL), server certificate, sessions
- Runs under `tini`: `SIGHUP` reloads ocserv, `docker stop` exits cleanly, built-in health check

---

## 📁 Directory layout

```
.
├─ Dockerfile
├─ scripts/
│  ├─ start.sh         # self-signed bootstrap, iptables setup/cleanup, start ocserv
│  ├─ ocs              # management CLI (users, client certs, server cert, sessions)
│  ├─ get-cert.sh      # issue/renew Let's Encrypt certs via acme.sh (HTTP-01 / DNS-01)
│  ├─ make-client.sh   # issue a client certificate (+ .p12)
│  ├─ crl.sh           # certificate revocation list
│  ├─ checks.sh        # checks shared by start.sh and `ocs doctor`
│  └─ healthcheck.sh   # container health check
├─ templates/
│  ├─ ca.tmpl
│  ├─ client.tmpl
│  ├─ ocserv.conf.tmpl
│  └─ server.tmpl
```

---

## 🧰 Config file (`ocserv.conf`)

The container uses `/etc/ocserv/config/ocserv.conf`. Mount a host folder to keep and edit it:

```yaml
volumes:
  - ./ocserv/config:/etc/ocserv/config
```

- First start: `ocserv.conf` is generated from `templates/ocserv.conf.tmpl`.
- Next starts: if `ocserv.conf` already exists, it won’t be overwritten.
- After an edit: `docker kill -s HUP ocserv` (or `docker exec ocserv occtl reload`)
  makes the running ocserv reload it; connected users stay connected. Settings
  that ocserv marks as non-reloadable (`auth`, ports, certificate paths, ...)
  still need a restart.

The container reports its health (`docker ps`: healthy) from `occtl show status`
(always healthy with `use-occtl = false` or a command other than the default).
To turn the check off: `healthcheck: { disable: true }` in compose, or
`docker run --no-healthcheck`.

---

## 🧩 Environment (compose)

Add under `services.ocserv.environment`:

```yaml
environment:
  # Base
  - VPN_SUBNET=10.10.10.0/24
  - VPN_ROUTES=default         # all traffic, or only some networks: see "All traffic or only your networks"
  # - VPN_DNS=192.168.1.1      # DNS servers for the clients
  # - VPN_IPV6=nat             # IPv6 through the VPN: see "IPv6"
  - USE_IPTABLES_NFT=true      # set false on legacy hosts (e.g. Synology)
  - ENABLE_DTLS=true           # set false to force TCP-only (DTLS/UDP disabled)
  - AUTH_MODE=password-or-cert # see "Authentication modes" below
  - CLIENT_CERT_DAYS=3650      # validity of new client certificates
  # Self-signed bootstrap
  - SRV_CN=vpn.example.com   # server CN
  - SRV_CA=VPN CA            # self-signed CA name
  # ACME (used by scripts/get-cert.sh)
  - ACME_ACCOUNT_EMAIL=admin@example.com
  - ACME_SERVER=letsencrypt
```

Recommended volumes:
```yaml
volumes:
  - ./ocserv/cert/:/etc/ocserv/cert
  - ./ocserv/auth:/etc/ocserv/auth
  - ./ocserv/acme:/etc/acme
  - ./ocserv/config:/etc/ocserv/config   # generated ocserv.conf lives here
```

On first start the container will generate `./ocserv/config/ocserv.conf` from the template.
If the file already exists, it will be used as-is.

`VPN_SUBNET` is written into `ocserv.conf` on the first start and used for the
NAT rules on every start. To change the subnet later, change `VPN_SUBNET` and
the `ipv4-network` / `ipv4-netmask` lines of `ocserv.conf` together. If
`VPN_SUBNET` is not set, NAT follows `ocserv.conf`; with several client
networks there (virtual hosts), set `VPN_SUBNET` to a network that covers all
of them.

Ports (example when host 443 is busy):
```yaml
ports:
  - "43443:443/tcp"
  # Optional but recommended for better performance (DTLS over UDP):
  - "43443:443/udp"
```

Capabilities & device:
```yaml
devices:
  - /dev/net/tun
cap_add:
  - NET_ADMIN
```

## 🧩 Docker Compose
```yaml
services:
  ocserv:
    image: docker.io/petecovod/ocserv:1
    container_name: ocserv
    ports:
      - "43443:443/tcp"
      - "43443:443/udp"   # optional (DTLS)
    cap_add:
      - NET_ADMIN
    devices:
      - /dev/net/tun
    volumes:
      - ./ocserv/cert/:/etc/ocserv/cert
      - ./ocserv/auth:/etc/ocserv/auth
      - ./ocserv/acme:/etc/acme
      - ./ocserv/config:/etc/ocserv/config
    environment:
      - TZ=Europe/Moscow
      - SRV_CN=vpn.example.com # Change me
      - SRV_CA=VPN
      - VPN_SUBNET=10.10.10.0/24
      - ENABLE_DTLS=true
      # ACME (for get-cert.sh)
      - ACME_ACCOUNT_EMAIL=admin@example.com # Change me
      - ACME_SERVER=letsencrypt #zerossl/buypass
    restart: unless-stopped
    network_mode: "bridge"
```

---

## 🧭 All traffic or only your networks

| `VPN_ROUTES` | What goes through the VPN |
|---|---|
| `default` (default) | all traffic of the client |
| `192.168.1.0/24, 10.0.0.0/8` | only these networks (split tunnel); the rest goes directly |

`VPN_DNS` sets the DNS servers for the clients, for example your router, so
that local names work: `VPN_DNS=192.168.1.1`. All DNS queries then go to them
through the VPN. Without `VPN_DNS`, clients use `8.8.8.8` and `1.1.1.1` when
all traffic goes through the VPN, and keep their own DNS in a split tunnel.

Both accept IPv4 only, separated by commas or spaces, and are written into
`ocserv.conf` on the first start. If an existing file has other `route` or
`dns` lines, the log shows what to replace them with; edit the file and restart
the container.

`VPN_ROUTES` tells clients what to send; it is not a firewall. To block access
to other networks, see `restrict-user-to-routes` in `ocserv.conf`.

---

## 🌐 IPv6

By default only IPv4 works through the VPN. When all traffic goes through it,
clients also send their IPv6 into the tunnel, but with the private
`ipv6-network` of the generated `ocserv.conf` it gets no further, so it does
not bypass the VPN. Do not remove `ipv6-network` from `ocserv.conf`: without it
the IPv6 traffic of some clients goes around the VPN.

`VPN_IPV6=nat` gives clients IPv6 through the server. The container needs IPv6
itself:

```yaml
services:
  ocserv:
    environment:
      - VPN_IPV6=nat
    sysctls:
      - net.ipv6.conf.all.forwarding=1
    networks: [vpn]          # instead of network_mode
networks:
  vpn:
    enable_ipv6: true
```

With host networking, set the sysctl on the host instead; if the host gets its
IPv6 route from router advertisements, it also needs `accept_ra = 2` on that
interface. If something is missing, IPv4 keeps working, and the log and
`ocs doctor` say what to change.

---

## ⚡ DTLS (UDP) and `ENABLE_DTLS`

OpenConnect uses TCP (CSTP) for control and can use DTLS over UDP for data when available.
UDP is **optional**: if it’s blocked on a network, clients will fall back to TCP automatically.
Note: TCP BBR affects only TCP traffic; DTLS uses UDP and is not governed by TCP congestion control.

Toggle DTLS/UDP with:

- `ENABLE_DTLS=true` (default): DTLS enabled, `udp-port` is set to `443` by default.
- `ENABLE_DTLS=false`: DTLS disabled, `udp-port` is set to `0` (TCP-only).

If you set `ENABLE_DTLS=false`, you can also omit the UDP port mapping (`443/udp`).

`ENABLE_DTLS` is applied when `ocserv.conf` is generated (first start). For an
existing file, change its `udp-port` line and restart the container.

---

## 🎭 Hiding the server from scanners (camouflage)

By default anyone who opens the address in a browser, or scans it, can tell
that it is a VPN server. With `camouflage` ocserv answers as a VPN server only
to clients whose address contains a secret; everyone else gets an HTTP error.

1. Make a secret of letters and digits, for example with `openssl rand -hex 12`.
2. Find these lines in `ocserv.conf`, remove the `#` and set the secret:

   ```
   camouflage = true
   camouflage_secret = "your-secret"
   ```

3. Reload: `docker exec ocserv occtl reload`.
4. In the client, change the address to
   **`https://vpn.example.com:43443/?your-secret`**.

Without the secret the server answers `404 Not Found`. If `camouflage_realm` is
set too, it answers `401` like a password-protected website.

- From then on **every** client needs the new address. Not every client can keep
  the part after `?`: try yours before you give the address to others.
- Cisco clients on a computer also contact the server without the secret, to
  detect a captive portal. ocserv's documentation says to turn that detection
  off in the client, otherwise it does not connect.
- This is not a second password: all users share the secret, and it is part of
  an address. Keep strong passwords or client certificates.
- The certificate still shows its host names to anyone who connects.

---

## 🚀 First run: from zero to a connected phone

1. Take the compose file above, set `SRV_CN` to the DNS name (or IP address)
   that clients will connect to, and start it:

   ```bash
   docker compose up -d ocserv
   ```

   The first start writes `ocserv.conf` from the template, creates a
   self-signed CA and server certificate, sets up NAT and starts ocserv.

2. Forward the published port (`43443` in the example, TCP and UDP) to this
   host in your router or cloud firewall.

3. Create a user:

   ```bash
   docker exec -it ocserv ocs user add alice
   ```

4. Check the server side:

   ```bash
   docker exec ocserv ocs doctor
   ```

5. On the phone or computer install **Cisco Secure Client** or **OpenConnect**
   and add a connection with the address **`vpn.example.com:43443`**: the name
   from `SRV_CN` and the published port (the port can be left out only if it is
   443). Then log in as `alice`.

The client warns about an untrusted server until it can verify the
certificate. Get a public one ([Let’s Encrypt](#-lets-encrypt-via-acmesh)), or
install the CA of this server, `./ocserv/cert/ca.pem`, on the device. Do not
copy `ca-key.pem` from the same folder: it is the secret key of that CA.

## 🩺 Connected, but it does not work

Start with `docker exec ocserv ocs doctor`: it checks the tunnel device, IPv4
forwarding, NAT and the server certificate, and says what to change. Problems
with the tunnel device, forwarding and `VPN_SUBNET` are also reported in
`docker logs ocserv` at every start.

The output of `ocs doctor` includes every host name in your server
certificates. Remove the names you do not want to publish before you paste it
into an issue or a chat.

| What you see | What to check |
|---|---|
| The container stops with `cannot create VPN tunnels` | `devices: [/dev/net/tun]` and `cap_add: [NET_ADMIN]` in compose; if the host has no `/dev/net/tun`, run `modprobe tun` there |
| Connected, but no internet | `ocs doctor`. A common cause: `VPN_SUBNET` was changed after the first start, while `ocserv.conf` still has the old `ipv4-network` |
| Connected, internet works, but the home or office network does not | The network the client is in uses the same addresses (often `192.168.0.0/24` or `192.168.1.0/24`) as the one behind the VPN, or as `VPN_SUBNET`: change one of them |
| `Cookie is not acceptable` (HTTP 401) | The session has ended: log in again. If it happens right after every login, see `docker logs ocserv` |
| Disconnected after 20–30 minutes without traffic | `ocserv.conf` written by an image before 1.3 limits idle time: remove the `idle-timeout` and `mobile-idle-timeout` lines |
| IPv6 sites do not open | IPv6 is off by default, see [IPv6](#-ipv6) |
| Slow, or stalls on some networks | UDP may be filtered: compare with `udp-port = 0` in `ocserv.conf` (TCP only) |
| The client gets `404` or `401` before it asks for a password | [Camouflage](#-hiding-the-server-from-scanners-camouflage) is on, and the address in the client has no secret or a wrong one |
| Untrusted server warning | The address in the client must be a name in the certificate (`ocs doctor` prints them), and the certificate must be public or its CA installed on the device |
| Cannot connect at all | The published port, the firewall of the host, port forwarding in the router, the DNS record |

After editing `ocserv.conf`, restart the container.

---

## 🛠️ `ocs` — management CLI

The image ships `ocs`, a small CLI that wraps the common operations with
validation, clear errors and `--help`, so you don't have to remember long
`ocpasswd` / `occtl` invocations.

```bash
docker exec -it ocserv ocs help
```

Handy host alias:

```bash
alias ocs='docker exec -it ocserv ocs'
# then simply:  ocs user add alice
```

Commands:

```
ocs user list                 # list password-auth users
ocs user add <name>           # create a user (prompts for password)
ocs user passwd <name>        # change a user's password
ocs user del <name>           # delete a user
ocs client list               # client certs: expiry, serial, status
ocs client issue <name> --p12 # issue a client cert (+ .p12 for device import)
ocs client renew <name>       # new client cert; the old one is revoked
ocs client revoke <name>      # revoke a client cert, close its sessions
ocs cert issue <http|dns>     # issue/renew the server cert (acme.sh)
ocs cert info                 # server cert subject/issuer/expiry + status
ocs session list              # active VPN sessions
ocs session kill <name>       # disconnect a user
ocs status                    # server status (uptime, sessions, bans)
ocs doctor                    # what keeps clients from getting traffic
```

> The underlying scripts (`get-cert.sh`, `make-client.sh`) and raw tools
> (`ocpasswd`, `occtl`) still work directly for backward compatibility; `ocs`
> is just the friendlier front door.

## 🔑 Authentication modes

`AUTH_MODE` sets how users log in:

| `AUTH_MODE` | A user needs |
|---|---|
| `password` | a password |
| `cert` | a client certificate |
| `password-or-cert` (default) | a password **or** a client certificate (either one is enough; this is not two-factor) |
| `password-and-cert` | a client certificate **and** the password of the user named in its CN |

The mode is written into `ocserv.conf` on the first start, and the log shows it
on every start (`Authentication: ...`). `ocserv.conf` is never rewritten: if
`AUTH_MODE` is set and the existing file uses another mode, the container
stops with an error that shows the lines to change. To switch the mode later,
edit the `auth` / `enable-auth` lines in `ocserv.conf` (or set `AUTH_MODE` to
see what they should be) and restart the container; a reload does not change
authentication methods.

## 🔐 Users

### Password auth

```bash
docker exec -it ocserv ocs user add vpnuser     # add (prompts for password)
docker exec -it ocserv ocs user del vpnuser     # remove
docker exec -it ocserv ocs user list            # list
```

Raw equivalent: `ocpasswd -c /etc/ocserv/auth/passwd [-d] vpnuser`.

### Certificate auth

```bash
docker exec -it ocserv ocs client issue alice --p12
```
Files are stored under `/etc/ocserv/auth/clients/`:
- `alice-key.pem`, `alice-cert.pem`
- optional `alice.p12` (with `--p12`): asks for a password that protects the
  bundle; without a terminal, reads it from standard input (twice, one per line).
  The bundle is encrypted with AES-256. For a client that cannot import it
  (older Windows and macOS), add `--legacy` for a 3DES bundle.

A certificate is valid for `CLIENT_CERT_DAYS` days (default 3650), or for
`--days N` given to `issue` / `renew`, but never past the expiry of the CA.

```bash
docker exec ocserv ocs client list                 # expiry, serial, status
docker exec -it ocserv ocs client renew alice --p12 # new certificate; the old one is revoked
docker exec ocserv ocs client revoke alice         # lost device: revoke it
```

`revoke` adds the certificate to the revocation list
(`/etc/ocserv/cert/crl.pem`), closes the user's sessions and deletes the key.
`renew` revokes the previous certificate but keeps active sessions connected.
The list is enforced by the `crl = /etc/ocserv/cert/crl.pem` line of
`ocserv.conf`; the log shows on every start whether revocation is on.

Certificates issued by earlier image versions all have serial number 01, so
one of them cannot be revoked alone. Renew each of them, then block all of
them at once with `ocs client revoke-legacy`.

### Keeping the CA key offline

Whoever has the CA key (`/etc/ocserv/cert/ca-key.pem`) can issue client
certificates that the server accepts. ocserv itself never needs it: it only
uses `ca.pem`, `crl.pem` (the list is signed for 10 years) and the server
certificate with its key. The CA key is needed by `ocs client issue`, `renew`,
`revoke`, `revoke-legacy` and `crl-update`, so you can keep it off the server
and copy it in only for those:

```bash
# copy the key out, then move ./ca-key.pem off the server (password manager,
# encrypted backup); delete it from the container only once the copy is safe
docker cp ocserv:/etc/ocserv/cert/ca-key.pem ./ca-key.pem
docker exec ocserv rm /etc/ocserv/cert/ca-key.pem

# later, to issue, renew or revoke:
docker cp ./ca-key.pem ocserv:/etc/ocserv/cert/ca-key.pem &&
  docker exec -it ocserv ocs client issue alice --p12
docker exec ocserv rm /etc/ocserv/cert/ca-key.pem
```

Without the key these commands stop with `Missing CA`, and the certificates,
keys and `crl.pem` stay as they were. Keep `crl.pem` and `ca.pem` in the volume:
if `crl.pem` is lost, the container cannot rebuild it and does not start until
the key is back. Do not delete `ca.pem` either: without it a new CA is
generated on the next start, and no existing client certificate is accepted.

---

## 🔒 Let’s Encrypt via acme.sh

### HTTP-01 (standalone)

Requirements:
- Public **port 80** must reach this container (map `80:80` or forward via reverse proxy).
- DNS A/AAAA records point to your public IP.

Issue (`ocs cert issue http` is equivalent):
```bash
docker exec -it ocserv ocs cert issue http
```

### DNS-01 (no port 80)

Full provider list & required variables:  
https://github.com/acmesh-official/acme.sh/wiki/dnsapi

1) Put provider secrets in `/etc/acme/provider.env` (mounted from `./ocserv/acme`). Example (Cloudflare):
```
ACME_DNS=dns_cf
CF_Token=YOUR_CF_API_TOKEN
CF_Account_ID=YOUR_CF_ACCOUNT_ID
```
2) Issue (`ocs cert issue dns` is equivalent):
```bash
docker exec -it ocserv ocs cert issue dns
```

The DNS plugin is downloaded on first use from the same acme.sh release as the one
in the image (`ACME_VERSION`), not from `master`. To pin the exact file, put its
sha256 into `ACME_DNS_SHA256` (in `provider.env` or the compose `environment`):
a mismatch stops the script. The hash is checked on every run, also for a plugin
that is already there, for example one mounted read-only as
`/usr/local/share/dnsapi/<name>.sh`.

Provider secrets are saved by acme.sh into `/etc/acme/account.conf` (the
`./ocserv/acme` volume), so they persist and are reused automatically on renewal.
Files in `/etc/acme` are run as shell code, so the script refuses to work if any
of them is writable by group or others.

A new certificate is checked (valid, matches its key) and then loaded by the
running ocserv in place (`occtl reload`): connected users stay connected, and
no container restart is needed.

### Auto-renewal

`get-cert.sh` is safe to run on a schedule: `acme.sh` skips when the cert is not
yet due (no new order, no DNS challenge) and renews it at the time the CA
suggests (ACME renewal info), or about 30 days after it was issued if the CA
does not suggest one. A skipped renewal exits with code 0. A changed challenge
(`http` instead of `dns`, or another DNS plugin) is used from the next renewal
on. New keys are ECDSA P-384; a certificate with an older P-256 key moves to
P-384 at its next renewal. Schedule
it (e.g. every two weeks) with any host scheduler (cron, systemd timer, Synology
Task Scheduler), **without the `-it` flags**:

```bash
docker exec ocserv /scripts/get-cert.sh dns   # or: http
```

Example crontab entry (every two weeks):

```cron
0 4 1,15 * * docker exec ocserv /scripts/get-cert.sh dns
```

---

Apache License 2.0
