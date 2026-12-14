#!/usr/bin/env bash
# Configura nginx del host con HTTPS (Let's Encrypt) delante del api-gateway.
# Idempotente: si el certificado ya existe solo reescribe la config de nginx.
#
#   bash infra/servidor.sh
#
# Dominio: <ip-con-guiones>.sslip.io, que resuelve solo a la IP elastica (no hay que
# registrar nada). Si Let's Encrypt rechaza sslip.io (limite semanal), prueba nip.io.
#
# Publico:  https://<dominio>/api/**            -> api-gateway (127.0.0.1:8080)
#           https://<dominio>/actuator/health   -> salud del gateway
#           todo lo demas                        -> 404
# Kafka UI y RabbitMQ NO se publican: se usan por tunel (infra/ssh.sh tunel ...).
source "$(dirname "$0")/comun.sh"
requiere_servidor

DOMINIO=""
for d in "${EIP//./-}.sslip.io" "$EIP.nip.io"; do
  info "Certificado TLS para $d"
  if ssh_srv "sudo test -d /etc/letsencrypt/live/$d" ; then ok "ya existe"; DOMINIO=$d; break; fi
  if ssh_srv "sudo PYTHONWARNINGS=ignore certbot certonly --webroot -w /var/www/certbot -d $d --non-interactive --agree-tos \
                --register-unsafely-without-email -q"; then
    ok "emitido"; DOMINIO=$d; break
  fi
  echo "    fallo con $d, probando el siguiente" >&2
done
[ -n "$DOMINIO" ] || fallo "no se pudo emitir el certificado"
guardar DOMINIO "$DOMINIO"
guardar API_URL "https://$DOMINIO"

info "nginx"
ssh_srv "sudo tee /etc/nginx/conf.d/tallerpro.conf >/dev/null && sudo nginx -t -q && sudo systemctl reload nginx" <<EOF
# Generado por infra/servidor.sh: no editar a mano en el servidor.
server {
    listen 80 default_server;
    server_name _;
    location /.well-known/acme-challenge/ { root /var/www/certbot; }
    location / { return 301 https://$DOMINIO\$request_uri; }
}

server {
    listen 443 ssl default_server;
    http2 on;
    server_name $DOMINIO;

    ssl_certificate     /etc/letsencrypt/live/$DOMINIO/fullchain.pem;
    ssl_certificate_key /etc/letsencrypt/live/$DOMINIO/privkey.pem;
    ssl_protocols TLSv1.2 TLSv1.3;

    server_tokens off;
    add_header Strict-Transport-Security "max-age=31536000" always;
    add_header X-Content-Type-Options "nosniff" always;
    client_max_body_size 20m;

    location /api/ {
        proxy_pass http://127.0.0.1:8080;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_read_timeout 120s;
    }

    location = /actuator/health {
        proxy_pass http://127.0.0.1:8080/actuator/health;
    }

    location / { return 404; }
}
EOF
ok "https://$DOMINIO/api/  ->  api-gateway"
echo
ok "Siguiente: bash infra/deploy-backend.sh"
