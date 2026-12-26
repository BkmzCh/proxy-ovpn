# How-To: First-Time Server Bootstrap (`init_server.sh`)

Step-by-step operational guide for initializing the `proxy-ovpn` VPS gateway using `init_server.sh`.

> **Warning:** `init_server.sh` performs a **fresh bootstrap**. If `./ovpn-conf/pki` already exists, it asks for explicit `YES` confirmation before deleting existing client certificates, `rules/*.nft`, and `restore_rules.sh`. For day-2 client management on an already running gateway, use [`HOWTO_ADMIN_OVPN.md`](HOWTO_ADMIN_OVPN.md).

---

## 1. Prerequisites

On a clean Ubuntu / Debian VPS:

- **Docker Engine** and **Docker Compose v2** (`docker compose version`)
- **`openssl`** (used to generate the Traefik Dashboard password and APR1 hash)
- **`nftables`** (`init_server.sh` installs it via `apt-get` if missing)
- **DNS `A` records** pointing to your VPS public IP:
  - `vpn.example.com` (base `DOMAIN` / OpenVPN endpoint `OVPN_SERVER`)
  - `traefik.vpn.example.com` (Traefik Dashboard)
  - Wildcard `*.vpn.example.com` (or individual `A` records for each client subdomain)
- **Open firewall ports on the VPS / cloud security group:**
  - `80/tcp` (HTTP -> HTTPS redirect)
  - `443/tcp` (HTTPS + Let's Encrypt **TLS-ALPN-01** validation)
  - `<OVPN_PORT>/<OVPN_PROTO>` (default example: `3195/udp`)

Check your public network interface name (needed for `EXT_IF`):

```bash
ip route get 1.1.1.1 | awk '{for (i=1;i<=NF;i++) if ($i=="dev") print $(i+1); exit}'
```

---

## 2. Clone & Prepare `.env`

```bash
git clone --recurse-submodules https://github.com/BkmzCh/proxy-ovpn.git
cd proxy-ovpn
cp .env.example .env
nano .env
```

### Parameter Groups in `.env`

| Group | Variables | Notes |
| :--- | :--- | :--- |
| **General** | `DOMAIN`, `EMAIL` | Base domain for Traefik routes (`*.<DOMAIN>`) and Let's Encrypt ACME registration email. |
| **Traefik Dashboard** | `TRAEFIK_AUTH_USER` | Username for `https://traefik.<DOMAIN>`. `init_server.sh` auto-generates a random 16-char password and writes `TRAEFIK_RAW_PASSWORD` to `.env`. |
| **OpenVPN** | `OVPN_SERVER`, `OVPN_PORT`, `OVPN_PROTO`, `OVPN_NETWORK`, `OVPN_MASK`, `OVPN_CIPHER`, `OVPN_AUTH`, `OVPN_IMAGE` | Use an unused RFC 1918 subnet such as `10.88.0.0/24` (`255.255.255.0`). `OVPN_IMAGE` defaults to `kylemanna/openvpn:2.4` and is shared with `admin-ovpn.sh`. |
| **Docker Bridge** | `DOCKER_BRIDGE_NETWORK`, `DOCKER_BRIDGE_IP`, `DOCKER_GATEWAY_IP`, `DOCKER_NETWORK_NAME`, `EXT_IF` | Dedicated bridge connecting `traefik` and `openvpn_server` (e.g., `172.30.255.0/24`, OpenVPN at `.254`, host gateway at `.1`). `EXT_IF` must match the VPS public NIC from step 1. |
| **CrowdSec** | `CROWDSEC_LAPI_MODE`, `COMPOSE_PROFILES`, `CROWDSEC_MODE`, `CROWDSEC_LAPI_SCHEME`, `CROWDSEC_LAPI_HOST`, `CROWDSEC_LAPI_TLS_INSECURE`, `CROWDSEC_LAPI_KEY` | Choose **`local`** (default standalone container + auto keygen) or **`external`** (reuse an existing CrowdSec LAPI cluster). |

#### CrowdSec Mode A — `local` (default, recommended for standalone VPS)
Keep the defaults from `.env.example`:
```env
CROWDSEC_LAPI_MODE=local
COMPOSE_PROFILES=local-crowdsec
CROWDSEC_MODE=stream
CROWDSEC_LAPI_SCHEME=http
CROWDSEC_LAPI_HOST=crowdsec:8080
CROWDSEC_LAPI_TLS_INSECURE=false
CROWDSEC_LAPI_KEY=
```
`init_server.sh` starts `crowdsec`, waits for LAPI readiness, registers `traefik-bouncer`, and writes the generated API key back into `.env`.

#### CrowdSec Mode B — `external` (centralized LAPI cluster)
Set your existing LAPI endpoint and pre-created bouncer key before running `init_server.sh`:
```env
CROWDSEC_LAPI_MODE=external
COMPOSE_PROFILES=
CROWDSEC_MODE=stream
CROWDSEC_LAPI_SCHEME=https
CROWDSEC_LAPI_HOST=lapi.example.com:8080
CROWDSEC_LAPI_TLS_INSECURE=true
CROWDSEC_LAPI_KEY=your_bouncer_api_key_here
```

---

## 3. Run `sudo ./init_server.sh` (Stages 1–7)

> Run interactively in a real TTY because Easy-RSA prompts for your CA passphrase in Stage 5.

```bash
sudo ./init_server.sh
```

What each stage does internally:

1. **Stage 1 — Traefik Dashboard Auth & Directories**
   - Creates `./traefik-data/{dynamic,logs}`, `./ovpn-conf/ccd`, `./rules`, and `./.secrets` (`chmod 700`).
   - Initializes `./traefik-data/acme.json` with `{}` if empty (`chmod 600`).
   - Generates a random 16-character password (`openssl rand`), hashes it with `openssl passwd -apr1`, writes `./traefik-data/dynamic/admin-auth.yml`, updates `TRAEFIK_RAW_PASSWORD` in `.env`, and prints:
     ```text
     Dashboard: https://traefik.<DOMAIN>  |  <TRAEFIK_AUTH_USER>:<RAW_PASS>
     ```
2. **Stage 2 — CrowdSec LAPI Bootstrap**
   - In **`external`** mode: verifies `CROWDSEC_LAPI_HOST` and `CROWDSEC_LAPI_KEY` are non-empty and clears `COMPOSE_PROFILES`.
   - In **`local`** mode: creates `./crowdsec/{config,data}`, writes the local `COMPOSE_PROFILES=local-crowdsec` block to `.env`, runs `docker compose --profile local-crowdsec up -d crowdsec`, polls `cscli bouncers list` until ready, deletes any stale `traefik-bouncer`, creates a fresh `traefik-bouncer` key via `cscli bouncers add traefik-bouncer -o raw`, and saves `CROWDSEC_LAPI_KEY` to `.env`.
3. **Stage 3 — `nftables` Verification & Stale Chain Cleanup**
   - Installs `nftables` via `apt-get` if missing.
   - Flushes and deletes any leftover `VPN-DOCKER-<PORT>-*` chains in `ip filter` and `ip nat`.
4. **Stage 4 — OpenVPN Configuration (`ovpn_genconfig`)**
   - Cleans old files in `./ovpn-conf` and `./rules` (preserving `.gitkeep`), removes old `restore_rules.sh`, and generates a new config with:
     - `topology subnet`, `float`, `mssfix 1320`, `tun-mtu 1500`, `comp-lzo no`
     - `client-config-dir /etc/openvpn/ccd`, `crl-verify /etc/openvpn/crl.pem`
     - Push route to `${DOCKER_GATEWAY_IP}/32` and DNS `1.1.1.1` / `8.8.8.8`
   - Patches `ovpn-conf/openvpn.conf` to replace legacy `tls-auth` with **`tls-crypt /etc/openvpn/pki/ta.key`** and removes `key-direction 0`.
5. **Stage 5 — PKI & Initial CRL (Interactive)**
   - Runs `ovpn_initpki`: enter a **strong CA passphrase** (save it in your password manager — needed whenever you issue or revoke clients), accept or customize the Common Name, and re-enter the passphrase to sign the server certificate.
   - Runs `easyrsa gen-crl` and copies the initial CRL to `/etc/openvpn/crl.pem` (`chmod 644`).
6. **Stage 6 — Generate `restore_rules.sh`**
   - Writes an executable host-side script invoked by the `openvpn_rules_restorer` container on every boot/restart:
     - Waits up to 60s for Docker bridge `${DOCKER_NETWORK_NAME}-${OVPN_PORT}`.
     - Creates `VPN-DOCKER-<PORT>-{FORWARD,PREROUTING,POSTROUTING}` chains.
     - Replaces the `inet filter input` allow rule for `<OVPN_PORT>/<OVPN_PROTO>` (`comment "vpn-server-port"`).
     - Adds TCP MSS clamping (`maxseg size set 1200`).
     - Replaces the kernel route `${OVPN_NETWORK} via ${DOCKER_BRIDGE_IP}`.
     - Replays every `./rules/rules-*.nft` client file.
7. **Stage 7 — Stack Startup**
   - Runs `docker compose up -d --build --force-recreate --remove-orphans`, waits 3 seconds, and prints `docker compose ps` plus the last 30 lines of `traefik` logs.

---

## 4. Post-Bootstrap Verification Checklist

Run these checks right after `init_server.sh` completes:

```bash
# 1. All core containers must be Up (plus crowdsec in local mode)
docker compose ps

# 2. CrowdSec bouncer registered & pulling decisions (local mode)
docker exec crowdsec cscli bouncers list
docker exec crowdsec cscli metrics | head -n 30

# 3. OpenVPN rules restorer completed cleanly
docker logs openvpn_rules_restorer

# 4. nftables chains & kernel route to VPN subnet exist
sudo nft list chain ip filter "VPN-DOCKER-$(grep ^OVPN_PORT= .env | cut -d= -f2)-FORWARD"
ip route show "$(grep ^OVPN_NETWORK= .env | cut -d= -f2)"

# 5. Traefik Dashboard ACME TLS certificate issued without errors
docker compose logs --tail 50 traefik
```

Open `https://traefik.<DOMAIN>` in a browser and sign in with `TRAEFIK_AUTH_USER` and `TRAEFIK_RAW_PASSWORD` from `.env`.

---

## 5. Troubleshooting & Recovery

### `acme.json` was created as a directory
If you ran `docker compose up` *before* running `init_server.sh`, Docker mounts a non-existent `./traefik-data/acme.json` as an empty directory, causing Traefik ACME failures. Fix:
```bash
docker compose down
sudo rm -rf ./traefik-data/acme.json
echo "{}" > ./traefik-data/acme.json && chmod 600 ./traefik-data/acme.json
sudo ./init_server.sh
```

### Wrong `EXT_IF` (L4 `-tunnel` rules never match)
If you set `EXT_IF=eth0` on a VPS whose NIC is `ens3` or `enp1s0`, update `EXT_IF` in `.env`, re-run `admin-ovpn.sh frwd <client> -tunnel ... -force` for affected clients, and inspect `docker logs openvpn_rules_restorer`.

### CrowdSec plugin fails to start Traefik
Check `.env` values (`CROWDSEC_LAPI_KEY` must not be empty) and verify Traefik can reach LAPI:
```bash
docker exec crowdsec cscli bouncers list
docker compose logs --tail 50 traefik | grep -i crowdsec
```

### Switching CrowdSec mode (`local` <-> `external`)
Update the `CROWDSEC_*` and `COMPOSE_PROFILES` keys in `.env`, then recreate Traefik (without resetting OpenVPN PKI):
```bash
# For external mode: stop local crowdsec first
docker compose --profile local-crowdsec stop crowdsec || true
docker compose up -d --force-recreate traefik
```

### Full Clean Reset
To wipe PKI, clients, Traefik state, CrowdSec data, `.secrets/`, `restore_rules.sh`, and all `VPN-DOCKER-*` `nftables` chains:
```bash
sudo ./clean_project.sh
```
After confirming `YES`, you can re-run `sudo ./init_server.sh` from scratch.
