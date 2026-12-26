#!/bin/bash
set -o pipefail

# Всегда работаем из директории самого скрипта (можно вызывать из любого каталога)
SCRIPT_DIR="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
cd "$SCRIPT_DIR" || exit 1

# 1. Загрузка настроек
if [ -f .env ]; then
    set -a && source .env && set +a
else
    echo "Ошибка: .env не найден в $SCRIPT_DIR!"; exit 1
fi

CCD_DIR="./ovpn-conf/ccd"
RULES_DIR="./rules"
PROXY_DYNAMIC_DIR="./traefik-data/dynamic"
SECRETS_DIR="./.secrets"

mkdir -p "$CCD_DIR" "$RULES_DIR" "$PROXY_DYNAMIC_DIR" "$SECRETS_DIR"
chmod 700 "$SECRETS_DIR"

# --- ЛОГИКА ВЫЧИСЛЕНИЯ ТЕХНИЧЕСКОГО IP ---
BASE_IP=$(echo "$DOCKER_BRIDGE_NETWORK" | cut -d/ -f1)
IFS='.' read -ra OCTETS <<< "$BASE_IP"
TEMP_IP="${OCTETS[0]}.${OCTETS[1]}.${OCTETS[2]}.$((OCTETS[3] + 4))"
[ "$TEMP_IP" == "$DOCKER_BRIDGE_IP" ] && TEMP_IP="${OCTETS[0]}.${OCTETS[1]}.${OCTETS[2]}.$((OCTETS[3] + 3))"

OVPN_IMAGE="${OVPN_IMAGE:-kylemanna/openvpn:2.4}"
FULL_NET_NAME="${DOCKER_NETWORK_NAME}-${OVPN_PORT}"
DOCKER_BASE=(docker run --rm -i -v "$SCRIPT_DIR/ovpn-conf:/etc/openvpn" --net "$FULL_NET_NAME" --ip "$TEMP_IP" "$OVPN_IMAGE")
DOCKER_INTERACTIVE=(docker run --rm -it -v "$SCRIPT_DIR/ovpn-conf:/etc/openvpn" --net "$FULL_NET_NAME" --ip "$TEMP_IP" "$OVPN_IMAGE")

# --- ВСПОМОГАТЕЛЬНЫЕ ФУНКЦИИ ---

validate_name() {
    local name=$1
    if [[ ! "$name" =~ ^[a-zA-Z0-9._-]+$ ]]; then
        echo "Ошибка: некорректное имя клиента '$name' (допустимы a-z, A-Z, 0-9, ., _, -)."
        exit 1
    fi
}

validate_port() {
    local port=$1
    if [[ ! "$port" =~ ^[0-9]+$ ]] || [ "$port" -lt 1 ] || [ "$port" -gt 65535 ]; then
        echo "Ошибка: некорректный порт '$port'."
        exit 1
    fi
}

# Двойной режим: ручной ввод пароля CA через TTY по умолчанию,
# либо неинтерактивный режим при передаче переменной CA_PASS (для Ansible/CI)
run_easyrsa() {
    if [ -n "${CA_PASS:-}" ]; then
        docker run --rm -i \
            -e EASYRSA_BATCH=1 \
            -e EASYRSA_PASSIN=env:CA_PASS \
            -e CA_PASS="$CA_PASS" \
            -v "$SCRIPT_DIR/ovpn-conf:/etc/openvpn" \
            --net "$FULL_NET_NAME" --ip "$TEMP_IP" \
            "$OVPN_IMAGE" "$@"
    elif [ -t 0 ]; then
        "${DOCKER_INTERACTIVE[@]}" "$@"
    else
        echo "Ошибка: запуск без TTY. Для автоматизации передайте пароль CA в переменной окружения CA_PASS."
        return 1
    fi
}

read_client_meta() {
    local name=$1 pattern=$2
    local files=()
    [ -f "$SECRETS_DIR/$name.meta" ] && files+=("$SECRETS_DIR/$name.meta")
    [ -f "$CCD_DIR/$name" ] && files+=("$CCD_DIR/$name")
    [ "${#files[@]}" -gt 0 ] && grep -h "^# $pattern" "${files[@]}" 2>/dev/null | sort -u
}

append_client_meta() {
    local name=$1 line=$2
    local meta="$SECRETS_DIR/$name.meta"
    [ -f "$meta" ] || install -m 600 /dev/null "$meta"
    echo "$line" >> "$meta"
}

remove_client_meta_line() {
    local name=$1 regex=$2
    [ -f "$SECRETS_DIR/$name.meta" ] && sed -i "/$regex/d" "$SECRETS_DIR/$name.meta"
    [ -f "$CCD_DIR/$name" ] && sed -i "/$regex/d" "$CCD_DIR/$name"
}

clear_client_nft() {
    local name=$1
    local prefix="vpn$OVPN_PORT-$name-"
    for t in "filter VPN-DOCKER-$OVPN_PORT-FORWARD" "filter DOCKER-USER" "nat VPN-DOCKER-$OVPN_PORT-PREROUTING" "nat VPN-DOCKER-$OVPN_PORT-POSTROUTING"; do
        local table chain
        table=$(echo "$t" | awk '{print $1}')
        chain=$(echo "$t" | awk '{print $2}')
        nft -a list chain ip "$table" "$chain" 2>/dev/null \
            | grep -F "comment \"$prefix" \
            | awk '/handle / {print $NF}' \
            | xargs -r -I{} nft delete rule ip "$table" "$chain" handle {} 2>/dev/null
    done
}

clear_single_tunnel_nft() {
    local label=$1
    for t in "nat VPN-DOCKER-$OVPN_PORT-PREROUTING" "filter DOCKER-USER" "filter VPN-DOCKER-$OVPN_PORT-FORWARD"; do
        local table chain
        table=$(echo "$t" | awk '{print $1}')
        chain=$(echo "$t" | awk '{print $2}')
        nft -a list chain ip "$table" "$chain" 2>/dev/null \
            | grep -F "comment \"$label\"" \
            | awk '/handle / {print $NF}' \
            | xargs -r -I{} nft delete rule ip "$table" "$chain" handle {} 2>/dev/null
    done
}

save_rules() {
    local name=$1
    local script="$RULES_DIR/rules-$name.nft"
    local prefix="vpn$OVPN_PORT-$name-"
    cat <<EOF > "$script"
# NFTables rules for $name (Port $OVPN_PORT)
# Generated: $(date)

EOF
    for chain in "nat VPN-DOCKER-$OVPN_PORT-PREROUTING" "filter VPN-DOCKER-$OVPN_PORT-FORWARD" "filter DOCKER-USER" "nat VPN-DOCKER-$OVPN_PORT-POSTROUTING"; do
        local t_type c_name
        t_type=$(echo "$chain" | awk '{print $1}')
        c_name=$(echo "$chain" | awk '{print $2}')
    	nft -a list chain ip "$t_type" "$c_name" 2>/dev/null \
            | grep -F "comment \"$prefix" \
            | sed -E 's/ # handle [0-9]+//; s/counter packets [0-9]+ bytes [0-9]+/counter/; s/^[ \t]*//' \
            | awk '!seen[$0]++' \
            | while read -r rule; do
                local cmd="add"
                [ "$t_type" == "filter" ] && [ "$c_name" == "DOCKER-USER" ] && cmd="insert"
                echo "$cmd rule ip $t_type $c_name $rule" >> "$script"
            done



         
    done
}

get_next_ip() {
    local base
    base=$(echo "$OVPN_NETWORK" | cut -d. -f1-3)
    for i in {10..254}; do
        local ip="$base.$i"
        if ! grep -rqFw "$ip" "$CCD_DIR/" 2>/dev/null; then
            echo "$ip"
            return 0
        fi
    done
    return 1
}

# --- ЯДРО ЛОГИКИ (TRAEFIK, FRWD & UNFRWD) ---

generate_traefik_cfg() {
    local NAME=$1 IP=$2 S_PORT=$3 D_PORT=$4 NOPASS=$5 SCHEME=${6:-http} ALIAS=$7
    local CLEAN_DOMAIN="${DOMAIN,,}"
    local HOST_PREFIX="${ALIAS:-$NAME-$S_PORT}"
    HOST_PREFIX="${HOST_PREFIX,,}"
    local FULL_HOST="${HOST_PREFIX}.${CLEAN_DOMAIN}"
    local CFG="$PROXY_DYNAMIC_DIR/client-$NAME-$S_PORT.yml"
    local PASS="" HASH="" AUTH_INFO="NO AUTH"

    if [ "$NOPASS" = false ]; then
        PASS=$(tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 14)
        HASH=$(openssl passwd -apr1 "$PASS")
        AUTH_INFO="$NAME:$PASS"
        cat <<EOF > "$CFG"
http:
  middlewares:
    auth-$NAME-$S_PORT:
      basicAuth:
        users: ["$NAME:$HASH"]
        removeHeader: true
  routers:
    router-$NAME-$S_PORT:
      rule: "Host(\`$FULL_HOST\`)"
      entryPoints: ["websecure"]
      middlewares: ["crowdsec@docker", "auth-$NAME-$S_PORT"]
      service: service-$NAME-$S_PORT
      tls: { certResolver: "le-resolver" }
  services:
    service-$NAME-$S_PORT:
      loadBalancer:
        servers: [{ url: "$SCHEME://$IP:$D_PORT" }]
EOF
    else
        cat <<EOF > "$CFG"
http:
  routers:
    router-$NAME-$S_PORT:
      rule: "Host(\`$FULL_HOST\`)"
      entryPoints: ["websecure"]
      middlewares: ["crowdsec@docker"]
      service: service-$NAME-$S_PORT
      tls: { certResolver: "le-resolver" }
  services:
    service-$NAME-$S_PORT:
      loadBalancer:
        servers: [{ url: "$SCHEME://$IP:$D_PORT" }]
EOF
    fi

    remove_client_meta_line "$NAME" "^# PORT: ${S_PORT} |"
    append_client_meta "$NAME" "# PORT: $S_PORT | URL: https://$FULL_HOST | AUTH: $AUTH_INFO"
}

frwd() {
    local NAME=$1; shift
    validate_name "$NAME"

    local PORTS_L7="" TUNNEL_L4="" NOPASS=false SCHEME="http" ALIAS="" FORCE=false
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -ports) PORTS_L7="$2"; shift ;;
            -tunnel) TUNNEL_L4="$2"; shift ;;
            -noauth|-nopass) NOPASS=true ;;
            -https|-ssl) SCHEME="https" ;;
            -name|-alias|-host) ALIAS="$2"; shift ;;
            -force|-f) FORCE=true ;;
            *) echo "Предупреждение: неизвестный флаг '$1' проигнорирован." ;;
        esac
        shift
    done

    local TARGET_IP
    TARGET_IP=$(grep -E "^ifconfig-push " "$CCD_DIR/$NAME" 2>/dev/null | awk '{print $2}')
    [ -z "$TARGET_IP" ] && { echo "Ошибка: Клиент $NAME не найден"; return 1; }

    if [[ "$PORTS_L7" == *","* ]] && [ -n "$ALIAS" ]; then
        echo "Ошибка: флаг -name нельзя использовать одновременно с несколькими -ports."
        echo "Вызовите frwd отдельно для каждого порта со своим -name."
        return 1
    fi

    # --- L7 Web (Traefik) ---
    if [ -n "$PORTS_L7" ]; then
        IFS=',' read -ra ADDR_LIST <<< "$PORTS_L7"
        for item in "${ADDR_LIST[@]}"; do
            local S_P D_P
            if [[ "$item" == *":"* ]]; then
                S_P="${item%%:*}"
                D_P="${item#*:}"
            else
                S_P="$item"
                D_P="$item"
            fi
            validate_port "$S_P"
            validate_port "$D_P"

            local cfg_file="$PROXY_DYNAMIC_DIR/client-$NAME-$S_P.yml"
            if [ -f "$cfg_file" ] && [ "$FORCE" = false ]; then
                echo "Web-порт $S_P уже настроен для $NAME. Пропускаю (используйте -force для перезаписи)."
            else
                generate_traefik_cfg "$NAME" "$TARGET_IP" "$S_P" "$D_P" "$NOPASS" "$SCHEME" "$ALIAS"
                echo "Web-порт $S_P -> $SCHEME://$TARGET_IP:$D_P настроен для $NAME."
            fi
        done
    fi

    # --- L4 Tunnel (NFTables) ---
    if [ -n "$TUNNEL_L4" ]; then
        IFS=',' read -ra ADDR_LIST <<< "$TUNNEL_L4"
        for item in "${ADDR_LIST[@]}"; do
            local S_P D_P
            if [[ "$item" == *":"* ]]; then
                S_P="${item%%:*}"
                D_P="${item#*:}"
            else
                S_P="$item"
                D_P="$item"
            fi
            validate_port "$S_P"
            validate_port "$D_P"

            local LABEL="vpn$OVPN_PORT-$NAME-tunnel-$S_P"
            if nft list ruleset 2>/dev/null | grep -Fq "comment \"$LABEL\""; then
                if [ "$FORCE" = false ]; then
                    echo "Tunnel порт $S_P уже существует для $NAME. Пропускаю (используйте -force для перезаписи)."
                    continue
                fi
                clear_single_tunnel_nft "$LABEL"
            fi

            nft add rule ip nat "VPN-DOCKER-$OVPN_PORT-PREROUTING" iifname "$EXT_IF" tcp dport "$S_P" counter dnat to "$TARGET_IP:$D_P" comment "$LABEL"
            nft add rule ip nat "VPN-DOCKER-$OVPN_PORT-PREROUTING" iifname "$EXT_IF" udp dport "$S_P" counter dnat to "$TARGET_IP:$D_P" comment "$LABEL"
            nft insert rule ip filter DOCKER-USER ip daddr "$TARGET_IP" tcp dport "$D_P" counter accept comment "$LABEL"
            nft insert rule ip filter DOCKER-USER ip daddr "$TARGET_IP" udp dport "$D_P" counter accept comment "$LABEL"

            remove_client_meta_line "$NAME" "^# TUNNEL: ${S_P} ->"
            append_client_meta "$NAME" "# TUNNEL: $S_P -> $D_P (TCP/UDP)"
            echo "Tunnel порт $S_P -> $TARGET_IP:$D_P (TCP/UDP) добавлен для $NAME."
        done
    fi

    # SNAT для корректного возврата трафика через Docker-шлюз
    local SNAT_COMMENT="vpn$OVPN_PORT-$NAME-snat"
    if ! nft list chain ip nat "VPN-DOCKER-$OVPN_PORT-POSTROUTING" 2>/dev/null | grep -Fq "comment \"$SNAT_COMMENT\""; then
        nft add rule ip nat "VPN-DOCKER-$OVPN_PORT-POSTROUTING" ip daddr "$TARGET_IP" counter snat to "$DOCKER_GATEWAY_IP" comment "$SNAT_COMMENT" 2>/dev/null
    fi

    save_rules "$NAME"
}

unfrwd() {
    local NAME=$1; shift
    validate_name "$NAME"

    local PORTS_L7="" TUNNEL_L4=""
    while [ "$#" -gt 0 ]; do
        case "$1" in
            -ports) PORTS_L7="$2"; shift ;;
            -tunnel) TUNNEL_L4="$2"; shift ;;
            *) echo "Предупреждение: неизвестный флаг '$1' проигнорирован." ;;
        esac
        shift
    done

    if [ -z "$PORTS_L7" ] && [ -z "$TUNNEL_L4" ]; then
        echo "Usage: $0 unfrwd <имя> [-ports p1,p2] [-tunnel p1,p2]"
        return 1
    fi

    [ ! -f "$CCD_DIR/$NAME" ] && { echo "Ошибка: Клиент $NAME не найден"; return 1; }

    # --- Удаление L7 Web (Traefik) ---
    if [ -n "$PORTS_L7" ]; then
        IFS=',' read -ra ADDR_LIST <<< "$PORTS_L7"
        for item in "${ADDR_LIST[@]}"; do
            local S_P="${item%%:*}"
            validate_port "$S_P"
            local cfg_file="$PROXY_DYNAMIC_DIR/client-$NAME-$S_P.yml"
            if [ -f "$cfg_file" ]; then
                rm -f "$cfg_file"
                echo "Web-порт $S_P удалён из Traefik для $NAME."
            else
                echo "Конфиг Traefik для Web-порта $S_P ($NAME) не найден."
            fi
            remove_client_meta_line "$NAME" "^# PORT: ${S_P} |"
        done
    fi

    # --- Удаление L4 Tunnel (NFTables) ---
    if [ -n "$TUNNEL_L4" ]; then
        IFS=',' read -ra ADDR_LIST <<< "$TUNNEL_L4"
        for item in "${ADDR_LIST[@]}"; do
            local S_P="${item%%:*}"
            validate_port "$S_P"
            local LABEL="vpn$OVPN_PORT-$NAME-tunnel-$S_P"
            clear_single_tunnel_nft "$LABEL"
            remove_client_meta_line "$NAME" "^# TUNNEL: ${S_P} ->"
            echo "Tunnel порт $S_P удалён из NFTables для $NAME."
        done
        save_rules "$NAME"
    fi
}

migrate_secrets() {
    echo "--- Перенос метаданных (# PORT / # TUNNEL) из ccd в $SECRETS_DIR ---"
    for f in "$CCD_DIR"/*; do
        [ -f "$f" ] || continue
        local name
        name=$(basename "$f")
        if grep -qE "^# (PORT:|TUNNEL:)" "$f"; then
            local meta="$SECRETS_DIR/$name.meta"
            [ -f "$meta" ] || install -m 600 /dev/null "$meta"
            grep -E "^# (PORT:|TUNNEL:)" "$f" >> "$meta"
            sort -u -o "$meta" "$meta"
            sed -i -E '/^# (PORT:|TUNNEL:)/d' "$f"
            echo "Перенесено: $name -> $meta"
        fi
    done
    echo "Готово. Каталог $CCD_DIR очищен от паролей и метаданных."
}

# --- ОСНОВНАЯ ЛОГИКА CASE ---

case "$1" in
    make)
        NAME=$2
        [ -z "$NAME" ] && { echo "Usage: $0 make <имя> [-ports ...] [-tunnel ...]"; exit 1; }
        validate_name "$NAME"
        shift 2

        if [ ! -f "$CCD_DIR/$NAME" ]; then
            IP=$(get_next_ip) || { echo "Ошибка: закончились свободные IP в сети $OVPN_NETWORK"; exit 1; }
            echo "--- Создание клиента $NAME ($IP) ---"

            run_easyrsa easyrsa build-client-full "$NAME" nopass || {
                echo "Ошибка: не удалось выпустить сертификат для $NAME."
                exit 1
            }

            install -m 600 /dev/null "$NAME.ovpn.tmp"
            "${DOCKER_BASE[@]}" ovpn_getclient "$NAME" > "$NAME.ovpn.tmp" || {
                rm -f "$NAME.ovpn.tmp"
                echo "Ошибка: не удалось выгрузить профиль $NAME."
                exit 1
            }

            TA_KEY=$(cat ./ovpn-conf/pki/ta.key)
            install -m 600 /dev/null "$NAME.ovpn"
            sed -e '/<tls-auth>/,/<\/tls-auth>/d' -e '/key-direction 1/d' "$NAME.ovpn.tmp" > "$NAME.ovpn"
            printf "<tls-crypt>\n%s\n</tls-crypt>\n" "$TA_KEY" >> "$NAME.ovpn"
            rm -f "$NAME.ovpn.tmp"

            echo "ifconfig-push $IP $OVPN_MASK" > "$CCD_DIR/$NAME"
            install -m 600 /dev/null "$SECRETS_DIR/$NAME.meta"
        fi

        frwd "$NAME" "$@" || exit 1
        "$0" list "$NAME"
        ;;

    frwd)
        shift
        [ -z "$1" ] && { echo "Usage: $0 frwd <имя> [-ports ...] [-tunnel ...] [-force]"; exit 1; }
        frwd "$@"
        ;;

    unfrwd)
        shift
        [ -z "$1" ] && { echo "Usage: $0 unfrwd <имя> [-ports ...] [-tunnel ...]"; exit 1; }
        unfrwd "$@"
        ;;

    del)
        NAME=$2
        [ -z "$NAME" ] && { echo "Error: Name required"; exit 1; }
        validate_name "$NAME"
        echo "--- Удаление $NAME ---"

        # Сначала безопасно отзываем сертификат (если он существует)
        if [ -f "./ovpn-conf/pki/issued/$NAME.crt" ]; then
            run_easyrsa ovpn_revokeclient "$NAME" remove || {
                echo "Ошибка: отзыв сертификата $NAME отменён/не удался. Правила и файлы оставлены без изменений."
                exit 1
            }
        else
            echo "Предупреждение: сертификат $NAME.crt не найден в PKI, удаляю оставшиеся конфиги и правила."
        fi

        clear_client_nft "$NAME"
        rm -f "$RULES_DIR/rules-$NAME.nft" \
              "$PROXY_DYNAMIC_DIR/client-$NAME-"*.yml \
              "$CCD_DIR/$NAME" \
              "$SECRETS_DIR/$NAME.meta" \
              "$NAME.ovpn"
        echo "Клиент $NAME полностью удалён."
        ;;

    list)
        if [ -z "$2" ]; then
            printf "%-15s | %-15s | %-10s | %-10s\n" "CLIENT" "VPN IP" "WEB" "TUNNEL"
            echo "----------------------------------------------------------------------"
            for f in "$CCD_DIR"/*; do
                [ -f "$f" ] || continue
                N=$(basename "$f")
                IP=$(grep -E "^ifconfig-push " "$f" | awk '{print $2}')
                W=$(read_client_meta "$N" "PORT:" | wc -l)
                T=$(read_client_meta "$N" "TUNNEL:" | wc -l)
                printf "%-15s | %-15s | %-10s | %-10s\n" "$N" "$IP" "$W" "$T"
            done
        else
            NAME=$2
            validate_name "$NAME"
            F="$CCD_DIR/$NAME"
            [ ! -f "$F" ] && { echo "Не найден"; exit 1; }
            echo "=== Info: $NAME ==="
            grep -E "^ifconfig-push " "$F" | awk '{print "IP:      " $2}'
            echo -e "\n[ Web ]"
            WEB_OUT=$(read_client_meta "$NAME" "PORT:")
            [ -n "$WEB_OUT" ] && echo "$WEB_OUT" || echo "  None"
            echo -e "\n[ Tunnel ]"
            TUN_OUT=$(read_client_meta "$NAME" "TUNNEL:")
            [ -n "$TUN_OUT" ] && echo "$TUN_OUT" || echo "  None"
        fi
        ;;

    migrate-secrets)
        migrate_secrets
        ;;

    *)
        cat <<EOF
==========================================================================
                    Управление VPN и Прокси (admin-ovpn.sh)
==========================================================================
Использование: $0 <команда> [имя_клиента] [флаги...]

ОСНОВНЫЕ КОМАНДЫ:
  make   <имя> [флаги]  Выпустить сертификат OpenVPN (tls-crypt) и применить правила
  frwd   <имя> [флаги]  Добавить или обновить (-force) правила Traefik / NFTables
  unfrwd <имя> [флаги]  Удалить конкретные Web-порты или L4-туннели без отзыва ключа
  del    <имя>          Отозвать сертификат, удалить правила NFT, Traefik и секреты
  list   [имя]          Сводная таблица клиентов или детали (IP, URL, BasicAuth)
  migrate-secrets       Перенести старые пароли/метаданные из ccd/ в .secrets/

ФЛАГИ ПЕРЕАДРЕСАЦИИ (для make, frwd и unfrwd):
  -ports <порты>        L7 Web-прокси через Traefik (HTTPS + Let's Encrypt + CrowdSec)
                        Формат: port или ext:int (через запятую)
                        Пример: -ports 80  или  -ports 8080:80,8443:443

  -tunnel <порты>       L4 Прямой проброс портов через NFTables (TCP/UDP)
                        Формат: ext:int или port (через запятую)
                        Пример: -tunnel 36022:22  или  -tunnel 25565

ФЛАГИ НАСТРОЙКИ (для make и frwd):
  -name, -alias <sub >  Кастомный поддомен вместо <имя>-<порт> (приводится к lowercase)
                        Пример: -name cups-wh1 -> https://cups-wh1.<DOMAIN>

  -https, -ssl          ВАЖНО: внешний вход на Traefik ВСЕГДА по HTTPS!
                        Этот флаг нужен ТОЛЬКО если сам целевой сервис внутри VPN
                        отдаёт HTTPS (Proxmox, ESXi, Portainer). Для обычного HTTP
                        НЕ указывать (иначе Traefik отдаст 500 Internal Server Error).

  -noauth, -nopass      Отключить BasicAuth на Traefik (по умолчанию генерируется
                        случайный пароль и сохраняется в .secrets/<имя>.meta).

  -force, -f            Перезаписать уже существующее правило порта/туннеля
                        (например, чтобы сменить -https, -noauth или -name).

ПРИМЕРЫ ИСПОЛЬЗОВАНИЯ:
  1. Создать клиента под PrintTunnel (Orange Pi Zero / голый Linux) с BasicAuth:
     $0 make cups-wh1 -ports 633 -name cups-wh1

  2. Создать клиента под HTTP-сервис с родной авторизацией (например, IP-KVM):
     $0 make kvm-gw -ports 80 -noauth -name kvm

  3. Создать клиента под Proxmox (бэкенд HTTPS + SSH L4-туннель):
     $0 make pve-node -ports 8006 -https -noauth -name pve-node -tunnel 36022:22

  4. Добавить новый Web-порт и L4-туннель к существующему клиенту:
     $0 frwd pve-node -ports 8080:80 -name monitor
     $0 frwd pve-node -tunnel 36443:443

  5. Пересоздать существующий Web-порт (например, убрать BasicAuth):
     $0 frwd kvm-gw -ports 80 -noauth -name kvm -force

  6. Удалить конкретный Web-порт (клиент и остальные порты продолжают работать):
     $0 unfrwd pve-node -ports 8080

  7. Удалить конкретный L4-туннель (указывается внешний порт):
     $0 unfrwd pve-node -tunnel 36443

  8. Посмотреть доступы и пароли клиента / полностью удалить клиента:
     $0 list kvm-gw
     $0 del test-ok

РЕЖИМ АВТОМАТИЗАЦИИ (без TTY — Ansible / CI):
  По умолчанию пароль от CA вводится вручную в терминале.
  Для неинтерактивного запуска передайте пароль через переменную CA_PASS:
     CA_PASS='...' $0 make demo -ports 80 -name demo
==========================================================================
EOF
        ;;
esac
