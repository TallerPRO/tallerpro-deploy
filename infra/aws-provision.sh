#!/usr/bin/env bash
# Crea (o completa) la infraestructura AWS del backend. Idempotente: se puede volver a
# ejecutar; lo que ya existe se reutiliza (se busca por nombre/tag).
#
#   bash infra/aws-provision.sh
#
# Crea: par de llaves, security group (80/443 abiertos, 22 solo desde tu IP actual),
# EC2 Amazon Linux 2023 con Docker (infra/user-data.sh) e IP elastica.
# Si tu IP cambia, vuelve a ejecutarlo (o infra/ssh.sh abrir) para actualizar la regla SSH.
source "$(dirname "$0")/comun.sh"
aws_ok

# ---------- Par de llaves ----------
info "Par de llaves $NOMBRE-key"
if aws ec2 describe-key-pairs --key-names "$NOMBRE-key" >/dev/null 2>&1; then
  [ -f "$LLAVE" ] || fallo "el par $NOMBRE-key existe en AWS pero no esta $LLAVE (borralo en la consola EC2 y reintenta)"
  ok "ya existe"
else
  aws ec2 create-key-pair --key-name "$NOMBRE-key" --key-type ed25519 --query KeyMaterial --output text | tr -d '\r' | sed '/^$/d' > "$LLAVE"
  chmod 600 "$LLAVE"
  ok "creado: $LLAVE"
fi

# ---------- Security group ----------
info "Security group $NOMBRE-sg"
VPC=$(aws ec2 describe-vpcs --filters Name=isDefault,Values=true --query 'Vpcs[0].VpcId' --output text)
SG=$(aws ec2 describe-security-groups --filters Name=group-name,Values="$NOMBRE-sg" Name=vpc-id,Values="$VPC" \
     --query 'SecurityGroups[0].GroupId' --output text)
if [ "$SG" = "None" ]; then
  SG=$(aws ec2 create-security-group --group-name "$NOMBRE-sg" --vpc-id "$VPC" \
       --description "TallerPro backend: HTTP/HTTPS publico, SSH solo admin" --query GroupId --output text)
  for p in 80 443; do
    aws ec2 authorize-security-group-ingress --group-id "$SG" --protocol tcp --port $p --cidr 0.0.0.0/0 >/dev/null
  done
  ok "creado $SG"
else
  ok "ya existe $SG"
fi
guardar SG_ID "$SG"
bash "$INFRA/ssh.sh" abrir

# ---------- EC2 ----------
info "Instancia $NOMBRE-backend ($TIPO_INSTANCIA)"
ID=$(aws ec2 describe-instances --filters Name=tag:Name,Values="$NOMBRE-backend" \
     Name=instance-state-name,Values=pending,running,stopping,stopped \
     --query 'Reservations[0].Instances[0].InstanceId' --output text)
if [ "$ID" = "None" ]; then
  # Ultima AMI de Amazon Linux 2023 (el Learner Lab no deja leer el parametro SSM publico).
  AMI=$(aws ec2 describe-images --owners amazon \
        --filters 'Name=name,Values=al2023-ami-2023.*-kernel-*-x86_64' Name=state,Values=available \
        --query 'sort_by(Images,&CreationDate)[-1].ImageId' --output text)
  ID=$(aws ec2 run-instances --image-id "$AMI" --instance-type "$TIPO_INSTANCIA" \
       --key-name "$NOMBRE-key" --security-group-ids "$SG" \
       --block-device-mappings "DeviceName=/dev/xvda,Ebs={VolumeSize=$DISCO_GB,VolumeType=gp3,DeleteOnTermination=true}" \
       --metadata-options HttpTokens=required,HttpEndpoint=enabled \
       --user-data "file://$(cygpath -m "$INFRA/user-data.sh" 2>/dev/null || echo "$INFRA/user-data.sh")" \
       --tag-specifications "ResourceType=instance,Tags=[{Key=Name,Value=$NOMBRE-backend},{Key=Proyecto,Value=$NOMBRE}]" \
       --query 'Instances[0].InstanceId' --output text)
  rm -f "$LOCAL/known_hosts"   # instancia nueva = huella SSH nueva
  ok "creada $ID (AMI $AMI)"
else
  ok "ya existe $ID"
fi
guardar INSTANCE_ID "$ID"
ESTADO_EC2=$(aws ec2 describe-instances --instance-ids "$ID" --query 'Reservations[0].Instances[0].State.Name' --output text)
[ "$ESTADO_EC2" = "stopped" ] && { aws ec2 start-instances --instance-ids "$ID" >/dev/null; ok "estaba detenida: iniciando"; }
aws ec2 wait instance-running --instance-ids "$ID"

# ---------- IP elastica ----------
info "IP elastica"
ALLOC=$(aws ec2 describe-addresses --filters Name=tag:Name,Values="$NOMBRE-eip" --query 'Addresses[0].AllocationId' --output text)
if [ "$ALLOC" = "None" ]; then
  ALLOC=$(aws ec2 allocate-address --domain vpc \
          --tag-specifications "ResourceType=elastic-ip,Tags=[{Key=Name,Value=$NOMBRE-eip},{Key=Proyecto,Value=$NOMBRE}]" \
          --query AllocationId --output text)
fi
aws ec2 associate-address --allocation-id "$ALLOC" --instance-id "$ID" --allow-reassociation >/dev/null
IP=$(aws ec2 describe-addresses --allocation-ids "$ALLOC" --query 'Addresses[0].PublicIp' --output text)
guardar EIP "$IP"
ok "$IP"

# ---------- Esperar a que cloud-init termine ----------
info "Esperando SSH y la instalacion inicial (Docker, nginx, certbot)"
for i in $(seq 1 60); do
  if ssh_srv 'test -f /var/lib/tallerpro-listo' 2>/dev/null; then ok "servidor listo"; break; fi
  [ "$i" = 60 ] && fallo "el servidor no termino la instalacion; revisa: infra/ssh.sh 'sudo tail -50 /var/log/cloud-init-output.log'"
  sleep 10
done

echo
ok "Instancia: $ID   IP: $EIP"
ok "Siguiente: bash infra/servidor.sh   (TLS + nginx)"
