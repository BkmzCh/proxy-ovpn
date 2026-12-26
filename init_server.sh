#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "$SCRIPT_DIR"

if [ -f .env ]; then
    set -a && source .env && set +a
else
    echo "Ошибка: .env не найден! Скопируйте .env.example в .env и заполните параметры."
    exit 1
fi

if [ -d ./ovpn-conf/pki ]; then
    echo "ВНИМАНИЕ: обнаружен существующий PKI в ./ovpn-conf/pki!"
    read -r -p "Перезаписать CA и удалить ВСЕ сертификаты клиентов? Введите YES: " CONFIRM
    [ "$CONFIRM" = "YES" ] || { echo "Отменено."; exit 1; }
fi

echo "--- 1. Настройка доступа к Traefik Dashboard ---"
RAW_PASS=$(openssl rand -base64 16 | tr -dc 'a-zA-Z0-9' | head -c 16)
HASHED_PASS=$(openssl passwd -apr1 "$RAW_PASS")
mkdir -p ./traefik-data/dynamic ./traefik-data/logs ./ovpn-conf/ccd ./rules ./.secrets
chmod 700 ./.secrets
[ -s ./traefik-data/acme.json ] || echo "{}" > ./traefik-data/acme.json
chmod 600 ./traefik-data/acme.json

cat <<EOF > ./traefik-data/dynamic/admin-auth.yml
http:
  middlewares:
    admin-auth:
      basicAuth:
        users:
          - "${TRAEFIK_AUTH_USER}:${HASHED_PASS}"
EOF

sed -i '/^TRAEFIK_RAW_PASSWORD=/d; /^TRAEFIK_DASHBOARD_AUTH=/d' .env
echo "TRAEFIK_RAW_PASSWORD=$RAW_PASS" >> .env
echo "Dashboard: https://traefik.${DOMAIN}  |  ${TRAEFIK_AUTH_USER}:${RAW_PASS}"

CROWDSEC_LAPI_MODE="${CROWDSEC_LAPI_MODE:-local}"
echo "--- 2. Настройка CrowdSec LAPI (режим: ${CROWDSEC_LAPI_MODE}) ---"
if [ "$CROWDSEC_LAPI_MODE" = "external" ]; then
    if [ -z "${CROWDSEC_LAPI_HOST:-}" ] || [ -z "${CROWDSEC_LAPI_KEY:-}" ]; then
        echo "Ошибка: для CROWDSEC_LAPI_MODE=external задайте CROWDSEC_LAPI_HOST и CROWDSEC_LAPI_KEY в .env"
        exit 1
    fi
    sed -i '/^COMPOSE_PROFILES=/d' .env
    echo "COMPOSE_PROFILES=" >> .env
    export COMPOSE_PROFILES=""
    echo "Используется внешний LAPI: ${CROWDSEC_LAPI_SCHEME:-https}://${CROWDSEC_LAPI_HOST}"
else
    mkdir -p ./crowdsec/config ./crowdsec/data
    sed -i '/^COMPOSE_PROFILES=/d; /^CROWDSEC_LAPI_MODE=/d; /^CROWDSEC_MODE=/d; /^CROWDSEC_LAPI_SCHEME=/d; /^CROWDSEC_LAPI_HOST=/d; /^CROWDSEC_LAPI_TLS_INSECURE=/d; /^CROWDSEC_LAPI_KEY=/d' .env
    cat <<EOF >> .env
CROWDSEC_LAPI_MODE=local
COMPOSE_PROFILES=local-crowdsec
CROWDSEC_MODE=stream
CROWDSEC_LAPI_SCHEME=http
CROWDSEC_LAPI_HOST=crowdsec:8080
CROWDSEC_LAPI_TLS_INSECURE=false
EOF
    export CROWDSEC_LAPI_MODE="local"
    export COMPOSE_PROFILES="local-crowdsec"
    export CROWDSEC_MODE="stream"
    export CROWDSEC_LAPI_SCHEME="http"
    export CROWDSEC_LAPI_HOST="crowdsec:8080"
    export CROWDSEC_LAPI_TLS_INSECURE="false"

    docker compose --profile local-crowdsec up -d crowdsec
    until docker exec crowdsec cscli bouncers list >/dev/null 2>&1; do
        echo "Ожидание готовности CrowdSec LAPI..."
        sleep 2
    done
    docker exec crowdsec cscli bouncers delete traefik-bouncer >/dev/null 2>&1 || true
    NEW_LAPI_KEY=$(docker exec crowdsec cscli bouncers add traefik-bouncer -o raw)
    [ -n "$NEW_LAPI_KEY" ] || { echo "Ошибка: не удалось создать ключ CrowdSec LAPI."; exit 1; }

    echo "CROWDSEC_LAPI_KEY=$NEW_LAPI_KEY" >> .env
    export CROWDSEC_LAPI_KEY="$NEW_LAPI_KEY"
fi

echo "--- 3. Проверка nftables и очистка старых цепочек VPN-DOCKER ---"
if ! command -v nft >/dev/null 2>&1; then
    sudo apt-get update && sudo apt-get install -y nftables
fi

for table in "filter" "nat"; do
    nft -a list table ip "$table" 2>/dev/null \
        | grep -oP 'chain \K(VPN-DOCKER-[0-9]+-[A-Z]+)' \
        | while read -r old_chain; do
            nft flush chain ip "$table" "$old_chain" 2>/dev/null || true
            nft delete chain ip "$table" "$old_chain" 2>/dev/null || true
        done
done

echo "--- 4. Инициализация OpenVPN (${OVPN_PROTO}://${OVPN_SERVER}:${OVPN_PORT}) ---"
find ./ovpn-conf -mindepth 1 ! -name '.gitkeep' -delete
find ./rules -mindepth 1 ! -name '.gitkeep' -delete
rm -f restore_rules.sh
mkdir -p ./ovpn-conf/ccd
touch ./ovpn-conf/.gitkeep ./ovpn-conf/ccd/.gitkeep ./rules/.gitkeep ./traefik-data/dynamic/.gitkeep

docker compose run --rm openvpn ovpn_genconfig \
  -u "${OVPN_PROTO}://${OVPN_SERVER}:${OVPN_PORT}" \
  -s "$OVPN_NETWORK" \
  -n 1.1.1.1 -n 8.8.8.8 \
  -d \
  -C "$OVPN_CIPHER" \
  -a "$OVPN_AUTH" \
  -e "mssfix 1320" \
  -e "tun-mtu 1500" \
  -e "topology subnet" \
  -e "float" \
  -e "client-config-dir /etc/openvpn/ccd" \
  -e "crl-verify /etc/openvpn/crl.pem" \
  -p "route ${DOCKER_GATEWAY_IP} 255.255.255.255" \
  -p "topology subnet" \
  -E "comp-lzo no" \
  -E "mssfix 1320" \
  -E "tun-mtu 1500" \
  -m "1500"

CONF_FILE="./ovpn-conf/openvpn.conf"
if [ -f "$CONF_FILE" ]; then
    sed -i 's|^tls-auth .*|tls-crypt /etc/openvpn/pki/ta.key|' "$CONF_FILE"
    sed -i '/^key-direction 0/d' "$CONF_FILE"
    sed -i 's/^comp-lzo.*/comp-lzo no/' "$CONF_FILE"
fi

echo "--- 5. Генерация PKI и начального CRL (потребуется пароль CA) ---"
docker compose run --rm openvpn ovpn_initpki
docker compose run --rm openvpn sh -c 'easyrsa gen-crl && cp /etc/openvpn/pki/crl.pem /etc/openvpn/crl.pem && chmod 644 /etc/openvpn/crl.pem'

echo "--- 6. Генерация restore_rules.sh ---"
cat <<EOF > restore_rules.sh
#!/bin/sh
# Сгенерировано init_server.sh для порта ${OVPN_PORT} (${OVPN_PROTO})

IFACE="${DOCKER_NETWORK_NAME}-${OVPN_PORT}"
OVPN_PORT="${OVPN_PORT}"
OVPN_PROTO="${OVPN_PROTO}"
PREFIX="vpn\${OVPN_PORT}-"

echo "Ожидание интерфейса \$IFACE..."
for i in \$(seq 1 30); do
    if ip link show "\$IFACE" >/dev/null 2>&1; then
        echo "Интерфейс \$IFACE найден!"
        break
    fi
    sleep 2
done

nft add table ip filter 2>/dev/null
nft add chain ip filter "VPN-DOCKER-\${OVPN_PORT}-FORWARD" '{ type filter hook forward priority filter - 1; }'
nft add table ip nat 2>/dev/null
nft add chain ip nat "VPN-DOCKER-\${OVPN_PORT}-PREROUTING" '{ type nat hook prerouting priority dstnat - 1; }'
nft add chain ip nat "VPN-DOCKER-\${OVPN_PORT}-POSTROUTING" '{ type nat hook postrouting priority srcnat - 1; }'

nft -a list chain inet filter input 2>/dev/null \
    | grep -F 'comment "vpn-server-port"' \
    | awk '/handle / {print \$NF}' \
    | while read -r h; do nft delete rule inet filter input handle "\$h" 2>/dev/null; done
nft add rule inet filter input "\$OVPN_PROTO" dport "\$OVPN_PORT" accept comment "vpn-server-port"

nft flush chain ip filter "VPN-DOCKER-\${OVPN_PORT}-FORWARD" 2>/dev/null
nft flush chain ip nat "VPN-DOCKER-\${OVPN_PORT}-PREROUTING" 2>/dev/null
nft flush chain ip nat "VPN-DOCKER-\${OVPN_PORT}-POSTROUTING" 2>/dev/null

nft -a list chain ip filter DOCKER-USER 2>/dev/null \
    | grep -F "comment \"\${PREFIX}" \
    | awk '/handle / {print \$NF}' \
    | while read -r h; do nft delete rule ip filter DOCKER-USER handle "\$h" 2>/dev/null; done

nft add rule ip filter "VPN-DOCKER-\${OVPN_PORT}-FORWARD" tcp flags syn tcp option maxseg size set 1200

ip route replace ${OVPN_NETWORK} via ${DOCKER_BRIDGE_IP} dev "\$IFACE" 2>/dev/null

RULES_DIR="/rules"
if [ -d "\$RULES_DIR" ]; then
    for f in "\$RULES_DIR"/rules-*.nft; do
        [ -e "\$f" ] || continue
        echo "Загрузка NFT правил: \$f"
        nft -f "\$f"
    done
fi
EOF
chmod +x restore_rules.sh

echo "--- 7. Запуск стека ---"
docker compose up -d --build --force-recreate --remove-orphans
sleep 3
docker compose ps
docker compose logs --tail 30 traefik
echo "--- Инициализация завершена ---"
