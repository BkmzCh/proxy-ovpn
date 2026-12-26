#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "$SCRIPT_DIR"

if [ -f .env ]; then
    set -a && source .env && set +a
fi

read -r -p "ВНИМАНИЕ: полностью удалить PKI, клиентов, секреты и правила proxy_ovpn? Введите YES: " CONFIRM
[ "$CONFIRM" = "YES" ] || { echo "Отменено."; exit 1; }

echo "--- Остановка контейнеров проекта ---"
docker compose down --remove-orphans -v || true

if [ -n "${DOCKER_NETWORK_NAME:-}" ] && [ -n "${OVPN_PORT:-}" ]; then
    BR_NAME="${DOCKER_NETWORK_NAME}-${OVPN_PORT}"
    docker network rm "$BR_NAME" 2>/dev/null || true
    sudo ip link set "$BR_NAME" down 2>/dev/null || true
    sudo ip link delete "$BR_NAME" 2>/dev/null || true
fi

echo "--- Очистка данных проекта (с сохранением .gitkeep) ---"
find ./ovpn-conf -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true
mkdir -p ./ovpn-conf/ccd
touch ./ovpn-conf/.gitkeep ./ovpn-conf/ccd/.gitkeep

find ./traefik-data/dynamic -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true
rm -rf ./traefik-data/logs/* ./traefik-data/acme.json
mkdir -p ./traefik-data/logs
echo "{}" > ./traefik-data/acme.json && chmod 600 ./traefik-data/acme.json

rm -rf ./crowdsec/data/* ./crowdsec/config/* ./.secrets/* ./*.ovpn ./*.ovpn.tmp
mkdir -p ./crowdsec/config ./crowdsec/data ./.secrets
chmod 700 ./.secrets

find ./rules -mindepth 1 ! -name '.gitkeep' -delete 2>/dev/null || true
rm -f restore_rules.sh

echo "--- Очистка NFTables правил проекта (без затрагивания чужих контейнеров и ip raw) ---"
for table in "filter" "nat"; do
    nft -a list table ip "$table" 2>/dev/null \
        | grep -oP 'chain \K(VPN-DOCKER-[0-9]+-[A-Z]+)' \
        | while read -r old_chain; do
            nft flush chain ip "$table" "$old_chain" 2>/dev/null || true
            nft delete chain ip "$table" "$old_chain" 2>/dev/null || true
        done
done

if [ -n "${OVPN_PORT:-}" ]; then
    nft -a list chain ip filter DOCKER-USER 2>/dev/null \
        | grep -F "comment \"vpn${OVPN_PORT}-" \
        | awk '/handle / {print $NF}' \
        | while read -r h; do nft delete rule ip filter DOCKER-USER handle "$h" 2>/dev/null || true; done
fi

nft -a list chain inet filter input 2>/dev/null \
    | grep -F 'comment "vpn-server-port"' \
    | awk '/handle / {print $NF}' \
    | while read -r h; do nft delete rule inet filter input handle "$h" 2>/dev/null || true; done

echo "--- Проект полностью очищен. Можно запускать ./init_server.sh ---"
