#!/usr/bin/env bash
# Estado del despliegue. Si la EC2 esta detenida (el Learner Lab la apaga al cerrar la
# sesion) la inicia y espera a que el backend vuelva (todo tiene restart: unless-stopped).
#
#   bash infra/estado.sh
source "$(dirname "$0")/comun.sh"
aws_ok
requiere_servidor

E=$(aws ec2 describe-instances --instance-ids "$INSTANCE_ID" --query 'Reservations[0].Instances[0].State.Name' --output text)
info "EC2 $INSTANCE_ID: $E"
if [ "$E" = "stopped" ]; then
  aws ec2 start-instances --instance-ids "$INSTANCE_ID" >/dev/null
  aws ec2 wait instance-running --instance-ids "$INSTANCE_ID"
  ok "iniciada; esperando a SSH"
  for i in $(seq 1 30); do ssh_srv true 2>/dev/null && break; sleep 5; done
fi

# Tu IP pudo cambiar desde la ultima vez.
ssh_srv true 2>/dev/null || bash "$INFRA/ssh.sh" abrir

info "Contenedores"
ssh_srv "cd $REMOTO && docker compose -f docker-compose.prod.yml ps -a --format 'table {{.Service}}\t{{.Status}}'"

info "URLs"
printf '    Front:  %s  -> %s\n' "${FRONT_URL:-?}/" "$(curl -s -o /dev/null -w '%{http_code}' "${FRONT_URL:-http://x}/")"
printf '    API:    %s  -> %s\n' "${API_URL:-?}/actuator/health" "$(curl -s "${API_URL:-http://x}/actuator/health")"
printf '    SSH:    bash infra/ssh.sh   |  RabbitMQ: bash infra/ssh.sh tunel rabbit\n'
