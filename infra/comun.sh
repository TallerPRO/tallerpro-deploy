# Funciones y variables compartidas por los scripts de infra/. Se carga con `source`.
#
# Todo lo que es local y sensible vive en infra/.local/ (fuera de git):
#   tallerpro-key.pem   llave SSH de la EC2
#   estado.env          IDs y URLs de lo creado (instancia, IP, dominio, front)
#   known_hosts         huella SSH de la EC2
set -euo pipefail

INFRA="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKEND="$(cd "$INFRA/.." && pwd)"
FRONTEND="$(cd "$BACKEND/../Frontend" && pwd)"
LOCAL="$INFRA/.local"
mkdir -p "$LOCAL"

# ---- AWS (Learner Lab, cuenta actual) ----
# Git Bash no debe reescribir argumentos tipo /dev/xvda al llamar a aws/az (Windows).
aws() { MSYS_NO_PATHCONV=1 command aws "$@"; }
az()  { MSYS_NO_PATHCONV=1 command az "$@"; }
export AWS_REGION="${AWS_REGION:-us-east-1}" AWS_DEFAULT_REGION="${AWS_REGION:-us-east-1}" AWS_PAGER=""
NOMBRE=tallerpro
TIPO_INSTANCIA="${TIPO_INSTANCIA:-t3.large}"   # 8 GB: el compose usa ~4,3 GB en reposo
DISCO_GB=40
LLAVE="$LOCAL/tallerpro-key.pem"

# ---- Azure (front): suscripcion "Azure for Students" ----
AZ_SUSCRIPCION="${AZ_SUSCRIPCION:-c3114cfe-4bef-4a07-86e7-50687a3ef760}"
AZ_GRUPO=rg-tallerpro-front
AZ_STORAGE=tallerprofrontcfb2d2

# Directorio del proyecto en la EC2.
REMOTO=/home/ec2-user/tallerpro/Backend

ESTADO="$LOCAL/estado.env"
[ -f "$ESTADO" ] && source "$ESTADO"

# guardar CLAVE VALOR: persiste un dato en estado.env y lo deja en la variable.
guardar() {
  touch "$ESTADO"
  grep -v "^$1=" "$ESTADO" > "$ESTADO.tmp" || true
  printf '%s=%q\n' "$1" "$2" >> "$ESTADO.tmp"
  mv "$ESTADO.tmp" "$ESTADO"
  printf -v "$1" '%s' "$2"
}

info() { printf '\033[36m==> %s\033[0m\n' "$*"; }
ok()   { printf '\033[32m    %s\033[0m\n' "$*"; }
fallo(){ printf '\033[31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

aws_ok() {
  aws sts get-caller-identity >/dev/null 2>&1 \
    || fallo "credenciales de AWS vencidas: copia las nuevas del Learner Lab (AWS Details) a ~/.aws/credentials [default]"
}

az_ok() {
  az account show --subscription "$AZ_SUSCRIPCION" >/dev/null 2>&1 \
    || fallo "sesion de Azure vencida: ejecuta 'az login'"
}

requiere_servidor() {
  [ -n "${EIP:-}" ] || fallo "no hay servidor registrado en $ESTADO: ejecuta primero infra/aws-provision.sh"
  [ -f "$LLAVE" ] || fallo "falta la llave $LLAVE"
}

SSH_OPTS=(-i "$LLAVE" -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile="$LOCAL/known_hosts"
          -o ServerAliveInterval=30 -o ConnectTimeout=10 -o LogLevel=ERROR)
ssh_srv() { ssh "${SSH_OPTS[@]}" "ec2-user@$EIP" "$@"; }
scp_srv() { scp "${SSH_OPTS[@]}" "$@"; }
