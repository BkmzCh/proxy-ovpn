# How-To: Day-2 Client & Proxy Management (`admin-ovpn.sh`)

Operational guide for creating OpenVPN clients, publishing L7 HTTPS routes through Traefik + CrowdSec, forwarding L4 TCP/UDP ports through `nftables`, automating with Ansible/CI, and revoking access cleanly using `admin-ovpn.sh`.

> Prerequisite: the VPS gateway is already initialized with [`HOWTO_INIT_SERVER.md`](HOWTO_INIT_SERVER.md). You can invoke `admin-ovpn.sh` from any working directory — it automatically `cd`s into its own repository folder.

---

## 1. Per-Client Artifacts

Every client created with `make` gets up to 5 isolated artifacts:

| Path | Permissions | Purpose |
| :--- | :---: | :--- |
| `./<name>.ovpn` | `0600` | Self-contained OpenVPN client profile with inline `<tls-crypt>` key (delete from VPS after delivering securely to the client). |
| `./ovpn-conf/ccd/<name>` | `0644` | Static VPN IP assignment (`ifconfig-push <ip> <mask>`), auto-allocated from `.10` to `.254` in `OVPN_NETWORK`. |
| `./traefik-data/dynamic/client-<name>-<port>.yml` | `0644` | Hot-reloaded Traefik v3 router, service, `crowdsec@docker` middleware, and optional auto-generated BasicAuth (`removeHeader: true`). |
| `./rules/rules-<name>.nft` | `0644` | Persistent `nftables` rules (`PREROUTING` DNAT, `DOCKER-USER` accept, `POSTROUTING` SNAT) replayed automatically on reboot by `openvpn_rules_restorer`. |
| `./.secrets/<name>.meta` | `0600` | Client metadata record (HTTPS URLs, generated BasicAuth passwords, and L4 tunnel mappings). |

Client names must match `^[a-zA-Z0-9._-]+$`. Ports must be integers in `1–65535`.

---

## 2. Commands & Flags Reference

### Commands

| Command | Syntax | Description |
| :--- | :--- | :--- |
| `make` | `./admin-ovpn.sh make <name> [flags]` | Issue client certificate (`tls-crypt`), allocate static CCD IP, apply forwarding rules, and print client details. Safe to re-run to add rules if the client already exists. |
| `frwd` | `./admin-ovpn.sh frwd <name> [flags]` | Add or overwrite (`-force`) L7 Traefik routes and/or L4 `nftables` tunnels for an existing client. |
| `unfrwd` | `./admin-ovpn.sh unfrwd <name> [-ports ...] [-tunnel ...]` | Remove specific L7 Web ports or L4 tunnels **without** revoking the client certificate. |
| `del` | `./admin-ovpn.sh del <name>` | Revoke certificate in Easy-RSA PKI, regenerate CRL, remove all `nftables` rules, Traefik YAML, CCD, `.secrets/<name>.meta`, and `./<name>.ovpn`. |
| `list` | `./admin-ovpn.sh list [name]` | Summary table of all clients (`CLIENT`, `VPN IP`, `WEB`, `TUNNEL`), or full credentials/URLs/tunnels for one client. |
| `migrate-secrets` | `./admin-ovpn.sh migrate-secrets` | One-time migration moving legacy `# PORT:` / `# TUNNEL:` comments out of `ovpn-conf/ccd/*` into `.secrets/<name>.meta`. |

### Flags (for `make`, `frwd`, and `unfrwd`)

| Flag | Aliases | Behavior |
| :--- | :--- | :--- |
| `-ports <list>` | — | L7 HTTPS reverse-proxy via Traefik (`Let's Encrypt` + `crowdsec@docker`). Format: `port` or `ext:int`, comma-separated (e.g., `80` or `8080:80,8443:443`). |
| `-tunnel <list>` | — | L4 direct TCP+UDP port forward via `nftables`. Format: `ext:int` or `port`, comma-separated (e.g., `36022:22`). |
| `-name <sub>` | `-alias`, `-host` | Custom lowercase subdomain instead of `<name>-<port>` (e.g., `-name cups-wh1` -> `https://cups-wh1.<DOMAIN>`). Cannot be combined with comma-separated multiple `-ports`; run `frwd` once per port instead. |
| `-https` | `-ssl` | Use HTTPS toward the **backend inside VPN** (Proxmox, ESXi, Portainer). **External Traefik entry is ALWAYS HTTPS** — do *not* pass `-https` for plain HTTP backends or Traefik will return `500 Internal Server Error`. |
| `-noauth` | `-nopass` | Disable Traefik BasicAuth (use only when the backend enforces its own strong authentication). By default, a random 14-char password is generated and stored in `.secrets/<name>.meta`. |
| `-force` | `-f` | Overwrite an existing Web route or L4 tunnel rule (e.g., to switch `-https`, toggle `-noauth`, rename subdomain, or rotate BasicAuth password). |

---

## 3. Practical Recipes

### Recipe 1 — Centralized Legacy Printing (Orange Pi Zero + `clients/printtunnel`)

1. Create a VPN client and HTTPS BasicAuth route (protected by CrowdSec) on the VPS:
   ```bash
   ./admin-ovpn.sh make cups-wh1 -ports 633 -name cups-wh1
   ```
   Enter the CA passphrase when prompted. Note the printed URL (`https://cups-wh1.<DOMAIN>`) and BasicAuth credentials (`cups-wh1:<password>`).

2. Securely copy `./cups-wh1.ovpn` to the bare Linux host / SBC (e.g., Orange Pi Zero) inside `clients/printtunnel/conf/vpn/client.ovpn`:
   ```bash
   scp cups-wh1.ovpn user@orange-pi:/opt/printtunnel/conf/vpn/client.ovpn
   ```
   Then start PrintTunnel on the SBC:
   ```bash
   cd /opt/printtunnel && cp .env.example .env && docker compose up -d --build
   ```

3. Remove the temporary `.ovpn` copy on the VPS once transferred (you can keep or back it up offline):
   ```bash
   shred -u ./cups-wh1.ovpn
   ```

4. **Windows IPP note:** Windows clients perform an expected HTTP `401` BasicAuth challenge-response on `POST /printers/*`. Update `crowdsec-ipp-whitelist.yaml` with the printing office's public IP (replace example `203.0.113.10`) and your router name (`router-cups-wh1-633@file`), then restart CrowdSec (`docker compose --profile local-crowdsec restart crowdsec`) so the office isn't falsely banned.

---

### Recipe 2 — HTTP Web Service with Native Login (No Double Auth)

For services that already have their own login screen (e.g., an IP-KVM or app with RBAC):
```bash
./admin-ovpn.sh make kvm-gw -ports 80 -noauth -name kvm
```
Creates `https://kvm.<DOMAIN>` -> `http://<vpn-ip>:80` with `crowdsec@docker` enabled and no extra BasicAuth layer.

---

### Recipe 3 — HTTPS Backend + Direct SSH L4 Tunnel (e.g., Proxmox VE)

```bash
./admin-ovpn.sh make pve-node -ports 8006 -https -noauth -name pve-node -tunnel 36022:22
```
- `https://pve-node.<DOMAIN>` -> `https://<vpn-ip>:8006` (`-https` is required because Proxmox speaks HTTPS internally; Traefik sets `insecureSkipVerify=true` for self-signed backend certs).
- `<vps-ip>:36022` (TCP/UDP) -> `<vpn-ip>:22` via `nftables` DNAT + SNAT.

> Remember to also allow `36022/tcp` in your VPS host firewall / cloud security group.

---

### Recipe 4 — Add Extra Ports or Tunnels Later (`frwd`)

Using `ext:int` port mapping and separate custom subdomains:
```bash
./admin-ovpn.sh frwd pve-node -ports 8080:80 -name monitor
./admin-ovpn.sh frwd pve-node -tunnel 36443:443
```

---

### Recipe 5 — Rotate BasicAuth Password or Change Route Flags (`-force`)

```bash
# Generate a brand-new BasicAuth password on port 633
./admin-ovpn.sh frwd cups-wh1 -ports 633 -name cups-wh1 -force

# View the new password
./admin-ovpn.sh list cups-wh1

# Switch an existing route from BasicAuth to -noauth
./admin-ovpn.sh frwd kvm-gw -ports 80 -noauth -name kvm -force
```

---

### Recipe 6 — Remove a Single Port or Tunnel (`unfrwd`)

The client VPN certificate and all other routes remain untouched:
```bash
./admin-ovpn.sh unfrwd pve-node -ports 8080
./admin-ovpn.sh unfrwd pve-node -tunnel 36443
```
*(Always specify the **external** port `S_P` when removing a mapped rule.)*

---

### Recipe 7 — Revoke a Client Safely (`del`)

```bash
./admin-ovpn.sh del cups-wh1
```
Safety behavior: `admin-ovpn.sh` runs `ovpn_revokeclient <name> remove` **first**. If the CA passphrase is wrong or cancelled, it aborts immediately without deleting `nftables` rules, Traefik YAML, or CCD metadata. Only after PKI revocation succeeds does it clean up all remaining client files and `nftables` rules.

---

### Recipe 8 — Non-Interactive Mode for Ansible / CI (`CA_PASS`)

By default, `run_easyrsa` requires a TTY to prompt for the CA passphrase. For headless automation, pass `CA_PASS`:

```bash
# Interactive secret prompt (avoids saving CA_PASS in shell history)
read -rs CA_PASS && echo
CA_PASS="$CA_PASS" ./admin-ovpn.sh make demo -ports 80 -name demo
unset CA_PASS
```

In Ansible playbooks, source `CA_PASS` from **Ansible Vault** and always set `no_log: true`:
```yaml
- name: Issue OpenVPN client for remote PrintTunnel
  ansible.builtin.command:
    argv:
      - /docker/proxy_ovpn/admin-ovpn.sh
      - make
      - cups-wh1
      - -ports
      - "633"
      - -name
      - cups-wh1
  environment:
    CA_PASS: "{{ vault_proxy_ovpn_ca_pass }}"
  no_log: true
```

---

### Recipe 9 — Migrate Legacy Metadata from `ccd/` (`migrate-secrets`)

If upgrading from an older version where `# PORT:` and `# TUNNEL:` comments (including BasicAuth passwords) were stored inside `ovpn-conf/ccd/*`:
```bash
./admin-ovpn.sh migrate-secrets
```
Moves them into mode-`0600` `./.secrets/<name>.meta` files and strips them from `ccd/`.

---

## 4. Troubleshooting

| Symptom | Cause & Fix |
| :--- | :--- |
| **`500 Internal Server Error`** on HTTPS URL | `-https` flag mismatch: remove `-https` (re-run with `-force`) if the backend inside VPN serves plain HTTP, or add `-https` if it serves HTTPS. |
| **`504 Gateway Timeout`** | Client VPN tunnel is down or firewall on client blocks incoming traffic from `DOCKER_GATEWAY_IP` / `OVPN_NETWORK`. Check `docker exec openvpn_server cat /tmp/openvpn-status.log` (if enabled) or test `curl -v http://<vpn-ip>:<port>` from the VPS host. |
| **L4 `-tunnel` unreachable** | Verify `EXT_IF` matches the VPS public NIC, cloud firewall allows the external port, and check counters: `sudo nft list chain ip nat VPN-DOCKER-<OVPN_PORT>-PREROUTING` and `sudo nft list chain ip filter DOCKER-USER`. |
| **Office IP banned after printing** | Expected Windows IPP `401` BasicAuth challenge triggered CrowdSec. Check `docker exec crowdsec cscli decisions list`, unban with `docker exec crowdsec cscli decisions delete --ip <ip>`, and configure `crowdsec-ipp-whitelist.yaml`. |
| **Certificate revoked but client files missing** | If `ovpn-conf/pki/issued/<name>.crt` no longer exists, `del <name>` prints a warning and cleanly removes leftover Traefik/NFT/CCD/meta files. |
