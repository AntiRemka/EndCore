#!/usr/bin/env bash
# Remnawave Node + Caddy self-steal (VLESS + XHTTP + Reality)
# Ubuntu/Debian, чистый VDS, запуск от root: bash install-node.sh
# До запуска: A-запись домена уже указывает на этот сервер (без CDN-проксирования),
# нода создана в панели и у вас есть SECRET_KEY.
set -euo pipefail

[[ $EUID -eq 0 ]] || { echo "Запустите от root"; exit 1; }

read -rp  "Домен ноды (нейтральный): " DOMAIN
read -rp  "IP панели Remnawave: " PANEL_IP
read -rp  "NODE_PORT [2222]: " NODE_PORT; NODE_PORT=${NODE_PORT:-2222}
read -rsp "SECRET_KEY из панели: " SECRET_KEY; echo
SECRET_KEY=${SECRET_KEY#SECRET_KEY=}
SECRET_KEY=${SECRET_KEY//\"/}
[[ -n $DOMAIN && -n $PANEL_IP && -n $SECRET_KEY ]] || { echo "Пустое значение"; exit 1; }

apt-get update -qq
apt-get install -y -qq curl openssl ufw
command -v docker >/dev/null || curl -fsSL https://get.docker.com | sh

# BBR
cat > /etc/sysctl.d/99-node.conf <<EOF
net.core.default_qdisc=fq
net.ipv4.tcp_congestion_control=bbr
EOF
sysctl -p /etc/sysctl.d/99-node.conf >/dev/null || echo "Предупреждение: BBR не включился, продолжаю"

mkdir -p /opt/remnanode /opt/selfsteal/html
cd /opt/remnanode

umask 077
cat > .env <<EOF
NODE_PORT=${NODE_PORT}
SECRET_KEY=${SECRET_KEY}
EOF
umask 022

cat > docker-compose.yml <<'EOF'
services:
  remnanode:
    container_name: remnanode
    hostname: remnanode
    image: remnawave/node:latest
    network_mode: host
    restart: always
    cap_add:
      - NET_ADMIN
    env_file: .env
    ulimits:
      nofile:
        soft: 1048576
        hard: 1048576
    logging:
      options: { max-size: "10m", max-file: "3" }

  caddy:
    container_name: caddy-selfsteal
    image: caddy:2
    network_mode: host
    restart: always
    volumes:
      - /opt/selfsteal/Caddyfile:/etc/caddy/Caddyfile:ro
      - /opt/selfsteal/html:/srv:ro
      - caddy_data:/data
      - caddy_config:/config
    logging:
      options: { max-size: "10m", max-file: "3" }

volumes:
  caddy_data:
  caddy_config:
EOF

cat > /opt/selfsteal/Caddyfile <<EOF
{
	https_port 9443
	servers {
		protocols h1 h2
	}
}

http://${DOMAIN} {
	redir https://${DOMAIN}{uri} permanent
}

https://${DOMAIN} {
	bind 127.0.0.1
	root * /srv
	encode gzip
	file_server
}
EOF

# Заглушка. ЗАМЕНИТЕ на свой уникальный сайт, разный на каждой ноде.
[[ -f /opt/selfsteal/html/index.html ]] || cat > /opt/selfsteal/html/index.html <<EOF
<!doctype html><html lang="en"><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>${DOMAIN}</title>
<body style="font-family:system-ui;max-width:40rem;margin:4rem auto;padding:0 1rem">
<h1>${DOMAIN}</h1><p>Internal file storage. Authorized users only.</p>
</body></html>
EOF

# Firewall: сначала SSH, чтобы не потерять доступ
SSH_PORT=$(sshd -T 2>/dev/null | awk '/^port /&&!p{print $2; p=1}' || true); SSH_PORT=${SSH_PORT:-22}
ufw allow "${SSH_PORT}/tcp"
ufw allow 80/tcp
ufw allow 443/tcp
ufw allow from "${PANEL_IP}" to any port "${NODE_PORT}" proto tcp
ufw --force enable

docker compose up -d

# Ключи Reality и готовый Config Profile
KEYS=$(docker run --rm ghcr.io/xtls/xray-core x25519)
PRIV=$(echo "$KEYS" | awk -F': *' '/Private/{print $2; exit}')
[[ -n $PRIV ]] || { echo "Не удалось получить ключ:"; echo "$KEYS"; exit 1; }
SID=$(openssl rand -hex 8)
XPATH="/$(openssl rand -hex 6)"
TAG="XHTTP_$(openssl rand -hex 3)"

cat > /opt/remnanode/config-profile.json <<EOF
{
  "log": { "loglevel": "warning" },
  "inbounds": [
    {
      "tag": "${TAG}",
      "port": 443,
      "listen": "0.0.0.0",
      "protocol": "vless",
      "settings": { "clients": [], "decryption": "none" },
      "streamSettings": {
        "network": "xhttp",
        "security": "reality",
        "xhttpSettings": { "path": "${XPATH}", "mode": "auto" },
        "realitySettings": {
          "target": "127.0.0.1:9443",
          "xver": 0,
          "serverNames": ["${DOMAIN}"],
          "privateKey": "${PRIV}",
          "shortIds": ["${SID}"]
        }
      },
      "sniffing": { "enabled": true, "destOverride": ["http", "tls", "quic"] }
    }
  ],
  "outbounds": [
    { "tag": "DIRECT", "protocol": "freedom" },
    { "tag": "BLOCK", "protocol": "blackhole" }
  ],
  "routing": {
    "rules": [
      { "ip": ["geoip:private", "geoip:ru"], "outboundTag": "BLOCK" },
      { "domain": ["geosite:private", "geosite:category-ru"], "outboundTag": "BLOCK" },
      { "protocol": ["bittorrent"], "outboundTag": "BLOCK" }
    ]
  }
}
EOF

echo
echo "===== Вставьте в панели: Config Profiles ====="
cat /opt/remnanode/config-profile.json
echo
echo "Копия: /opt/remnanode/config-profile.json"
echo "Проверка: curl -I https://${DOMAIN}  (после назначения профиля ноде)"
