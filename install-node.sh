#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

die() {
  printf 'Ошибка: %s\n' "$*" >&2
  exit 1
}

[[ $EUID -eq 0 ]] || die "Запусти через sudo bash install-node.sh"
[[ -d /run/systemd/system && -r /etc/os-release ]] ||
  die "Требуется Debian или Ubuntu с systemd."

. /etc/os-release
case "${ID:-}" in
  debian|ubuntu) ;;
  *) die "Поддерживаются Debian и Ubuntu." ;;
esac

if [[ ${SSH_CONNECTION:-} == *:* ]]; then
  die "SSH-сессия использует IPv6. Переподключись по IPv4."
fi

node_dir=/opt/remnanode
site_dir=/opt/remnawave-selfsteal
rules=/etc/remnanode-firewall.nft
unit=/etc/systemd/system/remnanode-firewall.service
override=/etc/systemd/system/docker.service.d/remnanode-firewall.conf
ipv6_conf=/etc/sysctl.d/99-remnanode-ipv6.conf

for path in "$node_dir" "$site_dir" "$rules" "$unit" "$override" "$ipv6_conf"; do
  [[ ! -e $path && ! -L $path ]] || die "Уже существует: $path"
done

read -rp 'Домен Selfsteal, например edge.example.com: ' domain
domain=${domain,,}
label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
[[ ${#domain} -le 253 && $domain =~ ^($label\.)+$label$ ]] ||
  die "Введи домен без https://, порта и пути."

read -rp 'Исходящий публичный IPv4 панели Remnawave: ' panel_ip
[[ $panel_ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] ||
  die "Некорректный IPv4."

IFS=. read -ra octets <<< "$panel_ip"
for octet in "${octets[@]}"; do
  [[ $octet =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( 10#$octet <= 255 )) ||
    die "Некорректный IPv4."
done

read -rsp 'Новый SECRET_KEY ноды из панели: ' secret
printf '\n'
[[ -n $secret && $secret != *"'"* && $secret != *\\* && $secret != *$'\r'* ]] ||
  die "Вставь однострочное значение SECRET_KEY без окружающих кавычек."

apt-get update
apt-get install -y ca-certificates curl nftables iproute2 procps openssl

check_ports() {
  local port
  for port in 80 443 2222 9443; do
    [[ -z $(ss -H -ltn "sport = :$port") ]] ||
      die "TCP-порт $port занят. Проверь: ss -ltnp 'sport = :$port'"
  done
}

check_ports

if nft list table inet remnanode_guard >/dev/null 2>&1; then
  die "Таблица nftables remnanode_guard уже существует."
fi

if ! command -v docker >/dev/null; then
  installer=$(mktemp)
  trap 'rm -f "$installer"' EXIT
  curl -fsSL https://get.docker.com -o "$installer"
  sh "$installer"
fi

docker compose version >/dev/null || die "Требуется Docker Compose v2."
systemctl enable --now docker

for name in remnanode caddy-remnawave; do
  if docker container inspect "$name" >/dev/null 2>&1; then
    die "Контейнер $name уже существует."
  fi
done
check_ports

# Скачиваем образы до изменения сетевых настроек.
docker pull remnawave/node:latest
docker pull caddy:2

# Собственная таблица nftables. Оба контейнера используют network_mode: host,
# поэтому входящие соединения к API ноды проходят через цепочку input.
cat > "$rules" <<EOF
add table inet remnanode_guard
flush table inet remnanode_guard
table inet remnanode_guard {
  chain input {
    type filter hook input priority -100; policy accept;
    meta nfproto ipv6 counter drop
    ip saddr != $panel_ip tcp dport 2222 counter drop
  }
}
EOF

nft -c -f "$rules"
nft_bin=$(command -v nft)

cat > "$unit" <<EOF
[Unit]
Description=Remnawave node ingress firewall
After=nftables.service ufw.service
Before=docker.service

[Service]
Type=oneshot
ExecStart=$nft_bin -f $rules
ExecReload=$nft_bin -f $rules
RemainAfterExit=yes

[Install]
WantedBy=multi-user.target
EOF

install -d -m 755 "$(dirname "$override")"
cat > "$override" <<'EOF'
[Unit]
Requires=remnanode-firewall.service
After=remnanode-firewall.service
EOF

systemctl daemon-reload
systemctl enable --now remnanode-firewall.service

if command -v ufw >/dev/null && LC_ALL=C ufw status | grep -q '^Status: active'; then
  ufw allow from "$panel_ip" to any port 2222 proto tcp
  ufw allow 80/tcp
  ufw allow 443/tcp
fi

# Повторно применяем таблицу после настройки UFW.
systemctl reload remnanode-firewall.service

cat > "$ipv6_conf" <<'EOF'
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.all.disable_ipv6 = 1
EOF

if [[ -d /proc/sys/net/ipv6/conf ]]; then
  sysctl -p "$ipv6_conf"
fi

install -d -m 700 "$node_dir" "$site_dir"
install -d -m 755 "$site_dir/html"

printf "SECRET_KEY='%s'\n" "$secret" > "$node_dir/.env"
unset secret

# Формат панели. Compose подставляет SECRET_KEY из /opt/remnanode/.env.
cat > "$node_dir/docker-compose.yml" <<'EOF'
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: remnawave/node:latest
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    environment:
      NODE_PORT: "2222"
      SECRET_KEY: "${SECRET_KEY:?Укажи SECRET_KEY в .env}"
EOF

printf 'SELF_STEAL_DOMAIN=%s\n' "$domain" > "$site_dir/.env"

# Сертификат получается через публичный HTTP/80.
# HTTPS-сайт слушает на loopback; публичный TCP/443 займёт Xray.
cat > "$site_dir/Caddyfile" <<'EOF'
{
    https_port 9443
    auto_https disable_redirects
}

http://{$SELF_STEAL_DOMAIN} {
    bind 0.0.0.0
    redir https://{$SELF_STEAL_DOMAIN}{uri} permanent
}

https://{$SELF_STEAL_DOMAIN} {
    bind 127.0.0.1
    tls {
        issuer acme {
            disable_tlsalpn_challenge
        }
    }
    root * /var/www/html
    file_server
}
EOF

cat > "$site_dir/html/index.html" <<EOF
<!doctype html>
<html lang="ru">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>$domain</title>
</head>
<body>
  <main><h1>$domain</h1><p>Сайт работает.</p></main>
</body>
</html>
EOF
chmod 644 "$site_dir/html/index.html"

cat > "$site_dir/docker-compose.yml" <<'EOF'
services:
  caddy:
    image: caddy:2
    container_name: caddy-remnawave
    restart: unless-stopped
    network_mode: host
    env_file:
      - .env
    volumes:
      - ./Caddyfile:/etc/caddy/Caddyfile:ro
      - ./html:/var/www/html:ro
      - caddy_data:/data
      - caddy_config:/config

volumes:
  caddy_data:
  caddy_config:
EOF

short_id=$(openssl rand -hex 8)
cat > "$node_dir/panel-settings.txt" <<EOF
Нода в Remnawave
  Адрес ноды: публичный IPv4 этого VPS
  Порт API: 2222
  Разрешённый исходящий IPv4 панели: $panel_ip

Профиль Xray в панели
  protocol: vless
  listen: 0.0.0.0
  port: 443
  settings.decryption: none
  streamSettings.network: tcp
  streamSettings.security: reality
  realitySettings.target: 127.0.0.1:9443
  realitySettings.xver: 0
  realitySettings.serverNames: ["$domain"]
  realitySettings.shortIds: ["$short_id"]
  realitySettings.privateKey: приватный ключ пары REALITY

Host / клиент
  Адрес: $domain
  Порт: 443
  SNI: $domain
  Short ID: $short_id
  Public key: публичный ключ той же пары REALITY
  Fingerprint: chrome (для клиента с uTLS)
  Flow: xtls-rprx-vision (согласовать с профилем)
EOF

node_compose=(
  docker compose
  --project-directory "$node_dir"
  --env-file "$node_dir/.env"
  -f "$node_dir/docker-compose.yml"
)
site_compose=(
  docker compose
  --project-directory "$site_dir"
  --env-file "$site_dir/.env"
  -f "$site_dir/docker-compose.yml"
)

# Экспортированные переменные оболочки имеют приоритет над Compose .env.
unset SECRET_KEY SELF_STEAL_DOMAIN

"${node_compose[@]}" config --quiet
"${site_compose[@]}" config --quiet
"${site_compose[@]}" run --rm --no-deps caddy \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile

"${site_compose[@]}" up -d
"${node_compose[@]}" up -d

printf '\nОжидаю действительный HTTPS-сертификат для %s...\n' "$domain"
if ! curl --silent --fail --noproxy '*' \
    --retry 24 --retry-all-errors --retry-delay 5 --retry-max-time 125 \
    --max-time 5 --resolve "$domain:9443:127.0.0.1" \
    "https://$domain:9443/" -o /dev/null; then
  die "HTTPS пока не подтверждён. Проверь DNS, внешний TCP/80 и docker logs --tail 80 caddy-remnawave. После исправления Caddy повторит получение сертификата."
fi

printf '\nЛокальный HTTPS проверен. Действующие правила firewall:\n'
nft list chain inet remnanode_guard input

printf '\nПараметры сохранены в %s/panel-settings.txt\n\n' "$node_dir"
cat "$node_dir/panel-settings.txt"
