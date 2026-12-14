#!/bin/bash
# cloud-init de la EC2 (Amazon Linux 2023): se ejecuta UNA vez al crear la instancia.
# Instala Docker + Compose + Buildx, git, nginx y certbot, y agrega 4 GB de swap
# (los builds de Maven de 7 servicios aprietan la RAM de un t3.large).
set -euxo pipefail

dnf install -y docker git nginx cronie python3-pip
systemctl enable --now docker crond
usermod -aG docker ec2-user

# Plugins de Docker (AL2023 no trae compose ni un buildx reciente).
P=/usr/local/lib/docker/cli-plugins
mkdir -p "$P"
curl -fsSL https://github.com/docker/compose/releases/latest/download/docker-compose-linux-x86_64 -o "$P/docker-compose"
BX=$(curl -fsSL https://api.github.com/repos/docker/buildx/releases/latest | python3 -c 'import json,sys;print(json.load(sys.stdin)["tag_name"])')
curl -fsSL "https://github.com/docker/buildx/releases/download/$BX/buildx-$BX.linux-amd64" -o "$P/docker-buildx"
chmod +x "$P/docker-compose" "$P/docker-buildx"

# Swap
if [ ! -f /swapfile ]; then
  fallocate -l 4G /swapfile && chmod 600 /swapfile && mkswap /swapfile && swapon /swapfile
  echo '/swapfile none swap sw 0 0' >> /etc/fstab
fi

# certbot en un venv (AL2023 no lo empaqueta) + renovacion diaria.
python3 -m venv /opt/certbot
/opt/certbot/bin/pip install -q --upgrade pip certbot
ln -sf /opt/certbot/bin/certbot /usr/local/bin/certbot
echo '17 3 * * * root /usr/local/bin/certbot renew -q --deploy-hook "systemctl reload nginx"' > /etc/cron.d/certbot

# nginx: solo el reto ACME hasta que infra/servidor.sh instale el certificado.
mkdir -p /var/www/certbot
cat > /etc/nginx/conf.d/tallerpro.conf <<'EOF'
server {
    listen 80 default_server;
    server_name _;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 404; }
}
EOF
# Quita el server por defecto de nginx.conf para que no choque con default_server.
sed -i '/^    server {/,/^    }/d' /etc/nginx/nginx.conf
systemctl enable --now nginx

mkdir -p /home/ec2-user/tallerpro && chown ec2-user:ec2-user /home/ec2-user/tallerpro
touch /var/lib/tallerpro-listo
