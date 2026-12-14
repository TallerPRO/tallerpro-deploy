#!/usr/bin/env bash
# Acceso al servidor.
#
#   bash infra/ssh.sh                      sesion SSH interactiva
#   bash infra/ssh.sh '<comando>'          ejecuta un comando remoto
#   bash infra/ssh.sh abrir                permite SSH desde tu IP publica actual (y quita las anteriores)
#   bash infra/ssh.sh tunel rabbit         consola RabbitMQ (DLQ) en http://localhost:15672
#   bash infra/ssh.sh tunel kafka-ui       Kafka UI en http://localhost:8090 (la levanta si hace falta)
#
# En el servidor: cd ~/tallerpro/Backend && docker compose -f docker-compose.prod.yml ps
source "$(dirname "$0")/comun.sh"

case "${1:-}" in
  abrir)
    aws_ok
    [ -n "${SG_ID:-}" ] || fallo "no hay security group registrado"
    MI_IP=$(curl -fsS https://checkip.amazonaws.com | tr -d '[:space:]')
    info "SSH (22) solo desde $MI_IP/32"
    VIEJAS=$(aws ec2 describe-security-groups --group-ids "$SG_ID" \
      --query 'SecurityGroups[0].IpPermissions[?FromPort==`22`].IpRanges[].CidrIp' --output text)
    for c in $VIEJAS; do
      [ "$c" = "$MI_IP/32" ] && continue
      aws ec2 revoke-security-group-ingress --group-id "$SG_ID" --protocol tcp --port 22 --cidr "$c" >/dev/null
      ok "quitada $c"
    done
    grep -qw "$MI_IP/32" <<<"$VIEJAS" \
      || aws ec2 authorize-security-group-ingress --group-id "$SG_ID" --protocol tcp --port 22 --cidr "$MI_IP/32" >/dev/null
    ok "listo"
    ;;
  tunel)
    requiere_servidor
    case "${2:-}" in
      rabbit)
        # El cluster no publica puertos: se apunta a la IP interna del contenedor rabbitmq-1.
        IPC=$(ssh_srv "docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' tallerpro-prod-rabbitmq-1-1 2>/dev/null || docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}' rabbitmq-1" | awk '{print $1}')
        [ -n "$IPC" ] || fallo "no encontre el contenedor rabbitmq-1"
        info "Consola RabbitMQ: http://localhost:15672/#/queues  (filtra por 'dlq'; usuario RABBITMQ_USER del .env). Ctrl+C para cerrar."
        ssh "${SSH_OPTS[@]}" -N -L "15672:$IPC:15672" "ec2-user@$EIP"
        ;;
      kafka-ui)
        ssh_srv "cd $REMOTO && docker compose -f docker-compose.prod.yml --env-file .env --profile tools up -d kafka-ui" >/dev/null
        info "Kafka UI: http://localhost:8090  (KAFKA_UI_USER / KAFKA_UI_PASSWORD del .env). Ctrl+C para cerrar."
        ssh "${SSH_OPTS[@]}" -N -L 8090:127.0.0.1:8090 "ec2-user@$EIP"
        ;;
      *) fallo "uso: infra/ssh.sh tunel rabbit|kafka-ui" ;;
    esac
    ;;
  "")
    requiere_servidor
    ssh "${SSH_OPTS[@]}" -t "ec2-user@$EIP" "cd $REMOTO 2>/dev/null; exec bash -l"
    ;;
  *)
    requiere_servidor
    ssh_srv "$@"
    ;;
esac
