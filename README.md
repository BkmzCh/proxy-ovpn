# proxy-ovpn — Zero-Trust NAT-Traversal & Reverse-Proxy Gateway

Self-hosted gateway combining **OpenVPN (`tls-crypt`, Easy-RSA PKI, CCD static IPs)**, **Traefik v3 (automatic Let's Encrypt TLS-ALPN-01)**, **CrowdSec LAPI + Traefik Bouncer Plugin (`v1.3.3`, stream mode)**, and **persistent per-client `nftables` DNAT/SNAT** — managed through a single Bash CLI (`admin-ovpn.sh`).

Built to expose private on-premises services and **legacy hardware** stuck behind **CGNAT, gray mobile/residential IPs, or strict NAT** — with no router access or inbound port forwarding required at the remote site.

> **Bundled Client Submodule (`clients/printtunnel`):** Includes [**PrintTunnel**](https://github.com/BkmzCh/printtunnel) as a Git submodule at `clients/printtunnel/`. Running `proxy-ovpn` on a public VPS and `clients/printtunnel` on an inexpensive **bare Linux host / SBC (e.g., Orange Pi Zero)** turns older-revision USB, JetDirect (`:9100`), and Zebra ZPL printers into centralized HTTPS/IPP network printers accessible from anywhere.

---

## End-to-End Architecture (with `clients/printtunnel` & Orange Pi Zero)

```mermaid
flowchart LR
    Users["ERP / Office Workstations / Windows IPP"] -->|"HTTPS + BasicAuth (443/tcp)"| Traefik["Traefik v3 + CrowdSec Bouncer v1.3.3"]
    CS["CrowdSec LAPI (local container or external cluster)"] <-->|"stream decisions + access.log"| Traefik

    subgraph VPS["Public Cloud VPS (proxy-ovpn)"]
        Traefik -->|"ovpn_net bridge"| OVPN["openvpn_server (tls-crypt, CCD static IPs)"]
        NFT["openvpn_rules_restorer (nftables DNAT/SNAT + MSS clamp)"] -. "L4 TCP/UDP tunnels" .- OVPN
    end

    OVPN -->|"Encrypted UDP tunnel (no public IP needed)"| SBC["Bare Linux SBC / Orange Pi Zero (clients/printtunnel)"]

    subgraph Site["Remote Warehouse / Office (CGNAT / Mobile ISP)"]
        SBC -->|"USB passthrough"| USB["Legacy USB Printers"]
        SBC -->|"TCP 9100 (ZPL / Raw / SNMP)"| ZPL["Older-Revision Zebra / JetDirect Printers"]
        SBC -->|"mDNS / IPP"| IPP["LAN Printers"]
    end
```

---

## Key Features

- **Out-of-the-Box CrowdSec Protection:** Traefik ships with the `crowdsec-bouncer-traefik-plugin` (`v1.3.3`, stream mode) active on every route (`admin-ovpn.sh` attaches `crowdsec@docker` automatically) plus rate limiting on the dashboard.
  - **`CROWDSEC_LAPI_MODE=local` (default):** `init_server.sh` spins up the bundled `crowdsec` container (`local-crowdsec` profile), waits for LAPI readiness, registers `traefik-bouncer`, and writes `CROWDSEC_LAPI_KEY` into `.env`.
  - **`CROWDSEC_LAPI_MODE=external`:** connects the Traefik bouncer directly to an existing central CrowdSec LAPI cluster without running a duplicate container.
- **Windows IPP Compatibility:** includes `crowdsec-ipp-whitelist.yaml` to prevent CrowdSec from falsely banning trusted printing sites during expected Windows IPP HTTP `401` BasicAuth challenge-response cycles on `POST /printers/*`.
- **L7 HTTPS Reverse Proxy (`-ports`):** publishes any VPN client HTTP/HTTPS port as `https://<alias>.<DOMAIN>` with automatic Let's Encrypt TLS-ALPN-01 certificates and optional auto-generated Traefik BasicAuth (`removeHeader: true`, credentials stored in `.secrets/<client>.meta` with mode `0600`).
- **L4 Direct Tunnels (`-tunnel`):** forwards arbitrary TCP/UDP ports straight through persistent per-client `nftables` chains (`VPN-DOCKER-<PORT>-*` + `DOCKER-USER` + SNAT back to the Docker gateway) with TCP MSS clamping (`1200`).
- **Survives Reboots:** the lightweight Alpine `openvpn_rules_restorer` container automatically reapplies `nftables` rules and VPN routes from `./rules/rules-*.nft` on startup.
- **Bundled `PrintTunnel` Submodule:** `clients/printtunnel/` tracks [`BkmzCh/printtunnel`](https://github.com/BkmzCh/printtunnel) so both halves of the remote-printing stack are versioned together.
- **Interactive or CI/Ansible Mode:** prompts for the Easy-RSA CA password on TTY by default, or runs non-interactively when `CA_PASS=...` is provided.
- **Secrets Hygiene:** `admin-ovpn.sh migrate-secrets` moves legacy metadata out of `ovpn-conf/ccd/` into mode-`0700` `.secrets/`.

---

## Documentation (How-To Guides)

- [**`docs/HOWTO_INIT_SERVER.md`**](docs/HOWTO_INIT_SERVER.md) — First-time VPS bootstrap with `init_server.sh`: prerequisites, `.env` walkthrough, CrowdSec `local` vs `external` modes, Stages 1–7 internals, verification checklist, and clean recovery.
- [**`docs/HOWTO_ADMIN_OVPN.md`**](docs/HOWTO_ADMIN_OVPN.md) — Day-2 client lifecycle with `admin-ovpn.sh`: per-client artifacts, complete command/flag reference, practical recipes (Orange Pi Zero + `PrintTunnel`, `-https` vs HTTP, `-force`, `unfrwd`, `del`, Ansible `CA_PASS`), and troubleshooting.

---

## Quick Start (VPS Gateway)

1. Clone with submodules and configure `.env`:
   ```bash
   git clone --recurse-submodules https://github.com/BkmzCh/proxy-ovpn.git
   cd proxy-ovpn
   cp .env.example .env
   nano .env
   ```
   Ensure DNS `A` records for `<DOMAIN>`, `traefik.<DOMAIN>`, and client subdomains point to your VPS IP, and ports `80/tcp`, `443/tcp`, and `<OVPN_PORT>/<OVPN_PROTO>` are open.

2. Initialize Traefik auth, CrowdSec LAPI + bouncer key, OpenVPN PKI, CRL, `restore_rules.sh`, and start the stack:
   ```bash
   sudo ./init_server.sh
   ```
   The script prompts for your Easy-RSA CA passphrase once and prints the generated Traefik Dashboard credentials.

3. Check running containers:
   ```bash
   docker compose ps
   ```

---

## Companion Walkthrough: Centralized Legacy Printing (Orange Pi Zero + `clients/printtunnel`)

1. **On the VPS (`proxy-ovpn`):** issue a dedicated OpenVPN client and HTTPS BasicAuth route (protected by CrowdSec) in one command:
   ```bash
   ./admin-ovpn.sh make cups-wh1 -ports 633 -name cups-wh1
   ```
   This outputs `./cups-wh1.ovpn` (`0600`) and prints the URL (`https://cups-wh1.<DOMAIN>`) and generated BasicAuth password.

2. **On the remote bare Linux machine (e.g., Orange Pi Zero, Raspberry Pi, or mini-PC behind CGNAT/4G):** copy `clients/printtunnel/` (or clone with `--recurse-submodules`), drop `cups-wh1.ovpn` at `clients/printtunnel/conf/vpn/client.ovpn`, and run:
   ```bash
   cd clients/printtunnel
   cp .env.example .env
   docker compose up -d --build
   ```
   PrintTunnel brings up `tun0`, discovers attached legacy USB, mDNS/IPP, SNMP, and Zebra ZPL (`:9100`) printers in CUPS, and serves them strictly over the VPN tunnel.

3. **Connect ERP or Windows clients:** point them at `https://cups-wh1.<DOMAIN>/printers/<QUEUE>` using the BasicAuth credentials. If Windows IPP triggers HTTP `401` challenges, update `crowdsec-ipp-whitelist.yaml` with the printing site's public IP and router name (`router-cups-wh1-633@file`).

---

## `admin-ovpn.sh` CLI Reference

| Command | Description |
| :--- | :--- |
| `./admin-ovpn.sh make <name> [flags]` | Issue client certificate (`tls-crypt`), assign static CCD IP, apply L7/L4 rules |
| `./admin-ovpn.sh frwd <name> [flags]` | Add or overwrite (`-force`) Traefik L7 or `nftables` L4 rules for an existing client |
| `./admin-ovpn.sh unfrwd <name> [flags]` | Remove specific Web ports or L4 tunnels without revoking the client certificate |
| `./admin-ovpn.sh del <name>` | Revoke certificate in PKI, regenerate CRL, remove `nftables`, Traefik, CCD & `.secrets` |
| `./admin-ovpn.sh list [name]` | Show client summary table or detailed IPs, URLs, BasicAuth credentials, and tunnels |
| `./admin-ovpn.sh migrate-secrets` | Migrate `# PORT:` / `# TUNNEL:` metadata from `ovpn-conf/ccd/` into `.secrets/` |

### Common Flags

- `-ports <p>` — L7 HTTPS proxy through Traefik + CrowdSec (`port` or `ext:int`, comma-separated)
- `-tunnel <p>` — L4 direct TCP/UDP forward via `nftables` (`port` or `ext:int`, comma-separated)
- `-name <sub >` — custom subdomain prefix (lowercased) instead of `<name>-<port>`
- `-https` — use HTTPS toward the **backend** inside VPN (Proxmox, Portainer, ESXi); omit for plain HTTP backends
- `-noauth` — disable Traefik BasicAuth (use only when the backend enforces its own strong authentication)
- `-force` — overwrite an existing port/tunnel rule

### Examples

```bash
# Legacy remote printer node (PrintTunnel on Orange Pi Zero) with HTTPS BasicAuth
./admin-ovpn.sh make cups-wh1 -ports 633 -name cups-wh1

# HTTP service with native auth (e.g., IP-KVM)
./admin-ovpn.sh make kvm-gw -ports 80 -noauth -name kvm

# Proxmox VE node (HTTPS backend + SSH L4 tunnel)
./admin-ovpn.sh make pve-node -ports 8006 -https -noauth -name pve-node -tunnel 36022:22

# Non-interactive mode for Ansible / CI
CA_PASS='your-ca-password' ./admin-ovpn.sh make demo -ports 80 -name demo
```

---

## Clean Reset

To completely wipe PKI, client configs, Traefik state, CrowdSec data, secrets, and `VPN-DOCKER-*` `nftables` chains:
```bash
sudo ./clean_project.sh
```

---

## Configuration

See [`.env.example`](.env.example). Key variables:

| Variable | Example | Description |
| :--- | :--- | :--- |
| `DOMAIN` / `EMAIL` | `vpn.example.com` | Base domain for Traefik routes and ACME Let's Encrypt email |
| `OVPN_PORT` / `OVPN_PROTO` | `3195` / `udp` | OpenVPN listening port and protocol |
| `OVPN_NETWORK` / `OVPN_MASK` | `10.88.0.0/24` | OpenVPN client subnet (`topology subnet`) |
| `OVPN_IMAGE` | `kylemanna/openvpn:2.4` | Unified image tag used by Compose and `admin-ovpn.sh` |
| `DOCKER_BRIDGE_NETWORK` | `172.30.255.0/24` | Bridge subnet shared between Traefik and OpenVPN |
| `EXT_IF` | `eth0` | Public network interface used in `nftables` DNAT rules |
| `CROWDSEC_LAPI_MODE` | `local` | `local` (bundled container + auto keygen) or `external` (central LAPI) |
| `CROWDSEC_MODE` | `stream` | Traefik bouncer query mode (`stream` recommended) |

---

## Security Notes

- Keep `./.secrets/`, `./ovpn-conf/`, `./traefik-data/acme.json`, `./crowdsec/data/`, and all generated `*.ovpn` profiles strictly private (gitignored by default).
- Note that the Traefik CrowdSec plugin uses stream mode and polls LAPI every few seconds; if you move LAPI to an external host, monitor LAPI reachability or pair with a host-level `crowdsec-firewall-bouncer`.

---

## License

MIT — see [LICENSE](LICENSE).
