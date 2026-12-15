#!/usr/bin/env bash
# Compila el Frontend (Astro estatico) y lo publica en el sitio web estatico de una
# Storage Account de Azure (HTTPS: https://<cuenta>.z13.web.core.windows.net).
#
#   bash infra/deploy-frontend.sh
#
# Se compila desde tu copia local de Frontend/ (avisa si tiene cambios sin commit).
# Las PUBLIC_* salen de Frontend/.env.production, salvo las URLs, que se fuerzan aqui:
#   PUBLIC_BFF_BASE_URL          = APIGW_URL (AWS API Gateway, infra/aws-apigateway.sh) si existe;
#                                  si no, API_URL (https://<ip>.sslip.io de la EC2)
#   PUBLIC_AZURE_REDIRECT_URI    = <front>/auth/callback/
#   PUBLIC_AZURE_POST_LOGOUT_URI = <front>/login/
# Esas dos URIs deben estar registradas (plataforma SPA) en la App Registration de Azure AD.
#
# Por que Storage y no Static Web Apps: la suscripcion Azure for Students bloquea Static
# Web Apps en todas sus regiones permitidas.
source "$(dirname "$0")/comun.sh"
az_ok
[ -n "${API_URL:-}" ] || fallo "no hay API_URL: ejecuta antes infra/servidor.sh"
# Entrada del front: AWS API Gateway (valida el JWT antes de llegar a la EC2) cuando esta creado.
API_FRONT="${APIGW_URL:-$API_URL}"

AZ=(--subscription "$AZ_SUSCRIPCION")
WEB=$(az storage account show -n "$AZ_STORAGE" -g "$AZ_GRUPO" "${AZ[@]}" --query primaryEndpoints.web -o tsv)
guardar FRONT_URL "${WEB%/}"

if [ -d "$FRONTEND/.git" ]; then
  s=$(git -C "$FRONTEND" status --porcelain | wc -l)
  [ "$s" != 0 ] && echo "    AVISO Frontend: $s archivo(s) sin commit (se publican igual, desde tu copia local)"
fi

info "Compilando el front contra $API_FRONT"
(
  cd "$FRONTEND"
  export PUBLIC_BFF_BASE_URL="$API_FRONT"
  export PUBLIC_AZURE_REDIRECT_URI="$FRONT_URL/auth/callback/"
  export PUBLIC_AZURE_POST_LOGOUT_URI="$FRONT_URL/login/"
  npm run build --silent
)
DIST="$FRONTEND/dist"
DIST_W=$(cygpath -m "$DIST" 2>/dev/null || echo "$DIST")   # ruta para az (Windows)
# Nada sensible debe ir al sitio publico.
find "$DIST" \( -name '.env*' -o -name '*.map' -o -name '.git*' \) -print -delete

info "Publicando en $FRONT_URL"
# Llave de la cuenta solo en memoria, para esta ejecucion.
export AZURE_STORAGE_ACCOUNT="$AZ_STORAGE"
AZURE_STORAGE_KEY=$(az storage account keys list -n "$AZ_STORAGE" -g "$AZ_GRUPO" "${AZ[@]}" --query '[0].value' -o tsv)
export AZURE_STORAGE_KEY
B=(--destination '$web' --overwrite true --no-progress --only-show-errors --output none)

# Content-Type explicito: en Windows el CLI adivina por el registro y puede servir .js
# como text/plain, que el navegador rechaza para modulos.
subir() { # patron content-type cache-control
  az storage blob upload-batch --source "$DIST_W" "${B[@]}" --pattern "$1" \
    --content-type "$2" --content-cache-control "$3"
}
INMUTABLE="public, max-age=31536000, immutable"
SIN_CACHE="no-cache"
subir '_astro/*.js'  'text/javascript; charset=utf-8' "$INMUTABLE"
subir '_astro/*.css' 'text/css; charset=utf-8'        "$INMUTABLE"
# (el patron es fnmatch: '*' tambien cruza '/', asi que '*.html' cubre subcarpetas)
subir '*.html'       'text/html; charset=utf-8'       "$SIN_CACHE"
subir '*.svg'        'image/svg+xml'                  "public, max-age=86400"
subir '*.ico'        'image/x-icon'                   "public, max-age=86400"
subir '*.png'        'image/png'                      "public, max-age=86400"
subir '*.webp'       'image/webp'                     "public, max-age=86400"
subir '*.woff2'      'font/woff2'                     "public, max-age=31536000"
subir '*.json'       'application/json'               "no-cache"
OTROS=$(cd "$DIST" && find . -type f ! -name '*.js' ! -name '*.css' ! -name '*.html' ! -name '*.svg' \
        ! -name '*.ico' ! -name '*.png' ! -name '*.webp' ! -name '*.woff2' ! -name '*.json')
[ -z "$OTROS" ] || echo "    AVISO: tipos no contemplados (no se subieron), agregalos al script: $OTROS"

info "Borrando archivos que ya no existen en el build"
LOCALES=$(cd "$DIST" && find . -type f | sed 's|^\./||' | sort)
REMOTOS=$(az storage blob list -c '$web' --num-results '*' --query '[].name' -o tsv --only-show-errors | tr -d '\r' | sort)
comm -13 <(echo "$LOCALES") <(echo "$REMOTOS") | while read -r f; do
  [ -n "$f" ] && az storage blob delete -c '$web' -n "$f" --only-show-errors && echo "    - $f"
done

ok "Front: $FRONT_URL/"
ok "API:   $API_FRONT/api/"
