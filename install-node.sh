cat > install-remnanode.sh <<'INSTALL_SCRIPT'
#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

die() {
  printf 'Ошибка: %s\n' "$*" >&2
  exit 1
}

[[ $EUID -eq 0 ]] || die "Запусти скрипт через sudo bash."
[[ -d /run/systemd/system && -r /etc/os-release ]] ||
  die "Требуется Debian или Ubuntu с systemd."
. /etc/os-release
case "$ID" in
  debian|ubuntu) ;;
  *) die "Этот установщик рассчитан на Debian и Ubuntu." ;;
esac

if [[ ${SSH_CONNECTION:-} == *:* ]]; then
  die "Текущая SSH-сессия использует IPv6. Переподключись по IPv4."
fi

node_dir=/opt/remnanode
site_dir=/opt/remnawave-selfsteal
rules=/etc/remnanode-firewall.nft
unit=/etc/systemd/system/remnanode-firewall.service
override=/etc/systemd/system/docker.service.d/remnanode-firewall.conf
ipv6_conf=/etc/sysctl.d/99-remnanode-ipv6.conf

for path in "$node_dir" "$site_dir" "$rules" "$unit" "$override" "$ipv6_conf"; do
  [[ ! -e $path && ! -L $path ]] || die "Путь уже существует: $path"
done

read -rp 'Домен Selfsteal, например edge.example.com: ' domain
domain=${domain,,}
label='[a-z0-9]([a-z0-9-]{0,61}[a-z0-9])?'
[[ ${#domain} -le 253 && $domain =~ ^($label\.)+$label$ ]] ||
  die "Введи доменное имя без https://, порта и пути."

read -rp 'Исходящий IPv4 панели Remnawave: ' panel_ip
[[ $panel_ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "Некорректный IPv4."
IFS=. read -ra octets <<< "$panel_ip"
for octet in "${octets[@]}"; do
  [[ $octet =~ ^(0|[1-9][0-9]{0,2})$ ]] && (( 10#$octet <= 255 )) ||
    die "Некорректный IPv4."
done

read -rsp 'SECRET_KEY ноды из панели Remnawave: ' secret
printf '\n'
[[ -n $secret && $secret != *"'"* && $secret != *\\* && $secret != *$'\r'* ]] ||
  die "Требуется однострочный SECRET_KEY из панели."

apt-get update
apt-get install -y ca-certificates curl nftables iproute2 procps openssl

for port in 80 443 2222 9443; do
  [[ -z $(ss -H -ltn "sport = :$port") ]] ||
    die "TCP-порт $port занят. Проверь: ss -ltnp 'sport = :$port'"
done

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

# Фильтр применяется к хосту: оба контейнера используют network_mode: host.
# Повторное применение атомарно обновляет только нашу таблицу.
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
Description=Remnawave node firewall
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

cat > "$ipv6_conf" <<'EOF'
net.ipv6.conf.default.disable_ipv6 = 1
net.ipv6.conf.all.disable_ipv6 = 1
EOF
if [[ -d /proc/sys/net/ipv6/conf ]]; then
  sysctl -p "$ipv6_conf"
fi

install -d -m 700 "$node_dir" "$site_dir"
install -d -m 755 "$site_dir/html"

printf "NODE_PORT=2222\nSECRET_KEY='%s'\n" "$secret" > "$node_dir/.env"
unset secret
cat > "$node_dir/compose.yaml" <<'EOF'
services:
  remnanode:
    image: remnawave/node:latest
    container_name: remnanode
    hostname: remnanode
    restart: unless-stopped
    network_mode: host
    env_file:
      - .env
EOF

printf 'SELF_STEAL_DOMAIN=%s\n' "$domain" > "$site_dir/.env"

# Публичный TCP/443 занимает Xray. Caddy получает сертификат через HTTP-01.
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

cat > "$site_dir/compose.yaml" <<'EOF'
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
  Адрес подключения панели: публичный IPv4 этого VPS
  Порт API: 2222
  Разрешённый исходящий IPv4 панели: $panel_ip

Профиль Xray в Remnawave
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
  realitySettings.privateKey: приватный ключ пары REALITY из панели

Host и клиент
  Адрес: $domain
  Порт: 443
  SNI: $domain
  Fingerprint: chrome
  Short ID: $short_id
  Public key: публичный ключ той же пары REALITY
  Flow: xtls-rprx-vision (согласовать в профиле и клиенте)
EOF

node_compose=(docker compose --project-directory "$node_dir" -f "$node_dir/compose.yaml")
site_compose=(docker compose --project-directory "$site_dir" -f "$site_dir/compose.yaml")

"${node_compose[@]}" pull
"${site_compose[@]}" pull
"${site_compose[@]}" run --rm --no-deps caddy \
  caddy validate --config /etc/caddy/Caddyfile --adapter caddyfile
"${site_compose[@]}" up -d
"${node_compose[@]}" up -d

printf '\nОжидаю HTTPS-сертификат для %s...\n' "$domain"
if ! curl --silent --fail --noproxy '*' \
    --retry 24 --retry-all-errors --retry-delay 5 --retry-max-time 125 \
    --max-time 5 --resolve "$domain:9443:127.0.0.1" \
    "https://$domain:9443/" -o /dev/null; then
  die "Контейнеры запущены, но HTTPS ещё не подтверждён. Проверь DNS, доступность TCP/80 и docker logs caddy-remnawave. Параметры панели сохранены в $node_dir/panel-settings.txt."
fi

printf '\nЛокальный HTTPS проверен. Параметры сохранены в %s/panel-settings.txt\n\n' "$node_dir"
cat "$node_dir/panel-settings.txt"
INSTALL_SCRIPT

chmod 700 install-remnanode.sh
sudo bash ./install-remnanode.sh
