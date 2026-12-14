#!/usr/bin/env bash
# Despliega (o actualiza) el backend en la EC2 desde GitHub.
#
#   bash infra/deploy-backend.sh                    todo (menos el frontend, que va en Azure)
#   bash infra/deploy-backend.sh ms-tallerpro-jobs  solo ese servicio (y lo que necesite)
#   bash infra/deploy-backend.sh --env              solo sube el .env y recrea lo que cambio
#
# Flujo de un cambio: commit + push en el repo del servicio -> este script con el servicio.
# El servidor no tiene cambios propios: cada repo se deja EXACTAMENTE en origin/<rama> de
# infra/repos.conf (git reset --hard).
#
# .env: la fuente es Backend/.env de tu PC (fuera de git). Se sube con permisos 600 y con
# FRONTEND_ORIGINS = URL del front en Azure y el gateway escuchando solo en 127.0.0.1.
source "$(dirname "$0")/comun.sh"
requiere_servidor
[ -f "$BACKEND/.env" ] || fallo "falta $BACKEND/.env (parte de .env.example)"

SOLO_ENV=false
[ "${1:-}" = "--env" ] && { SOLO_ENV=true; shift; }
SERVICIOS=("$@")

# ---------- Aviso si hay cambios locales que el servidor no vera ----------
if ! $SOLO_ENV; then
  info "Revisando que los repos locales esten subidos a GitHub"
  while read -r dir url rama; do
    [[ -z "$dir" || "$dir" == \#* ]] && continue
    d="$BACKEND/$dir"; [ -d "$d/.git" ] || continue
    git -C "$d" fetch -q origin "$rama" 2>/dev/null || true
    sucios=$(git -C "$d" status --porcelain | wc -l)
    adelante=$(git -C "$d" rev-list --count "origin/$rama..HEAD" 2>/dev/null || echo "?")
    actual=$(git -C "$d" branch --show-current)
    [ "$sucios" != 0 ] && echo "    AVISO $dir: $sucios archivo(s) sin commit (no se despliegan)"
    [ "$adelante" != 0 ] && echo "    AVISO $dir: $adelante commit(s) sin push en $actual"
    [ "$actual" != "$rama" ] && echo "    AVISO $dir: estas en '$actual' pero se despliega '$rama' (infra/repos.conf)"
  done < "$INFRA/repos.conf"
fi

# ---------- Codigo ----------
if ! $SOLO_ENV; then
  info "Actualizando repos en el servidor"
  REPOS=$(grep -vE '^\s*(#|$)' "$INFRA/repos.conf")
  ssh_srv "bash -s" <<EOF
set -euo pipefail
cd /home/ec2-user/tallerpro
while read -r dir url rama; do
  destino=Backend/\$dir; [ "\$dir" = "." ] && destino=Backend
  if [ ! -d "\$destino/.git" ]; then
    git clone -q -b "\$rama" "\$url" "\$destino"
  else
    git -C "\$destino" fetch -q origin "\$rama"
    git -C "\$destino" checkout -q -B "\$rama" "origin/\$rama"
    git -C "\$destino" reset -q --hard "origin/\$rama"
  fi
  printf '    %-22s %-26s %s\n' "\$dir" "\$rama" "\$(git -C "\$destino" log -1 --format='%h %s' | cut -c1-60)"
done <<'REPOS'
$REPOS
REPOS
EOF
fi

# ---------- .env ----------
info "Subiendo .env"
TMP="$LOCAL/env.subir"
trap 'rm -f "$TMP"' EXIT
grep -vE '^(FRONTEND_ORIGINS|GATEWAY_BIND_ADDRESS)=' "$BACKEND/.env" > "$TMP"
{
  echo "GATEWAY_BIND_ADDRESS=127.0.0.1"
  echo "FRONTEND_ORIGINS=${FRONT_URL:-$(grep -E '^FRONTEND_ORIGINS=' "$BACKEND/.env" | cut -d= -f2-)}"
} >> "$TMP"
ssh_srv "umask 077 && cat > $REMOTO/.env" < "$TMP"
ok "FRONTEND_ORIGINS=$(grep '^FRONTEND_ORIGINS=' "$TMP" | cut -d= -f2-)"

# ---------- Build y arranque ----------
info "Build y arranque (puede tardar: compila con Maven dentro de Docker)"
ssh_srv "bash -s" <<EOF
set -euo pipefail
cd $REMOTO
C="docker compose -f docker-compose.prod.yml --env-file .env"
\$C config -q
SERV="${SERVICIOS[*]:-}"
if [ -z "\$SERV" ]; then
  # Todo menos el frontend (Azure) y kafka-init (one-shot: lo arranca depends_on).
  SERV=\$(\$C config --services | grep -vxE 'frontend|kafka-init' | tr '\n' ' ')
fi
if ! $SOLO_ENV; then
  # Uno por uno: en paralelo, 7 builds de Maven agotan la RAM.
  for s in \$SERV; do
    if \$C config --format json | python3 -c "import json,sys;sys.exit(0 if 'build' in json.load(sys.stdin)['services']['\$s'] else 1)"; then
      echo "    build \$s"; \$C build -q "\$s"
    fi
  done
fi
\$C up -d --wait --wait-timeout 600 \$SERV
docker image prune -f >/dev/null
\$C ps --format 'table {{.Service}}\t{{.Status}}'
EOF
ok "Backend desplegado: ${API_URL:-https://$EIP}/actuator/health"
